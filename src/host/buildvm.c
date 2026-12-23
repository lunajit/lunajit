// Generate headers from the definitions of the bytecode instructions and from
// the LJLIB_* macros in the sources of the libraries. Only runs during a build.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// Usage: buildvm <mode> <output file> [lib/*.c]
//   bcdef   list of the fast functions with a handler in the interpreter
//   ffdef   list of all library functions
//   libdef  tables to register the library functions
//   vmdef   names of instructions and library functions for the Lua modules
//   rawbc   uncompressed bytecode, for LUAJIT_UNPACKED_IMAGES

#define LJ_BUILDVM

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "core/obj.h"
#include "lib/lib.h"
#include "luajit.h"
#include "vm/bc.h"

#include "compile/compile_bc.h"
#include "compile/unpack.c"
#include "ffi/cparse_bc.h"
#include "host/buildvm_libbc.h"

typedef enum {
	BUILD_BCDEF,
	BUILD_FFDEF,
	BUILD_LIBDEF,
	BUILD_VMDEF,
	BUILD_RAWBC,
	BUILD__MAX
} BuildMode;

static const char *const mode_names[BUILD__MAX] = {"bcdef", "ffdef", "libdef", "vmdef", "rawbc"};

static BuildMode mode;
static FILE *out;

LJ_NORET static void fatal(const char *fmt, ...) {
	va_list argp;
	va_start(argp, fmt);
	fprintf(stderr, "buildvm: ");
	vfprintf(stderr, fmt, argp);
	fputc('\n', stderr);
	exit(1);
}

// -- Bytecode -----------------------------------------------------------------

static void emit_bcnames(void) {
	static const char *const names[] = {
#define BCNAME(name, ma, mb, mc, mt) #name,
		BCDEF(BCNAME)
#undef BCNAME
	};
	fprintf(out, "bcnames = \"");
	for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++)
		fprintf(out, "%-6s", names[i]);
	fprintf(out, "\",\n\n");
}

static void emit_image(const char *name, const uint8_t *in, uint32_t inlen, uint32_t len) {
	uint8_t *work = malloc(LJ_UNPACK_WORK + len), *p = work + LJ_UNPACK_WORK;
	if (!work || lj_unpack(p, len, in, inlen, work))
		fatal("cannot unpack %s", name);
	fprintf(out, "\n#define %s_size %u\n", name, len);
	fprintf(out, "static const uint8_t %s[%u] = {\n", name, len);
	for (uint32_t i = 0; i < len; i++)
		fprintf(out, "%d,%s", p[i], i % 24 == 23 ? "\n" : "");
	fprintf(out, "\n};\n");
	free(work);
}

// -- Library definitions ------------------------------------------------------

// Description of the current module for lj_lib_register(), see lib/lib.c.
static uint8_t obuf[8192];
static size_t olen;

static char modname[80];
static enum { MOD_NONE, MOD_EMPTY, MOD_FUNCS } modstate;
static enum { REG_OK, REG_NOREG, REG_NOREGUV } regfunc;
static int ffid, ffasmfunc;

static void put(const void *p, size_t n) {
	if (olen + n > sizeof(obuf))
		fatal("module %s is too large", modname);
	memcpy(obuf + olen, p, n);
	olen += n;
}

static void put_byte(int b) {
	uint8_t x = (uint8_t)b;
	put(&x, 1);
}

static void bump_hsize(void) { obuf[2]++; }

static void put_name(const char *p, int kind) {
	size_t n = strlen(modname);
	if (kind != LIBINIT_STRING && !strncmp(p, modname, n) && p[n] == '_')
		p += n + 1;
	n = strlen(p);
	if (n > LIBINIT_MAXSTR)
		fatal("string too long: '%s'", p);
	put_byte((int)n | kind);
	put(p, n);
}

static void end_module(void) {
	if (mode != BUILD_LIBDEF || modstate == MOD_NONE)
		return;
	fprintf(out, "%s\n};\n", modstate == MOD_EMPTY ? "\tNULL" : "");
	fprintf(out, "static const uint8_t lj_lib_init_%s[] = {", modname);
	put_byte(LIBINIT_END);
	for (size_t i = 0; i < olen; i++)
		fprintf(out, "%s%d,", i % 24 == 0 ? "\n" : "", obuf[i]);
	fprintf(out, "\n};\n#endif\n\n");
	modstate = MOD_NONE;
}

static void def_module(char *name, int arg) {
	UNUSED(arg);
	end_module();
	if (strlen(name) >= sizeof(modname))
		fatal("module name too long: '%s'", name);
	strcpy(modname, name);
	if (mode != BUILD_LIBDEF)
		return;
	modstate = MOD_EMPTY;
	olen = 0;
	put_byte(ffid);
	put_byte(ffasmfunc);
	put_byte(0); // Hash table size.
	fprintf(out, "#ifdef LJLIB_MODULE_%s\n#undef LJLIB_MODULE_%s\n", name, name);
	fprintf(out, "static const lua_CFunction lj_lib_cf_%s[] = {\n", name);
}

static void def_func(char *name, int kind) {
	if (kind != LIBINIT_CF)
		ffasmfunc++;
	switch (mode) {
	case BUILD_BCDEF:
		if (kind != LIBINIT_CF)
			fprintf(out, " \\\n\t_(%s)", name);
		break;
	case BUILD_FFDEF: fprintf(out, "FFDEF(%s)\n", name); break;
	case BUILD_VMDEF: {
		size_t n = strlen(modname);
		for (size_t i = 1; name[i] && i <= n; i++)
			if (name[i] == '_')
				name[i] = '.';
		fprintf(out, "\"%s\",\n", name);
		break;
	}
	default:
		if (modstate == MOD_NONE)
			fatal("no module for function definition %s", name);
		if (regfunc == REG_NOREG) {
			put_byte(LIBINIT_FFID);
			break;
		}
		if (kind != LIBINIT_ASM_) {
			fprintf(out, "%s\tlj_%s_%s", modstate == MOD_FUNCS ? ",\n" : "",
				kind == LIBINIT_CF ? "cf" : "ffh", name);
			modstate = MOD_FUNCS;
		}
		if (regfunc == REG_NOREGUV) {
			put_byte(kind);
		} else {
			bump_hsize();
			put_name(name, kind);
		}
		break;
	}
	ffid++;
	regfunc = REG_OK;
}

static uint8_t *skip_uleb128(uint8_t *p, uint32_t *v) {
	int sh = 0;
	*v = 0;
	do {
		*v |= (uint32_t)(*p & 0x7f) << sh;
		sh += 7;
	} while (*p++ >= 0x80);
	return p;
}

// A function written in Lua. Its bytecode is from genlibbc.lua.
static void def_lua(char *name, int arg) {
	UNUSED(arg);
	if (mode != BUILD_LIBDEF)
		return;
	for (int i = 0; libbc_map[i].name; i++) {
		if (strcmp(libbc_map[i].name, name))
			continue;
		bump_hsize();
		put_byte(LIBINIT_LUA);
		put_name(name, 0);
		uint8_t *p = obuf + olen;
		put(libbc_code + libbc_map[i].ofs, (size_t)(libbc_map[i + 1].ofs - libbc_map[i].ofs));
		// All numbers are doubles, so CHECK_int does the same as CHECK_num.
		uint32_t n;
		p = skip_uleb128(skip_uleb128(skip_uleb128(p + 4, &n), &n), &n);
		for (; n; n--, p += 4) {
			if (p[0] == BC_ISTYPE && p[2] == ~LJ_TNUMX + 1) {
				p[0] = BC_ISNUM;
				p[2]++;
			}
		}
		return;
	}
	fatal("missing bytecode for %s, run 'make libbc'", name);
}

// Push a value, which is an upvalue of the next function.
static void def_push(char *p, int arg) {
	size_t len = strlen(p);
	int slot;
	UNUSED(arg);
	if (mode != BUILD_LIBDEF)
		return;
	if (len > 1 && p[0] == '"' && p[len - 1] == '"') {
		p[len - 1] = '\0';
		put_name(p + 1, LIBINIT_STRING);
	} else if (*p >= '0' && *p <= '9') {
		char *ep;
		double d = strtod(p, &ep);
		if (*ep)
			fatal("bad number for LJLIB_PUSH: %s", p);
		put_byte(LIBINIT_NUMBER);
		put(&d, sizeof(d));
	} else if (!strcmp(p, "lastcl")) {
		put_byte(LIBINIT_LASTCL);
	} else if (sscanf(p, "top - %d", &slot) == 1) {
		put_byte(LIBINIT_COPY);
		put_byte(slot);
	} else {
		fatal("bad value for LJLIB_PUSH: %s", p);
	}
}

static void def_set(char *p, int arg) {
	UNUSED(arg);
	if (mode != BUILD_LIBDEF)
		return;
	put_name(strcmp(p, "!") ? p : "", LIBINIT_STRING); // ! sets the environment.
	put_byte(LIBINIT_SET);
	bump_hsize();
}

static void def_regfunc(char *p, int arg) {
	UNUSED(p);
	regfunc = arg;
}

// What follows LJLIB_ and the characters which end its argument.
static const struct {
	const char *suffix, *stop;
	void (*func)(char *p, int arg);
	int arg;
} handlers[] = {
	{"MODULE_", " \t\r\n", def_module, 0},
	{"CF(", ")", def_func, LIBINIT_CF},
	{"ASM(", ")", def_func, LIBINIT_ASM},
	{"ASM_(", ")", def_func, LIBINIT_ASM_},
	{"LUA(", ")", def_lua, 0},
	{"PUSH(", ")", def_push, 0},
	{"SET(", ")", def_set, 0},
	{"NOREGUV", NULL, def_regfunc, REG_NOREGUV},
	{"NOREG", NULL, def_regfunc, REG_NOREG},
};

static void scan_line(char *p) {
	while ((p = strstr(p, "LJLIB_"))) {
		size_t i, n = sizeof(handlers) / sizeof(handlers[0]);
		p += 6;
		for (i = 0; i < n && strncmp(p, handlers[i].suffix, strlen(handlers[i].suffix)); i++)
			;
		if (i == n)
			fatal("unknown library definition LJLIB_%s", p);
		p += strlen(handlers[i].suffix);
		size_t len = handlers[i].stop ? strcspn(p, handlers[i].stop) : 0;
		if (!p[len])
			return;
		p[len] = '\0';
		handlers[i].func(p, handlers[i].arg);
		p += len + 1;
	}
}

// Is the code after this line enabled? Only knows some conditions at the top level.
static int is_enabled(const char *line) {
	static const struct {
		const char *cond;
		int value;
	} conds[] = {{"#if LJ_52\n", LJ_52}, {"#if LJ_HASFFI\n", LJ_HASFFI},
		{"#if LJ_HASBUFFER\n", LJ_HASBUFFER}};
	for (size_t i = 0; i < sizeof(conds) / sizeof(conds[0]); i++)
		if (!strcmp(line, conds[i].cond))
			return conds[i].value;
	return 1;
}

static void scan_file(const char *name) {
	char buf[256];
	FILE *fp = fopen(name, "r");
	int skip = 0; // Nesting level inside of disabled code.
	if (!fp)
		fatal("cannot open '%s': %s", name, strerror(errno));
	regfunc = REG_OK;
	while (fgets(buf, sizeof(buf), fp)) {
		if (skip)
			skip += !strncmp(buf, "#if", 3) - !strncmp(buf, "#endif", 6);
		else if (is_enabled(buf))
			scan_line(buf);
		else
			skip = 1;
	}
	fclose(fp);
	end_module();
}

// -- Main program -------------------------------------------------------------

int main(int argc, char **argv) {
	if (argc < 3)
		fatal("usage: buildvm <mode> <output file> [files]");
	while (strcmp(argv[1], mode_names[mode]))
		if (++mode == BUILD__MAX)
			fatal("unknown mode %s", argv[1]);
	out = fopen(argv[2], "w");
	if (!out)
		fatal("cannot open '%s': %s", argv[2], strerror(errno));

	fprintf(
		out, "%s This is a generated file. DO NOT EDIT!\n\n", mode == BUILD_VMDEF ? "--" : "//");
	if (mode == BUILD_BCDEF) {
		fprintf(out, "#define FFASMDEF(_)");
	} else if (mode == BUILD_VMDEF) {
		fprintf(out,
			"assert(require(\"jit\").version == \"%s\", \"LuaJIT core/library version "
			"mismatch\")\n\n",
			LUAJIT_VERSION);
		fprintf(out, "return {\n\n");
		emit_bcnames();
		fprintf(out, "ffnames = {\n[0]=\"Lua\",\n\"C\",\n");
	} else if (mode == BUILD_RAWBC) {
		emit_image("lj_compile_bc", lj_compile_bc, sizeof(lj_compile_bc), lj_compile_bc_size);
		emit_image("lj_cparse_bc", lj_cparse_bc, sizeof(lj_cparse_bc), lj_cparse_bc_size);
	}

	ffid = FF_C + 1;
	for (int i = 3; i < argc && mode != BUILD_RAWBC; i++)
		scan_file(argv[i]);

	if (mode == BUILD_BCDEF)
		fprintf(out, "\n");
	else if (mode == BUILD_FFDEF)
		fprintf(out,
			"\n#undef FFDEF\n\n#ifndef FF_NUM_ASMFUNC\n#define FF_NUM_ASMFUNC %d\n#endif\n",
			ffasmfunc);
	else if (mode == BUILD_VMDEF)
		fprintf(out, "},\n\n}\n");

	if (ferror(out) || fclose(out))
		fatal("cannot write '%s': %s", argv[2], strerror(errno));
	return 0;
}

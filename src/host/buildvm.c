/*
** LuaJIT VM builder.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
**
** This is a tool to generate the definitions for bytecode instructions,
** fast functions and library modules from the library source code.
**
** This tool is not particularly optimized because it's only used while
** _building_ LuaJIT. There's no point in distributing or installing it.
**
** Caveat: some memory is not free'd, error handling is lazy.
** It's a one-shot tool -- any effort fixing this would be wasted.
*/

#include "buildvm.h"
#include "lj_obj.h"
#include "lj_bc.h"
#include "luajit.h"

/* -- Generate VM enums --------------------------------------------------- */

const char *const bc_names[] = {
#define BCNAME(name, ma, mb, mc, mt)       #name,
BCDEF(BCNAME)
#undef BCNAME
  NULL
};



/* Emit list of ASM fast functions. */
static void emit_bcdef(BuildCtx *ctx)
{
  fprintf(ctx->fp, "/* This is a generated file. DO NOT EDIT! */\n\n");
  fprintf(ctx->fp, "#define FFASMDEF(_)");
}

/* Emit VM definitions as Lua code for debug modules. */
static void emit_vmdef(BuildCtx *ctx)
{
  int i;
  fprintf(ctx->fp, "-- This is a generated file. DO NOT EDIT!\n\n");
  fprintf(ctx->fp, "assert(require(\"jit\").version == \"%s\", \"LuaJIT core/library version mismatch\")\n\n", LUAJIT_VERSION);
  fprintf(ctx->fp, "return {\n\n");

  fprintf(ctx->fp, "bcnames = \"");
  for (i = 0; bc_names[i]; i++) fprintf(ctx->fp, "%-6s", bc_names[i]);
  fprintf(ctx->fp, "\",\n\n");

}

/* -- Unpacked bytecode images -------------------------------------------- */

#include "../lj_compile_bc.h"
#include "../lj_cparse_bc.h"
#include "../lj_unpack.c"

static void emit_rawimage(BuildCtx *ctx, const char *name, const uint8_t *in,
			  size_t inlen, size_t len)
{
  uint8_t *out = (uint8_t *)malloc(LJ_UNPACK_WORK + len), *p;
  size_t i;
  if (!out || lj_unpack(out + LJ_UNPACK_WORK, (uint32_t)len, in,
			(uint32_t)inlen, out)) {
    fprintf(stderr, "Error: cannot unpack %s\n", name);
    exit(1);
  }
  fprintf(ctx->fp, "\n#define %s_size\t%d\n", name, (int)len);
  fprintf(ctx->fp, "static const uint8_t %s[%d] = {\n", name, (int)len);
  for (p = out + LJ_UNPACK_WORK, i = 0; i < len; i++)
    fprintf(ctx->fp, "%d,%s", p[i], (i % 24 == 23) ? "\n" : "");
  fprintf(ctx->fp, "\n};\n");
  free(out);
}

/* Emit bytecode for LUAJIT_UNPACKED_IMAGES. */
static void emit_rawbc(BuildCtx *ctx)
{
  fprintf(ctx->fp, "/* This is a generated file. DO NOT EDIT! */\n");
  emit_rawimage(ctx, "lj_compile_bc", lj_compile_bc, sizeof(lj_compile_bc),
		lj_compile_bc_size);
  emit_rawimage(ctx, "lj_cparse_bc", lj_cparse_bc, sizeof(lj_cparse_bc),
		lj_cparse_bc_size);
}

/* -- Argument parsing ---------------------------------------------------- */

/* Build mode names. */
static const char *const modenames[] = {
#define BUILDNAME(name)		#name,
BUILDDEF(BUILDNAME)
#undef BUILDNAME
  NULL
};

/* Print usage information and exit. */
static void usage(void)
{
  int i;
  fprintf(stderr, LUAJIT_VERSION " VM builder.\n");
  fprintf(stderr, LUAJIT_COPYRIGHT ", " LUAJIT_URL "\n");
  fprintf(stderr, "Target architecture: " LJ_ARCH_NAME "\n\n");
  fprintf(stderr, "Usage: buildvm -m mode [-o outfile] [infiles...]\n\n");
  fprintf(stderr, "Available modes:\n");
  for (i = 0; i < BUILD__MAX; i++)
    fprintf(stderr, "  %s\n", modenames[i]);
  exit(1);
}

/* Parse the output mode name. */
static BuildMode parsemode(const char *mode)
{
  int i;
  for (i = 0; modenames[i]; i++)
    if (!strcmp(mode, modenames[i]))
      return (BuildMode)i;
  usage();
  return (BuildMode)-1;
}

/* Parse arguments. */
static void parseargs(BuildCtx *ctx, char **argv)
{
  const char *a;
  int i;
  ctx->mode = (BuildMode)-1;
  ctx->outname = "-";
  for (i = 1; (a = argv[i]) != NULL; i++) {
    if (a[0] != '-')
      break;
    switch (a[1]) {
    case '-':
      if (a[2]) goto err;
      i++;
      goto ok;
    case '\0':
      goto ok;
    case 'm':
      i++;
      if (a[2] || argv[i] == NULL) goto err;
      ctx->mode = parsemode(argv[i]);
      break;
    case 'o':
      i++;
      if (a[2] || argv[i] == NULL) goto err;
      ctx->outname = argv[i];
      break;
    default: err:
      usage();
      break;
    }
  }
ok:
  ctx->args = argv+i;
  if (ctx->mode == (BuildMode)-1) goto err;
}

int main(int argc, char **argv)
{
  BuildCtx ctx_;
  BuildCtx *ctx = &ctx_;

  UNUSED(argc);
  parseargs(ctx, argv);

  if (ctx->outname[0] == '-' && ctx->outname[1] == '\0') {
    ctx->fp = stdout;
  } else if (!(ctx->fp = fopen(ctx->outname, "w"))) {
    fprintf(stderr, "Error: cannot open output file '%s': %s\n",
	    ctx->outname, strerror(errno));
    exit(1);
  }

  switch (ctx->mode) {
  case BUILD_bcdef:
    emit_bcdef(ctx);
    emit_lib(ctx);
    break;
  case BUILD_vmdef:
    emit_vmdef(ctx);
    emit_lib(ctx);
    fprintf(ctx->fp, "}\n\n");
    break;
  case BUILD_ffdef:
  case BUILD_libdef:
  case BUILD_recdef:
    emit_lib(ctx);
    break;
  case BUILD_rawbc:
    emit_rawbc(ctx);
    break;
  default:
    break;
  }

  fflush(ctx->fp);
  if (ferror(ctx->fp)) {
    fprintf(stderr, "Error: cannot write to output file: %s\n",
	    strerror(errno));
    exit(1);
  }
  fclose(ctx->fp);

  return 0;
}


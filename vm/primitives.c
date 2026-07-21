/*
 * primitives.c — Irreducible C primitives for lj VM.
 *
 * Only things Lua can't express: raw memory access, syscalls,
 * type introspection, setjmp/longjmp, format strings.
 * Everything else lives in stdlib.lua.
 */
#include "primitives.h"
#include "value.h"
#include "string.h"
#include "table.h"
#include "vm.h"
#include "loader.h"
#include "alloc.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <setjmp.h>
#include <math.h>

static LjVM *g_vm = NULL;

/* Multi-return buffer for C functions (used by __next, __str_byte, __str_find) */
LjValue lj_cresults[16];
int lj_cresult_count = 0;

/* --- Helper: value → display string --- */
static const char *val_cstr(LjValue v, char *buf, size_t buflen) {
    if (lj_is_nil(v)) return "nil";
    if (lj_is_bool(v)) return lj_as_bool(v) ? "true" : "false";
    if (lj_is_number(v)) {
        double n = lj_as_number(v);
        if (n == (double)(long long)n && n >= -1e15 && n <= 1e15)
            snprintf(buf, buflen, "%lld", (long long)n);
        else
            snprintf(buf, buflen, "%.14g", n);
        return buf;
    }
    if (lj_is_string(v)) return lj_str_data(lj_as_string(v));
    if (lj_is_table(v)) { snprintf(buf, buflen, "table: %p", (void*)lj_as_table(v)); return buf; }
    if (lj_is_closure(v) || lj_is_cfunc(v)) { snprintf(buf, buflen, "function: %p", (void*)(uintptr_t)(v & PTR_MASK)); return buf; }
    return "?";
}

/* --- __print(...) --- */
static LjValue prim_print(int nargs, LjValue *args) {
    char buf[64];
    for (int i = 0; i < nargs; i++) {
        if (i > 0) putchar('\t');
        fputs(val_cstr(args[i], buf, sizeof(buf)), stdout);
    }
    putchar('\n');
    fflush(stdout);
    return lj_nil();
}

/* --- __type(v) --- */
static LjValue prim_type(int nargs, LjValue *args) {
    LjValue v = nargs > 0 ? args[0] : lj_nil();
    return lj_string(lj_str_intern_cstr(lj_typename(v)));
}

/* --- __error(msg) --- */
static LjValue prim_error(int nargs, LjValue *args) {
    lj_vm_error_val(g_vm, nargs > 0 ? args[0] : lj_nil());
    return lj_nil();
}

/* --- __pcall(f, ...) --- */
static LjValue prim_pcall(int nargs, LjValue *args) {
    if (nargs < 1) { lj_vm_error(g_vm, "pcall: missing argument"); return lj_nil(); }
    LjErrorHandler handler;
    handler.prev = g_vm->error_handler;
    g_vm->error_handler = &handler;
    if (setjmp(handler.jmp) == 0) {
        LjValue result[1];
        lj_vm_call(g_vm, args[0], nargs - 1, nargs > 1 ? &args[1] : NULL, result, 1);
        g_vm->error_handler = handler.prev;
        return lj_bool(true);
    } else {
        g_vm->error_handler = handler.prev;
        return lj_bool(false);
    }
}

/* --- __setmetatable(t, mt) --- */
static LjValue prim_setmetatable(int nargs, LjValue *args) {
    if (nargs < 1 || !lj_is_table(args[0])) { lj_vm_error(g_vm, "setmetatable: not a table"); return lj_nil(); }
    LjTable *t = lj_as_table(args[0]);
    t->metatable = (nargs >= 2 && lj_is_table(args[1])) ? lj_as_table(args[1]) : NULL;
    return args[0];
}

/* --- __getmetatable(t) --- */
static LjValue prim_getmetatable(int nargs, LjValue *args) {
    if (nargs < 1 || !lj_is_table(args[0])) return lj_nil();
    LjTable *t = lj_as_table(args[0]);
    return t->metatable ? lj_table(t->metatable) : lj_nil();
}

/* --- __rawget(t, k) --- */
static LjValue prim_rawget(int nargs, LjValue *args) {
    if (nargs < 2 || !lj_is_table(args[0])) { lj_vm_error(g_vm, "rawget: not a table"); return lj_nil(); }
    return lj_tab_rawget(lj_as_table(args[0]), args[1]);
}

/* --- __rawset(t, k, v) --- */
static LjValue prim_rawset(int nargs, LjValue *args) {
    if (nargs < 3 || !lj_is_table(args[0])) { lj_vm_error(g_vm, "rawset: not a table"); return lj_nil(); }
    lj_tab_set(lj_as_table(args[0]), args[1], args[2]);
    return args[0];
}

/* --- __rawlen(v) --- returns # for tables or string length */
static LjValue prim_rawlen(int nargs, LjValue *args) {
    if (nargs < 1) return lj_number(0);
    LjValue v = args[0];
    if (lj_is_table(v)) return lj_number((double)lj_tab_len(lj_as_table(v)));
    if (lj_is_string(v)) return lj_number((double)lj_str_len(lj_as_string(v)));
    return lj_number(0);
}

/* --- __next(t, k) → key, value --- */
static LjValue prim_next(int nargs, LjValue *args) {
    if (nargs < 1 || !lj_is_table(args[0])) { lj_vm_error(g_vm, "next: not a table"); return lj_nil(); }
    LjTable *t = lj_as_table(args[0]);
    LjValue key = nargs >= 2 ? args[1] : lj_nil();
    LjValue out_key, out_val;
    if (lj_tab_next(t, key, &out_key, &out_val)) {
        extern LjValue lj_cresults[];
        extern int lj_cresult_count;
        lj_cresults[0] = out_key;
        lj_cresults[1] = out_val;
        lj_cresult_count = 2;
        return out_key;
    }
    return lj_nil();
}

/* --- __tonumber(v, base?) --- */
static LjValue prim_tonumber(int nargs, LjValue *args) {
    if (nargs < 1) return lj_nil();
    LjValue v = args[0];
    if (lj_is_number(v)) return v;
    if (lj_is_string(v)) {
        const char *s = lj_str_data(lj_as_string(v));
        char *end;
        double n = strtod(s, &end);
        while (*end == ' ' || *end == '\t' || *end == '\n') end++;
        if (end != s && *end == '\0') return lj_number(n);
    }
    return lj_nil();
}

/* --- __tostring(v) --- */
static LjValue prim_tostring(int nargs, LjValue *args) {
    LjValue v = nargs > 0 ? args[0] : lj_nil();
    char buf[64];
    const char *s = val_cstr(v, buf, sizeof(buf));
    return lj_string(lj_str_intern(s, strlen(s)));
}

/* --- __str_byte(s, i, j?) --- */
static LjValue prim_str_byte(int nargs, LjValue *args) {
    if (nargs < 1 || !lj_is_string(args[0])) { lj_vm_error(g_vm, "string.byte: not a string"); return lj_nil(); }
    LjString *s = lj_as_string(args[0]);
    int len = (int)lj_str_len(s); const char *data = lj_str_data(s);
    int i = (nargs >= 2 && !lj_is_nil(args[1])) ? (int)lj_as_number(args[1]) : 1;
    int j = (nargs >= 3 && !lj_is_nil(args[2])) ? (int)lj_as_number(args[2]) : i;
    if (i < 0) i = len + i + 1;
    if (j < 0) j = len + j + 1;
    if (i < 1) i = 1; if (j > len) j = len;
    if (i > j) return lj_nil();

    int count = j - i + 1;
    if (count == 1) return lj_number((double)(unsigned char)data[i - 1]);

    extern LjValue lj_cresults[];
    extern int lj_cresult_count;
    if (count > 16) count = 16;
    for (int k = 0; k < count; k++)
        lj_cresults[k] = lj_number((double)(unsigned char)data[i - 1 + k]);
    lj_cresult_count = count;
    return lj_cresults[0];
}

/* --- __str_char(b1, ...) --- */
static LjValue prim_str_char(int nargs, LjValue *args) {
    char buf[256];
    int n = nargs > 255 ? 255 : nargs;
    for (int i = 0; i < n; i++) buf[i] = (char)(unsigned char)(int)lj_as_number(args[i]);
    return lj_string(lj_str_intern(buf, (size_t)n));
}

/* --- __str_sub(s, i, j?) --- */
static LjValue prim_str_sub(int nargs, LjValue *args) {
    if (nargs < 2 || !lj_is_string(args[0])) { lj_vm_error(g_vm, "string.sub: not a string"); return lj_nil(); }
    LjString *s = lj_as_string(args[0]);
    int len = (int)lj_str_len(s); const char *data = lj_str_data(s);
    int i = (int)lj_as_number(args[1]);
    int j = (nargs >= 3 && !lj_is_nil(args[2])) ? (int)lj_as_number(args[2]) : -1;
    if (i < 0) i = len + i + 1;
    if (j < 0) j = len + j + 1;
    if (i < 1) i = 1; if (j > len) j = len;
    if (i > j) return lj_string(lj_str_intern("", 0));
    return lj_string(lj_str_intern(data + (i - 1), (size_t)(j - i + 1)));
}

/* --- __str_find(s, pat, init?, plain?) — plain only --- */
static LjValue prim_str_find(int nargs, LjValue *args) {
    if (nargs < 2 || !lj_is_string(args[0]) || !lj_is_string(args[1])) {
        lj_vm_error(g_vm, "string.find: bad args"); return lj_nil();
    }
    LjString *s = lj_as_string(args[0]); LjString *pat = lj_as_string(args[1]);
    int slen = (int)lj_str_len(s); int plen = (int)lj_str_len(pat);
    const char *sd = lj_str_data(s); const char *pd = lj_str_data(pat);
    int init = (nargs >= 3 && !lj_is_nil(args[2])) ? (int)lj_as_number(args[2]) : 1;
    if (init < 0) init = slen + init + 1;
    if (init < 1) init = 1;
    if (init > slen + 1) return lj_nil();

    if (plen == 0) {
        extern LjValue lj_cresults[]; extern int lj_cresult_count;
        lj_cresults[0] = lj_number((double)init);
        lj_cresults[1] = lj_number((double)(init - 1));
        lj_cresult_count = 2;
        return lj_cresults[0];
    }

    int haylen = slen - (init - 1);
    if (plen > haylen) return lj_nil();
    const char *hay = sd + (init - 1);

    for (int i = 0; i <= haylen - plen; i++) {
        if (memcmp(hay + i, pd, (size_t)plen) == 0) {
            int start = (int)(hay + i - sd) + 1;
            extern LjValue lj_cresults[]; extern int lj_cresult_count;
            lj_cresults[0] = lj_number((double)start);
            lj_cresults[1] = lj_number((double)(start + plen - 1));
            lj_cresult_count = 2;
            return lj_cresults[0];
        }
    }
    return lj_nil();
}

/* --- __str_format(fmt, ...) --- */
static LjValue prim_str_format(int nargs, LjValue *args) {
    if (nargs < 1 || !lj_is_string(args[0])) { lj_vm_error(g_vm, "string.format: bad fmt"); return lj_nil(); }
    const char *fd = lj_str_data(lj_as_string(args[0]));
    int flen = (int)lj_str_len(lj_as_string(args[0]));
    char out[8192]; int opos = 0; int ai = 1;

    for (int i = 0; i < flen && opos < (int)sizeof(out) - 1; i++) {
        if (fd[i] != '%') { out[opos++] = fd[i]; continue; }
        i++; if (i >= flen) break;
        if (fd[i] == '%') { out[opos++] = '%'; continue; }

        char spec[64]; int sp = 0; spec[sp++] = '%';
        while (i < flen && (fd[i]=='-'||fd[i]=='+'||fd[i]==' '||fd[i]=='0'||fd[i]=='#'))
            { if(sp<60)spec[sp++]=fd[i]; i++; }
        while (i < flen && fd[i]>='0' && fd[i]<='9')
            { if(sp<60)spec[sp++]=fd[i]; i++; }
        if (i < flen && fd[i]=='.') {
            if(sp<60)spec[sp++]=fd[i]; i++;
            while(i<flen&&fd[i]>='0'&&fd[i]<='9'){if(sp<60)spec[sp++]=fd[i];i++;}
        }
        if (i >= flen) break;
        char c = fd[i]; if(sp<62)spec[sp++]=c; spec[sp]='\0';

        char tmp[512]; tmp[0]='\0';
        switch(c) {
        case 'd':case 'i': if(ai<nargs)snprintf(tmp,sizeof(tmp),spec,(int)lj_as_number(args[ai])); ai++; break;
        case 'f':case 'g':case 'e': if(ai<nargs)snprintf(tmp,sizeof(tmp),spec,lj_as_number(args[ai])); ai++; break;
        case 'x':case 'X': if(ai<nargs)snprintf(tmp,sizeof(tmp),spec,(unsigned)(long long)lj_as_number(args[ai])); ai++; break;
        case 's':
            if(ai<nargs){
                LjValue v=args[ai];
                if(lj_is_string(v))snprintf(tmp,sizeof(tmp),spec,lj_str_data(lj_as_string(v)));
                else if(lj_is_nil(v))snprintf(tmp,sizeof(tmp),spec,"nil");
                else if(lj_is_bool(v))snprintf(tmp,sizeof(tmp),spec,lj_as_bool(v)?"true":"false");
                else{char b[64];snprintf(tmp,sizeof(tmp),spec,val_cstr(v,b,64));}
            } ai++; break;
        case 'q':
            if(ai<nargs&&lj_is_string(args[ai])){
                LjString*qs=lj_as_string(args[ai]);const char*qd=lj_str_data(qs);int ql=(int)lj_str_len(qs);
                int tp=0;tmp[tp++]='"';
                for(int k=0;k<ql&&tp<(int)sizeof(tmp)-6;k++){
                    unsigned char ch=(unsigned char)qd[k];
                    if(ch=='"'){tmp[tp++]='\\';tmp[tp++]='"';}
                    else if(ch=='\\'){tmp[tp++]='\\';tmp[tp++]='\\';}
                    else if(ch=='\n'){tmp[tp++]='\\';tmp[tp++]='n';}
                    else if(ch=='\r'){tmp[tp++]='\\';tmp[tp++]='r';}
                    else if(ch=='\0'){tmp[tp++]='\\';tmp[tp++]='0';}
                    else if(ch<32)tp+=snprintf(tmp+tp,sizeof(tmp)-(size_t)tp,"\\%d",ch);
                    else tmp[tp++]=(char)ch;
                }
                tmp[tp++]='"';tmp[tp]='\0';
            } ai++; break;
        default: tmp[0]=c;tmp[1]='\0'; break;
        }
        int tl=(int)strlen(tmp);
        for(int k=0;k<tl&&opos<(int)sizeof(out)-1;k++)out[opos++]=tmp[k];
    }
    out[opos]='\0';
    return lj_string(lj_str_intern(out,(size_t)opos));
}

/* --- __exec(bytecode_string) — load and execute bytecode --- */
static LjValue prim_exec(int nargs, LjValue *args) {
    if (nargs < 1 || !lj_is_string(args[0])) { lj_vm_error(g_vm, "__exec: expected string"); return lj_nil(); }
    LjString *s = lj_as_string(args[0]);
    const char *err = NULL;
    LjProto *proto = lj_load((const uint8_t *)lj_str_data(s), lj_str_len(s), &err);
    if (!proto) { lj_vm_error(g_vm, "__exec: %s", err ? err : "load failed"); return lj_nil(); }
    return lj_vm_exec(g_vm, proto);
}

/* --- __str_pack(fmt, v) — only "<d" needed --- */
static LjValue prim_str_pack(int nargs, LjValue *args) {
    if (nargs < 2) return lj_nil();
    double v = lj_as_number(args[1]);
    char buf[8]; memcpy(buf, &v, 8);
    return lj_string(lj_str_intern(buf, 8));
}

/* --- __str_rep(s, n) --- */
static LjValue prim_str_rep(int nargs, LjValue *args) {
    if (nargs < 2 || !lj_is_string(args[0])) return lj_string(lj_str_intern("", 0));
    LjString *s = lj_as_string(args[0]);
    int n = (int)lj_as_number(args[1]);
    uint32_t slen = lj_str_len(s); const char *sd = lj_str_data(s);
    if (n <= 0 || slen == 0) return lj_string(lj_str_intern("", 0));
    size_t total = (size_t)slen * (size_t)n;
    char *buf = (char *)lj_alloc(total + 1);
    for (int i = 0; i < n; i++) memcpy(buf + (size_t)i * slen, sd, slen);
    buf[total] = '\0';
    return lj_string(lj_str_intern(buf, total));
}

/* --- __tbl_concat(t, sep, i, j) --- */
static LjValue prim_tbl_concat(int nargs, LjValue *args) {
    if (nargs < 4 || !lj_is_table(args[0])) return lj_string(lj_str_intern("", 0));
    LjTable *t = lj_as_table(args[0]);
    const char *sep = ""; uint32_t sep_len = 0;
    if (lj_is_string(args[1])) { sep = lj_str_data(lj_as_string(args[1])); sep_len = lj_str_len(lj_as_string(args[1])); }
    int i = (int)lj_as_number(args[2]);
    int j = (int)lj_as_number(args[3]);
    if (i > j) return lj_string(lj_str_intern("", 0));

    /* Two-pass: compute length, then build */
    size_t total = 0;
    for (int k = i; k <= j; k++) {
        LjValue elem = lj_tab_rawget(t, lj_number((double)k));
        if (lj_is_string(elem)) total += lj_str_len(lj_as_string(elem));
        else if (lj_is_number(elem)) { char b[64]; snprintf(b, 64, "%.14g", lj_as_number(elem)); total += strlen(b); }
        if (k < j) total += sep_len;
    }

    char *buf = (char *)lj_alloc(total + 1);
    size_t pos = 0;
    for (int k = i; k <= j; k++) {
        LjValue elem = lj_tab_rawget(t, lj_number((double)k));
        if (lj_is_string(elem)) {
            LjString *s = lj_as_string(elem); memcpy(buf + pos, lj_str_data(s), lj_str_len(s)); pos += lj_str_len(s);
        } else if (lj_is_number(elem)) {
            char b[64]; double n = lj_as_number(elem);
            int l;
            if (n == (double)(long long)n && n >= -1e15 && n <= 1e15) l = snprintf(b, 64, "%lld", (long long)n);
            else l = snprintf(b, 64, "%.14g", n);
            memcpy(buf + pos, b, (size_t)l); pos += (size_t)l;
        }
        if (k < j && sep_len > 0) { memcpy(buf + pos, sep, sep_len); pos += sep_len; }
    }
    buf[pos] = '\0';
    return lj_string(lj_str_intern(buf, pos));
}

/* --- Registration --- */
static void reg(LjTable *g, const char *name, LjCFunc fn) {
    lj_tab_set_str(g, lj_str_intern_cstr(name), lj_cfunc(fn));
}

void lj_primitives_init(LjVM *vm) {
    g_vm = vm;
    LjTable *g = vm->globals;
    reg(g, "__print",          prim_print);
    reg(g, "__type",           prim_type);
    reg(g, "__error",          prim_error);
    reg(g, "__pcall",          prim_pcall);
    reg(g, "__setmetatable",   prim_setmetatable);
    reg(g, "__getmetatable",   prim_getmetatable);
    reg(g, "__rawget",         prim_rawget);
    reg(g, "__rawset",         prim_rawset);
    reg(g, "__rawlen",         prim_rawlen);
    reg(g, "__next",           prim_next);
    reg(g, "__tonumber",       prim_tonumber);
    reg(g, "__tostring",       prim_tostring);
    reg(g, "__str_byte",       prim_str_byte);
    reg(g, "__str_char",       prim_str_char);
    reg(g, "__str_sub",        prim_str_sub);
    reg(g, "__str_find",       prim_str_find);
    reg(g, "__str_format",     prim_str_format);
    reg(g, "__str_pack",       prim_str_pack);
    reg(g, "__str_rep",        prim_str_rep);
    reg(g, "__tbl_concat",     prim_tbl_concat);
    reg(g, "__exec",           prim_exec);
}

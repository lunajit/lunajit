/*
** Load and dump code.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#include <errno.h>
#include <stdio.h>

#define lj_load_c
#define LUA_CORE

#include "lua.h"
#include "lauxlib.h"

#include "lj_obj.h"
#include "lj_gc.h"
#include "lj_err.h"
#include "lj_buf.h"
#include "lj_func.h"
#include "lj_frame.h"
#include "lj_vm.h"
#include "lj_load.h"
#include "lj_compile.h"
#include "lj_private.h"
#include "lj_bcdump.h"

/* -- Load Lua source code and bytecode ----------------------------------- */

/* Get more input from reader. */
int lj_load_more(LoadState *ls)
{
  size_t sz;
  const char *p = ls->rfunc(ls->L, ls->rdata, &sz);
  if (p == NULL || sz == 0) return (ls->c = -1);
  if (sz >= LJ_MAX_BUF) {
    if (sz != ~(size_t)0) lj_err_mem(ls->L);
    sz = ~(uintptr_t)0 - (uintptr_t)p;
    if (sz >= LJ_MAX_BUF) sz = LJ_MAX_BUF-1;
    ls->endmark = 1;
  }
  ls->pe = p + sz;
  ls->p = p + 1;
  return (ls->c = (int)(uint8_t)p[0]);
}

/* Get next character. */
static int load_next(LoadState *ls)
{
  if (ls->p < ls->pe)
    return (ls->c = (int)(uint8_t)*ls->p++);
  return lj_load_more(ls);
}

/* Skip the header. Returns 1 for a bytecode dump and 0 for source text. */
static int load_header(LoadState *ls)
{
  int header = 0;
  load_next(ls);  /* Read-ahead first char. */
  if (ls->c == 0xef && ls->p + 2 <= ls->pe && (uint8_t)ls->p[0] == 0xbb &&
      (uint8_t)ls->p[1] == 0xbf) {  /* Skip UTF-8 BOM (if buffered). */
    ls->p += 2;
    load_next(ls);
    header = 1;
  }
  if (ls->c == '#') {
    if (ls->p < ls->pe && ls->p[0] == '!') {
      /* Skip POSIX #! header line (if buffered). */
      int old;
      do {
	load_next(ls);
	if (ls->c < 0) return 0;
      } while (!(ls->c == '\n' || ls->c == '\r'));
      old = ls->c;
      load_next(ls);  /* Skip "\n", "\r", "\r\n" or "\n\r". */
      if ((ls->c == '\n' || ls->c == '\r') && ls->c != old) load_next(ls);
      ls->line = 2;
      header = 1;
    } else {  /* Parse it as a line number directive. */
      ls->line = 0;
    }
  }
  if (ls->c == LUA_SIGNATURE[0]) {  /* Bytecode dump. */
    if (header) {
      /*
      ** Loading bytecode with an extra header is disabled for security
      ** reasons. This may circumvent the usual check for bytecode vs.
      ** Lua code by looking at the first char. Since this is a potential
      ** security violation no attempt is made to echo the chunkname either.
      */
      lua_State *L = ls->L;
      setstrV(L, L->top++, lj_err_str(L, LJ_ERR_BCBAD));
      lj_err_throw(L, LUA_ERRSYNTAX);
    }
    return 1;
  }
  return 0;
}

static TValue *cpload(lua_State *L, lua_CFunction dummy, void *ud)
{
  LoadState *ls = (LoadState *)ud;
  GCproto *pt;
  GCfunc *fn;
  int bc;
  UNUSED(dummy);
  cframe_errfunc(L->cframe) = -1;  /* Inherit error function. */
  bc = load_header(ls);
  if (ls->mode) {
    int xmode = 1;
    const char *mode = ls->mode;
    char c;
    while ((c = *mode++)) {
      if (c == (bc ? 'b' : 't')) xmode = 0;
      if (c == (LJ_FR2 ? 'W' : 'X')) ls->fr2 = !LJ_FR2;
    }
    if (xmode) {
      setstrV(L, L->top++, lj_err_str(L, LJ_ERR_XMODE));
      lj_err_throw(L, LUA_ERRSYNTAX);
    }
  }
  pt = bc ? lj_bcread(ls) : lj_compile(ls);
  if (ls->fr2 == LJ_FR2) {
    fn = lj_func_newL_empty(L, pt, tabref(L->env));
    /* Don't combine above/below into one statement. */
    setfuncV(L, L->top++, fn);
  } else {
    /* Non-native generation returns a dumpable, but non-runnable prototype. */
    setprotoV(L, L->top++, pt);
  }
  return NULL;
}

static const char *reader_file(lua_State *L, void *ud, size_t *size);
static const char *reader_string(lua_State *L, void *ud, size_t *size);

LUA_API int lua_loadx(lua_State *L, lua_Reader reader, void *data,
		      const char *chunkname, const char *mode)
{
  LoadState ls;
  GCobj *priv = lj_private_current(G(L));
  int status;
  ls.L = L;
  ls.pe = ls.p = NULL;
  ls.more = !(reader == reader_file || reader == reader_string);
  ls.rfunc = reader;
  ls.rdata = data;
  ls.chunkarg = chunkname ? chunkname : "?";
  ls.mode = mode;
  ls.line = 1;
  ls.endmark = 0;
  ls.fr2 = LJ_FR2;  /* Generate native bytecode by default. */
  lj_buf_init(L, &ls.sb);
  status = lj_vm_cpcall(L, NULL, &ls, cpload);
  if (status) lj_private_unwind(G(L), priv);
  lj_buf_free(G(L), &ls.sb);
  lj_gc_check(L);
  return status;
}


LUA_API int lua_load(lua_State *L, lua_Reader reader, void *data,
		     const char *chunkname)
{
  return lua_loadx(L, reader, data, chunkname, NULL);
}

typedef struct FileReaderCtx {
  FILE *fp;
  SBuf sb;
} FileReaderCtx;

/* Read a whole file. */
static const char *reader_file(lua_State *L, void *ud, size_t *size)
{
  FileReaderCtx *ctx = (FileReaderCtx *)ud;
  SBuf *sb = &ctx->sb;
  size_t n;
  UNUSED(L);
  if (sb->b) return NULL;
  do {
    char *w = lj_buf_more(sb, LUAL_BUFFERSIZE);
    n = fread(w, 1, (size_t)(sb->e - w), ctx->fp);
    sb->w = w + n;
  } while (n > 0);
  *size = sbuflen(sb);
  return sb->b;
}

/* Read a piece of stdin. It may be interactive, so don't read ahead. */
static const char *reader_stdin(lua_State *L, void *ud, size_t *size)
{
  FileReaderCtx *ctx = (FileReaderCtx *)ud;
  UNUSED(L);
  if (feof(ctx->fp)) return NULL;
  lj_buf_reset(&ctx->sb);
  *size = fread(lj_buf_need(&ctx->sb, LUAL_BUFFERSIZE), 1, LUAL_BUFFERSIZE,
		ctx->fp);
  return *size > 0 ? ctx->sb.b : NULL;
}

LUALIB_API int luaL_loadfilex(lua_State *L, const char *filename,
			      const char *mode)
{
  FileReaderCtx ctx;
  int status;
  const char *chunkname;
  int err = 0;
  if (filename) {
    chunkname = lua_pushfstring(L, "@%s", filename);
    ctx.fp = fopen(filename, "rb");
    if (ctx.fp == NULL) {
      L->top--;
      lua_pushfstring(L, "cannot open %s: %s", filename, strerror(errno));
      return LUA_ERRFILE;
    }
  } else {
    ctx.fp = stdin;
    chunkname = "=stdin";
  }
  lj_buf_init(L, &ctx.sb);
  status = lua_loadx(L, filename ? reader_file : reader_stdin, &ctx,
		     chunkname, mode);
  lj_buf_free(G(L), &ctx.sb);
  if (ferror(ctx.fp)) err = errno;
  if (filename) {
    fclose(ctx.fp);
    L->top--;
    copyTV(L, L->top-1, L->top);
  }
  if (err) {
    const char *fname = filename ? filename : "stdin";
    L->top--;
    lua_pushfstring(L, "cannot read %s: %s", fname, strerror(err));
    return LUA_ERRFILE;
  }
  return status;
}

LUALIB_API int luaL_loadfile(lua_State *L, const char *filename)
{
  return luaL_loadfilex(L, filename, NULL);
}

typedef struct StringReaderCtx {
  const char *str;
  size_t size;
} StringReaderCtx;

static const char *reader_string(lua_State *L, void *ud, size_t *size)
{
  StringReaderCtx *ctx = (StringReaderCtx *)ud;
  UNUSED(L);
  if (ctx->size == 0) return NULL;
  *size = ctx->size;
  ctx->size = 0;
  return ctx->str;
}

LUALIB_API int luaL_loadbufferx(lua_State *L, const char *buf, size_t size,
				const char *name, const char *mode)
{
  StringReaderCtx ctx;
  ctx.str = buf;
  ctx.size = size;
  return lua_loadx(L, reader_string, &ctx, name, mode);
}

LUALIB_API int luaL_loadbuffer(lua_State *L, const char *buf, size_t size,
			       const char *name)
{
  return luaL_loadbufferx(L, buf, size, name, NULL);
}

LUALIB_API int luaL_loadstring(lua_State *L, const char *s)
{
  return luaL_loadbuffer(L, s, strlen(s), s);
}

/* -- Dump bytecode ------------------------------------------------------- */

LUA_API int lua_dump(lua_State *L, lua_Writer writer, void *data)
{
  cTValue *o = L->top-1;
  uint32_t flags = LJ_FR2*BCDUMP_F_FR2;  /* Default mode for legacy C API. */
  lj_checkapi(L->top > L->base, "top slot empty");
  if (tvisfunc(o) && isluafunc(funcV(o)))
    return lj_bcwrite(L, funcproto(funcV(o)), writer, data, flags);
  else
    return 1;
}


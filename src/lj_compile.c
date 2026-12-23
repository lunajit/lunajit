/*
** Lua compiler (source code -> bytecode).
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
**
** The compiler itself is written in Lua, see ../compiler/compiler.lua.
*/

#define lj_compile_c
#define LUA_CORE

#include "lauxlib.h"

#include "lj_obj.h"
#include "lj_gc.h"
#include "lj_err.h"
#include "lj_debug.h"
#include "lj_buf.h"
#include "lj_str.h"
#include "lj_tab.h"
#include "lj_bc.h"
#if LJ_HASFFI
#include "lj_ctype.h"
#include "lj_cdata.h"
#include "lualib.h"
#endif
#include "lj_strscan.h"
#include "lj_strfmt.h"
#include "lj_lib.h"
#include "lj_compile.h"
#include "lj_private.h"
#include "lj_vmevent.h"

/* -- Primitives for the compiler ----------------------------------------- */

/* more(): get the next piece of source or nil from lj_compile(). */
static int compile_more(lua_State *L)
{
  /* Like lua_yield(), which would take this for a yield from a hook. */
  L->cframe = NULL;
  L->status = LUA_YIELD;
  return -1;
}

/* concat(t [, sep]): table.concat() for a table of strings. */
static int compile_concat(lua_State *L)
{
  GCtab *t = tabV(L->base);
  GCstr *sep = L->base+1 < L->top ? strV(L->base+1) : NULL;
  SBuf *sb = lj_buf_puttab(lj_buf_tmp_(L), t, sep, 1, (int32_t)lj_tab_len(t));
  setstrV(L, L->top++, lj_buf_str(L, sb));
  lj_gc_check(L);
  return 1;
}

/* number(s): scan a number literal.
** Returns nil if it is malformed, or the value and whether it is a cdata.
*/
static int compile_number(lua_State *L)
{
  GCstr *s = strV(L->base);
  TValue *tv = L->top++;
  StrScanFmt fmt;
  fmt = lj_strscan_scan((const uint8_t *)strdata(s), s->len, tv,
	  (LJ_DUALNUM ? STRSCAN_OPT_TOINT : STRSCAN_OPT_TONUM) |
	  (LJ_HASFFI ? (STRSCAN_OPT_LL|STRSCAN_OPT_IMAG) : 0));
  if (LJ_DUALNUM && fmt == STRSCAN_INT) {
    setitype(tv, LJ_TISNUM);
  } else if (fmt == STRSCAN_NUM) {
    /* Already in correct format. */
#if LJ_HASFFI
  } else if (fmt != STRSCAN_ERROR) {
    TValue num = *tv;
    GCcdata *cd;
    lj_assertL(fmt == STRSCAN_I64 || fmt == STRSCAN_U64 || fmt == STRSCAN_IMAG,
	       "unexpected number format %d", fmt);
    setnilV(tv);
    ctype_loadffi(L);
    if (fmt == STRSCAN_IMAG) {
      cd = lj_cdata_new_(L, CTID_COMPLEX_DOUBLE, 2*sizeof(double));
      ((double *)cdataptr(cd))[0] = 0;
      ((double *)cdataptr(cd))[1] = num.n;
    } else {
      cd = lj_cdata_new_(L, fmt==STRSCAN_I64 ? CTID_INT64 : CTID_UINT64, 8);
      *(uint64_t *)cdataptr(cd) = num.u64;
    }
    setcdataV(L, L->top-1, cd);
    setboolV(L->top, 1);
    L->top++;
    lj_gc_check(L);
    return 2;
#endif
  } else {
    setnilV(tv);
  }
  return 1;
}

/* negate(cd): negate a number literal in-place. */
static int compile_negate(lua_State *L)
{
#if LJ_HASFFI
  GCcdata *cd = cdataV(L->base);
  uint64_t *p = (uint64_t *)cdataptr(cd);
  if (cd->ctypeid == CTID_COMPLEX_DOUBLE)
    p[1] ^= U64x(80000000,00000000);
  else
    *p = ~*p+1u;
#else
  UNUSED(L);
#endif
  return 0;
}

/* ktab(narr, nhash): create a template table for at least narr-1 array and
** nhash hash entries. ktab(narr, t): grow the array of a template table.
*/
static int compile_ktab(lua_State *L)
{
  uint32_t narr = (uint32_t)numberVint(L->base);
  if (tvistab(L->base+1)) {
    GCtab *t = tabV(L->base+1);
    if (t->asize < narr)
      lj_tab_reasize(L, t, narr-1);
    return 0;
  } else {
    uint32_t nhash = (uint32_t)numberVint(L->base+1);
    settabV(L, L->top++, lj_tab_new(L, narr, hsize2hbits(nhash)));
    lj_gc_check(L);
    return 1;
  }
}

/* Get an element of an array. */
static LJ_AINLINE cTValue *arrget(GCtab *t, uint32_t i)
{
  return lj_tab_getint(t, (int32_t)i);
}

#define arrint(t, i)	((uint32_t)numberVint(arrget((t), (i))))

/* Arrays of the compiler: upvalues of proto(). */
enum { A_OP, A_RA, A_RD, A_LN, A_VNAME, A_VINFO, A_VSLOT, A_VSTART, A_VEND,
       A__MAX };

#define ARR(name)	(tabV(lj_lib_upvalue(L, A_##name+1)))

/* Arguments of proto(). */
enum { P_FR2, P_CHUNK, P_FLAGS, P_NUMPARAMS, P_FRAMESIZE, P_PCBASE, P_PC,
       P_VBASE, P_VTOP, P_MINLINE, P_MAXLINE, P_NUV, P_UVTMP, P_UVMAP,
       P_NKGC, P_KGC, P_NKN, P_KN };

#define ARGI(name)	((uint32_t)numberVint(L->base+P_##name))
#define ARGT(name)	(tabV(L->base+P_##name))

/* Limit for the variable stack. Must match the compiler. */
#define LJ_MAX_VSTACK	(65536 - LJ_MAX_UPVAL)

/* Fixup the upvalues of a child prototype. */
static void fixup_uv(GCproto *pt, GCtab *vinfo, GCtab *vslot)
{
  uint16_t *uv = proto_uv(pt);
  MSize i, n = pt->sizeuv;
  for (i = 0; i < n; i++) {
    uint32_t v = uv[i];
    if (v >= LJ_MAX_VSTACK)
      uv[i] = (uint16_t)(v - LJ_MAX_VSTACK);
    else if (tvistrue(arrget(vinfo, v)))  /* Assigned after its definition. */
      uv[i] = (uint16_t)(arrint(vslot, v) | PROTO_UV_LOCAL);
    else
      uv[i] = (uint16_t)(arrint(vslot, v) | PROTO_UV_LOCAL|PROTO_UV_IMMUTABLE);
  }
}

#ifndef LUAJIT_DISABLE_DEBUGINFO
/* Write upvalue and variable info to the temporary buffer. */
static SBuf *write_varinfo(lua_State *L, MSize nuv, MSize pcbase, MSize *ofsvar)
{
  SBuf *sb = lj_buf_tmp_(L);
  GCtab *vname = ARR(VNAME), *vinfo = ARR(VINFO);
  GCtab *vstart = ARR(VSTART), *vend = ARR(VEND), *uvmap = ARGT(UVMAP);
  MSize i, vtop = ARGI(VTOP);
  BCPos lastpc = 0;
  for (i = 0; i < nuv; i++) {
    lj_buf_putstr(sb, strV(arrget(vname, arrint(uvmap, i))));
    lj_buf_putb(sb, '\0');
  }
  *ofsvar = sbuflen(sb);
  for (i = ARGI(VBASE); i < vtop; i++) {
    cTValue *o = arrget(vinfo, i);
    BCPos startpc;
    char *p;
    if (tvisstr(o) && *strdata(strV(o)) != 'c')
      continue;  /* "goto" or "label", but not "const". */
    o = arrget(vname, i);
    if (tvisstr(o)) {
      lj_buf_putstr(sb, strV(o));
      lj_buf_putb(sb, '\0');
    } else {  /* Hidden variable of a loop. */
      lj_buf_putb(sb, numberVint(o));
    }
    startpc = arrint(vstart, i) - pcbase;
    p = lj_buf_more(sb, 2*5);
    p = lj_strfmt_wuleb128(p, startpc-lastpc);
    p = lj_strfmt_wuleb128(p, arrint(vend, i) - pcbase - startpc);
    sb->w = p;
    lastpc = startpc;
  }
  lj_buf_putb(sb, '\0');  /* Terminator for varinfo. */
  return sb;
}

/* Write line info. */
static void write_lineinfo(GCproto *pt, GCtab *ln, MSize pcbase)
{
  void *lineinfo = (void *)proto_lineinfo(pt);
  uint32_t first = (uint32_t)pt->firstline;
  MSize i, n = pt->sizebc-1;
  for (i = 0; i < n; i++) {
    uint32_t delta = arrint(ln, pcbase+1+i) - first;
    lj_assertX(delta <= (uint32_t)pt->numline, "bad line delta");
    if (pt->numline < 256)
      ((uint8_t *)lineinfo)[i] = (uint8_t)delta;
    else if (pt->numline < 65536)
      ((uint16_t *)lineinfo)[i] = (uint16_t)delta;
    else
      ((uint32_t *)lineinfo)[i] = delta;
  }
}
#endif

/* proto(...): create a prototype. */
static int compile_proto(lua_State *L)
{
  MSize pcbase = ARGI(PCBASE), sizebc = ARGI(PC) - pcbase;
  MSize nkgc = ARGI(NKGC), nkn = ARGI(NKN), nuv = ARGI(NUV);
  MSize i, sizept, ofsk, ofsuv;
#ifndef LUAJIT_DISABLE_DEBUGINFO
  BCLine numline = (BCLine)(ARGI(MAXLINE) - ARGI(MINLINE));
  MSize ofsli, ofsdbg, ofsvar;
  SBuf *sb;
#endif
  GCproto *pt;
  BCIns *bc;
  TValue *kn;

  /* Calculate total size of prototype including all colocated arrays. */
  sizept = (MSize)sizeof(GCproto) + sizebc*(MSize)sizeof(BCIns) +
	   nkgc*(MSize)sizeof(GCRef);
  sizept = (sizept + (MSize)sizeof(TValue)-1) & ~((MSize)sizeof(TValue)-1);
  ofsk = sizept; sizept += nkn*(MSize)sizeof(TValue);
  ofsuv = sizept; sizept += ((nuv+1)&~1)*2;
#ifndef LUAJIT_DISABLE_DEBUGINFO
  ofsli = sizept;
  sizept += (sizebc-1) << (numline < 256 ? 0 : numline < 65536 ? 1 : 2);
  ofsdbg = sizept;
  sb = write_varinfo(L, nuv, pcbase, &ofsvar);
  sizept += sbuflen(sb);
#endif

  /* Allocate prototype and initialize its fields. */
  pt = (GCproto *)lj_mem_newgco(L, sizept);
  pt->gct = ~LJ_TPROTO;
  pt->sizept = sizept;
  pt->trace = 0;
  pt->flags = (uint8_t)ARGI(FLAGS);
  pt->numparams = (uint8_t)ARGI(NUMPARAMS);
  pt->framesize = (uint8_t)ARGI(FRAMESIZE);
  setgcref(pt->chunkname, obj2gco(strV(L->base+P_CHUNK)));

  /* Close potentially uninitialized gap between bc and kgc. */
  *(uint32_t *)((char *)pt + ofsk - sizeof(GCRef)*(nkgc+1)) = 0;

  /* Bytecode instructions. */
  pt->sizebc = sizebc;
  bc = proto_bc(pt);
  bc[0] = BCINS_AD(tvistruecond(L->base+P_FR2) ?
		   ((pt->flags & PROTO_VARARG) ? BC_FUNCV : BC_FUNCF) :
		   BC_NOT,  /* Mark non-native prototype. */
		   pt->framesize, 0);
  {
    GCtab *op = ARR(OP), *ra = ARR(RA), *rd = ARR(RD);
    for (i = 1; i < sizebc; i++)
      bc[i] = BCINS_AD(arrint(op, pcbase+i), arrint(ra, pcbase+i),
		       arrint(rd, pcbase+i));
  }

  /* Constants. */
  setmref(pt->k, (char *)pt + ofsk);
  pt->sizekgc = nkgc;
  pt->sizekn = nkn;
  for (i = 0; i < nkgc; i++) {
    GCobj *o = gcV(arrget(ARGT(KGC), i));
    /* NOBARRIER: The prototype is new (marked white). */
    setgcref(mref(pt->k, GCRef)[~(ptrdiff_t)i], o);
    if (o->gch.gct == ~LJ_TPROTO)
      fixup_uv(gco2pt(o), ARR(VINFO), ARR(VSLOT));
  }
  kn = mref(pt->k, TValue);
  for (i = 0; i < nkn; i++) {
    cTValue *o = arrget(ARGT(KN), i);
    if (tvisint(o)) setintV(&kn[i], intV(o)); else setnumV(&kn[i], numV(o));
  }

  /* Upvalues. Fixed up when the parent is finished. */
  setmref(pt->uv, (char *)pt + ofsuv);
  pt->sizeuv = (uint8_t)nuv;
  for (i = 0; i < nuv; i++)
    proto_uv(pt)[i] = (uint16_t)arrint(ARGT(UVTMP), i);

  /* Debug info. */
#ifndef LUAJIT_DISABLE_DEBUGINFO
  pt->firstline = (BCLine)ARGI(MINLINE);
  pt->numline = numline;
  setmref(pt->lineinfo, (char *)pt + ofsli);
  write_lineinfo(pt, ARR(LN), pcbase);
  setmref(pt->uvinfo, (char *)pt + ofsdbg);
  setmref(pt->varinfo, (char *)pt + ofsdbg + ofsvar);
  memcpy((char *)pt + ofsdbg, sb->b, sbuflen(sb));
#else
  pt->firstline = pt->numline = 0;
  setmref(pt->lineinfo, NULL);
  setmref(pt->uvinfo, NULL);
  setmref(pt->varinfo, NULL);
#endif

  setprotoV(L, L->top++, pt);
  lj_vmevent_send(G(L), BC,
    setprotoV(V, V->top++, pt);
  );
  lj_gc_check(L);
  return 1;
}

/* newproto(OP, RA, ...): create the function proto() for these arrays. */
static int compile_newproto(lua_State *L)
{
  lua_pushcclosure(L, compile_proto, A__MAX);
  return 1;
}

/* Push the arguments for the chunk of the compiler. */
void lj_compile_open(lua_State *L)
{
  static const lua_CFunction prim[] = {
    lj_private_throw, compile_more, compile_concat, compile_number,
    compile_negate, compile_ktab, compile_newproto
  };
  MSize i;
  lj_private_lib_base(L);
  lj_private_lib_string(L);
  lj_private_lib_bit(L);
  for (i = 0; i < sizeof(prim)/sizeof(prim[0]); i++)
    lua_pushcfunction(L, prim[i]);
}

/* -- Interface to the compiler ------------------------------------------- */

/* Push the current piece of source. */
static void compile_push(lua_State *L1, LoadState *ls)
{
  /* No GC step until the string is anchored. */
  GCstr *s = ls->c < 0 ? &G(L1)->strempty :
	     lj_str_new(ls->L, ls->p-1, (size_t)(ls->pe - ls->p) + 1);
  setstrV(L1, L1->top++, s);
}

/* Compile Lua source. */
GCproto *lj_compile(LoadState *ls)
{
  lua_State *L = ls->L;
  lua_State *L1 = lj_private_start(L, PRIVATE_COMPILE);
  TValue *base = L1->top;
  int status;
#ifdef LUAJIT_DISABLE_DEBUGINFO
  ls->chunkname = lj_str_newlit(L, "=");
#else
  ls->chunkname = lj_str_newz(L, ls->chunkarg);
#endif
  if (ls->endmark) ls->pe = ls->p + strlen(ls->p);
  compile_push(L1, ls);
  setstrV(L1, L1->top++, ls->chunkname);
  setintV(L1->top++, ls->line);
  setboolV(L1->top, (ls->c >= 0 && ls->more)); L1->top++;
  setboolV(L1->top, ls->fr2); L1->top++;
  while ((status = lj_private_resume(L, L1, base)) == LUA_YIELD) {
    if (lj_load_more(ls) < 0)
      setnilV(L1->top++);
    else
      compile_push(L1, ls);
    base = L1->top - 1;
  }
  if (status == LUA_OK) {
    GCproto *pt = protoV(L1->top-1);
    lj_private_finish(L1, PRIVATE_COMPILE);
    return pt;
  }
  if (status != LUA_ERRSYNTAX)
    lj_err_mem(L);  /* Nothing else can go wrong. */
  copyTV(L, L->top, L1->top-1);
  L->top++;
  lj_private_finish(L1, PRIVATE_COMPILE);
  lj_err_throw(L, LUA_ERRSYNTAX);
  return NULL;  /* unreachable */
}


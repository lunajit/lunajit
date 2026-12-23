/*
** Private threads for the parts of the VM that are written in Lua.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#define lj_private_c
#define LUA_CORE

#include "lj_obj.h"
#include "lj_gc.h"
#include "lj_err.h"
#include "lj_func.h"
#include "lj_state.h"
#include "lj_frame.h"
#include "lj_dispatch.h"
#include "lj_profile.h"
#include "lj_bcdump.h"
#include "lj_compile.h"
#include "lj_cparse.h"
#include "lj_private.h"
#include "lj_unpack.h"
#include "lj_vm.h"

#ifdef LUAJIT_UNPACKED_IMAGES
#include "lj_rawbc.h"
#else
#include "lj_compile_bc.h"
#if LJ_HASFFI
#include "lj_cparse_bc.h"
#endif
#endif

/*
** Private code must be invisible to the program:
**
** - It runs on its own threads. Nothing refers to them, except for GC roots.
**   Finalizers and VM event handlers have a thread of their own, too. Private
**   code never calls back into the program. It yields to its caller for that.
** - Its functions are private copies. It has no globals.
** - Hooks and the profiler are off while it runs, like in a finalizer.
**
** The chunk of a module creates an instance, which is the function to call. A
** private thread holds one instance. The stack of an unused thread is:
**
**   | link | instance |
**
** A running thread is anchored in GCROOT_PRIVATE and links to the thread which
** was running before. So a nested use gets another thread. A thread is kept for
** the next use, but only until the next GC cycle. One that runs out of memory or
** never returns is dropped.
*/

#define private_base(L1)	(tvref((L1)->stack)+1+LJ_FR2)

/* Module to load. The memory is freed by the caller, even after an error. */
typedef struct PrivateLoad {
  uint8_t *mem;		/* Memory for unpacking or NULL. */
  MSize memsz;
  PrivateID id;
} PrivateLoad;

/* Get the bytecode of a module. */
static const uint8_t *private_image(lua_State *L, PrivateLoad *pl, MSize *len)
{
  const uint8_t *image = lj_compile_bc;
  MSize size = (MSize)sizeof(lj_compile_bc);
  *len = lj_compile_bc_size;
#if LJ_HASFFI
  if (pl->id == PRIVATE_CPARSE) {
    image = lj_cparse_bc;
    size = (MSize)sizeof(lj_cparse_bc);
    *len = lj_cparse_bc_size;
  }
#endif
#ifdef LUAJIT_UNPACKED_IMAGES
  UNUSED(L); UNUSED(size);
  return image;
#else
  pl->mem = lj_mem_newvec(L, LJ_UNPACK_WORK + *len, uint8_t);
  pl->memsz = LJ_UNPACK_WORK + *len;
  if (lj_unpack(pl->mem + LJ_UNPACK_WORK, *len, image, size, pl->mem))
    lj_assertL(0, "bad bytecode image");
  return pl->mem + LJ_UNPACK_WORK;
#endif
}

/* Push the arguments for the chunk of a module. */
static void private_open(lua_State *L1, PrivateID id)
{
#if LJ_HASFFI
  if (id == PRIVATE_CPARSE) {
    lj_cparse_open(L1);
    return;
  }
#endif
  UNUSED(id);
  lj_compile_open(L1);
}

/* Create an instance. */
static TValue *cpinstance(lua_State *L1, lua_CFunction dummy, void *ud)
{
  PrivateLoad *pl = (PrivateLoad *)ud;
  PrivateID id = pl->id;
  GCRef *root = &G(L1)->gcroot[GCROOT_PRIVATE_PROTO+id];
  ptrdiff_t base;
  UNUSED(dummy);
  if (gcref(*root) == NULL) {  /* Load the module on first use. */
    LoadState ls;
    MSize len;
    memset(&ls, 0, sizeof(ls));
    ls.L = L1;
    ls.p = (const char *)private_image(L1, pl, &len);
    ls.pe = ls.p + len;
    ls.c = (uint8_t)*ls.p++;
    ls.chunkarg = "=?";
    ls.fr2 = LJ_FR2;
    /* NOBARRIER: g->gcroot[] is a GC root. */
    setgcref(*root, obj2gco(lj_bcread(&ls)));
  }
  setfuncV(L1, L1->top, lj_func_newL_empty(L1, gco2pt(gcref(*root)),
					    tabref(L1->env)));
  L1->top++;
  if (LJ_FR2) setnilV(L1->top++);
  base = savestack(L1, L1->top);
  private_open(L1, id);  /* May resize the stack. */
  cframe_nres(L1->cframe) = 1+1;
  return restorestack(L1, base);
}

/* Run a private thread with hooks and the profiler off. */
static int private_run(lua_State *L, lua_State *L1, TValue *base,
		       PrivateLoad *pl)
{
  global_State *g = G(L);
  uint8_t oldh = hook_save(g);
  int status;
  hook_entergc(g);
  if (LJ_HASPROFILE && (oldh & HOOK_PROFILE)) lj_dispatch_update(g, 0);
  g->ccalls--;  /* The caller has already checked for a C stack overflow. */
  status = base ? lj_vm_resume(L1, base, 0, 0) :
		  lj_vm_cpcall(L1, NULL, pl, cpinstance);
  g->ccalls++;
  setgcref(g->cur_L, obj2gco(L));
  hook_restore(g, oldh);
#if LJ_HASPROFILE
  if ((oldh & HOOK_PROFILE)) lj_dispatch_update(g, 0);
  else lj_profile_private(g);
#endif
  return status;
}

/* Get a private thread with the frame of the instance on top of the stack.
** Only call this and the following functions from a protected C call.
*/
lua_State *lj_private_start(lua_State *L, PrivateID id)
{
  global_State *g = G(L);
  GCobj *o = gcref(g->prividle[id]);
  lua_State *L1 = o ? gco2th(o) : lj_state_new(L);
  TValue *base = private_base(L1);
  setgcrefnull(g->prividle[id]);
  /* NOBARRIER: a thread is never black. */
  setgcrefr(L1->env, L->env);
  if (lj_private_current(g))
    setthreadV(L1, base, gco2th(lj_private_current(g)));
  else
    setnilV(base);
  /* NOBARRIER: g->gcroot[] is a GC root. */
  setgcref(g->gcroot[GCROOT_PRIVATE], obj2gco(L1));
  if (!o) {
    PrivateLoad pl;
    int status;
    pl.mem = NULL;
    pl.id = id;
    L1->top = base+1;
    status = private_run(L, L1, NULL, &pl);
    if (pl.mem) lj_mem_free(g, pl.mem, pl.memsz);
    if (status != LUA_OK)
      lj_err_mem(L);  /* Nothing else can go wrong. */
  }
  copyTV(L1, L1->top, L1->top-1);
  L1->top++;
  if (LJ_FR2) setnilV(L1->top++);
  return L1;
}

/* Start or resume a private thread. */
int lj_private_resume(lua_State *L, lua_State *L1, TValue *base)
{
  return private_run(L, L1, base, NULL);
}

/* Keep a private thread for later use. It has returned or raised an error. */
void lj_private_finish(lua_State *L1, PrivateID id)
{
  global_State *g = G(L1);
  TValue *base = private_base(L1);
  lj_private_unwind(g, tvisnil(base) ? NULL : obj2gco(threadV(base)));
  lj_func_closeuv(L1, base);
  L1->status = LUA_OK;
  L1->base = base;
  L1->top = base+2;
  setgcref(g->prividle[id], obj2gco(L1));
}

/* throw(err): raise an error in private code. */
int lj_private_throw(lua_State *L)
{
  lj_err_throw(L, LUA_ERRSYNTAX);
  return 0;  /* unreachable */
}

/* Drop all private threads above the given one, e.g. after an error. */
void lj_private_unwind(global_State *g, GCobj *o)
{
  /* NOBARRIER: g->gcroot[] is a GC root. */
  setgcrefp(g->gcroot[GCROOT_PRIVATE], o);
}


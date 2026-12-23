// Lua/C API: calls, coroutines and memory management.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// Major portions taken verbatim or adapted from the Lua interpreter.
// Copyright (C) 1994-2008 Lua.org, PUC-Rio. See COPYRIGHT.

#include "lauxlib.h"

#include "api/api.h"
#include "core/func.h"
#include "core/gc.h"
#include "core/state.h"
#include "core/str.h"
#include "core/tab.h"
#include "core/udata.h"
#include "vm/err.h"
#include "vm/frame.h"
#include "vm/meta.h"
#include "vm/vm.h"
#if LJ_HASFFI
#include "ffi/ctype.h"
#endif

// -- Calls --------------------------------------------------------------------

#define checkapi_running() \
	lj_checkapi(L->status == LUA_OK || L->status == LUA_ERRERR, "thread called in wrong state %d", \
		L->status)

static TValue *api_call_base(lua_State *L, int nargs) {
	TValue *o = L->top, *base = o - nargs;
	L->top = o + 1;
	for (; o > base; o--)
		copyTV(L, o, o - 1);
	setnilV(o);
	return o + 1;
}

LUA_API void lua_call(lua_State *L, int nargs, int nresults) {
	checkapi_running();
	lj_checkapi_slot(nargs + 1);
	lj_vm_call(L, api_call_base(L, nargs), nresults + 1);
}

LUA_API int lua_pcall(lua_State *L, int nargs, int nresults, int errfunc) {
	global_State *g = G(L);
	uint8_t oldh = hook_save(g);
	ptrdiff_t ef;
	checkapi_running();
	lj_checkapi_slot(nargs + 1);
	if (errfunc == 0) {
		ef = 0;
	} else {
		cTValue *o = api_slot_stack(L, errfunc);
		ef = savestack(L, o);
	}
	int status = lj_vm_pcall(L, api_call_base(L, nargs), nresults + 1, ef);
	if (status)
		hook_restore(g, oldh);
	return status;
}

static TValue *cpcall(lua_State *L, lua_CFunction func, void *ud) {
	GCfunc *fn = lj_func_newC(L, 0, lj_api_env(L));
	TValue *top = L->top;
	fn->c.f = func;
	setfuncV(L, top++, fn);
	setnilV(top++);
#if LJ_64
	ud = lj_lightud_intern(L, ud);
#endif
	setrawlightudV(top++, ud);
	cframe(L->cframe)->nres = 1 + 0; // Zero results.
	L->top = top;
	return top - 1; // Now call the newly allocated C function.
}

LUA_API int lua_cpcall(lua_State *L, lua_CFunction func, void *ud) {
	global_State *g = G(L);
	uint8_t oldh = hook_save(g);
	checkapi_running();
	int status = lj_vm_cpcall(L, func, ud, cpcall);
	if (status)
		hook_restore(g, oldh);
	return status;
}

LUALIB_API int luaL_callmeta(lua_State *L, int idx, const char *field) {
	if (luaL_getmetafield(L, idx, field)) {
		TValue *top = L->top--;
		setnilV(top++);
		copyTV(L, top++, lj_api_slot(L, idx));
		L->top = top;
		lj_vm_call(L, top - 1, 1 + 1);
		return 1;
	}
	return 0;
}

LUA_API void lua_concat(lua_State *L, int n) {
	lj_checkapi_slot(n);
	if (n >= 2) {
		n--;
		do {
			TValue *top = lj_meta_cat(L, L->top - 1, -n);
			if (top == NULL) {
				L->top -= n;
				break;
			}
			n -= (int)(L->top - (top - 2));
			L->top = top + 2;
			lj_vm_call(L, top, 1 + 1);
			L->top -= 2;
			copyTV(L, L->top - 1, L->top + 1);
		} while (--n > 0);
	} else if (n == 0) { // Push empty string.
		setstrV(L, L->top, &G(L)->strempty);
		incr_top(L);
	}
	// else n == 1: nothing to do.
}

// -- Coroutine yield and resume -----------------------------------------------

LUA_API int lua_isyieldable(lua_State *L) { return cframe_canyield(L->cframe); }

LUA_API int lua_yield(lua_State *L, int nresults) {
	void *cf = L->cframe;
	global_State *g = G(L);
	if (cframe_canyield(cf)) {
		cf = cframe_raw(cf);
		if (!hook_active(g)) { // Regular yield: move results down if needed.
			cTValue *f = L->top - nresults;
			if (f > L->base) {
				TValue *t = L->base;
				while (--nresults >= 0)
					copyTV(L, t++, f++);
				L->top = t;
			}
			L->cframe = NULL;
			L->status = LUA_YIELD;
			return -1;
		} else { // Yield from hook: add a pseudo-frame.
			TValue *top = L->top;
			hook_leave(g);
			(top++)->u64 = L->multres;
			(top)->u64 = LJ_CONT_HOOK;
			top++;
			setframe_pc(top, cframe(cf)->pc - 1);
			top++;
			setframe_gc(top, obj2gco(L), LJ_TTHREAD);
			top++;
			setframe_ftsz(top, ((char *)(top + 1) - (char *)L->base) + FRAME_CONT);
			L->top = L->base = top + 1;
#if LJ_TARGET_WINDOWS || ((LJ_TARGET_X64 || defined(LUAJIT_UNWIND_EXTERNAL)) && !LJ_NO_UNWIND)
			lj_err_throw(L, LUA_YIELD);
#else
			L->cframe = NULL;
			L->status = LUA_YIELD;
			lj_vm_unwind_c(cf, LUA_YIELD);
#endif
		}
	}
	lj_err_msg(L, LJ_ERR_CYIELD);
	return 0; // unreachable
}

LUA_API int lua_resume(lua_State *L, int nargs) {
	if (L->cframe == NULL && L->status <= LUA_YIELD)
		return lj_vm_resume(
			L, L->status == LUA_OK ? api_call_base(L, nargs) : L->top - nargs, 0, 0);
	L->top = L->base;
	setstrV(L, L->top, lj_err_str(L, LJ_ERR_COSUSP));
	incr_top(L);
	return LUA_ERRRUN;
}

// -- Suspending the C stack ---------------------------------------------------

// A C function called from Lua may switch away from its C stack and continue
// later, e.g. with JSPI on wasm32 or with fibers. Until then the program goes
// on somewhere else, e.g. in an event loop, which may run FFI callbacks:
//
// - A callback must not use the suspended thread. An uncaught error would be
//   caught by a frame on the suspended C stack. So callbacks get a thread
//   without any C frames, where such an error calls the panic function.
// - The state of the VM has to be the same again, when C code continues.
//
// The state is kept on the stack of the thread for callbacks:
//
//   | previous thread for callbacks or nil | current thread | ccalls |
//
// The nesting level is not reset, because the stacks may share their memory.
// E.g. there is only one stack in linear memory on wasm32. For this reason
// the last function which was suspended must continue first.
LUA_API void luaJIT_suspend(lua_State *L) {
	global_State *g = G(L);
	GCRef *root = &g->gcroot[GCROOT_FFI_CBTHREAD];
	lua_State *L1 = gcref(*root) ? gco2th(gcref(*root)) : NULL;
	TValue *o;
	if (gcref(g->cur_L))
		L = gco2th(gcref(g->cur_L));
	if (L1 == NULL || L1->cframe != NULL || L1->top != L1->base) {
		lua_State *oldL = L1;
		L1 = lj_state_new(L); // May throw.
		o = L1->top;
		if (oldL)
			setthreadV(L1, o, oldL);
		else
			setnilV(o);
		// NOBARRIER: g->gcroot[] is a GC root. A thread is never black.
		setgcref(*root, obj2gco(L1));
	} else {
		o = L1->top;
		setnilV(o);
	}
	setthreadV(L1, o + 1, L);
	setintV(o + 2, (int32_t)g->ccalls);
	L1->top = o + 3;
#if LJ_HASFFI
	if (ctype_ctsG(g))
		ctype_ctsG(g)->L = L1;
#endif
}

LUA_API void luaJIT_unsuspend(lua_State *L) {
	global_State *g = G(L);
	GCRef *root = &g->gcroot[GCROOT_FFI_CBTHREAD];
	lua_State *L1 = gco2th(gcref(*root));
	TValue *o = L1->base;
	lj_checkapi(L1->cframe == NULL && L1->top == o + 3, "C stack not suspended");
	g->ccalls = (uint32_t)lj_num2int(numV(o + 2));
	L = threadV(o + 1);
	setgcref(g->cur_L, obj2gco(L));
#if LJ_HASFFI
	if (ctype_ctsG(g))
		ctype_ctsG(g)->L = L;
#endif
	L1->top = o;
	if (tvisthread(o))
		setgcref(*root, obj2gco(threadV(o)));
}

// -- GC and memory management -------------------------------------------------

LUA_API int lua_gc(lua_State *L, int what, int data) {
	global_State *g = G(L);
	int res = 0;
	switch (what) {
	case LUA_GCSTOP: g->gc.threshold = LJ_MAX_MEM; break;
	case LUA_GCRESTART:
		g->gc.threshold = data == -1 ? (g->gc.total / 100) * g->gc.pause : g->gc.total;
		break;
	case LUA_GCCOLLECT: lj_gc_fullgc(L); break;
	case LUA_GCCOUNT: res = (int)(g->gc.total >> 10); break;
	case LUA_GCCOUNTB: res = (int)(g->gc.total & 0x3ff); break;
	case LUA_GCSTEP: {
		GCSize a = (GCSize)data << 10;
		g->gc.threshold = (a <= g->gc.total) ? (g->gc.total - a) : 0;
		while (g->gc.total >= g->gc.threshold)
			if (lj_gc_step(L) > 0) {
				res = 1;
				break;
			}
		break;
	}
	case LUA_GCSETPAUSE:
		res = (int)(g->gc.pause);
		g->gc.pause = (MSize)data;
		break;
	case LUA_GCSETSTEPMUL:
		res = (int)(g->gc.stepmul);
		g->gc.stepmul = (MSize)data;
		break;
	case LUA_GCISRUNNING: res = (g->gc.threshold != LJ_MAX_MEM); break;
	default: res = -1; // Invalid option.
	}
	return res;
}

LUA_API lua_Alloc lua_getallocf(lua_State *L, void **ud) {
	global_State *g = G(L);
	if (ud)
		*ud = g->allocd;
	return g->allocf;
}

LUA_API void lua_setallocf(lua_State *L, lua_Alloc f, void *ud) {
	global_State *g = G(L);
	g->allocd = ud;
	g->allocf = f;
}

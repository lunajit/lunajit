// Instruction dispatch handling.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include "core/buf.h"
#include "core/func.h"
#include "core/obj.h"
#include "core/state.h"
#include "core/str.h"
#include "core/tab.h"
#include "text/strfmt.h"
#include "vm/bc.h"
#include "vm/debug.h"
#include "vm/err.h"
#include "vm/ff.h"
#include "vm/frame.h"
#include "vm/meta.h"
#if LJ_HASFFI
#include "ffi/ccallback.h"
#endif

#include "vm/dispatch.h"
#if LJ_HASPROFILE
#include "vm/profile.h"
#endif
#include "luajit.h"
#include "vm/vm.h"

// Bump GG_NUM_ASMFF in vm/dispatch.h as needed. Ugly.
static_assert(GG_NUM_ASMFF == FF_NUM_ASMFUNC, "adjust GG_NUM_ASMFF");

// -- Dispatch table management ------------------------------------------------

// Initialize instruction dispatch table.
void lj_dispatch_init(GG_State *GG) {
#if LJ_VM_TAIL
	ASMFunction *disp = GG->dispatch;
	memcpy(disp, lj_vm_ops, GG_LEN_DDISP * sizeof(ASMFunction));
	memcpy(disp + GG_LEN_DDISP, lj_vm_ops, GG_LEN_SDISP * sizeof(ASMFunction));
#endif
	GG->g.bc_cfunc_ext = GG->g.bc_cfunc_int = bcins_ad(BC_FUNCC, LUA_MINSTACK, 0);
	for (uint32_t i = 0; i < GG_NUM_ASMFF; i++)
		GG->bcff[i] = bcins_ad(BC__MAX + i, 0, 0);
}

// Update dispatch table depending on various flags. The switch shape of the
// interpreter has no dispatch table and only checks the dispatch mode.
void lj_dispatch_update(global_State *g, int nolock) {
#if LJ_HASPROFILE && !LJ_PROFILE_SIGPROF
	int profile_locked = nolock ? 0 : lj_profile_lock();
#endif
	uint8_t oldmode = g->dispatchmode;
	uint8_t mode = 0;
#if LJ_HASPROFILE
	mode |= (g->hookmask & HOOK_PROFILE) ? (DISPMODE_PROF | DISPMODE_INS) : 0;
#endif
	mode |= (g->hookmask & (LUA_MASKLINE | LUA_MASKCOUNT)) ? DISPMODE_INS : 0;
	mode |= (g->hookmask & LUA_MASKCALL) ? DISPMODE_CALL : 0;
	mode |= (g->hookmask & LUA_MASKRET) ? DISPMODE_RET : 0;
	if (oldmode != mode) { // Mode changed?
#if LJ_VM_TAIL
		ASMFunction *disp = G2GG(g)->dispatch;
#endif
		g->dispatchmode = mode;
#if LJ_VM_TAIL

		// Set dynamic instruction dispatch.
		if ((oldmode ^ mode) & (DISPMODE_PROF | DISPMODE_INS)) {
			// Need to update the whole table.
			if (!(mode & DISPMODE_INS)) { // No ins dispatch?
				// Copy static dispatch table to dynamic dispatch table.
				memcpy(&disp[0], &disp[GG_LEN_DDISP], GG_LEN_SDISP * sizeof(ASMFunction));
				// Overwrite with dynamic return dispatch.
				if ((mode & DISPMODE_RET)) {
					disp[BC_RETM] = lj_vm_rethook;
					disp[BC_RET] = lj_vm_rethook;
					disp[BC_RET0] = lj_vm_rethook;
					disp[BC_RET1] = lj_vm_rethook;
				}
			} else {
				ASMFunction f = (mode & DISPMODE_PROF) ? lj_vm_profhook : lj_vm_inshook;
				for (uint32_t i = 0; i < GG_LEN_SDISP; i++)
					disp[i] = f;
			}
		} else if (!(mode & DISPMODE_INS)) {
			// Set dynamic return dispatch.
			if ((mode & DISPMODE_RET)) {
				disp[BC_RETM] = lj_vm_rethook;
				disp[BC_RET] = lj_vm_rethook;
				disp[BC_RET0] = lj_vm_rethook;
				disp[BC_RET1] = lj_vm_rethook;
			} else {
				disp[BC_RETM] = disp[GG_LEN_DDISP + BC_RETM];
				disp[BC_RET] = disp[GG_LEN_DDISP + BC_RET];
				disp[BC_RET0] = disp[GG_LEN_DDISP + BC_RET0];
				disp[BC_RET1] = disp[GG_LEN_DDISP + BC_RET1];
			}
		}

		// Set dynamic call dispatch.
		if ((oldmode ^ mode) & DISPMODE_CALL) { // Update the whole table?
			if ((mode & DISPMODE_CALL) == 0) {  // No call hooks?
				for (uint32_t i = GG_LEN_SDISP; i < GG_LEN_DDISP; i++)
					disp[i] = lj_vm_ops[i];
			} else {
				for (uint32_t i = GG_LEN_SDISP; i < GG_LEN_DDISP; i++)
					disp[i] = lj_vm_callhook;
			}
		}
#endif
	}
#if LJ_HASPROFILE && !LJ_PROFILE_SIGPROF
	if (profile_locked)
		lj_profile_unlock();
#else
	UNUSED(nolock);
#endif
}

// -- JIT mode setting ---------------------------------------------------------

// Public API function: control the JIT engine.
int luaJIT_setmode(lua_State *L, int idx, int mode) {
	global_State *g = G(L);
	int mm = mode & LUAJIT_MODE_MASK;
	// Avoid pulling the rug from under our own feet.
	if ((g->hookmask & HOOK_GC))
		lj_err_caller(L, LJ_ERR_NOGCMM);
	switch (mm) {
	case LUAJIT_MODE_ENGINE:
	case LUAJIT_MODE_FUNC:
	case LUAJIT_MODE_ALLFUNC:
	case LUAJIT_MODE_ALLSUBFUNC:
		UNUSED(idx);
		if ((mode & LUAJIT_MODE_ON))
			return 0; // Failed.
		break;
	case LUAJIT_MODE_WRAPCFUNC:
		if ((mode & LUAJIT_MODE_ON)) {
			if (idx != 0) {
				cTValue *tv = idx > 0 ? L->base + (idx - 1) : L->top + idx;
				if (tvislightud(tv))
					g->wrapf = (lua_CFunction)lightudV(g, tv);
				else
					return 0; // Failed.
			} else {
				return 0; // Failed.
			}
			setbc_op(&g->bc_cfunc_ext, BC_FUNCCW);
		} else {
			setbc_op(&g->bc_cfunc_ext, BC_FUNCC);
		}
		break;
	default: return 0; // Failed.
	}
	return 1; // OK.
}

// Enforce (dynamic) linker error for version mismatches. See cli/luajit.c.
LUA_API void LUAJIT_VERSION_SYM(void) {}

// -- Hooks --------------------------------------------------------------------

// This function can be called asynchronously (e.g. during a signal).
LUA_API int lua_sethook(lua_State *L, lua_Hook func, int mask, int count) {
	global_State *g = G(L);
	mask &= HOOK_EVENTMASK;
	if (func == NULL || mask == 0) {
		mask = 0;
		func = NULL;
	} // Consistency.
	if (!LJ_HASHOOK && func != NULL)
		return 0; // Failed.
	g->hookf = func;
	g->hookcount = g->hookcstart = (int32_t)count;
	g->hookmask = (uint8_t)((g->hookmask & ~HOOK_EVENTMASK) | mask);
	lj_dispatch_update(g, 0);
	return 1;
}

LUA_API lua_Hook lua_gethook(lua_State *L) { return G(L)->hookf; }

LUA_API int lua_gethookmask(lua_State *L) { return G(L)->hookmask & HOOK_EVENTMASK; }

LUA_API int lua_gethookcount(lua_State *L) { return (int)G(L)->hookcstart; }

// Call a hook.
static void callhook(lua_State *L, int event, BCLine line) {
	global_State *g = G(L);
	lua_Hook hookf = g->hookf;
	if (hookf && !hook_active(g)) {
		lua_Debug ar;
		ar.event = event;
		ar.currentline = line;
		// Top frame, nextframe = NULL.
		ar.i_ci = (int)((L->base - 1) - tvref(L->stack));
		lj_state_checkstack(L, 1 + LUA_MINSTACK);
#if LJ_HASPROFILE && !LJ_PROFILE_SIGPROF
		lj_profile_hook_enter(g);
#else
		hook_enter(g);
#endif
		{
			// The hook has no Lua frame of its own. Tell the error handling.
			CFrame *cf = (CFrame *)cframe_raw(L->cframe);
			uint32_t foreign = cf->foreign;
			cf->foreign = 1;
			hookf(L, &ar);
			cf->foreign = foreign;
		}
		lj_assertG(hook_active(g), "active hook flag removed");
		setgcref(g->cur_L, obj2gco(L));
#if LJ_HASPROFILE && !LJ_PROFILE_SIGPROF
		lj_profile_hook_leave(g);
#else
		hook_leave(g);
#endif
	}
}

// -- Dispatch callbacks -------------------------------------------------------

// Calculate number of used stack slots in the current frame.
static BCReg cur_topslot(GCproto *pt, const BCIns *pc, uint32_t nres) {
	BCIns ins = pc[-1];
	if (bc_op(ins) == BC_UCLO)
		ins = pc[bc_j(ins)];
	switch (bc_op(ins)) {
	case BC_CALLM:
	case BC_CALLMT: return bc_a(ins) + bc_c(ins) + nres - 1 + 2;
	case BC_RETM: return bc_a(ins) + bc_d(ins) + nres - 1;
	case BC_TSETM: return bc_a(ins) + nres - 1;
	default: return pt->framesize;
	}
}

// Instruction dispatch. Used by instr/line/return hooks.
void lj_dispatch_ins(lua_State *L, const BCIns *pc) {
	ERRNO_SAVE
	GCfunc *fn = curr_func(L);
	GCproto *pt = funcproto(fn);
	void *cf = cframe_raw(L->cframe);
	const BCIns *oldpc = cframe(cf)->pc;
	global_State *g = G(L);
	cframe(cf)->pc = pc;
	BCReg slots = cur_topslot(pt, pc, L->multres);
	L->top = L->base + slots; // Fix top.
	if ((g->hookmask & LUA_MASKCOUNT) && g->hookcount == 0) {
		g->hookcount = g->hookcstart;
		callhook(L, LUA_HOOKCOUNT, -1);
		L->top = L->base + slots; // Fix top again.
	}
	if ((g->hookmask & LUA_MASKLINE)) {
		BCPos npc = proto_bcpos(pt, pc) - 1;
		// May point to other bytecode, so don't truncate the difference.
		size_t opc = (size_t)(oldpc - proto_bc(pt)) - 1;
		BCLine line = lj_debug_line(pt, npc);
		if (pc <= oldpc || opc >= pt->sizebc || line != lj_debug_line(pt, (BCPos)opc)) {
			callhook(L, LUA_HOOKLINE, line);
			L->top = L->base + slots; // Fix top again.
		}
	}
	if ((g->hookmask & LUA_MASKRET) && bc_isret(bc_op(pc[-1])))
		callhook(L, LUA_HOOKRET, -1);
	ERRNO_RESTORE
}

// Initialize call. Ensure stack space and return # of missing parameters.
static int call_init(lua_State *L, GCfunc *fn) {
	if (isluafunc(fn)) {
		GCproto *pt = funcproto(fn);
		int numparams = pt->numparams;
		int gotparams = (int)(L->top - L->base);
		int need = pt->framesize;
		if ((pt->flags & PROTO_VARARG))
			need += 2 + gotparams;
		lj_state_checkstack(L, (MSize)need);
		numparams -= gotparams;
		return numparams >= 0 ? numparams : 0;
	} else {
		lj_state_checkstack(L, LUA_MINSTACK);
		return 0;
	}
}

// Call dispatch. Used by call hooks.
void lj_dispatch_call(lua_State *L) {
	ERRNO_SAVE
	GCfunc *fn = curr_func(L);
	global_State *g = G(L);
	int missing = call_init(L, fn);
	if ((g->hookmask & LUA_MASKCALL)) {
		for (int i = 0; i < missing; i++) // Add missing parameters.
			setnilV(L->top++);
		callhook(L, LUA_HOOKCALL, -1);
		// Preserve modifications of missing parameters by lua_setlocal().
		while (missing-- > 0 && tvisnil(L->top - 1))
			L->top--;
	}
	ERRNO_RESTORE
}

#if LJ_HASPROFILE
// Profile dispatch.
void lj_dispatch_profile(lua_State *L, const BCIns *pc) {
	ERRNO_SAVE
	GCfunc *fn = curr_func(L);
	GCproto *pt = funcproto(fn);
	void *cf = cframe_raw(L->cframe);
	const BCIns *oldpc = cframe(cf)->pc;
	cframe(cf)->pc = pc;
	L->top = L->base + cur_topslot(pt, pc, L->multres);
	{
		// The profiler callback has no Lua frame. Tell the error handling.
		CFrame *cfr = (CFrame *)cf;
		uint32_t foreign = cfr->foreign;
		cfr->foreign = 1;
		lj_profile_interpreter(L);
		cfr->foreign = foreign;
	}
	cframe(cf)->pc = oldpc;
	global_State *g = G(L);
	setgcref(g->cur_L, obj2gco(L));
	setvmstate(g, INTERP);
	ERRNO_RESTORE
}
#endif

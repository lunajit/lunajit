// VM event handling.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include <stdio.h>

#include "core/obj.h"
#include "core/state.h"
#include "core/str.h"
#include "core/tab.h"
#include "vm/dispatch.h"
#include "vm/vm.h"
#include "vm/vmevent.h"

ptrdiff_t lj_vmevent_prepare(lua_State *L, VMEvent ev) {
	global_State *g = G(L);
	GCstr *s = lj_str_newlit(L, LJ_VMEVENTS_REGKEY);
	cTValue *tv = lj_tab_getstr(tabV(registry(L)), s);
	if (tvistab(tv)) {
		int hash = VMEVENT_HASH(ev);
		tv = lj_tab_getint(tabV(tv), hash);
		if (tv && tvisfunc(tv)) {
			lj_state_checkstack(L, LUA_MINSTACK);
			setfuncV(L, L->top++, funcV(tv));
			setnilV(L->top++);
			return savestack(L, L->top);
		}
	}
	g->vmevmask &= ~VMEVENT_MASK(ev); // No handler: cache this fact.
	return 0;
}

void lj_vmevent_call(lua_State *L, ptrdiff_t argbase) {
	global_State *g = G(L);
	lua_State *oldL = gco2th(gcref(g->cur_L));
	uint8_t oldmask = g->vmevmask;
	uint8_t oldh = hook_save(g);
	g->vmevmask = 0; // Disable all events.
	hook_vmevent(g);
	int status = lj_vm_pcall(L, restorestack(L, argbase), 0 + 1, 0);
	if (LJ_UNLIKELY(status)) {
		// Really shouldn't use stderr here, but where else to complain?
		L->top--;
		fputs("VM handler failed: ", stderr);
		fputs(tvisstr(L->top) ? strVdata(L->top) : "?", stderr);
		fputc('\n', stderr);
	}
	setgcref(g->cur_L, obj2gco(oldL));
	hook_restore(g, oldh);
	if (g->vmevmask != VMEVENT_NOCACHE)
		g->vmevmask = oldmask; // Restore event mask, but not if not modified.
}

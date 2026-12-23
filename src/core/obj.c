// Miscellaneous object handling.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include "core/obj.h"

// Object type names.
const char *const lj_obj_typename[] = {// ORDER LUA_T
	"no value", "nil", "boolean", "userdata", "number", "string", "table", "function", "userdata",
	"thread", "proto", "cdata"};

const char *const lj_obj_itypename[] = {// ORDER LJ_T
	"nil", "boolean", "boolean", "userdata", "string", "upval", "thread", "proto", "function",
	"trace", "cdata", "table", "userdata", "number"};

// Compare two objects without calling metamethods.
int lj_obj_equal(cTValue *o1, cTValue *o2) {
	if (itype(o1) == itype(o2)) {
		if (tvispri(o1))
			return 1;
		if (!tvisnum(o1))
			return o1->u64 == o2->u64;
	} else if (!tvisnum(o1) || !tvisnum(o2)) {
		return 0;
	}
	return numV(o1) == numV(o2);
}

// Return pointer to object or its object data.
const void *lj_obj_ptr(global_State *g, cTValue *o) {
	UNUSED(g);
	if (tvisudata(o))
		return uddata(udataV(o));
	else if (tvislightud(o))
		return lightudV(g, o);
	else if (LJ_HASFFI && tviscdata(o))
		return cdataptr(cdataV(o));
	else if (tvisgcv(o))
		return gcV(o);
	else
		return NULL;
}

// FFI calls to C functions.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "ffi/ctype.h"

#if LJ_HASFFI

LJ_FUNC CTypeID lj_ccall_ctid_vararg(CTState *cts, cTValue *o);
LJ_FUNC int lj_ccall_func(lua_State *L, GCcdata *cd);
#if LJ_TARGET_WASM
LJ_FUNC WasmSig lj_ccall_sig(CTState *cts, CType *ct);
LJ_FUNC const char *lj_ccall_sigstr(lua_State *L, WasmSig sig);
#endif

#endif

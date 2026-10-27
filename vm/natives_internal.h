// lj — interface shared by the VM native implementation split.
//
// Each unit keeps its natives static and exposes only the few that another unit
// (or openLibs) registers.  Natives read their arguments before writing results,
// because `ret` may overlap `args`.  They return at most NRET values.

#pragma once

#include "gc.h"
#include "natives.h"
#include "platform.h"
#include "value.h"

#define NAT(name) static int name(Value *args, int nargs, Value *ret)
#define NAT_PUB(name) int name(Value *args, int nargs, Value *ret)
#define ARG(i) ((i) < nargs ? args[i] : NIL)
#define RET(i, v) ret[i] = (v)

// A Native is a bare OBJ_HEADER plus its function pointer.
static inline Native *newNative(NativeFn fn) {
    Native *native = gcAlloc(sizeof(Native), O_NAT);
    native->fn = fn;
    native->flags = 0;
    return native;
}

// load.c
NAT_PUB(nativeLoad);
NAT_PUB(nativeLoadBc);

// ffi_natives.c
NAT_PUB(nativeFfiLib);
NAT_PUB(nativeFfiCopy);
NAT_PUB(nativeFfiFill);
NAT_PUB(nativeFfiFn);
NAT_PUB(nativeFfiStruct);
NAT_PUB(nativeFfiGc);
NAT_PUB(nativeFfiSizeof);
NAT_PUB(nativeFfiString);
NAT_PUB(nativeFfiAddr);
NAT_PUB(nativeNewCdata);

// Compat-only VM introspection for the Lua front-end (LJ_FFI_COMPAT).
#if LJ_FFI_COMPAT
NAT_PUB(nativeFfiCTypeof);
NAT_PUB(nativeFfiCTypeInfo);
NAT_PUB(nativeFfiFieldOffset);
#endif

// jit_natives.c
NAT_PUB(nativeJitOn);
NAT_PUB(nativeJitOff);
NAT_PUB(nativeJitRt);
NAT_PUB(nativeJitBind);
NAT_PUB(nativeJitIndex);

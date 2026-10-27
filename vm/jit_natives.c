// lj — the jit natives: on/off, the helper address table, and ffi.jitbind.

#include <string.h>

#include "cdata.h"
#include "error.h"
#include "interp.h"
#include "jitruntime.h"
#include "meta.h"
#include "natives.h"
#include "natives_internal.h"
#include "platform.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

#if !LJ_HAS_JIT
#error "vm/jit_natives.c is only for JIT-enabled builds"
#endif

static int nativeJitActive(Value *args, int nargs, Value *ret);

// ffi.jitbind(fn, fallback): marks a struct cdata as a JIT-compiled function and
// stores the interpreted closure it falls back to.  The first cdata bound
// registers its struct type.
NAT_PUB(nativeJitBind) {
    if (!isKind(ARG(0), O_CD)) fail("ffi.jitbind expects a struct cdata");
    CData *cdata = asObj(ARG(0));
    if (cdata->ct->ct != CT_STRUCT || cdata->ct->size < sizeof(Jit))
        fail("ffi.jitbind expects the jit function struct (code, fallback, consts, calls, bails)");
    if (!isKind(ARG(1), O_CLO)) fail("ffi.jitbind expects a closure as the fallback");
    if (!jitType) jitType = cdata->ct;
    else if (cdata->ct != jitType)
        fail("ffi.jitbind: a different struct type is already registered as the jit type");
    ((Jit *)cdata->data)->fallback = ARG(1);
    RET(0, ARG(0));
    return 1;
}

// Addresses the JIT bakes into generated code, in registration order.
typedef struct { const char *name; void *address; } PtrEntry;

// Defined in vm/jitcall.c, next to the machine-code entry points.  Declared
// here rather than in a shared header: only the address table needs them.
extern const size_t jitStackLimit;
void jitRtStackOverflow(void);
void jitRtEnterFrame(long cost);
uint64_t jitRtLeaveFrame(uint64_t ret, long cost);
int jitRtRegionCaptured(Value *regs, long nregs, const uint8_t *mask);
void jitRtRegionRefresh(Value *regs, long nregs, Value *slot0, const uint8_t *mask);
int jitRtResume(void *cl, Value *regs, long nregs, long pc, Value *va, long nva,
                long top, Upval *open, Value *ret, long nres);

// Sanitizer builds register every compiled frame's Value slots as explicit GC
// roots (vm/closure.c): the conservative C-stack scan can miss a Value held
// only in a register under a sanitizer stack layout.  Release keeps the two
// helper calls out of the prologue/epilogue entirely.
#if defined(__SANITIZE_ADDRESS__)
# define LJ_JIT_ROOT_FRAMES 1
#elif defined(__has_feature)
# if __has_feature(address_sanitizer)
#  define LJ_JIT_ROOT_FRAMES 1
# endif
#endif

static const PtrEntry JIT_RT[] = {
#ifdef LJ_JIT_ROOT_FRAMES
    { "frameenter", (void *)jitFrameEnter },
    { "frameleave", (void *)jitFrameLeave },
#endif
    { "stacktop", (void *)&stackTop },
    { "stacklimit", (void *)&jitStackLimit },
    { "overflow", (void *)jitRtStackOverflow },
    { "enter", (void *)jitRtEnterFrame },
    { "leave", (void *)jitRtLeaveFrame },
    { "captured", (void *)jitRtRegionCaptured },
    { "refresh", (void *)jitRtRegionRefresh },
    { "resume", (void *)jitRtResume },
    { "gettab", (void *)jitRtGettab },
    { "settab", (void *)jitRtSettab },
    { "newtab", (void *)jitRtNewtab },
    { "concat", (void *)jitRtConcat },
    { "len", (void *)jitRtLen },
    { "pow", (void *)jitRtPow },
    { "globals", (void *)jitRtGlobals },
    // The interned metamethod names: generated code looks up __index itself.
    { "mmname", (void *)mmName },
    // A live flag, not a copy: generated code's direct self-call checks it.
    { "profenabled", (void *)&profEnabled },
    { "str", (void *)newStr },
    { "call", (void *)jitRtCall },
    { "vararg", (void *)jitRtVararg },
    { "vpack", (void *)jitRtVarargPack },
    { "setlist", (void *)jitRtSetlist },
    { "setlistk", (void *)jitRtSetlistK },
    { "newrec", (void *)jitRtNewrec },
    { "closure", (void *)jitRtClosure },
    { "close", (void *)jitRtClose },
    { "ptrbox", (void *)jitRtPtrbox },
    { "strbox", (void *)jitRtStrbox },
    { "boxi64", (void *)jitRtBoxI64 },
    { "boxu64", (void *)jitRtBoxU64 },
    { "ptrboxof", (void *)jitRtPtrBoxOf },
};

static void registerPtrs(Table *table, const PtrEntry *entries, size_t count) {
    for (size_t i = 0; i < count; i++)
        tabSet(table, str(entries[i].name), newPtrCdata(entries[i].address));
}

// jit.rt(): the VM helper addresses generated code calls, baked into the machine
// code it emits.
NAT_PUB(nativeJitRt) {
    (void)args; (void)nargs;
    Table *rt = newTable();
    registerPtrs(rt, JIT_RT, sizeof JIT_RT / sizeof *JIT_RT);
    RET(0, obj(rt));
    return 1;
}

// gc_mark.c roots an object by raw address (the pin lives with the collector
// because the mark walk owns it).  Declared here rather than in gc.h so the
// pin stays a jit-internal concern.
bool gcPinAt(void *addr);

// jit._pinAt(addr): pins the FFun at a raw address for the process lifetime.
// An upvalue-resolved CALL plan bakes the FFun's address and boxed Value into
// machine code, and the collector traces neither (a Jit marks only its
// fallback), so the object needs a root here.  The argument is reflection's
// pointer cdata; a missing, non-pointer, null or foreign address returns false
// instead of crashing, and the compile simply bakes without a root.
NAT(nativeJitPinAt) {
    Value v = ARG(0);
    if (!isKind(v, O_CD)) { RET(0, FALSE); return 1; }
    CData *cdata = asObj(v);
    if (cdata->ct->ct != CT_PTR) { RET(0, FALSE); return 1; }
    void *addr;
    memcpy(&addr, cdata->data, sizeof addr);
    RET(0, boo(gcPinAt(addr)));
    return 1;
}

// jit.missing: __index of the jit table, which the bundle fills in on demand.
NAT_PUB(nativeJitIndex) {
    // _pinAt is not part of the Lua bundle: it exists so reflection can root
    // the FFuns it resolves through upvalues.  Serving it here keeps the
    // native table's registration (libs.c) unchanged.
    if (isKind(ARG(1), O_STR) && !strcmp(((Str *)asObj(ARG(1)))->data, "_active")) {
        RET(0, obj(newNative(nativeJitActive)));
        return 1;
    }
    if (isKind(ARG(1), O_STR) && !strcmp(((Str *)asObj(ARG(1)))->data, "_pinAt")) {
        RET(0, obj(newNative(nativeJitPinAt)));
        return 1;
    }
    loadJitBundle();
    Value jitLib = tabGet(asObj(globals), str("jit"));
    RET(0, isKind(jitLib, O_TAB) ? tabGet(asObj(jitLib), ARG(1)) : NIL);
    return 1;
}

NAT(nativeJitActive) { (void)args; (void)nargs; RET(0, boo(jitOn())); return 1; }

NAT_PUB(nativeJitOn) { (void)args; (void)nargs; (void)ret; jitSetEnabled(1); return 0; }
NAT_PUB(nativeJitOff) {
    (void)ret;
    if (nargs > 0 && isKind(ARG(0), O_CLO)) {
        // Blacklists one function: the compiled code and the hot counter are
        // shared by every closure of its proto.
        Proto *proto = ((Closure *)asObj(ARG(0)))->proto;
        proto->jit = FALSE;
        proto->region = FALSE;
        proto->region2 = FALSE;
        return 0;
    }
    jitSetEnabled(0);
    return 0;
}

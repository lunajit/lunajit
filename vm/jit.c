// lj — the T2 method JIT: the normative contract between vm/jit.c (C) and
// src/jit/*.lua (templates and the x86-64 assembler).  PLAN.md "T2 JIT" and
// "Phase 6" bind both halves; this block is the interface they are written
// against and every statement in it is normative.  Nothing outside the JIT may
// depend on it: with vm.jit false the tier-1 RBO path is unchanged.
//
// 1. Capability and invocation
// ---------------------------
// LJ_JIT is 1 only on x86-64 SysV (Linux, macOS) and 0 elsewhere; main.c
// clamps LJ_TIER to 1 when it is 0.  vm.jit is true iff LJ_JIT and the runtime
// tier is 2 (LJ_TIER, default 2).  The opt image (opt.ljbc = src/opt +
// src/jit) reads vm.jit once: when it is true it requires src/jit and installs
// the hook with vm.onjit(handler); when false the JIT modules are never loaded
// and vm.mcode/vm.enter do not exist.
//
// The compilation unit is a closure with an installed Rbo.  The second hot
// counter is Proto.hot: tier 1 re-arms it to LJ_HOT2 (default 2000) after a
// successful install when the tier is 2, and from then on every RBO back-edge
// (LOOP, FORL, ITERL while the frame runs RBO code) counts it down.  That
// countdown is the only cost tier 2 adds to an interpreted RBO loop: one
// decrement and one not-taken branch per back-edge, and the latch is ordered
// so the in-RBO case is the predicted first case (the PF_NOOPT and no-Rbo
// tests move into the cold paths), which leaves the per-iteration instruction
// count at the phase-5 level.  When the counter reaches 0 the latch calls
// tierUp(p, pc) with p->rbo installed; tierUp then, if LJ_JIT and the tier is
// 2 and the Rbo has neither mcode nor nojit, calls handler(fn) once, inside
// the same protected-call discipline as the tier-1 hook: setjmp around
// callBound, G.tierBusy = 1, and G.top/G.frame/G.nframes/G.callDepth/scratch
// restored afterwards, G.feedback cleared.  handler(fn) receives the closure,
// reads the Rbo with vm.rbo(fn), emits code and calls vm.mcode.  It may call
// vm.log(s) to set the reason of a decline.  Afterwards:
//   rbo->mcode != NULL           -> "jit ok <chunk>:<line>"
//   the hook raised              -> "jit fail <chunk>:<line> error"
//   the hook returned, no mcode  -> "jit fail <chunk>:<line> <vm.log reason>",
//                                   defaulting to "no mcode"
// and in every case Proto.hot = 1<<30 so the counter never fires again for
// this Rbo; a failure also sets rbo->nojit = 1 (the PF_NOOPT analogue: this Rbo
// is never retried and its frames keep running RBO code in the interpreter).
// vm.onjit stores the handler as a GC root, and a nested tierUp (G.tierBusy)
// never re-enters it.  <chunk>:<line> are Proto.name and Proto.lines[at] of
// the triggering pc, the fields "rbo ok" uses, and lines are printed only under
// LJ_JITLOG.  A new Rbo (installed after 32 deopts retired the old one) starts
// with mcode = mosr = NULL, nojit = 0 and gets its own attempt.
//
// 2. vm.rbo(fn) — the input IR
// ----------------------------
// The phase-5 shape, unchanged (src/ops.lua owns the encoding):
//   code  u32[] 1-based; the RBO words, wide payload words included
//   map   u32[] 1-based; map[i] is the baseline pc whose pre-state equals word
//         i's pre-state; bit 31 marks a phase-7 inline entry
//   hint  u32[] 1-based; the Rbo's own IC array, zeroed at install
//   xk    array 1-based; Lua index i == 0-based XK index i (XK[0] is nil, and
//         the C array r13 points at has nxk entries)
//   osr   u32[] 1-based, flat {baselineBodyPc, rboEntryPc, ...} pairs
//   framesize, deopts, prev (bool)
// The JIT also reads vm.proto(fn) (numparams, isvararg, framesize, nupvals,
// uvdesc, nested, lines, cols, name) and vm.k(fn) (K[1..nk] as Lua values).
// Values are never embedded in machine code: every K/XK operand is loaded from
// Proto.k / Rbo.xk at run time.  Both are GC roots; a Value immediate in code
// would be an unmarked pointer.
//
// 3. vm.layout — struct offsets and constants
// -------------------------------------------
// A flat name -> number table built from offsetof/sizeof and integer
// constants.  Units: every offset and size is in BYTES (Value.size is 8;
// LJ_STACK and LJ_MAXFRAMES are counts).  No Lua module may hard-code a layout
// number.  Keys:
//   Value.size Value.shift Value.qnan Value.sign Value.objtag Value.payl
//   Value.nil Value.false Value.true
//   O_FREE O_STR O_TAB O_CLO O_NAT O_PRO O_UPV O_FFN O_CT O_CD O_CDV
//   TB_SEALED TB_FROZEN PF_NOOPT LJ_STACK LJ_MAXFRAMES
//   A_ADD A_SUB A_MUL A_DIV A_IDIV A_MOD A_POW
//   CMP_LT CMP_GE CMP_LE CMP_GT CMP_EQ CMP_NE
//   BIT_BAND BIT_BOR BIT_BXOR BIT_SHL BIT_SHR BIT_SAR
//   GCHead.kind GCHead.mark GCHead.flags GCHead.aux GCHead.size
//   Str.len Str.hash Str.data Str.size
//   Table.tflags Table.mmabsent Table.asize Table.acap Table.hmask
//   Table.hcount Table.arr Table.node Table.meta Table.mmindex Table.size
//   Node.key Node.val Node.size
//   Closure.p Closure.uv Closure.size        (uv[i] at Closure.uv + 8*i)
//   Proto.numparams Proto.isvararg Proto.framesize Proto.pflags Proto.nupvals
//   Proto.uvdesc Proto.k Proto.code Proto.hint Proto.lines Proto.cols
//   Proto.name Proto.nk Proto.ncode Proto.hot Proto.rbo Proto.size
//   Rbo.code Rbo.map Rbo.hint Rbo.ncode Rbo.xk Rbo.nxk Rbo.osr Rbo.nosr
//   Rbo.framesize Rbo.deopts Rbo.mcode Rbo.mosr Rbo.nojit Rbo.size
//   Frame.cl Frame.pc Frame.base Frame.func Frame.nres Frame.inrbo
//   Frame.framesize Frame.rbo Frame.size
//   Upval.v Upval.closed Upval.next Upval.size
//   Native.fn Native.size
//   FFun.ret FFun.nargs FFun.fn FFun.args FFun.size
//   CData.ct CData.fin CData.data CData.size CDataRef.ct CDataRef.ptr
//   CType.ct CType.size
//   G.stack G.stackend G.top G.frames G.nframes G.frame G.globals G.nextFn
//   G.intrFns
// X.size is sizeof(X); for a flexible-array object it is the header size, the
// offset of the flexible member.  GCHead.* are the offsets inside every object
// (OBJ_HEADER sits at offset 0).  G.stack is the byte offset of stack[0] from
// &G and G.stackend the offset of its one-past-end (offsetof(GState, stack) +
// LJ_STACK * 8), so the overflow test is `lea rax,[r12+G.stackend]; cmp rbx,
// rax`.  Offsets may exceed 2^31 (G.frames is ~8 MiB in): emit them as disp32
// or imm64.  The mark epoch is not a GState field; it is the data address
// rt.epoch (section 4).
//
// 4. vm.rt — helper addresses and C signatures
// --------------------------------------------
// A flat name -> address table.  Every value is the ABSOLUTE virtual address
// of the C symbol as a Lua number (exact: user-space addresses are < 2^53), so
// a template emits `mov rax, imm64; call rax`.  Data addresses are listed too;
// the type below is what the address has.  Calls use the SysV C ABI: integer
// and pointer arguments in rdi, rsi, rdx, rcx, r8, r9, doubles in xmm0/xmm1; a
// Value (uint64_t) is integer-class; uint64_t and pointer results come back in
// rax, a C int in eax, a double in xmm0.
//   arith    Value arithSlow(Proto *p, uint32_t i, int kind, Value x, Value y)
//            kind = A_*; the ADDVV..POWVV/UNM slow path: coercion, __add and
//            friends, errors.  i is the RBO pc (hint slot and line info).
//   bit      Value bitSlow(Proto *p, uint32_t i, int op, Value x, Value y)
//            op = BIT_*; the int64 conversion of numbers and integer cdata.
//   cmp      int cmpSlow(int op, Value x, Value y)
//            op = CMP_*; 1 when the comparison holds, else 0; raises on
//            incomparable values.
//   concat   Value concatRange(Proto *p, uint32_t hint, Value *base,
//                              uint32_t b, uint32_t c)
//            R[b]..R[c] in one allocation; base is the frame's register base.
//   len      Value lenValue(Value x)                  #x with __len
//   getIndex Value getIndex(Value t, Value k)         TGETV/SELF semantics
//   setIndex void setIndex(Value t, Value k, Value v) TSETV semantics
//            These two include the tableIndex/newindex metamethod paths; there
//            are no separate rt entries for those.
//   getStr   Value getStrHintSlow(Proto *p, uint32_t *hint, uint32_t i,
//                                 Value t, Value key)
//   setStr   void setStrHintSlow(Proto *p, uint32_t *hint, uint32_t i,
//                                Value t, Value key, Value v)
//            The string-key IC miss path of TGETS/TSETS/GGET/GSET/SELF/
//            TGETH/TSETH; hint is the frame's hint array (Proto.hint or
//            Rbo.hint) and i the pc index; it revalidates and updates the slot.
//   setList  void tabSetList(Table *t, uint32_t start, const Value *src,
//                            int n, int stride)        SETLIST with b != 0
//   checkTab Table *checkTab(Value v, const char *what)  raises if not a table
//   newTab   Table *newTablePrealloc(uint32_t arrayHint, uint32_t hashHint)
//   fnew     void ljRtFnew(GState *g, Value *base, uint32_t a, Proto *np)
//            FNEW: allocates the closure, captures its upvalues from base, and
//            stores obj(closure) in base[a]; may raise (SAVEPC first).
//   barrier  void gcBarrier(GCHead *parent, Value child)
//            The write barrier; call it only when parent->mark equals the
//            current epoch, then perform the store.
//   closeUp  void closeUpvals(Value *level)          UCLO, JMP with a != 0
//   toNum    double toNum(Value v, const char *what)  FORI bounds; may raise
//   mod      double modDouble(double x, double y)     Lua's % (FMOD, FMODK)
//   pow      double pow(double x, double y)           libm pow (FPOW)
//   typeName Value *ljObjTypeName      [O_FREE..O_CDV], indexed by kind
//   typeStrs Value *ljTypeStrs         [nil, number, boolean]
//            the two tables type() reads; INTR id 7 is two loads and a test.
//   intr     int ljRboIntrinsic(int id, Value *args, int nargs, Value *ret)
//            INTR ids 0, 8, 9 (string.byte, string.sub, select): returns 1 with
//            the result in *ret, or -1 when the precondition fails, in which
//            case the template exits and the interpreter re-runs INTR (which
//            deopts).  Ids 1..7 are pure SSE and templates inline them.
//   call     int ljRtCall(GState *g, Value *base, int a, int b, int c)
//            Full CALL semantics for base[a] when the callee is not a compiled
//            closure: natives, FFun, interpreted closures, __call, varargs and
//            b = 0 all land here.  Results at base[a]; returns n >= 0; applies
//            c's result convention and G.top exactly like the interpreter's
//            CALL.
//   callPrep void *ljRtCallPrep(GState *g, Value *base, int a, int b, int c)
//            The compiled-callee fast path.  If base[a] is a closure whose
//            Proto.rbo->mcode is non-NULL it pushes that frame with pushFrame
//            semantics (vararg layout, nil fill, stack checks and their
//            "stack overflow" raise), sets Frame.pc = rbo->code and G.top =
//            base[a+1] + rbo->framesize, and returns rbo->mcode.  Otherwise it
//            pushes nothing and returns NULL.
//   callPost int ljRtCallPost(GState *g, Value *base, int a, int c, int status)
//            Completes a call whose callee returned `status` (the callee's
//            eax).  On -1 it resumes that frame in the interpreter to
//            completion, which pops it; otherwise it pops the callee Frame
//            itself.  Either way it then applies c's result convention to
//            base[a..], sets G.top and returns n.  base is the caller's
//            register base.
//   resume   int ljRtResumeTop(GState *g)
//            Interprets the top frame (G.frame, at Frame.pc) to completion and
//            returns its result count with the results at that frame's
//            Frame.func.  callPost uses it; it is not a deopt.
//   epoch    uint8_t *gcEpoch  (data)
//            the current mark epoch; the barrier test is
//            `cmp byte [obj+GCHead.mark], [*epoch]`.
//
// tierUp and rboDeopt are deliberately absent.  Machine code never tiers up
// (the interpreter does, inside pushFrame, reached through ljRtCall) and never
// deopts: a failed guard exits, the interpreter re-runs the guard at the same
// RBO pc and rboDeopt takes over, so there is exactly one deopt mechanism.
// Error raising needs no separate entry: every helper above raises through
// throwValue/fail, and SAVEPC is a store, not a call.
//
// 5. Native ABI of machine code
// -----------------------------
// A compiled body is a SysV function that also obeys these rules.
//   Pinned on entry (set by the entry stub, or by a caller's CALL template):
//     rbx = base, the Value* of this frame's registers (R[r] == base[r])
//     r12 = &G
//     r13 = Frame->rbo->xk
//     r14 = Frame* of this frame (== G.frame)
//     r15 = Value.objtag (SIGN|QNAN = 0xFFFC000000000000)
//   Callee-saved: rbx, rbp, r12, r13, r14, r15 and xmm6..xmm15.  A body saves
//   and restores the ones it uses, so both a C caller (through the stub) and a
//   compiled caller see them preserved.  rbp is never used by a body.  rax,
//   rcx, rdx, rsi, rdi, r8..r11 and xmm0..xmm5 are scratch, clobbered by every
//   helper.
//   Stack: rsp is 16-byte aligned at every call inside a body (it is 8 mod 16
//   at body entry, as after any call); the prologue and epilogue keep it so.
//   After a call to another compiled body, rbx/r13/r14 hold that callee's
//   entry values (its own epilogue restored them), so the caller reloads its
//   own from its stack frame.
//   Write-through: a register value always lives in base[r].  An XMM cache is
//   an additional copy of base[r] and every write stores both.  XMM caches
//   hold NUMBERS ONLY, never an object or a pointer, so the collector never
//   needs to see them.  A callee preserves xmm6..xmm15, but it (or a helper)
//   may overwrite the *slots* a cache mirrors: after any call, reload every
//   cached register whose index is at or above the call's result register a,
//   and the helper's own destination, from base[] before using it.
//   SAVEPC: before any helper call that can raise, and before an exit, store
//   the address of the current RBO word in Frame.pc:
//     mov rax, <rbo->code>; add rax, 4*rpc; mov [r14+Frame.pc], rax
//   rbo->code is not pinned; a body keeps it in its stack frame.  The stored
//   value is "the instruction to (re)execute", the interpreter's own SAVEPC
//   and `pc = f->pc` resume convention.
//   Return protocol, eax:
//     eax >= 0  the frame returned eax results, already written to
//               Frame.func[0..eax-1] (== base[-1] for a non-vararg frame).  The
//               body has closed upvalues at or above base and touched no other
//               frame state; the caller applies the Frame's nres.
//     eax = -1  exit: Frame.pc names the RBO word to resume at; the frame is
//               still live and is the top frame.  Any other negative value is
//               a bug.
//   A body never changes G.nframes, G.frame or G.top except through
//   ljRtCall/callPrep/callPost.  It never returns while a callee frame is
//   live: a CALL template that sees eax = -1 hands it to callPost, never
//   propagates it.
//   Calls between compiled functions: callPrep returns the callee's mcode,
//   the template sets rbx = the new Frame's base, r13 = its Rbo.xk, r14 = the
//   new Frame and executes `call mcode`; eax < 0 is then completed by
//   callPost, which resumes the frame through ljRtResumeTop.  Everything else
//   calls ljRtCall.
//
// 6. vm.enter and vm.mcode — executable memory
// --------------------------------------------
// vm.enter(addr) registers the JIT-emitted entry stub once, before the first
// vm.mcode.  The stub is a C-ABI function
//     int enter(GState *g, Value *base, void *addr)
// that sets the five pinned registers from g, base and addr (r14 = g->frame,
// r13 = g->frame->rbo->xk, r15 = objtag) and calls addr, returning its eax.  C
// enters machine code only through it; a compiled caller does the same setup
// inline instead.  Calling vm.enter again replaces the stub.  vm.mcode
// requires a registered stub and returns false, "no entry stub" otherwise.
//
// vm.mcode(fn, bytes, osrOffsets) -> true | false, err
//   fn          a closure with a currently installed Rbo (vm.rbo(fn) ~= nil)
//   bytes       a Lua string of position-independent machine code, 1..1 MiB
//   osrOffsets  an array with exactly rbo->nosr elements; element i is the
//               0-based byte offset of the machine entry for osr pair i, or
//               nil/false for "no machine entry" (mosr[i] = NULL: that loop
//               keeps running in the interpreter).  Offsets are < #bytes.
// On success it copies bytes into executable memory, sets rbo->mcode and
// rbo->mosr[], and returns true; the current frame is not switched (the next
// function entry, or the next back-edge whose RBO target has a mosr entry,
// enters the code).  On any failure it returns false, err and leaves the Rbo
// untouched.
// Executable memory: 1 MiB mmap chunks, PROT_READ|PROT_WRITE, allocated on
// demand.  Each function starts on a 4 KiB boundary inside the current chunk
// and the pages it occupies are mprotect'ed PROT_READ|PROT_EXEC right after the
// copy, so code is never writable and executable at once and the rest of the
// chunk stays writable for the next function.  Memory is never freed or
// reused.  When the total mapped reaches 64 MiB, vm.mcode returns false,
// "jit code limit" and the JIT stops compiling (every later Rbo gets nojit on
// its first attempt).  mmap and mprotect failures are reported the same way.
//
// 7. Dispatch, exits, calls, errors, GC
// -------------------------------------
// The interpreter enters machine code at exactly two places:
//  * function entry: when a frame is pushed for a proto whose current Rbo has
//    mcode, at rbo->mcode with base = Frame.base, before the first instruction
//    is fetched.  The registers are exactly what an interpreted RBO entry
//    would see.  The decision is made where a tiered frame is pushed
//    (pushFrameTier), so tier-0 calls pay nothing for it.
//  * back-edge: at a taken LOOP/FORL/ITERL, when the taken target's RBO pc
//    equals osr[2i+1] for some i with mosr[i] != NULL, at mosr[i].  Two
//    latches reach this: the OSR path from baseline (a frame that deopted and
//    re-enters its loop) and the cold branch where Proto.hot just reached 0
//    and the hook installed the code.  An interpreted RBO loop's own back-edge
//    does not search for machine entries; it only counts Proto.hot down, so a
//    frame that started interpreting RBO before the compile keeps doing so
//    until it returns (its next call enters at function entry).  A preheader
//    reloads the XMM cache from the stack, so OSR needs no register copy.
// After an entry returns, eax >= 0 finishes the frame exactly as finishFrame
// does (pad to Frame.nres, results at Frame.func, set G.top, pop the frame);
// eax = -1 continues the interpreter's dispatch loop at Frame.pc in the same
// frame.
// Exits (eax = -1) happen only at a failed guard (GNUM, GNUM2, GSTR, GTAB,
// GNOMT, GVAL, GFUN, GCT, CALLL's closure check, INTR's identity check) and at
// the three ops that need the interpreter: CALLT, VARGT and SETLIST with b = 0.
// Nothing else exits: every other failure (a non-table in TGETV, a non-closure
// callee, a native, an intrinsic precondition) calls the matching helper, which
// either completes the op or raises.  Because a guard exit resumes at the same
// RBO pc, the interpreter's own guard handler performs the deopt through map;
// machine code never reads map.
// Lua errors and longjmp: machine code holds no state of its own.  Frames, the
// value stack and G.top are the interpreter's, every live Value is in the Lua
// stack (write-through), and a raise unwinds the C stack through machine code
// without unwind tables and without any JIT bookkeeping; the interpreter's
// protected call restores nframes/frame/top, closes upvalues and continues.
// GC: no Value is cached only in a GPR across a helper call, and every live
// Value is in the Lua stack or reachable from a root, so the precise stack scan
// plus Proto.k/Rbo.xk marking is complete.  A template that stores a Value into
// an object or an array slot keeps the barrier rule: `cmp byte
// [obj+GCHead.mark], [*epoch]; jne 1f; call barrier` before the store.
//
// Implementation status: the exec-memory allocator, the layout/rt tables, the
// natives and the call helpers land in the next turn.  Until then vm.jit stays
// false, vm.layout and vm.rt stay empty, and no Rbo can have mcode.

#include "lj.h"

#if LJ_JIT

// The entry stub emitted by the JIT and registered with vm.enter (section 6).
typedef int (*JitStub)(GState *g, Value *base, void *addr);
static JitStub jitStub;

int ljRtEnter(void *addr, Value *base) {
    if (!jitStub) return -1;  // unreachable: no mcode exists without a stub
    return jitStub(&G, base, addr);
}

void ljJitInit(Value vm) {
    // The backend publishes vm.jit, vm.layout, vm.rt, vm.onjit, vm.enter and
    // vm.mcode here (section 1).  Until it does, the surface stays absent and
    // vm.jit keeps the FALSE lib.c installs.
    (void)vm;
}

#else  // !LJ_JIT

int ljRtEnter(void *addr, Value *base) {
    (void)addr;
    (void)base;
    return -1;  // unreachable: no mcode exists without a backend
}

void ljJitInit(Value vm) { (void)vm; }

#endif

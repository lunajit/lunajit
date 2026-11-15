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
// successful install, and every RBO back-edge (LOOP, FORL, ITERL while the
// frame runs RBO code) counts it down.  PF_NOLATCH is the phase-6 pflags bit
// that says "a back-edge here has nothing to do": it is set when the Rbo is
// installed below tier 2 and by the tier-2 attempt itself (compiled, declined
// or errored), so a back-edge in an ordinary RBO loop is one flag test and the
// countdown only ever runs at tier 2 - the latch is two instructions cheaper
// than phase 5 at tier 1 and unchanged at tier 0.  When the counter reaches 0
// the latch calls tierUp(p, pc) with p->rbo installed; tierUp then, if LJ_JIT,
// the tier is 2, the Rbo has neither mcode nor nojit and no hook is already
// running (G.tierBusy), calls handler(fn) once, inside the same protected-call
// discipline as the tier-1 hook: setjmp around callBound, G.tierBusy = 1, and
// G.top/G.frame/G.nframes/G.callDepth/scratch restored afterwards,
// G.feedback cleared.  handler(fn) receives the closure, reads the Rbo with
// vm.rbo(fn), emits code and calls vm.mcode.  It may call vm.log(s) to set the
// reason of a decline.  Afterwards:
//   rbo->mcode != NULL           -> "jit ok <chunk>:<line>"
//   the hook raised              -> "jit fail <chunk>:<line> error"
//   the hook returned, no mcode  -> "jit fail <chunk>:<line> <vm.log reason>",
//                                   defaulting to "no mcode"
// and in every case Proto.hot = 1<<30 so the counter never fires again for
// this Rbo and PF_NOLATCH is set, which is what makes "Rbo.mcode != 0" mean
// "the tier-2 attempt is over, counter and flag work included": a template may
// rely on that implication, or test PF_NOLATCH (published in vm.layout) when
// it wants the bit itself.  A failure also sets rbo->nojit = 1 (the PF_NOOPT
// analogue: this Rbo is never retried and its frames keep running RBO code in
// the interpreter).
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
//   TB_SEALED TB_FROZEN PF_NOOPT PF_NOLATCH LJ_STACK LJ_MAXFRAMES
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
//   G.ipairsAux G.intrFns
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
//            op = BIT_*; coerces operands (numbers, integer cdata) and raises.
//            bitResult is published too, for templates that compute the int64
//            result inline and only need it boxed.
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
//   setList  void ljRtSetList(GState *g, Value *base, uint32_t a, uint32_t c,
//                            int n)
//            SETLIST for n values: checkTab(base[a]) then tabSetList(t, K[c],
//            base+a+1, n, 1).  b = 0 (count from G.top) is the template's
//            business: read G.top before calling.
//   checkTab Table *checkTab(Value v, const char *what)  raises if not a table
//   newTab   Table *newTablePrealloc(uint32_t arrayHint, uint32_t hashHint)
//   fnew     void ljRtFnew(GState *g, Value *base, uint32_t a, Proto *np)
//            FNEW: allocates the closure, captures its upvalues from base, and
//            stores obj(closure) in base[a]; may raise (SAVEPC first).
//   barrier  void gcBarrier(GCHead *parent, Value child)
//            The write barrier; call it only when parent->mark equals the
//            current epoch, then perform the store.
//   closeUp  void closeUpvals(Value *level)          UCLO, JMP with a != 0
//   fori     int ljRtFori(Value *base, uint32_t a)
//            FORI: toNum-coerces R[a..a+2] in place, stores R[a+3] when the
//            loop runs and returns 1, or 0 for an empty loop (jump to d).
//   unm      Value ljRtUnm(Value x)  the non-number half of UNM (coerce or
//            __unm); templates inline the isNumber sign flip.
//   varg     void ljRtVarg(GState *g, Value *base, uint32_t a, uint32_t b)
//            VARG: b = 0 copies all varargs and sets G.top = base+a+nva.
//   itern    int ljRtItern(GState *g, Value *base, uint32_t a)
//   iteri    int ljRtIteri(GState *g, Value *base, uint32_t a)
//            One ITERN/ITERI step: 0 = not the specialized shape, so the
//            template runs the generic ITERC path (copy R[a-3..a-1] to
//            R[a..a+2], call with 2 args, b-1 results, then R[a-1] = R[a]) and
//            no register was written; 1 = stepped and found a pair; 2 = the
//            iteration ended.  ITERI's getIndex may raise (SAVEPC first).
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
// Every body above lives in vm/rt.h and is compiled twice: interp.c gets it
// as file-local inlines (its own codegen is untouched, which the tier-0/1
// instruction counts depend on) and vm/rt.c publishes these entry points.
// A body leaves G.top in the interpreter's own convention; resume does not
// touch it, because an exit can follow a multret call whose live-water mark is
// the argument count of the CALLT it is about to run.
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
//   Callee-saved: rbx, rbp, r12, r13, r14, r15.  A body saves and restores the
//   ones it uses, so both a C caller (through the stub) and a compiled caller
//   see them preserved.  rbp is never used by a body.  rax, rcx, rdx, rsi,
//   rdi, r8..r11 and xmm0..xmm15 are scratch: every xmm register is
//   caller-saved in the SysV C ABI, so after any helper call a body reloads
//   every cache entry it will use.  Between compiled bodies our own convention
//   applies (a body preserves the xmm6..xmm15 it uses), so only entries at or
//   above a call's result register a need reloading; reloading all is always
//   safe.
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
//   Frames: a CALL template may push and pop the callee Frame itself, as
//   PLAN's compiled call does (prove closure -> Proto.rbo -> Rbo.mcode, check
//   the stack and frame limits, fill missing parameters, write Frame, call
//   mcode), or it may let ljRtCallCallPrep push it; either way G.nframes,
//   G.frame and G.top must end in the interpreter's convention, and anything
//   that is not a non-vararg closure with mcode goes to ljRtCall.  A callee
//   that exits (eax = -1) is handed to callPost, never propagated, so a body
//   never returns while a callee frame is live.  Because every nested
//   compiled call costs C stack, entering machine code must bound the nesting:
//   the per-function prologue exits to the interpreter once G.nframes reaches
//   4096, and the interpreter's own LJ_MAXFRAMES check then raises "stack
//   overflow" instead of the process overflowing its C stack.
//   Calls between compiled functions: callPrep returns the callee's mcode,
//   the template sets rbx = the new Frame's base, r13 = its Rbo.xk, r14 = the
//   new Frame and executes `call mcode`; eax < 0 is then completed by
//   callPost, which resumes the frame through ljRtResumeTop.  Everything else
//   calls ljRtCall.
//
// 6. vm.enter and vm.mcode — executable memory
// --------------------------------------------
// vm.enter(bytes) registers the entry stub once, before the first vm.mcode:
// bytes is a Lua string (1..4096) of position-independent code, copied into the
// exec allocator, sealed RX and remembered.  It returns true, or false and an
// error; a later call replaces the stub.  The stub is a C-ABI function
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
//    would see.  This happens inside pushFrame's tiered branch, which tier 0
//    never takes, so an interpreted call pays nothing for it; if the callee
//    returns at once, popJitReturn pops it, pads to its nres and leaves the
//    caller's Frame.pc past the call word.
//  * back-edge: at a taken LOOP/FORL/ITERL whose taken target is a loop body
//    start with a machine entry.  osr pairs are keyed by the baseline body
//    start, so the RBO case looks up map[target] and the baseline case the
//    target itself; mosr[i] belongs to pair i and must be the translation of
//    osr[2i+1] (the preheader) with every register in the stack and no cache,
//    because back-edges skip the preheader while a baseline OSR after a deopt
//    does not.  Two latches reach it: the OSR path from baseline and the cold
//    branch where Proto.hot reached 0 and the hook installed the code.  An
//    interpreted RBO loop's own back-edge does not search for entries; it only
//    counts Proto.hot down.
// After an entry returns, eax >= 0 finishes the frame exactly as finishFrame
// does (pad to Frame.nres, results at Frame.func, set G.top, pop the frame);
// eax = -1 continues the interpreter's dispatch loop at Frame.pc in the same
// frame.
// Exits (eax = -1) happen at a failed guard (GNUM, GNUM2, GSTR, GTAB, GNOMT,
// GVAL, GFUN, GCT, CALLL's closure check, INTR's identity check), at CAT or a
// BIT op whose operand needs a helper only the interpreter has, and at the ops
// that need the interpreter's own frame machinery: CALLT and VARGT (and
// SETLIST with b = 0 if a template does not read G.top itself).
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
// Implementation status: complete.  vm.layout, vm.rt, vm.onjit, vm.enter and
// vm.mcode are published by ljJitInit when the tier is 2; ljJitTierUp drives
// the hook; the interpreter enters machine code at function entry and at
// back-edges and turns eax into its own frame state (finishFrame for a return,
// Frame.pc for an exit).  Below tier 2 nothing of this exists and vm.jit is
// false.  This comment has to shrink to terse normative rules before the phase
// ends (vm/jit.c is budgeted at <= 200 lines).

#include "lj.h"

#if LJ_JIT

#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

// ---- executable memory (section 6) ---------------------------------------

#define JIT_CODE_CHUNK (1u << 20)
#define JIT_CODE_MAX   (64u << 20)

typedef int (*JitStub)(GState *g, Value *base, void *addr);
static JitStub jitStub;
static uint8_t *codeChunk;      // the current RW chunk, or NULL
static size_t codeUsed;         // page-aligned bytes taken from it
static size_t codeTotal;        // bytes mapped, all chunks

// The next page-aligned slot, or NULL at the cap.  Chunks are never freed.
static void *jitCode(size_t n) {
    size_t need = (n + 4095) & ~(size_t)4095;
    if (need > JIT_CODE_CHUNK) return NULL;
    if (!codeChunk || codeUsed + need > JIT_CODE_CHUNK) {
        if (codeTotal + JIT_CODE_CHUNK > JIT_CODE_MAX) return NULL;
        void *m = mmap(NULL, JIT_CODE_CHUNK, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (m == MAP_FAILED) return NULL;
        codeChunk = m;
        codeUsed = 0;
        codeTotal += JIT_CODE_CHUNK;
    }
    void *p = codeChunk + codeUsed;
    codeUsed += need;
    return p;
}

// Never writable and executable at once: copy, then seal the pages.
static bool jitSeal(void *p, size_t n) {
    return mprotect(p, (n + 4095) & ~(size_t)4095, PROT_READ | PROT_EXEC) == 0;
}

int ljRtEnter(void *addr, Value *base) {
    if (!jitStub) return -1;  // unreachable: no mcode without a stub
    return jitStub(&G, base, addr);
}

// ---- the natives (sections 1 and 6) --------------------------------------

static int jitBad(Value *ret, const char *msg) {
    RET(0, FALSE);
    RET(1, newStr(msg, (uint32_t)strlen(msg)));
    return 2;
}

NAT(nativeVmOnjit) {
    (void)ret;
    G.jitHook = ARG(0);
    return 0;
}

NAT(nativeVmEnter) {
    if (!isKind(ARG(0), O_STR)) return jitBad(ret, "vm.enter expects a byte string");
    Str *s = (Str *)asObj(ARG(0));
    if (s->len == 0 || s->len > 4096) return jitBad(ret, "vm.enter code size");
    void *mem = jitCode(s->len);
    if (!mem) return jitBad(ret, "jit code limit");
    memcpy(mem, s->data, s->len);
    if (!jitSeal(mem, s->len)) return jitBad(ret, "jit mprotect");
    jitStub = (JitStub)mem;
    RET(0, TRUE);
    return 1;
}

NAT(nativeVmMcode) {
    void **mosr = NULL;
    if (!jitStub) return jitBad(ret, "no entry stub");
    if (!isKind(ARG(0), O_CLO)) return jitBad(ret, "vm.mcode expects a function");
    Rbo *r = ((Closure *)asObj(ARG(0)))->p->rbo;
    if (!r) return jitBad(ret, "vm.mcode: no installed RBO");
    if (r->mcode) return jitBad(ret, "vm.mcode: already compiled");
    if (!isKind(ARG(1), O_STR)) return jitBad(ret, "vm.mcode expects a byte string");
    Str *code = (Str *)asObj(ARG(1));
    if (code->len == 0 || code->len > JIT_CODE_CHUNK) return jitBad(ret, "vm.mcode code size");
    Table *ot = NULL;
    if (r->nosr) {
        if (!isKind(ARG(2), O_TAB)) return jitBad(ret, "vm.mcode osrOffsets must be an array");
        ot = (Table *)asObj(ARG(2));
        if (tabLen(ot) != (double)r->nosr) return jitBad(ret, "vm.mcode osrOffsets length");
        mosr = calloc(r->nosr, sizeof *mosr);
        if (!mosr) return jitBad(ret, "out of memory");
    }
    void *mem = jitCode(code->len);
    if (!mem) {
        free(mosr);
        return jitBad(ret, "jit code limit");
    }
    memcpy(mem, code->data, code->len);
    if (!jitSeal(mem, code->len)) {
        free(mosr);
        return jitBad(ret, "jit mprotect");
    }
    for (uint32_t i = 0; mosr && i < r->nosr; i++) {
        Value ov = tabGet(ot, num(i + 1));
        if (isNil(ov) || ov == FALSE) continue;  // this loop stays interpreted
        double d = isNum(ov) ? asNum(ov) : -1.0;
        if (!(d >= 0.0 && d < (double)code->len) || (double)(uint32_t)d != d) {
            free(mosr);
            return jitBad(ret, "vm.mcode osrOffsets entry");
        }
        mosr[i] = (uint8_t *)mem + (uint32_t)d;
    }
    r->mosr = mosr;
    r->mcode = mem;
    RET(0, TRUE);
    return 1;
}

// ---- vm.layout (section 3) -----------------------------------------------

#define LOF(ty, f) tabSet(t, str(#ty "." #f), num((double)offsetof(ty, f)))
#define LOS(ty) tabSet(t, str(#ty ".size"), num((double)sizeof(ty)))
#define LON(k, v) tabSet(t, str(k), num((double)(v)))
// The NaN-boxed patterns are hex strings: x64.movabs takes them exactly.
#define LOX(k, s) tabSet(t, str(k), newStr(s, (uint32_t)strlen(s)))

static void jitLayout(Table *t) {
    LON("Value.size", sizeof(Value)); LON("Value.shift", 3);
    LOX("Value.qnan", "0x7ffc000000000000"); LOX("Value.sign", "0x8000000000000000");
    LOX("Value.objtag", "0xfffc000000000000"); LOX("Value.payl", "0x0000ffffffffffff");
    LOX("Value.nil", "0x7ffc000000000001"); LOX("Value.false", "0x7ffc000000000002");
    LOX("Value.true", "0x7ffc000000000003");
    LON("O_FREE", O_FREE); LON("O_STR", O_STR); LON("O_TAB", O_TAB);
    LON("O_CLO", O_CLO); LON("O_NAT", O_NAT); LON("O_PRO", O_PRO);
    LON("O_UPV", O_UPV); LON("O_FFN", O_FFN); LON("O_CT", O_CT);
    LON("O_CD", O_CD); LON("O_CDV", O_CDV);
    LON("TB_SEALED", TB_SEALED); LON("TB_FROZEN", TB_FROZEN);
    LON("PF_NOOPT", PF_NOOPT); LON("LJ_STACK", LJ_STACK); LON("LJ_MAXFRAMES", LJ_MAXFRAMES);
    LON("A_ADD", A_ADD); LON("A_SUB", A_SUB); LON("A_MUL", A_MUL); LON("A_DIV", A_DIV);
    LON("A_IDIV", A_IDIV); LON("A_MOD", A_MOD); LON("A_POW", A_POW);
    LON("CMP_LT", CMP_LT); LON("CMP_GE", CMP_GE); LON("CMP_LE", CMP_LE);
    LON("CMP_GT", CMP_GT); LON("CMP_EQ", CMP_EQ); LON("CMP_NE", CMP_NE);
    LON("BIT_BAND", BIT_BAND); LON("BIT_BOR", BIT_BOR); LON("BIT_BXOR", BIT_BXOR);
    LON("BIT_SHL", BIT_SHL); LON("BIT_SHR", BIT_SHR); LON("BIT_SAR", BIT_SAR);
    LOF(GCHead, kind); LOF(GCHead, mark); LOF(GCHead, flags); LOF(GCHead, aux);
    LOS(GCHead);
    LOF(Str, len); LOF(Str, hash); LOF(Str, data); LOS(Str);
    LOF(Table, tflags); LOF(Table, mmabsent); LOF(Table, asize); LOF(Table, acap);
    LOF(Table, hmask); LOF(Table, hcount); LOF(Table, arr); LOF(Table, node);
    LOF(Table, meta); LOF(Table, mmindex); LOS(Table);
    LOF(Node, key); LOF(Node, val); LOS(Node);
    LOF(Closure, p); LOF(Closure, uv); LOS(Closure);
    LOF(Proto, numparams); LOF(Proto, isvararg); LOF(Proto, framesize);
    LOF(Proto, pflags); LOF(Proto, nupvals); LOF(Proto, uvdesc); LOF(Proto, k);
    LOF(Proto, code); LOF(Proto, hint); LOF(Proto, lines); LOF(Proto, cols);
    LOF(Proto, name); LOF(Proto, nk); LOF(Proto, ncode); LOF(Proto, hot);
    LOF(Proto, rbo); LOS(Proto);
    LOF(Rbo, code); LOF(Rbo, map); LOF(Rbo, hint); LOF(Rbo, ncode); LOF(Rbo, xk);
    LOF(Rbo, nxk); LOF(Rbo, osr); LOF(Rbo, nosr); LOF(Rbo, framesize);
    LOF(Rbo, deopts); LOF(Rbo, mcode); LOF(Rbo, mosr); LOF(Rbo, nojit); LOS(Rbo);
    LOF(Frame, cl); LOF(Frame, pc); LOF(Frame, base); LOF(Frame, func);
    LOF(Frame, nres); LOF(Frame, inrbo); LOF(Frame, framesize); LOF(Frame, rbo);
    LOS(Frame);
    LOF(Upval, v); LOF(Upval, closed); LOF(Upval, next); LOS(Upval);
    LOF(Native, fn); LOS(Native);
    LOF(FFun, ret); LOF(FFun, nargs); LOF(FFun, fn); LOF(FFun, args); LOS(FFun);
    LOF(CData, ct); LOF(CData, fin); LOF(CData, data); LOS(CData);
    LOF(CDataRef, ct); LOF(CDataRef, ptr); LOF(CType, ct);
    LON("G.stack", offsetof(GState, stack));
    LON("G.stackend", offsetof(GState, stack) + LJ_STACK * sizeof(Value));
    LOF(GState, top); LOF(GState, frames); LOF(GState, nframes); LOF(GState, frame);
    LON("PF_NOLATCH", PF_NOLATCH);
    LOF(GState, globals); LOF(GState, nextFn); LOF(GState, ipairsAux);
    LOF(GState, intrFns);
}

// ---- vm.rt (section 4) ---------------------------------------------------

#define RT(k, f) tabSet(rt, str(k), num((double)(uintptr_t)(f)))

static void jitRt(Table *rt) {
    RT("arith", ljRtArith); RT("bit", ljRtBit); RT("cmp", ljRtCmp);
    RT("concat", ljRtConcat); RT("len", ljRtLen); RT("bitResult", bitResult);
    RT("getIndex", ljRtIndex); RT("setIndex", ljRtNewindex);
    RT("getStr", ljRtGetStr); RT("setStr", ljRtSetStr);
    RT("setList", ljRtSetList); RT("fori", ljRtFori); RT("unm", ljRtUnm);
    RT("itern", ljRtItern); RT("iteri", ljRtIteri);
    RT("checkTab", checkTab); RT("newTab", newTablePrealloc);
    RT("fnew", ljRtFnew); RT("barrier", gcBarrier); RT("closeUp", closeUpvals);
    RT("varg", ljRtVarg);
    RT("toNum", toNum); RT("mod", ljRtMod); RT("pow", pow);
    RT("typeName", ljObjTypeName); RT("typeStrs", ljTypeStrs);
    RT("intr", ljRboIntrinsic);
    RT("call", ljRtCall); RT("callPrep", ljRtCallPrep);
    RT("callPost", ljRtCallPost); RT("resume", ljRtResumeTop);
    RT("epoch", &gcEpoch);
}

void ljJitInit(Value vm) {
    if (G.tier < 2) return;  // vm.jit stays false and no JIT native exists
    if (!isKind(vm, O_TAB)) return;
    Table *vmt = (Table *)asObj(vm);
    Table *lay = newTablePrealloc(0, 128);
    jitLayout(lay);
    tabSet(vmt, str("layout"), obj(lay));
    Table *rt = newTablePrealloc(0, 32);
    jitRt(rt);
    tabSet(vmt, str("rt"), obj(rt));
    tabSet(vmt, str("onjit"), obj(newNative(nativeVmOnjit)));
    tabSet(vmt, str("enter"), obj(newNative(nativeVmEnter)));
    tabSet(vmt, str("mcode"), obj(newNative(nativeVmMcode)));
    // Last: the image gates require("lj.jit") on it.
    tabSet(vmt, str("jit"), TRUE);
}

// ---- the tier-2 half of tierUp (section 1) -------------------------------

void ljJitTierUp(Proto *p, uint32_t at) {
    Rbo *r = p->rbo;
    if (!r || r->mcode || r->nojit) return;
    volatile unsigned line = p->lines && at < p->ncode ? p->lines[at] : 0;
    const char *chunk = p->name ? p->name->data : "?";
    if (isNil(G.jitHook)) {
        r->nojit = 1;
        p->hot = 1 << 30;
        p->pflags |= PF_NOLATCH;
        if (G.jitLog) fprintf(stderr, "jit fail %s:%u no hook\n", chunk, line);
        return;
    }
    // The hook runs Lua, so it must not disturb the interrupted frame: save
    // everything a call can move and restore it afterwards.
    jmp_buf jb, *prev = G.errJmp;
    Value *savedTop = G.top;
    Frame *savedFrame = G.frame;
    uint32_t sfsz = savedFrame->inrbo && savedFrame->rbo
                  ? savedFrame->rbo->framesize : savedFrame->cl->p->framesize;
    if (savedFrame->base + sfsz > G.top) G.top = savedFrame->base + sfsz;
    int savedFrames = G.nframes, savedDepth = G.callDepth;
    size_t savedScratch = ljScratchDepth();
    Value savedErr = G.errValue;
    G.errValue = NIL;
    G.optLog = NIL;
    G.errJmp = &jb;
    G.tierBusy = 1;
    int ok = 0;
    Value args[1] = { obj(savedFrame->cl) };
    if (!setjmp(jb)) {
        Value res = NIL;
        callBound(G.jitHook, args, 1, &res, 0, 0);
        ok = 1;
    } else {
        G.errValue = NIL;
    }
    G.errJmp = prev;
    G.tierBusy = 0;
    G.feedback = 0;  // the hook ran Lua and may have re-armed collection
    G.top = savedTop;
    G.frame = savedFrame;
    G.nframes = savedFrames;
    G.callDepth = savedDepth;
    ljScratchRestore(savedScratch);
    G.errValue = savedErr;
    p->hot = 1 << 30;
    p->pflags |= PF_NOLATCH;  // one attempt per Rbo, whatever the outcome
    if (!ok) {
        r->nojit = 1;
        if (G.jitLog) fprintf(stderr, "jit fail %s:%u error\n", chunk, line);
        return;
    }
    if (!r->mcode) {
        const char *why = !isNil(G.optLog) && isKind(G.optLog, O_STR)
                        ? ((Str *)asObj(G.optLog))->data : "no mcode";
        r->nojit = 1;
        if (G.jitLog) fprintf(stderr, "jit fail %s:%u %s\n", chunk, line, why);
        return;
    }
    if (G.jitLog) fprintf(stderr, "jit ok %s:%u\n", chunk, line);
}

#else  // !LJ_JIT

int ljRtEnter(void *addr, Value *base) {
    (void)addr;
    (void)base;
    return -1;  // unreachable: no mcode exists without a backend
}

void ljJitInit(Value vm) { (void)vm; }
void ljJitTierUp(Proto *p, uint32_t at) { (void)p; (void)at; }

#endif

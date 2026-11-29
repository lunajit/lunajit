-- The trace recorder: mirrors lj_record.c for the ops in the plan's atom
-- list.  The interpreter drives it one instruction at a time through
-- TRACE.ins (vm/interp.c's h_REC): every instruction is recorded *before* it
-- executes, so vm.slot(i) still returns the values the trace will see.
--
-- One iteration is recorded linearly, from the loop body start to the closing
-- loop op, exactly as lj_record.c does.  The first read of a slot emits an
-- SLOAD with a type guard at that point; no PHIs and no LOOP are emitted by
-- the recorder.  At the closing loop op the loop's own semantics are recorded
-- (FORL: idx + step and the limit guard), the final slot state is captured,
-- and src/trace/opt/loop.lua copy-substitutes the body: it emits the LOOP
-- marker, re-emits the iteration through FOLD with the final slot refs
-- substituted for the SLOADs (so invariant work CSEs into the pre-roll and
-- drops out of the body), copies the guard snapshots, and emits the PHIs for
-- the loop-carried values.  The backend contract (LOOP, then PHIs sharing
-- their right operand's register, then the body) is unchanged.
--
-- Everything before LOOP is the pre-roll: it performs one iteration when the
-- trace is entered, so every guard in it can exit to the interpreter with the
-- stack state captured by its snapshot.
--
-- Anything outside this subset aborts with a named reason; the runtime counts
-- aborts and TRACE.start backs a loop off after MAX_ABORTS of them.
--
-- This file is the *core*: session state, the slot cache, type/guard/snapshot
-- helpers, the abort path, start/ins/stop, and the opcode dispatch table.  The
-- opcode handlers live in extension modules, each `return function(R) ...
-- end`, loaded here in a fixed order: rec_arith, rec_tab, rec_ff, rec_call,
-- rec_str.
--
-- ---------------------------------------------------------------- API (R)
--
-- Handlers: R.op[OPNAME] = function(J, ins, a, b, c, d) -> nil | 1
--   J is the recorder session, ins the raw instruction word and a, b, c, d
--   its decoded operands.  Returning 1 closes the trace.  Loop-closing
--   handlers live in R.close[LOOPNAME] = function(J, pci, ins) -> 1.
--
-- Constants and operand helpers:
--   R.IR, R.T, R.OP, R.GUARD, R.REF_BIAS   the IR module and its constants
--   R.O, R.ops, R.opName(op)              ISA table (name -> id, specs, name)
--   R.valueClass(v), R.typeOf(v)           Lua value -> class code, IR type
--   R.C_NIL..R.C_NUM                       value class codes (vm/trace.c)
--   R.basetype(t), R.isObjType(t), R.isPriType(t)
--   R.opOf/aOf/bOf/cOf/dOf(ins)            raw operand decoders
--   R.floor, R.rawget                      captured base functions
--   R.vm                                   the private native vm table
--
-- Emission and abort:
--   R.emit(J, op, t, a, b)                 FOLD/CSE; DROP -> nil, FAIL -> abort
--   R.guard(J, pc, op, t, a, b)            emit + attach the pc's snapshot
--   R.fail(reason)                         abort the trace ('nyi:' + reason)
--
-- Slot cache:
--   R.getslot(J, key)                      current ref of slot `key` (SLOAD on
--                                          first use, with its type guard)
--   R.setslot(J, key, ref)                 record a write to slot `key`
--   R.numSlot/numRef/tabSlot(J, key)       typed slot reads (NUM / any number / TAB)
--   R.toNum(J, ref)                        exact INT -> NUM conversion
--
-- Snapshots and constants:
--   R.snapFor(J, pc), R.entrySnap(J)       snapshot numbers
--   R.kgc(J, value, t), R.constRef(J, k)   interned KGC / pool constants
--
-- Other:
--   R.readUpvalue(J, uvIdx)                guarded, cached upvalue read
--   R.narrow                               src/trace/opt/narrow.lua
--   R.ffLookup(v)                          fast-function registry (rec_ff.lua)
--   R.FF                                   the registry table itself
--   R.close                                loop-closing handler table
--   R.iterOps                              iteration ops rec_tab owns; re-
--                                          registered after all modules load
--
-- Session fields handlers may use: J.J (the IR trace), J.fn, J.loopPc,
-- J.entryPc, J.lo, J.hi, J.pci, J.slots, J.written, J.helper, J.keep,
-- J.uvrefs, J.forInt, J.forStepPos.

local IR = require("lj.trace.ir")
local fold = require("lj.trace.opt.fold")
local loopopt = require("lj.trace.opt.loop")
local narrow = require("lj.trace.opt.narrow")
local ops = require("lj.ops")

local T, OP = IR.T, IR.OP
local GUARD, REF_BIAS = IR.GUARD, IR.REF_BIAS
-- Captured before any user code could shadow math.floor (the standard library
-- stashes the C functions in package.loaded["lj.rawmath"]).
local rawmath = package and package.loaded and package.loaded["lj.rawmath"]
	or math
local floor = rawmath.floor
local rawget = rawget

-- Opcode ids and names straight from the bundled ISA table.
local O, NAMES = {}, {}
for i, spec in ipairs(ops) do
	O[spec.name] = i - 1
	NAMES[i - 1] = spec.name
end
local function opName(op) return NAMES[op] or ("op" .. tostring(op)) end

local M = {}

local vm -- the private native table (set by lj.trace.init)
local finish -- the backend hook: finish(J, info) -> true | nil, reason
local S -- the active session, or nil
local aborts = setmetatable({}, { __mode = "k" }) -- fn -> { [loopPc] = count }
-- Side-trace aborts per function, keyed "<parent pc>/<exitno>" so a hot exit
-- is not retried forever after the recorder gives up on it.
local sideAborts = setmetatable({}, { __mode = "k" })
local MAX_ABORTS = 4
local BIG_BACKOFF = 0xFFFF

--- A retry period for aborts that depend on the iteration phase: a loop with
--- a power-of-two body length would otherwise re-enter recording at the exact
--- same iteration forever and blacklist without ever trying another one.
--- 'loop-left' belongs here: the recorded iteration took the loop's exit
--- branch (a break or an exit test), so retrying one iteration later samples
--- the loop body instead.
local ITER_PHASE = {
	iterville = true, iteri = true, iterctrl = true, ["loop-left"] = true,
}
local function iterBackoff(reason, count)
	if ITER_PHASE[reason] and vm and vm.hotloop then
		-- Shift the retry by the attempt number.  A constant period that is a
		-- multiple of the loop body length would sample the same (exiting)
		-- iteration phase on every attempt; consecutive periods walk past it.
		local b = vm.hotloop + (count or 1)
		if b >= 1 and b <= 65535 then return b end
	end
	return nil
end

-- Value class codes shared with vm/trace.c's typeCode().
local C_NIL, C_FALSE, C_TRUE, C_STR, C_TAB, C_FUNC, C_CDATA, C_NUM =
	0, 1, 2, 3, 4, 5, 6, 7

local function valueClass(v)
	local tv = type(v)
	if tv == "nil" then return C_NIL, T.NIL end
	if tv == "boolean" then
		if v then return C_TRUE, T.TRUE end
		return C_FALSE, T.FALSE
	end
	if tv == "number" then return C_NUM, T.NUM end
	if tv == "string" then return C_STR, T.STR end
	if tv == "table" then return C_TAB, T.TAB end
	if tv == "function" then return C_FUNC, T.FUNC end
	if tv == "cdata" or tv == "userdata" then return C_CDATA, T.CDATA end
	return nil
end

--- Intern a GC object constant for the backend.  asm.lua resolves a constant
--- it cannot interpret as an address through ctx.addr only for values that are
--- not strings, so a *string* constant would be parsed as an address; store the
--- raw pointer halves instead (const64 then boxes them for snapshots, and
--- operands materialize the pointer).
local function kgc(s, v, t)
	local J = s.J
	local ref = J:kgc(v, t)
	if type(J.kvals[ref]) ~= "table" then
		local hi, lo = vm.addr(v)
		J.kvals[ref] = { hi = hi, lo = lo }
	end
	return ref
end

local function basetype(t) return t % 32 end
local function isObjType(t)
	local b = basetype(t)
	return b == T.STR or b == T.TAB or b == T.FUNC or b == T.CDATA
end
local function isPriType(t)
	local b = basetype(t)
	return b == T.NIL or b == T.FALSE or b == T.TRUE
end

local function opOf(ins) return ins % 256 end
local function aOf(ins) return floor(ins / 256) % 256 end
local function bOf(ins) return floor(ins / 65536) % 256 end
local function cOf(ins) return floor(ins / 16777216) % 256 end
local function dOf(ins) return floor(ins / 65536) % 65536 end

local function fail(reason) error({ traceAbort = reason }, 0) end

-- --------------------------------------------------------------- frames
-- A trace may inline Lua calls: s.frames is the pending frame list, innermost
-- last, each entry the virtual counterpart of an interpreter Frame.  Slots in
-- the trace's IR are addressed from the trace's entry base, so every frame
-- carries its base offset (and its call-slot offset, which is the frame's
-- func slot).  The recorder's slot cache is one flat map over that address
-- space: a callee's argument registers are its caller's call slots.

--- Make the extension-visible session fields describe the current frame.
local function syncFrame(s)
	local f = s.frames[#s.frames]
	s.baseOff = f.baseOff
	s.fn = f.fnv
	s.lo = f.lo
	s.hi = f.hi
	s.loopPc = f.loopPc
	return f
end

--- The snapshot frame-list: callers saved at the instruction after their
--- CALL, the innermost at the instruction the exit re-executes.  A frame
--- closure is normally a constant ref; a closure the trace created itself is
--- named by the slot that holds it (the backend sets bit 31).
local function frameList(s, innerPc)
	local out = {}
	local n = #s.frames
	for k = 1, n do
		local f = s.frames[k]
		local pc = (k == n) and innerPc or f.pc
		out[k] = { f.car or f.cloRef, pc, f.baseOff }
	end
	return out
end

--- Highest slot address any live frame's register window reaches.
local function slotLimit(s)
	local lim = 0
	for k = 1, #s.frames do
		local f = s.frames[k]
		local e = f.baseOff + f.framesize
		if e > lim then lim = e end
	end
	return lim
end

-- --------------------------------------------------------------- snapshots

local snapFor, entrySnap, writeSlot, readSlot, numSlot, tabSlot, readUpvalue

--- Snapshot number for `pc`, created lazily and reused while no slot has been
--- written since (the plan's "coalesce consecutive guards").
function snapFor(s, pc)
	if s.snap and s.snapPc == pc and not s.dirty then return s.snap end
	local lim = slotLimit(s)
	local keys = {}
	for key in pairs(s.slots) do
		if key >= 0 and key < lim then keys[#keys + 1] = key end
	end
	table.sort(keys)
	local entries = {}
	local box = s.J.boxmap
	for i = 1, #keys do
		local ref = s.slots[keys[i]]
		if box and box[ref] then ref = box[ref] end
		entries[i] = { keys[i], ref }
	end
	local J = s.J
	s.snap = J:snapshot(pc, entries, frameList(s, pc))
	s.snapPc = pc
	s.dirty = false
	return s.snap
end

--- The trace-entry snapshot: nothing has been assigned yet, so an entry guard
--- exit restores nothing and the interpreter re-runs the iteration.  A side
--- trace is entered from the parent's patched exit *without* the parent's
--- snapshot being stored to the Lua stack, so its entry state is the parent's
--- exit state: an entry exit must write every inherited slot back.
function entrySnap(s)
	if not s.entrySnapNo then
		local entries = {}
		if s.entryRows then
			for i, row in ipairs(s.entryRows) do
				entries[i] = { row[1], row[2] }
			end
		end
		local f = s.frames[1]
		s.entrySnapNo = s.J:snapshot(s.entryPc, entries,
			{ { f.car or f.cloRef, s.entryPc, 0 } })
	end
	return s.entrySnapNo
end

--- Write a slot of the current frame (relative key, as bytecode addresses it).
function writeSlot(s, key, ref)
	local phys = s.baseOff + key
	s.slots[phys] = ref
	s.written[phys] = true
	s.dirty = true
end

-- --------------------------------------------------------------- emissions

--- Fold one instruction through FOLD/CSE.  fold.DROP means the guard folded
--- away (return nil), fold.FAIL that it always fails (abort the trace).
local function emit(s, op, t, a, b)
	local r = fold(s.J, op, t, a, b)
	if r == fold.DROP then return nil end
	if r == fold.FAIL then fail("guard-fail") end
	return r
end

--- Attach a snapshot to a newly emitted guard.  A guard that folded away, or
--- CSE'd to an earlier guard (whose snapshot already covers the exit), keeps
--- that earlier result and needs nothing here.  A load forwarded by mem.lua
--- is not the guard op any more, so it gets no snapshot either.
local function attach(s, r, op, pc)
	local J = s.J
	if type(r) ~= "number" or r < REF_BIAS then return end
	if J.op[r] ~= op or J.snap[r] then return end
	if #s.frames == 1 and pc == s.entryPc then
		J.snap[r] = entrySnap(s)
	else
		J.snap[r] = snapFor(s, pc)
	end
end

--- Emit a guard for `pc` and attach its exit snapshot.
local function guard(s, pc, op, t, a, b)
	if s.prepSnap then s.prepSnap(s) end
	local r = fold(s.J, op, t, a, b)
	if r == fold.DROP then return nil end
	if r == fold.FAIL then fail("guard-fail") end
	attach(s, r, type(op) == "number" and op or OP[op], pc)
	return r
end

--- Emit a guard whose exit resumes at the trace entry (setup-time checks).
local function guardEntry(s, op, t, a, b)
	if s.prepSnap then s.prepSnap(s) end
	local r = fold(s.J, op, t, a, b)
	if r == fold.DROP then return nil end
	if r == fold.FAIL then fail("guard-fail") end
	attach(s, r, type(op) == "number" and op or OP[op], s.entryPc)
	return r
end

-- ------------------------------------------------------------- slot reads

--- Load slot `key` as an SLOAD of type `t`, guarded.  An entry load (used by
--- FOR narrowing) exits to the trace entry; a body load exits at its own pc.
local function sloadAt(s, key, t, entry)
	local phys = s.baseOff + key
	local ref = s.slots[phys]
	if ref then return ref end
	local J = s.J
	local r
	if entry then
		r = guardEntry(s, "SLOAD", t + GUARD, phys, 0)
	else
		r = guard(s, s.pci, "SLOAD", t + GUARD, phys, 0)
	end
	if not r then fail("slottype") end
	s.slots[phys] = r
	return r
end

--- The value of slot `key` as a ref.  The first read emits a guarded SLOAD at
--- the current pc; later reads reuse that ref (the value the slot holds now).
--- Priority values (nil/false/true) become constants after the type guard, as
--- the backend keeps no register for them.
function readSlot(s, key)
	local phys = s.baseOff + key
	local ref = s.slots[phys]
	if ref then return ref end
	local v = vm.slot(key)
	local code, t = valueClass(v)
	if not code then fail("slottype") end
	local cur = s.frames[#s.frames]
	if cur.intSlots and cur.intSlots[key] and t == T.NUM then t = T.INT end
	local r = guard(s, s.pci, "SLOAD", t + GUARD, phys, 0)
	if not r then fail("slottype") end
	if code <= C_TRUE then
		ref = s.J:kpri(t)
	else
		ref = r
	end
	s.slots[phys] = ref
	return ref
end

--- A numeric slot ref, INT or NUM (recordArith picks the arithmetic).
function numRef(s, key)
	local r = readSlot(s, key)
	local b = basetype(s.J.t[r])
	if b ~= T.NUM and b ~= T.INT then fail("arith") end
	return r
end

--- An INT ref as a NUM ref (INT -> NUM is exact, never guarded).
local function toNum(s, r)
	if basetype(s.J.t[r]) == T.INT then
		return emit(s, "CONV", T.NUM, r, IR.convmode(T.INT, T.NUM))
	end
	return r
end

function numSlot(s, key)
	local r = readSlot(s, key)
	local b = basetype(s.J.t[r])
	if b == T.INT then return toNum(s, r) end
	if b ~= T.NUM then fail("arith") end
	return r
end

function tabSlot(s, key)
	local r = readSlot(s, key)
	if basetype(s.J.t[r]) ~= T.TAB then fail("tab") end
	return r
end

--- One upvalue read of the current frame: guard the class, read the value
--- through a C helper.  The closure ref is the frame's own (a constant for a
--- guarded call site, the FNEW result for a closure the trace made), so each
--- upvalue is read from the closure that is actually executing.  The read is
--- loop-invariant until a USET records a write: USET marks every upvalue read
--- so far `keep`, which stops the loop copy from hoisting it out of the body.
--- The closure of the current frame at run time.  The trace's start frame is
--- the interpreter's own: its func slot holds the instance actually executing,
--- which for a loop trace is not necessarily the closure the trace was recorded
--- for (a proto is shared by every closure made from it).  Every other frame is
--- the trace's own virtual one, and its call-slot ref is the callee value.
local function frameClosure(s)
	local cur = s.frames[#s.frames]
	if cur.isStart then
		-- A root trace is entered only for the closure (and arity) it was
		-- recorded for, so its constant is exact.  A loop trace does not know
		-- the frame's vararg actual count at entry, and a vararg frame's func
		-- slot moves with it: reading upvalues through a fixed slot could pick
		-- a different closure (or a vararg that happens to be a function), so
		-- leave the loop interpreted.
		if s.root then return cur.cloRef end
		if cur.isvararg then fail("varargclo") end
		return readSlot(s, cur.funcOff - s.baseOff)
	end
	return cur.cloRef
end

function readUpvalue(s, uvIdx)
	local cur = s.frames[#s.frames]
	local ref = cur.uvrefs[uvIdx]
	if ref then return ref end
	local v = vm.uv(cur.fnv, uvIdx)
	local code, t = valueClass(v)
	if not code then fail("slottype") end
	local J = s.J
	local pc = s.pci
	local clo = frameClosure(s)
	-- Closure.uv is a flexible array of raw Upval*: take its address, then
	-- AREF selects the slot (a Upval**), which the C helpers dereference.
	local arr = emit(s, "FREF", T.PTR, clo, 9)
	if not arr then fail("arith") end
	local uref = emit(s, "AREF", T.PTR, arr, J:kint(uvIdx))
	if not uref then fail("arith") end
	local tcode = emit(s, "CALLN", T.INT, uref, 0)
	if not tcode then fail("arith") end
	J.helper[tcode] = "uvtype"
	guard(s, pc, "EQ", T.INT + GUARD, tcode, J:kint(code))
	s.uvAll[#s.uvAll + 1] = tcode
	if code <= C_TRUE then
		ref = J:kpri(t)
	else
		local name = code == C_NUM and "uvnum" or "uvobj"
		local val = emit(s, "CALLN", code == C_NUM and T.NUM or t, uref, 0)
		if not val then fail("arith") end
		J.helper[val] = name
		s.uvAll[#s.uvAll + 1] = val
		ref = val
	end
	cur.uvrefs[uvIdx] = ref
	return ref
end

--- A recorded USET: mark the upvalue read chains so the loop copy re-reads
--- them in the body, and drop the per-frame caches (later reads see the new
--- value).
function invalidateUpvalues(s)
	for k = 1, #s.frames do s.frames[k].uvrefs = {} end
	for _, r in ipairs(s.uvAll) do s.J.keep[r] = true end
	s.uvMut = true
end

--- Write a slot's current ref to its Lua stack location.  A helper that reads
--- the frame through the stack (closure capture, upvalue close) needs the
--- value the trace holds in SSA, not the stale pre-trace memory.
function spillSlot(s, phys)
	local ref = s.slots[phys]
	if not ref then return end
	local r = emit(s, "SSTORE", T.NIL, phys, ref)
	if not r then fail("arith") end
end

--- A constant pool entry as an IR ref.
local function constRef(s, i)
	local v = vm.k(s.fn, i)
	local J = s.J
	local tv = type(v)
	if tv == "nil" then return J:kpri(T.NIL) end
	if tv == "boolean" then return J:kpri(v and T.TRUE or T.FALSE) end
	if tv == "number" then return J:knum(v) end
	if tv == "string" then return kgc(s, v, T.STR) end
	if tv == "table" then return kgc(s, v, T.TAB) end
	if tv == "function" then return kgc(s, v, T.FUNC) end
	if tv == "cdata" then return kgc(s, v, T.CDATA) end
	fail("kconst")
end

local function typeOf(v)
	local code, t = valueClass(v)
	if not code then fail("slottype") end
	return t
end

-- ------------------------------------------------------------------- API

--- The extension API table handed to each rec_*.lua module.  See the header
--- comment for the full contract.
local R = {
	IR = IR, T = T, OP = OP, GUARD = GUARD, REF_BIAS = REF_BIAS,
	O = O, ops = ops, opName = opName,
	C_NIL = C_NIL, C_FALSE = C_FALSE, C_TRUE = C_TRUE, C_STR = C_STR,
	C_TAB = C_TAB, C_FUNC = C_FUNC, C_CDATA = C_CDATA, C_NUM = C_NUM,
	floor = floor, rawget = rawget,
	valueClass = valueClass, typeOf = typeOf,
	basetype = basetype, isObjType = isObjType, isPriType = isPriType,
	opOf = opOf, aOf = aOf, bOf = bOf, cOf = cOf, dOf = dOf,
	fail = fail,
	emit = emit, guard = guard, guardEntry = guardEntry,
	getslot = readSlot, setslot = writeSlot,
	numSlot = numSlot, numRef = numRef, tabSlot = tabSlot, toNum = toNum,
	snapFor = snapFor, entrySnap = entrySnap,
	kgc = kgc, constRef = constRef,
	readUpvalue = readUpvalue, invalidateUpvalues = invalidateUpvalues,
	frameClosure = frameClosure, spillSlot = spillSlot,
	curFrame = function(s) return s.frames[#s.frames] end,
	pushFrame = function(s, f)
		s.frames[#s.frames + 1] = f
		syncFrame(s)
		return f
	end,
	popFrame = function(s)
		local f = s.frames[#s.frames]
		s.frames[#s.frames] = nil
		-- A root trace may tail-call from its bottom frame: the list is empty
		-- until the callee is pushed, and there is no current frame to sync.
		if #s.frames > 0 then syncFrame(s) end
		return f
	end,
	-- Physical slot access: a key is relative to the *current* frame on entry
	-- to getslot/setslot; call/return move results by computing the relative
	-- key from the physical one each time.
	narrow = narrow,
	op = {},
	close = {},
}

-- Opcode handlers live in the extension modules; load them in a fixed order so
-- duplicate registrations (there are none today) are deterministic.  rec_ff
-- precedes rec_call because the latter looks up fast functions.
for _, mod in ipairs({ "rec_arith", "rec_tab", "rec_ff", "rec_call",
	"rec_str", "rec_ffi" }) do
	require("lj.trace." .. mod)(R)
end
-- The generic-for iteration ops belong to rec_tab; re-apply them so a module
-- loaded after it cannot shadow them with a coarser abort.
for name, h in pairs(R.iterOps or {}) do R.op[name] = h end

-- ------------------------------------------------------------ core handlers

local function recordMove(s, a, d)
	if a ~= d then writeSlot(s, a, readSlot(s, d)) end
end

local function recordK(s, ins, op, a, d)
	local J = s.J
	if op == O.KGET then
		writeSlot(s, a, constRef(s, d))
	elseif op == O.KSHORT then
		writeSlot(s, a, J:knum(d >= 0x8000 and d - 0x10000 or d))
	elseif op == O.KPRI then
		writeSlot(s, a, J:kpri(d == 0 and T.NIL or d == 1 and T.FALSE or T.TRUE))
	else -- KNIL
		for i = a, d do writeSlot(s, i, J:kpri(T.NIL)) end
	end
end

--- `not x` is decided by the value's class, which the trace's guards fix.
local function recordNot(s, a, d)
	local J = s.J
	local x = readSlot(s, d)
	local truthy = not (basetype(J.t[x]) == T.NIL or basetype(J.t[x]) == T.FALSE)
	writeSlot(s, a, J:kpri(truthy and T.FALSE or T.TRUE))
end

--- Numeric-for entry (FORI).  Not this trace's own loop op (that is the FORL
--- at the end of the body), but recording it lets a path trace record a nested
--- loop's setup, run its first body iteration and link into the compiled inner
--- trace at the JFORL.  The entry test becomes a guard whose exit re-runs the
--- FORI instruction, so an empty range falls back to the interpreter.
local function recordFori(s, ins, a, b, c, d)
	local J = s.J
	local pc = s.pci
	local stepv = vm.slot(a + 2)
	if type(stepv) ~= "number" or stepv == 0 or stepv ~= stepv then
		fail("forstep")
	end
	local idx = numSlot(s, a)
	local limit = numSlot(s, a + 1)
	local step = numSlot(s, a + 2)
	guard(s, pc, stepv > 0 and "GT" or "LT", T.NUM + GUARD, step, J:knum(0))
	guard(s, pc, stepv > 0 and "LE" or "GE", T.NUM + GUARD, idx, limit)
	writeSlot(s, a + 3, idx)
end

R.op.FORI = function(J, ins, a, b, c, d)
	return recordFori(J, ins, a, b, c, d)
end

R.op.MOV = function(J, ins, a, b, c, d) return recordMove(J, a, d) end
R.op.KGET = function(J, ins, a, b, c, d)
	return recordK(J, ins, O.KGET, a, d)
end
R.op.KSHORT = function(J, ins, a, b, c, d)
	return recordK(J, ins, O.KSHORT, a, d)
end
R.op.KPRI = function(J, ins, a, b, c, d)
	return recordK(J, ins, O.KPRI, a, d)
end
R.op.KNIL = function(J, ins, a, b, c, d)
	return recordK(J, ins, O.KNIL, a, d)
end
R.op.NOT = function(J, ins, a, b, c, d) return recordNot(J, a, d) end

-- --------------------------------------------------------- side traces, links

--- The unconditional-exit ending: the trace always resumes the interpreter at
--- `pc` with the current slot state (a return below the start frame).
local function endExit(s, pc)
	local sn = snapFor(s, pc)
	s.J:emit("EXIT", T.NIL, sn, 0)
	s.ended = "exit"
	return 1
end

--- Store the final slot state and tail-jump to trace `target`'s entry.
local function endLink(s, target)
	local sn = snapFor(s, s.pci)
	s.J:emit("LINK", T.NIL, target, sn)
	s.ended = "link"
	if vm and vm.jitlog >= 2 then
		local used, _, tside = vm.traceinfo(target)
		io.stderr:write(string.format("link %s %s -> %d %s\n",
			s.side and "side" or "path", tostring(s.loopPc), target,
			not used and "missing" or (tside and "side" or "root")))
	end
	return 1
end

--- Record a patched loop op (JFORL/JLOOP/JITERL): its own semantics, exactly
--- as the interpreter's J-handler runs them, then a link into its trace.  The
--- loop is a *different* loop from the session's own, so its FOR values are
--- read as generic numbers: the session's narrowed FOR refs belong to its own
--- loop op and must not be reused here.  When the loop is leaving, the trace
--- ends with an unconditional exit at the instruction after the loop op.
local function linkLoop(s, pci, ins, op)
	local target = dOf(ins)
	local used = vm.traceinfo(target)
	if not used then fail("link") end
	local J = s.J
	if op == O.JFORL then
		local a = aOf(ins)
		local stepv = vm.slot(a + 2)
		if type(stepv) ~= "number" or stepv == 0 or stepv ~= stepv then
			fail("forstep")
		end
		local idx, limit, step =
			numSlot(s, a), numSlot(s, a + 1), numSlot(s, a + 2)
		local newIdx = emit(s, "ADD", T.NUM, idx, step)
		if not newIdx then fail("arith") end
		R.setslot(s, a, newIdx)
		local ge = stepv > 0 and "LE" or "GE"
		local g = fold(J, ge, T.NUM + GUARD, newIdx, limit)
		if g == fold.FAIL then return endExit(s, pci + 1) end
		if g ~= fold.DROP then attach(s, g, OP[ge], pci + 1) end
		R.setslot(s, a + 3, newIdx)
		return endLink(s, target)
	elseif op == O.JITERL then
		local a = aOf(ins)
		local v = R.getslot(s, a)
		if basetype(J.t[v]) == T.NIL then return endExit(s, pci + 1) end
		if not isPriType(J.t[v]) then R.setslot(s, a - 1, v) end
		return endLink(s, target)
	else -- JLOOP: the marker has no semantics of its own
		return endLink(s, target)
	end
end

--- A numeric FOR loop op that is *not* compiled (an outer loop a side trace
--- walked into): record its semantics as a branch instead of aborting.  The
--- index add and the range test are emitted exactly as the loop's own close
--- does, but the guard's exit resumes after the loop op (the leaving path)
--- and recording continues with the iteration the interpreter actually took.
--- If that iteration leaves the loop there is no continuing path to record,
--- so the session aborts "forleave" and is not installed.
local function foreignForl(s, pci, ins)
	local a = aOf(ins)
	local stepv = vm.slot(a + 2)
	if type(stepv) ~= "number" or stepv == 0 or stepv ~= stepv then
		fail("forstep")
	end
	local idx, limit, step =
		numSlot(s, a), numSlot(s, a + 1), numSlot(s, a + 2)
	local J = s.J
	local newIdx = emit(s, "ADD", T.NUM, idx, step)
	if not newIdx then fail("arith") end
	writeSlot(s, a, newIdx)
	local idxv, limv = vm.slot(a) + stepv, vm.slot(a + 1)
	if stepv > 0 and idxv > limv then fail("forleave") end
	if stepv < 0 and idxv < limv then fail("forleave") end
	-- The guard snapshot is the leaving state: index stored, visible slot
	-- still the previous one (the interpreter writes it only on the back
	-- edge), pc after the loop op.
	guard(s, pci + 1, stepv > 0 and "LE" or "GE", T.NUM + GUARD, newIdx, limit)
	writeSlot(s, a + 3, newIdx)
	return nil
end

--- A generic-for loop op that is not compiled.  The recorded control value
--- must be non-nil (otherwise the interpreter leaves and there is no path to
--- record); readSlot's type guard proves that on every later entry and exits
--- back to the ITERL itself, which re-runs the real test.  Then copy the
--- control to the iterator's slot exactly as the interpreter's back edge does.
local function foreignIterl(s, pci, ins)
	local a = aOf(ins)
	local v = vm.slot(a)
	if v == nil then fail("iterleave") end
	local ref = readSlot(s, a)
	local prevop = opOf(vm.ins(s.fn, pci - 1))
	if prevop ~= O.ITERN and prevop ~= O.ITERI then
		writeSlot(s, a - 1, ref)
	end
	return nil
end

-- ---------------------------------------------------------------- driver

--- Record one instruction.  Returns 0 to continue or 1 when the trace closed.
local function record(s, pci)
	s.pci = pci
	if s.side then
		-- A side trace runs from the parent's exit pc back to a compiled loop
		-- op (link) or a return.  Reaching its own start pc means it closed a
		-- loop of its own; that looping shape is not supported yet.
		if s.nrec > 0 and pci == s.startPc then fail("sideloop") end
		s.nrec = s.nrec + 1
		local ins = vm.ins(s.fn, pci)
		local op = opOf(ins)
		if op >= O.JFORL and op <= O.JITERL then
			-- A compiled loop inside an inlined callee would link out of the
			-- wrong frame; only the side trace's own frame may link.
			if #s.frames == 1 then return linkLoop(s, pci, ins, op) end
			fail("innerloop")
		end
		local name = opName(op)
		if (op == O.RET or op == O.RET0 or op == O.RET1) and #s.frames == 1 then
			-- A return from the frame the side trace started in leaves it.
			return endExit(s, pci)
		end
		local h = R.op[name]
		if h then
			return h(s, ins, aOf(ins), bOf(ins), cOf(ins), dOf(ins))
		end
		-- A loop op of an uncompiled loop (an outer loop the parent exit
		-- walked into) is recorded as an ordinary branch; only a J* op links.
		if op == O.FORL then return foreignForl(s, pci, ins) end
		if op == O.ITERL then return foreignIterl(s, pci, ins) end
		if op == O.LOOP then return nil end
		fail(name)
	end
	local cur = syncFrame(s)
	if cur.isStart and s.loopPc and pci == s.loopPc then
		local close = R.close[s.loopName]
		if not close then fail("notloop") end
		return close(s, pci, vm.ins(cur.fnv, pci))
	end
	if pci < cur.lo or pci > cur.hi then
		fail(cur.isStart and "loop-left" or "pc-out")
	end

	local ins = vm.ins(cur.fnv, pci)
	local op = opOf(ins)
	-- A nested loop that is already compiled: stop and link into it instead
	-- of aborting, so the inner loop runs compiled from here on.  A LINK keeps
	-- BASE, so it is only valid in the trace's own frame.
	if op >= O.JFORL and op <= O.JITERL then
		if #s.frames == 1 then return linkLoop(s, pci, ins, op) end
		fail("innerloop")
	end
	if pci < s.lo or pci > s.hi then fail("loop-left") end
	local name = opName(op)

	local h = R.op[name]
	if h then
		return h(s, ins, aOf(ins), bOf(ins), cOf(ins), dOf(ins))
	end
	if name == "FORI" or name == "FORL" or name == "LOOP" or name == "ITERL"
		or name == "ISNEXT" then
		fail("innerloop")
	end
	if op >= O.JFORL then fail("innerloop") end
	fail(name)
end

-- ---------------------------------------------------------------- session

--- The loop's bytecode extent: the body is [lo, hi] and the loop op is at
--- loopPc.  Returns the trace entry pc the interpreter reaches when the loop op
--- jumps back.
local function loopShape(fn, loopPc)
	local ins = vm.ins(fn, loopPc)
	local op = opOf(ins)
	local d = dOf(ins)
	if op == O.FORL then
		local entry = loopPc + 1 + d - 0x8000
		return "FORL", entry, entry, loopPc - 1, aOf(ins)
	end
	if op == O.LOOP then
		local endPc = loopPc + 1 + d - 0x8000
		return "LOOP", loopPc + 1, loopPc + 1, endPc - 1, aOf(ins)
	end
	if op == O.ITERL then
		local entry = loopPc + 1 + d - 0x8000
		return "ITERL", entry, entry, loopPc - 1, aOf(ins)
	end
	return nil
end

-- Slots a bytecode writes (dst A, KNIL range, FORI's four slots).  Used to
-- decide whether the FOR index and a table base stay invariant across the
-- loop body, which the INT range proof and the hoisted bounds check rely on.
local OP_DST = {}
for i, spec in ipairs(ops) do
	if spec.a == "dst" then OP_DST[i - 1] = true end
end

local function assignedSlots(fn, lo, hi)
	local set = {}
	for pci = lo, hi do
		local ins = vm.ins(fn, pci)
		local op = opOf(ins)
		if OP_DST[op] then
			set[aOf(ins)] = true
		elseif op == O.KNIL then
			for i = aOf(ins), dOf(ins) do set[i] = true end
		elseif op == O.FORI then
			local a = aOf(ins)
			for i = a, a + 3 do set[i] = true end
		end
	end
	return set
end

--- A fresh session built around one start frame.
local function newSession(fn, entryPc, lo, hi, loopName, loopPc, abortKey)
	local J = IR.new()
	J.snap = {}
	J.helper = {}
	J.keep = {}
	local s = {
		J = J, vm = vm, fn = fn, startFn = fn,
		loopPc = loopPc, ownLoopPc = loopPc, loopName = loopName,
		entryPc = entryPc, lo = lo, hi = hi,
		slots = {}, written = {}, hoist = {}, uvAll = {}, fresh = {},
		frames = {}, dirty = true, snapPc = -1, snap = nil,
		pci = entryPc, aborts = aborts[fn] or {}, abortKey = abortKey,
		gtop = 0, uvMut = false,
	}
	s.cloRef = kgc(s, fn, T.FUNC)
	return s
end

--- The start frame descriptor.  `actual` is the interpreter's vararg layout
--- count (base - func - 1): 0 for a plain frame.
local function startFrame(s, fn, actual, lo, hi, loopPc, entryPc)
	local np, framesize, isvararg, ncode = vm.pinfo(fn)
	return {
		fnv = fn, cloRef = s.cloRef, car = s.cloRef, baseOff = 0,
		funcOff = -1 - actual, framesize = framesize, numparams = np,
		isvararg = isvararg == 1, ncode = ncode,
		lo = lo, hi = hi, loopPc = loopPc, pc = entryPc,
		uvrefs = {}, intSlots = {}, isStart = true, bottom = true,
	}
end

--- Create the session for a hot loop.  For a FORL the step direction (and,
--- when the values are integral, the whole INT range proof) is a loop-entry
--- invariant, so its guards are emitted at the entry pc: exiting there re-runs
--- the iteration with nothing executed yet.
local function setup(fn, loopPc)
	local shape, entryPc, lo, hi, loopSlot = loopShape(fn, loopPc)
	if not shape then fail("notloop") end
	local np, framesize, isvararg, ncode = vm.pinfo(fn)
	if not ncode or entryPc < 0 or entryPc >= ncode then fail("badloop") end

	local s = newSession(fn, entryPc, lo, hi, shape, loopPc, loopPc)
	s.framesize = framesize
	s.loopSlot = loopSlot
	local actual = 0
	if isvararg == 1 then actual = vm.vargcount() end
	s.frames[1] = startFrame(s, fn, actual, lo, hi, loopPc, entryPc)
	s.gtop = s.frames[1].baseOff + framesize
	syncFrame(s)
	s.assigned = assignedSlots(fn, lo, hi)
	s.api = {
		emit = emit,
		guard = guard,
		numSlot = numSlot,
		fail = fail,
		sloadInt = function(ss, key) return sloadAt(ss, key, T.INT, true) end,
	}

	if shape == "FORL" then
		if not narrow.setup(s, loopSlot) then
			local stepv = vm.slot(loopSlot + 2)
			if type(stepv) ~= "number" or stepv == 0 or stepv ~= stepv then
				fail("forstep")
			end
			local step = sloadAt(s, loopSlot + 2, T.NUM, true)
			guard(s, entryPc, stepv > 0 and "GT" or "LT", T.NUM + GUARD,
				step, s.J:knum(0))
		end
	end

	if R.startSessionHook then R.startSessionHook(s) end
	aborts[fn] = s.aborts
	S = s
	return true
end

--- Inherit the parent exit's live slot values.  `psnap` (vm.exitsnap) gives
--- each slot the location the parent trace left it in: a register, or a spill
--- slot of the shared frame.  Each becomes the side trace's initial value:
--- a constant for a constant snapshot entry, otherwise one plain SLOAD at the
--- trace head flagged J.inherit so the backend emits the head move instead of
--- a stack load (PLAN.md "Side traces").  Slots absent from the snapshot stay
--- stack-backed and are SLOADed on first use as usual.
local function inheritParent(s, psnap)
	if not psnap then return end
	local J = s.J
	J.inherit = {}
	local rows = {}
	for _, e in ipairs(psnap) do
		local slot, kind, loc = e.slot, e.kind, e.loc
		local v = vm.slot(slot)
		local code, t = valueClass(v)
		if not code then fail("inherit") end
		if kind == 0 or kind == 1 then
			-- A constant the parent snapshot restores: the same value is in
			-- the stack right now.
			local ref
			if code <= C_TRUE then ref = J:kpri(t)
			elseif t == T.NUM then ref = J:knum(v)
			elseif t == T.STR or t == T.TAB or t == T.FUNC or t == T.CDATA then
				ref = kgc(s, v, t)
			else fail("inherit") end
			s.slots[slot] = ref
			rows[#rows + 1] = { slot, ref }
		else
			if vm.jitlog >= 2 then
				io.stderr:write(string.format(
					"side inherit slot %d kind %d loc %d\n", slot, kind, loc))
			end
			local it
			if kind == 4 or kind == 7 then
				if t ~= T.NUM then fail("inherit") end
				it = T.NUM
			elseif kind == 3 or kind == 6 then
				if t ~= T.NUM then fail("inherit") end
				it = T.INT
			else -- kind 2 / 5: an unboxed object pointer
				if not isObjType(t) then fail("inherit") end
				it = t
			end
			local ref = J:emit("SLOAD", it, slot, 0)
			J.inherit[ref] = { kind = kind, loc = loc }
			s.slots[slot] = ref
			rows[#rows + 1] = { slot, ref }
		end
	end
	s.entryRows = rows
end

--- Create the session for a hot Lua function entry.  It records from the
--- first real instruction until the start frame's RET, where an unconditional
--- exit hands the RET to the interpreter.
local function rootSetup(fn, pci, nargs)
	local np, framesize, isvararg, ncode = vm.pinfo(fn)
	if not ncode or ncode <= 0 then fail("badroot") end
	local ins0 = vm.ins(fn, 0)
	local entryPc = (opOf(ins0) == O.FUNCF) and 1 or 0
	if entryPc >= ncode then fail("badroot") end
	local actual = 0
	if isvararg == 1 then actual = vm.vargcount() end
	local s = newSession(fn, entryPc, entryPc, ncode - 1, nil, nil, pci or 0)
	s.root = true
	s.rootNargs = nargs or 0
	s.framesize = framesize
	s.frames[1] = startFrame(s, fn, actual, entryPc, ncode - 1, nil, entryPc)
	s.gtop = framesize
	syncFrame(s)
	s.api = {
		emit = emit,
		guard = guard,
		numSlot = numSlot,
		fail = fail,
		sloadInt = function(ss, key) return sloadAt(ss, key, T.INT, true) end,
	}
	aborts[fn] = s.aborts
	S = s
	return true
end

--- Create a side-trace session.  It starts at the parent exit's snapshot pc
--- with the Lua stack already restored, records linearly, and stops at the
--- first compiled loop op (LINK), its own start pc (sideloop, unsupported) or
--- a return (unconditional EXIT).
local function setupSide(fn, parent, exitno, startPc, psize, psnap)
	local _, framesize, _, ncode = vm.pinfo(fn)
	if startPc < 0 or startPc >= ncode then fail("badpc") end
	local J = IR.new()
	J.snap = {}
	J.helper = {}
	J.keep = {}
	J.sideInfo = { parent = parent, exit = exitno, psize = psize or 0,
		psnap = psnap }
	local s = {
		J = J, vm = vm, fn = fn, side = true,
		sideParent = parent, sideExit = exitno,
		startPc = startPc, entryPc = startPc, loopPc = startPc,
		loopName = nil, lo = 0, hi = ncode - 1,
		framesize = framesize, slots = {}, written = {}, intSlots = {},
		hoist = {}, uvrefs = {}, dirty = true, snapPc = -1, snap = nil,
		pci = startPc, nrec = 0, aborts = {}, assigned = {},
		baseOff = 0, gtop = framesize, uvAll = {}, uvMut = false,
		fresh = {}, frames = {},
	}
	s.cloRef = kgc(s, fn, T.FUNC)
	s.frames[1] = startFrame(s, fn, 0, 0, ncode - 1, nil, startPc)
	s.api = {
		emit = emit,
		guard = guard,
		numSlot = numSlot,
		fail = fail,
		sloadInt = function(ss, key) return sloadAt(ss, key, T.INT, true) end,
	}
	inheritParent(s, psnap)
	if R.startSessionHook then R.startSessionHook(s) end
	S = s
	return true
end

--- TRACE.startSide(fn, parent, exitno, startPc) -> true | false, backoff, why
function M.startSide(fn, parent, exitno, startPc)
	if S then return false, nil, "busy" end
	local used, ppc, pside, _, psize = vm.traceinfo(parent)
	if not used or pside then return false, nil, "sideparent" end
	-- The fast exit stub can store the parent's snapshot slots from their live
	-- locations without a C call; the C path remains for anything else.
	local psnap = vm.exitsnap(parent, exitno)
	if psnap and not pcall(function()
		for _, e in ipairs(psnap) do
			if e.kind < 0 or e.kind > 7 then error("kind") end
		end
	end) then
		psnap = nil
	end
	local key = tostring(ppc) .. "/" .. tostring(exitno)
	local counts = sideAborts[fn]
	if not counts then
		counts = {}
		sideAborts[fn] = counts
	end
	if (counts[key] or 0) >= MAX_ABORTS then
		return false, BIG_BACKOFF, "blacklisted"
	end
	local ok, res = pcall(setupSide, fn, parent, exitno, startPc, psize, psnap)
	if ok then
		S.sideKey = key
		return true
	end
	if type(res) == "table" and res.traceAbort then
		counts[key] = (counts[key] or 0) + 1
		if counts[key] >= MAX_ABORTS then
			return false, BIG_BACKOFF, res.traceAbort
		end
		return false, nil, res.traceAbort
	end
	error(res, 0)
end

--- TRACE.start(fn, pc, mode, nargs) -> true | false, backoff, reason
function M.start(fn, loopPc, mode, nargs)
	if S then return false, BIG_BACKOFF end
	-- Blacklisted after MAX_ABORTS: back the loop off with a huge period so it
	-- stays interpreted for the rest of the run (PLAN "Blacklisting").
	local key = loopPc or 0
	local counts = aborts[fn]
	if counts and (counts[key] or 0) >= MAX_ABORTS then
		return false, BIG_BACKOFF
	end
	local ok, res
	if mode == "root" then
		ok, res = pcall(rootSetup, fn, key, nargs)
	else
		ok, res = pcall(setup, fn, loopPc)
	end
	if ok then return true end
	if type(res) == "table" and res.traceAbort then
		local counts = aborts[fn]
		if not counts then
			counts = {}
			aborts[fn] = counts
		end
		counts[key] = (counts[key] or 0) + 1
		if counts[key] >= MAX_ABORTS then
			return false, BIG_BACKOFF, res.traceAbort
		end
		return false, iterBackoff(res.traceAbort, counts[loopPc]), res.traceAbort
	end
	error(res, 0)
end

--- Count one failure of session `s`.  Side traces are also counted per hot
--- exit so a parent does not retry a path the recorder cannot handle.
local function sessionAbort(s, why)
	local key = s.abortKey or s.loopPc or 0
	s.aborts[key] = (s.aborts[key] or 0) + 1
	if s.side and s.sideKey then
		local counts = sideAborts[s.fn]
		if not counts then
			counts = {}
			sideAborts[s.fn] = counts
		end
		counts[s.sideKey] = (counts[s.sideKey] or 0) + 1
	end
	return 2, "nyi:" .. tostring(why)
end

--- DCE, assemble and install a closed session.  `withLoopOpt` runs the
--- copy-substitution loop pass first (root loop traces only).
local function install(s, withLoopOpt)
	if withLoopOpt then
		local okl, lres, lwhy = pcall(loopopt.run, s.J, s)
		if not okl then error(lres, 0) end
		if not lres then return sessionAbort(s, lwhy) end
	end
	if not finish then return 2, "nyi:backend" end
	local okf, done, why = pcall(finish, s.J, {
		fn = s.root and s.frames[1].fnv or s.fn,
		loopPc = s.side and s.startPc or (s.root and 0 or s.ownLoopPc),
		entryPc = s.entryPc,
		root = s.root, rootNargs = s.rootNargs,
		nsnap = #s.J.snaps, nins = s.J.nins - REF_BIAS,
		side = s.side and { parent = s.sideParent, exit = s.sideExit }
			or nil,
	})
	if not okf then
		if type(done) == "table" and done.traceAbort then
			return sessionAbort(s, done.traceAbort)
		end
		error(done, 0)
	end
	if not done then return sessionAbort(s, why or "install") end
	return 1
end

--- Count an abort and, for a phase-dependent one, tell the runtime to reset
--- the loop's hot counter past the phase that just failed.  The extra values
--- are consumed by vm/trace.c's traceRecordIns; a side trace keeps the plain
--- two-result form (its retry is driven by the parent exit's hotcount).
local function rootAbort(s, why)
	local code, msg = sessionAbort(s, why)
	if not s.side then
		local b = iterBackoff(why, s.aborts[s.loopPc])
		if b then return code, msg, b, s.loopPc end
	end
	return code, msg
end

--- TRACE.ins(pcIndex) -> 0 continue | 1 stop | 2, reason abort
function M.ins(pci)
	local s = S
	if not s then return 2, "nosession" end
	if vm.jitlog >= 3 then
		local cur = s.frames[#s.frames]
		io.stderr:write("ins " .. tostring(pci) .. " " ..
			opName(opOf(vm.ins(cur.fnv, pci))) .. "\n")
	end
	local ok, res = pcall(record, s, pci)
	if not ok then
		S = nil
		if type(res) == "table" and res.traceAbort then
			return rootAbort(s, res.traceAbort)
		end
		if vm.jitlog >= 1 then
			local cur = s.frames and s.frames[#s.frames]
			io.stderr:write(string.format(
				"INTERNAL pci=%s err=%s nframes=%s fn=%s side=%s root=%s\n",
				tostring(pci), tostring(res), tostring(s.frames and #s.frames),
				tostring(cur and cur.fnv), tostring(s.side), tostring(s.root)))
		end
		error(res, 0)
	end
	if res == nil or res == 0 then return 0 end
	S = nil
	if s.uvMut and not s.root then
		-- An upvalue was written in the recorded iteration: its reads must
		-- stay in the loop body and be re-evaluated every iteration.
		for _, r in ipairs(s.uvAll) do s.J.keep[r] = true end
	end
	-- A function-entry root trace is finished as recorded (its EXIT already
	-- ends it; there is no loop op to optimize).
	if s.root then return install(s, false) end
	-- A trace that ends with an unconditional exit would add a transfer and
	-- still run the interpreter: never install one (a side trace would cost
	-- two C transfers per parent exit).
	if s.ended == "exit" then return sessionAbort(s, "endexit") end
	if s.side then
		if s.ended ~= "link" then return sessionAbort(s, "sideret") end
		return install(s, false)
	end
	-- A root trace that ran into an already-compiled nested loop is a straight
	-- path (it stopped before its own loop op): no loop optimization.
	if s.ended == "link" then return install(s, false) end
	-- The trace closed at its own loop op: loop-optimize it
	-- (copy-substitution, PHIs), then hand the finished IR to the backend.
	return install(s, true)
end

--- Called once by lj.trace.init with the private vm table and the backend.
function M.init(nativeTable, finishFn)
	vm = nativeTable
	R.vm = nativeTable
	finish = finishFn
end

--- Clear all recorder state (the per-pc abort counts included).
function M.reset()
	S = nil
	aborts = setmetatable({}, { __mode = "k" })
	sideAborts = setmetatable({}, { __mode = "k" })
end

return M

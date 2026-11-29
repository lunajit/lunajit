-- The Phase-2 trace recorder: mirrors lj_record.c for the ops in the plan's
-- atom list.  The interpreter drives it one instruction at a time through
-- TRACE.ins (vm/interp.c's h_REC): every instruction is recorded *before* it
-- executes, so vm.slot(i) still returns the values the trace will see.
--
-- Layout of a trace (see asm.lua's IR contract):
--
--   [entry SLOAD placeholders]   one per frame slot, patched on first read
--   [upvalue chains]             one 6-ins block per upvalue, patched on UGET
--   [PHI placeholders]           one per slot + one per upvalue
--   [loop guard]                 FORL's step-direction guard
--   LOOP                         the back-edge label
--   [body instructions]          recorded with fold() at every emission
--
-- Slots that the body reads before writing are loop-carried: their entry SLOAD
-- lives in the prefix and a PHI carries the value across the back edge.  Slots
-- written before being read need no PHI: the write is re-executed every
-- iteration.  Every guard gets a snapshot of the slots the trace has assigned
-- so far, so an exit leaves the interpreter's stack exactly as the trace had
-- it (traceExit writes the slots back; the interpreter's stack itself is never
-- written by the trace).
--
-- Anything outside this subset aborts with a named reason; the runtime counts
-- aborts and TRACE.start backs a loop off after MAX_ABORTS of them.

local IR = require("lj.trace.ir")
local fold = require("lj.trace.opt.fold")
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
local MAX_ABORTS = 4
local BIG_BACKOFF = 0xFFFF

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

-- --------------------------------------------------------------- snapshots

local snapFor, entrySnap, writeSlot, readSlot, numSlot, tabSlot, readUpvalue

--- Snapshot number for `pc`, created lazily and reused while no slot has been
--- written since (the plan's "coalesce consecutive guards").
function snapFor(s, pc)
	if s.snap and s.snapPc == pc and not s.dirty then return s.snap end
	local keys = {}
	for key in pairs(s.slots) do
		if key >= 0 and key < s.framesize then keys[#keys + 1] = key end
	end
	table.sort(keys)
	local entries = {}
	for i = 1, #keys do entries[i] = { keys[i], s.slots[keys[i]] } end
	local J = s.J
	s.snap = J:snapshot(pc, entries, { { s.cloRef, pc, 0 } })
	s.snapPc = pc
	s.dirty = false
	return s.snap
end

--- The trace-entry snapshot: nothing has been assigned yet, so an entry guard
--- exit restores nothing and the interpreter re-runs the iteration.
function entrySnap(s)
	if not s.entrySnapNo then
		s.entrySnapNo = s.J:snapshot(s.entryPc, {}, { { s.cloRef, s.entryPc, 0 } })
	end
	return s.entrySnapNo
end

function writeSlot(s, key, ref)
	s.slots[key] = ref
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

--- Emit a guard for `pc` and attach its snapshot.  A guard CSE'd to an earlier
--- ref keeps that ref's (earlier) snapshot: either one re-executes correctly.
local function guard(s, pc, op, t, a, b)
	local J = s.J
	local r = fold(J, op, t, a, b)
	if r == fold.DROP then return nil end
	if r == fold.FAIL then fail("guard-fail") end
	if r >= REF_BIAS and not J.snap[r] then J.snap[r] = snapFor(s, pc) end
	return r
end

--- Write an instruction into a pre-allocated prefix slot.
local function patch(s, ref, op, t, a, b, snap)
	local J = s.J
	J.op[ref] = op
	J.t[ref] = t
	J.a[ref] = a
	J.b[ref] = b
	if snap then J.snap[ref] = snap end
end

-- ------------------------------------------------------------- slot reads

--- Patch the prefix SLOAD placeholder for `key` and return its ref.  Guarded:
--- the slot must still hold a value of the recorded type or the trace exits at
--- the entry pc (semantically the body start).
local function patchEntry(s, key, t)
	local er = s.entryRef[key]
	if not er then fail("slottype") end
	patch(s, er, OP.SLOAD, t + GUARD, key, 0, entrySnap(s))
	return er
end

--- The value of slot `key` as a ref.  The first read of a slot is a
--- loop-carried load: an entry SLOAD in the prefix plus a PHI.  Priority values
--- (nil/false/true) are constants; only the SLOAD guard is needed for those.
function readSlot(s, key)
	local ref = s.slots[key]
	if ref then return ref end
	local v = vm.slot(key)
	local code, t = valueClass(v)
	if not code then fail("slottype") end
	local J = s.J
	if code <= C_TRUE then
		patchEntry(s, key, t)
		ref = J:kpri(t)
	else
		local er = patchEntry(s, key, t)
		local phi = s.phiRef[key]
		if not phi then fail("slottype") end
		patch(s, phi, OP.PHI, t, er, 0)
		s.phiUsed[key] = phi
		ref = phi
	end
	s.slots[key] = ref
	return ref
end

function numSlot(s, key)
	local r = readSlot(s, key)
	if basetype(s.J.t[r]) ~= T.NUM then fail("arith") end
	return r
end

function tabSlot(s, key)
	local r = readSlot(s, key)
	if basetype(s.J.t[r]) ~= T.TAB then fail("tab") end
	return r
end

--- One upvalue read, as a loop-invariant value: guard the class at the entry,
--- read the value through a C helper and carry it in a PHI.  The chain starts
--- from the closure in slot -1, so a trace entered from another closure reads
--- *its* upvalue and exits when the class differs.
function readUpvalue(s, uvIdx)
	local ref = s.uvrefs[uvIdx]
	if ref then return ref end
	local v = vm.uv(s.fn, uvIdx)
	local code, t = valueClass(v)
	if not code then fail("slottype") end
	local b0 = s.uvChain[uvIdx]
	if not b0 then fail("uvrange") end
	local J = s.J
	local es = entrySnap(s)
	local clo = b0
	patch(s, clo, OP.SLOAD, T.FUNC + GUARD, -1, 0, es)
	local arr = b0 + 1
	patch(s, arr, OP.FLOAD, T.PTR, clo, 9) -- Closure.uv
	local uref = b0 + 2
	patch(s, uref, OP.AREF, T.PTR, arr, J:kint(uvIdx))
	local tcode = b0 + 3
	patch(s, tcode, OP.CALLN, T.INT, uref, 0)
	J.helper[tcode] = "uvtype"
	local chk = b0 + 4
	patch(s, chk, OP.EQ, T.INT + GUARD, tcode, J:kint(code), es)
	if code <= C_TRUE then
		ref = J:kpri(t)
	else
		local val = b0 + 5
		local name = code == C_NUM and "uvnum" or "uvobj"
		patch(s, val, OP.CALLN, code == C_NUM and T.NUM or t, uref, 0)
		J.helper[val] = name
		local phi = s.uvPhiRef[uvIdx]
		patch(s, phi, OP.PHI, t, val, val)
		ref = phi
	end
	s.uvrefs[uvIdx] = ref
	return ref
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

-- ------------------------------------------------------------- table access

--- Guard that the table has no metatable: its fast store path and its
--- nil-value load path both require that, and the trace bypasses index/newindex.
local function guardNoMeta(s, pc, tab)
	local m = emit(s, "FLOAD", T.PTR, tab, 5) -- Table.meta
	if not m then fail("arith") end
	guard(s, pc, "EQ", T.PTR + GUARD, m, s.J:knull())
end

--- asize >= key (unsigned): the array part owns the key at run time.
local function guardArray(s, pc, tab, keyInt)
	local asize = emit(s, "FLOAD", T.INT, tab, 2) -- Table.asize
	if not asize then fail("arith") end
	guard(s, pc, "UGE", T.INT + GUARD, asize, keyInt)
end

--- A pointer to node `slot`: guard that the table still has that hash slot
--- (hmask >= slot) and still holds the key there, then HREFK.
local function hashNode(s, pc, tab, keyRef, slot)
	local J = s.J
	local hmask = emit(s, "FLOAD", T.INT, tab, 4) -- Table.hmask
	if not hmask then fail("arith") end
	guard(s, pc, "UGE", T.INT + GUARD, hmask, J:kint(slot))
	local node = emit(s, "FLOAD", T.PTR, tab, 3) -- Table.node
	if not node then fail("arith") end
	local kslot = J:kslot(keyRef, slot)
	local r = guard(s, pc, "HREFK", T.PTR, node, kslot)
	if not r then fail("hrefk") end
	return r
end

local function typeOf(v)
	local code, t = valueClass(v)
	if not code then fail("slottype") end
	return t
end

--- Load a Value from an array element or a hash node, guarded by its type.
local function loadValue(s, pc, addr, v)
	return guard(s, pc, "ALOAD", typeOf(v) + GUARD, addr, 0)
end

local function loadNode(s, pc, node, v)
	return guard(s, pc, "HLOAD", typeOf(v) + GUARD, node, 0)
end

--- The write barrier for an object value: the store itself is an ASTORE or
--- HSTORE, so the parent table must join the remembered set.  j.keep defeats
--- DCE for the call (it has no IR result).
local function barrier(s, tab, vref)
	local J = s.J
	if not isObjType(J.t[vref]) then return end
	local call = emit(s, "CALLN", T.NIL, tab, vref)
	J.helper[call] = "tbar"
	J.keep[call] = true
end

--- A store-time safety check shared by TSETV/TSETI/TSETS: the interpreter's
--- fast store path needs a table with no metatable and no seal flags.
local function checkStore(s, pc, tab, tabValue)
	local _, _, _, flags = vm.tinfo(tabValue)
	if flags ~= 0 then fail("tabflags") end
	guardNoMeta(s, pc, tab)
end

--- Convert a number key ref to a 0-based array index, guarding that it is an
--- exact int32 in 1..asize.
local function arrayIndex(s, pc, tab, keyRef)
	local J = s.J
	local idx = guard(s, pc, "CONV", T.INT + GUARD, keyRef,
		IR.convmode(T.NUM, T.INT))
	if not idx then fail("conv") end
	guardArray(s, pc, tab, idx)
	local idx0 = emit(s, "SUB", T.INT, idx, J:kint(1))
	if not idx0 then fail("arith") end
	return idx0
end

--- Is the recorded run-time key in the array part of `tabValue`?
local function inArray(tabValue, key)
	if type(key) ~= "number" then return false end
	local d = key
	if d ~= floor(d) or d < 1 then return false end
	return d <= vm.tinfo(tabValue)
end

--- The array or hash read used by TGETV/TGETI.
local function recordIndex(s, pc, tab, tabValue, keyRef, keyValue)
	if inArray(tabValue, keyValue) then
		local idx0 = arrayIndex(s, pc, tab, keyRef)
		local arr = emit(s, "FLOAD", T.PTR, tab, 1) -- Table.arr
		if not arr then fail("arith") end
		local aref = emit(s, "AREF", T.PTR, arr, idx0)
		if not aref then fail("arith") end
		return loadValue(s, pc, aref, rawget(tabValue, keyValue))
	end
	-- Hash part: only a key the trace knows as a constant can use HREFK.
	if not s.J:isconst(keyRef) then fail("hashkey") end
	local slot = vm.hslot(tabValue, keyValue)
	if slot < 0 then fail("absentkey") end
	local v = rawget(tabValue, keyValue)
	if v == nil then guardNoMeta(s, pc, tab) end
	local node = hashNode(s, pc, tab, keyRef, slot)
	return loadNode(s, pc, node, v)
end

-- ------------------------------------------------------------------- ops

local record -- forward

local function recordMove(s, ins)
	local a, d = aOf(ins), dOf(ins)
	if a ~= d then writeSlot(s, a, readSlot(s, d)) end
end

local function recordK(s, ins, op)
	local a = aOf(ins)
	local J = s.J
	if op == O.KGET then
		writeSlot(s, a, constRef(s, dOf(ins)))
	elseif op == O.KSHORT then
		local d = dOf(ins)
		writeSlot(s, a, J:knum(d >= 0x8000 and d - 0x10000 or d))
	elseif op == O.KPRI then
		local d = dOf(ins)
		writeSlot(s, a, J:kpri(d == 0 and T.NIL or d == 1 and T.FALSE or T.TRUE))
	else -- KNIL
		for i = a, dOf(ins) do writeSlot(s, i, J:kpri(T.NIL)) end
	end
end

local ARITH = {
	ADD = true, SUB = true, MUL = true, DIV = true, MOD = true, POW = true,
	IDIV = true,
}
local ARITH_OP = { ADD = "ADD", SUB = "SUB", MUL = "MUL", DIV = "DIV" }
local HELPER = { MOD = "fmod", POW = "pow" }

local function recordArith(s, ins, name, shape)
	local a = aOf(ins)
	local x, y
	if shape == "VV" then
		x, y = numSlot(s, bOf(ins)), numSlot(s, cOf(ins))
	elseif shape == "VK" then
		x = numSlot(s, bOf(ins))
		local kv = vm.k(s.fn, cOf(ins))
		if type(kv) ~= "number" then fail("arith") end
		y = s.J:knum(kv)
	else -- KV
		local kv = vm.k(s.fn, bOf(ins))
		if type(kv) ~= "number" then fail("arith") end
		x = s.J:knum(kv)
		y = numSlot(s, cOf(ins))
	end
	local J = s.J
	local r
	if name == "IDIV" then
		r = emit(s, "FPMATH", T.NUM, emit(s, "DIV", T.NUM, x, y),
			IR.FPM.FLOOR)
	elseif HELPER[name] then
		if J:isconst(x) and J:isconst(y) then
			r = emit(s, name, T.NUM, x, y)
		else
			r = emit(s, "CALLN", T.NUM, x, y)
			J.helper[r] = HELPER[name]
		end
	else
		r = emit(s, ARITH_OP[name], T.NUM, x, y)
	end
	if not r then fail("arith") end
	writeSlot(s, a, r)
end

local function recordUnm(s, ins)
	local a, d = aOf(ins), dOf(ins)
	local r = emit(s, "NEG", T.NUM, numSlot(s, d))
	if not r then fail("arith") end
	writeSlot(s, a, r)
end

--- `not x` is decided by the value's class, which the trace's guards fix.
local function recordNot(s, ins)
	local a, d = aOf(ins), dOf(ins)
	local J = s.J
	local x = readSlot(s, d)
	local truthy = not (basetype(J.t[x]) == T.NIL or basetype(J.t[x]) == T.FALSE)
	writeSlot(s, a, J:kpri(truthy and T.FALSE or T.TRUE))
end

local function recordLen(s, ins)
	local a, d = aOf(ins), dOf(ins)
	local r = readSlot(s, d)
	if basetype(s.J.t[r]) ~= T.STR then fail("len") end
	local len = emit(s, "FLOAD", T.INT, r, 7) -- Str.len
	if not len then fail("arith") end
	local num = emit(s, "CONV", T.NUM, len, IR.convmode(T.INT, T.NUM))
	if not num then fail("arith") end
	writeSlot(s, a, num)
end

-- ---------------------------------------------------------- comparisons

--- Emit the guard asserting the comparison's recorded direction.  `pos` is the
--- IR op for the bytecode's own condition; its negation is used when the JMP
--- was not taken.  Guards resume at the compare instruction itself, so the
--- interpreter re-evaluates it and takes its own branch -- exact for NaN,
--- since ISGE/ISGT are the NaN-correct negations.
local function cmpGuard(s, pc, pos, neg, x, y, taken)
	local J = s.J
	local tx, ty = basetype(J.t[x]), basetype(J.t[y])
	if tx == T.CDATA or ty == T.CDATA then fail("cdataeq") end
	local numeric = (tx == T.NUM or tx == T.INT) and (ty == T.NUM or ty == T.INT)
	if numeric then
		guard(s, pc, taken and pos or neg, T.NUM + GUARD, x, y)
		return
	end
	-- Object identity: meaningful only as equality, with equal classes.
	if pos ~= "EQ" and pos ~= "NE" then fail("cmp") end
	local op = taken and pos or neg
	if isPriType(J.t[x]) and isPriType(J.t[y]) then
		local r = guard(s, pc, op, T.NIL + GUARD, x, y)
		if not r then fail("cmp") end
		return
	end
	if tx ~= ty then
		-- Different classes are never equal.
		if op == "EQ" then fail("cmp") end
		return
	end
	guard(s, pc, op, tx + GUARD, x, y)
end

local POS = {
	ISLT = "LT", ISGE = "GE", ISLE = "LE", ISGT = "GT",
	ISEQV = "EQ", ISNEV = "NE", ISEQK = "EQ", ISNEK = "NE",
	ISLTK = "LT", ISGEK = "GE", ISLEK = "LE", ISGTK = "GT",
}
local NEG = {
	LT = "GE", GE = "LT", LE = "GT", GT = "LE", EQ = "NE", NE = "EQ",
}

--- Record a compare + JMP pair.  The interpreter folds a plain JMP (a == 0)
--- into the compare, so the JMP is never dispatched; when it closes upvalues
--- the compare falls into it, which this rejects.
local function recordCmp(s, pci, ins, op)
	local jins = vm.ins(s.fn, pci + 1)
	if opOf(jins) ~= O.JMP then fail("cmp") end
	if aOf(jins) ~= 0 then fail("uclo") end

	local name = opName(op)
	-- A truthiness or primitive-equality test is decided by the value's class,
	-- which the trace's guards already fix: whichever way the interpreter
	-- branched is the only possible one, so no guard is needed and the two
	-- directions are equally consistent.
	if name == "IST" or name == "ISF" or name == "ISTC" or name == "ISFC" then
		local r = readSlot(s, dOf(ins))
		if name == "ISTC" or name == "ISFC" then writeSlot(s, aOf(ins), r) end
		return
	end

	if name == "ISEQP" or name == "ISNEP" then
		readSlot(s, aOf(ins))
		return
	end

	local x, y, xv, yv
	local ai = aOf(ins)
	if name == "ISEQK" or name == "ISNEK" or name == "ISLTK"
		or name == "ISGEK" or name == "ISLEK" or name == "ISGTK" then
		x = readSlot(s, ai)
		y = constRef(s, dOf(ins))
		xv = vm.slot(ai)
		yv = vm.k(s.fn, dOf(ins))
	else
		x = readSlot(s, ai)
		y = readSlot(s, dOf(ins))
		xv = vm.slot(ai)
		yv = vm.slot(dOf(ins))
	end
	local taken
	if name == "ISLT" or name == "ISLTK" then taken = xv < yv
	elseif name == "ISGE" or name == "ISGEK" then taken = not (xv < yv)
	elseif name == "ISLE" or name == "ISLEK" then taken = xv <= yv
	elseif name == "ISGT" or name == "ISGTK" then taken = not (xv <= yv)
	elseif name == "ISEQV" or name == "ISEQK" then taken = xv == yv
	elseif name == "ISNEV" or name == "ISNEK" then taken = xv ~= yv
	else fail("cmp") end
	local pos = POS[name]
	cmpGuard(s, pci, pos, NEG[pos], x, y, taken)
end

-- ------------------------------------------------------------- table ops

local function tgetv(s, pci, ins)
	local a, b, c = aOf(ins), bOf(ins), cOf(ins)
	local tab = tabSlot(s, b)
	writeSlot(s, a, recordIndex(s, pci, tab, vm.slot(b), readSlot(s, c),
		vm.slot(c)))
end

local function tgeti(s, pci, ins)
	local a, b, idx = aOf(ins), bOf(ins), cOf(ins)
	local tab = tabSlot(s, b)
	writeSlot(s, a, recordIndex(s, pci, tab, vm.slot(b), s.J:knum(idx), idx))
end

local HASH_LOAD = function(s, pci, tab, tabValue, keyValue)
	local keyRef = kgc(s, keyValue, T.STR)
	local slot = vm.hslot(tabValue, keyValue)
	if slot < 0 then fail("absentkey") end
	local v = rawget(tabValue, keyValue)
	if v == nil then guardNoMeta(s, pci, tab) end
	return loadNode(s, pci, hashNode(s, pci, tab, keyRef, slot), v)
end

local function tgets(s, pci, ins)
	local a, b, c = aOf(ins), bOf(ins), cOf(ins)
	local key = vm.k(s.fn, c)
	if type(key) ~= "string" then fail("tgets") end
	writeSlot(s, a, HASH_LOAD(s, pci, tabSlot(s, b), vm.slot(b), key))
end

local function gget(s, pci, ins)
	local a, d = aOf(ins), dOf(ins)
	local key = vm.k(s.fn, d)
	if type(key) ~= "string" then fail("gget") end
	local globals = vm.globals
	local tab = kgc(s, globals, T.TAB)
	writeSlot(s, a, HASH_LOAD(s, pci, tab, globals, key))
end

--- The shared array-or-hash store body.
local function recordStore(s, pci, tab, tabValue, keyRef, keyValue, vref)
	if inArray(tabValue, keyValue) then
		checkStore(s, pci, tab, tabValue)
		local idx0 = arrayIndex(s, pci, tab, keyRef)
		local arr = emit(s, "FLOAD", T.PTR, tab, 1)
		if not arr then fail("arith") end
		local aref = emit(s, "AREF", T.PTR, arr, idx0)
		if not aref then fail("arith") end
		emit(s, "ASTORE", T.NIL, aref, vref)
		barrier(s, tab, vref)
		return
	end
	if not s.J:isconst(keyRef) then fail("hashkey") end
	local slot = vm.hslot(tabValue, keyValue)
	if slot < 0 then fail("newkey") end
	checkStore(s, pci, tab, tabValue)
	local node = hashNode(s, pci, tab, keyRef, slot)
	emit(s, "HSTORE", T.NIL, node, vref)
	barrier(s, tab, vref)
end

local function tsetv(s, pci, ins)
	local a, b, c = aOf(ins), bOf(ins), cOf(ins)
	local vref = readSlot(s, a)
	local tab = tabSlot(s, b)
	recordStore(s, pci, tab, vm.slot(b), readSlot(s, c), vm.slot(c), vref)
end

local function tseti(s, pci, ins)
	local a, b, idx = aOf(ins), bOf(ins), cOf(ins)
	local vref = readSlot(s, a)
	local tab = tabSlot(s, b)
	recordStore(s, pci, tab, vm.slot(b), s.J:knum(idx), idx, vref)
end

local function tsets(s, pci, ins)
	local a, b, c = aOf(ins), bOf(ins), cOf(ins)
	local vref = readSlot(s, a)
	local tab = tabSlot(s, b)
	local key = vm.k(s.fn, c)
	if type(key) ~= "string" then fail("tsets") end
	recordStore(s, pci, tab, vm.slot(b), kgc(s, key, T.STR), key, vref)
end

-- ------------------------------------------------------------ loop close

--- Finish the loop-carried values: each PHI's back-edge operand is the slot's
--- final ref, and the class must match the entry SLOAD's guard.
local function finishPhis(s)
	local J = s.J
	for key, phi in pairs(s.phiUsed) do
		local v = s.slots[key]
		if not v then fail("phi") end
		if basetype(J.t[v]) ~= basetype(J.t[phi]) then fail("loopcarry") end
		J.b[phi] = v
	end
	-- A guard only knew the slots read so far, but the interpreter may read any
	-- loop-carried slot after resuming at that guard.  A PHI is defined for the
	-- whole loop (its entry move runs before the label), so adding it to every
	-- snapshot taken in the body is always the value the loop has at that
	-- point.  The entry snapshot is excluded: its guards run before the PHI
	-- entry moves, where those slots are still untouched on the stack.
	for i = 1, #J.snaps do
		if i ~= s.entrySnapNo then
			local snap = J.snaps[i]
			local have = {}
			for k = 1, #snap.entries do have[snap.entries[k][1]] = true end
			for key, phi in pairs(s.phiUsed) do
				if not have[key] then
					snap.entries[#snap.entries + 1] = { key, phi }
				end
			end
			snap.nslots = #snap.entries
		end
	end
end

local function closeForl(s, pci, ins)
	local a = aOf(ins)
	local J = s.J
	local idx = numSlot(s, a)
	local step = numSlot(s, a + 2)
	local limit = numSlot(s, a + 1)
	local stepv = vm.slot(a + 2)
	if type(stepv) ~= "number" or stepv == 0 or stepv ~= stepv then
		fail("forstep")
	end
	local newIdx = emit(s, "ADD", T.NUM, idx, step)
	if not newIdx then fail("arith") end
	-- Update the index *before* the guard: on the exit path the interpreter's
	-- R[a] is the out-of-range value, while R[a+3] is still the last visible
	-- one (the interpreter does not write it on the fall-through path).
	writeSlot(s, a, newIdx)
	local r = guard(s, pci + 1, stepv > 0 and "LE" or "GE", T.NUM + GUARD,
		newIdx, limit)
	if not r then fail("forleave") end
	writeSlot(s, a + 3, newIdx)
	finishPhis(s)
	return 1
end

local function closeIterl(s, pci, ins)
	local v = readSlot(s, aOf(ins))
	local t = basetype(s.J.t[v])
	if t == T.NIL then fail("iterleave") end
	if not isPriType(s.J.t[v]) then writeSlot(s, aOf(ins) - 1, v) end
	finishPhis(s)
	return 1
end

--- The closing loop op is the last instruction of the trace.  The LOOP back
--- edge itself was emitted in the prefix; here the PHIs get their final values.
local function closeLoop(s, pci, ins)
	finishPhis(s)
	return 1
end

local LOOP_CLOSE = { FORL = closeForl, ITERL = closeIterl, LOOP = closeLoop }

-- ---------------------------------------------------------------- driver

--- Record one instruction.  Returns 0 to continue or 1 when the trace closed.
record = function(s, pci)
	if pci == s.loopPc then
		local close = LOOP_CLOSE[s.loopName]
		if not close then fail("notloop") end
		return close(s, pci, vm.ins(s.fn, pci))
	end
	if pci < s.lo or pci > s.hi then fail("loop-left") end

	local ins = vm.ins(s.fn, pci)
	local op = opOf(ins)
	local name = opName(op)

	if op == O.MOV then return recordMove(s, ins) end
	if op == O.KGET or op == O.KSHORT or op == O.KPRI or op == O.KNIL then
		return recordK(s, ins, op)
	end
	local suffix = name:sub(-2)
	if (suffix == "VV" or suffix == "VK" or suffix == "KV") then
		local base = name:sub(1, -3)
		if ARITH[base] then return recordArith(s, ins, base, suffix) end
	end
	if op == O.UNM then return recordUnm(s, ins) end
	if op == O.NOT then return recordNot(s, ins) end
	if op == O.LEN then return recordLen(s, ins) end
	if op == O.UGET then
		writeSlot(s, aOf(ins), readUpvalue(s, dOf(ins)))
		return
	end
	if op == O.GGET then return gget(s, pci, ins) end
	if op == O.TGETV then return tgetv(s, pci, ins) end
	if op == O.TGETI then return tgeti(s, pci, ins) end
	if op == O.TGETS then return tgets(s, pci, ins) end
	if op == O.TSETV then return tsetv(s, pci, ins) end
	if op == O.TSETI then return tseti(s, pci, ins) end
	if op == O.TSETS then return tsets(s, pci, ins) end

	if op == O.JMP then
		if aOf(ins) ~= 0 then fail("uclo") end
		local target = pci + 1 + dOf(ins) - 0x8000
		if target ~= s.loopPc and (target < s.lo or target > s.hi) then
			fail("loop-left")
		end
		return
	end
	if POS[name] or name == "IST" or name == "ISF" or name == "ISTC"
		or name == "ISFC" or name == "ISEQP" or name == "ISNEP" then
		return recordCmp(s, pci, ins, op)
	end
	if name == "FORI" or name == "FORL" or name == "LOOP" or name == "ITERL"
		or name == "ISNEXT" then
		fail("innerloop")
	end
	if name == "ITERC" or name == "ITERN" or name == "ITERI" then fail("call") end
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

--- Create the session and the prefix.  For a FORL the step direction is a
--- loop-entry invariant, so its guard goes in the prefix: exiting at the body
--- start rather than after the loop op (which would end the loop early).
local function setup(fn, loopPc)
	local shape, entryPc, lo, hi, loopSlot = loopShape(fn, loopPc)
	if not shape then fail("notloop") end
	local _, framesize, _, ncode, nupvals = vm.pinfo(fn)
	if not ncode or entryPc < 0 or entryPc >= ncode then fail("badloop") end

	local J = IR.new()
	J.snap = {}
	J.helper = {}
	J.keep = {}
	local s = {
		J = J, fn = fn, loopPc = loopPc, loopName = shape, entryPc = entryPc,
		lo = lo, hi = hi, loopSlot = loopSlot, framesize = framesize,
		entryRef = {}, phiRef = {}, phiUsed = {}, uvChain = {}, uvPhiRef = {},
		slots = {}, uvrefs = {}, dirty = true, snapPc = -1, snap = nil,
		aborts = aborts[fn] or {},
	}
	s.cloRef = kgc(s, fn, T.FUNC)

	for i = 0, framesize - 1 do
		s.entryRef[i] = J:emit(OP.NOP, T.NIL, 0, 0)
	end
	for u = 0, nupvals - 1 do
		s.uvChain[u] = J.nins
		for _ = 1, 6 do J:emit(OP.NOP, T.NIL, 0, 0) end
	end
	-- The backend requires every PHI to follow the LOOP marker: it places the
	-- loop label at LOOP and emits all PHI entry moves just before it, so the
	-- back edge jumps past them.
	s.loopRef = J:emit(OP.LOOP, T.NIL, 0, 0)
	for i = 0, framesize - 1 do
		s.phiRef[i] = J:emit(OP.NOP, T.NIL, 0, 0)
	end
	for u = 0, nupvals - 1 do
		s.uvPhiRef[u] = J:emit(OP.NOP, T.NIL, 0, 0)
	end
	-- The step-direction guard is the first body instruction: it reads a PHI,
	-- so it must run after the PHI entry moves, and a failure resumes at the
	-- entry pc with nothing of the iteration executed yet.
	s.loopGuard = J:emit(OP.NOP, T.NIL, 0, 0)

	if shape == "FORL" then
		local stepv = vm.slot(loopSlot + 2)
		if type(stepv) ~= "number" or stepv == 0 or stepv ~= stepv then
			fail("forstep")
		end
		local step = numSlot(s, loopSlot + 2)
		-- A constant step needs no run-time guard.
		if not J:isconst(step) then
			patch(s, s.loopGuard, OP[stepv > 0 and "GT" or "LT"],
				T.NUM + GUARD, step, J:knum(0), entrySnap(s))
		end
	end
	aborts[fn] = s.aborts
	S = s
	return true
end

--- TRACE.start(fn, loopPc) -> true | false, backoff, reason
function M.start(fn, loopPc)
	if S then return false, BIG_BACKOFF end
	-- Blacklisted after MAX_ABORTS: back the loop off with a huge period so it
	-- stays interpreted for the rest of the run (PLAN "Blacklisting").
	local counts = aborts[fn]
	if counts and (counts[loopPc] or 0) >= MAX_ABORTS then
		return false, BIG_BACKOFF
	end
	local ok, res = pcall(setup, fn, loopPc)
	if ok then return true end
	if type(res) == "table" and res.traceAbort then
		local counts = aborts[fn]
		if not counts then
			counts = {}
			aborts[fn] = counts
		end
		counts[loopPc] = (counts[loopPc] or 0) + 1
		if counts[loopPc] >= MAX_ABORTS then
			return false, BIG_BACKOFF, res.traceAbort
		end
		return false, nil, res.traceAbort
	end
	error(res, 0)
end

--- TRACE.ins(pcIndex) -> 0 continue | 1 stop | 2, reason abort
function M.ins(pci)
	local s = S
	if not s then return 2, "nosession" end
	if vm.jitlog >= 3 then
		io.stderr:write("ins " .. tostring(pci) .. " " ..
			opName(opOf(vm.ins(s.fn, pci))) .. "\n")
	end
	local ok, res = pcall(record, s, pci)
	if not ok then
		S = nil
		s.aborts[s.loopPc] = (s.aborts[s.loopPc] or 0) + 1
		if type(res) == "table" and res.traceAbort then
			return 2, "nyi:" .. res.traceAbort
		end
		error(res, 0)
	end
	if res == nil or res == 0 then return 0 end
	-- The trace closed: hand the finished IR to the backend.
	S = nil
	if not finish then return 2, "nyi:backend" end
	local okf, done, why = pcall(finish, s.J, {
		fn = s.fn, loopPc = s.loopPc, entryPc = s.entryPc,
		nsnap = #s.J.snaps, nins = s.J.nins - REF_BIAS,
	})
	if not okf then
		if type(done) == "table" and done.traceAbort then
			s.aborts[s.loopPc] = (s.aborts[s.loopPc] or 0) + 1
			return 2, "nyi:" .. done.traceAbort
		end
		error(done, 0)
	end
	if not done then
		s.aborts[s.loopPc] = (s.aborts[s.loopPc] or 0) + 1
		return 2, "nyi:" .. tostring(why)
	end
	return 1
end

--- Called once by lj.trace.init with the private vm table and the backend.
function M.init(nativeTable, finishFn)
	vm = nativeTable
	finish = finishFn
end

--- Clear all recorder state (the per-pc abort counts included).
function M.reset()
	S = nil
	aborts = setmetatable({}, { __mode = "k" })
end

return M

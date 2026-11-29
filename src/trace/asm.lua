-- The trace backend: SSA IR (src/trace/ir.lua) -> x86-64 bytes + snapshot blob.
--   local asm = require("lj.trace.asm")
--   local out = asm.assemble(J, ctx)            -- or nil, "nyi:OP"/"regalloc"
-- ctx = { layout = { tab_arr=, tab_asize=, tab_node=, tab_hmask=, tab_meta=,
--   node_size=, node_key=, node_val=, kind_TAB=, kind_STR=, kind_CLO=, up_v=,
--   up_val=, clo_uv=, str_len=, str_hash= }, exitState=, exitHandler=,
--   helpers = { name = address }, addr = optional fn(obj) -> raw address }
-- out = { code = bytes, loop = offset or nil, consts = { lua values },
--   consts64 = { 8-byte little-endian Values }, snap = { uint32 words },
--   nexit = number of exit stubs, slotops = spill accesses,
--   evictions = registers reclaimed by farthest-next-use eviction }
-- ABI: uint32_t trace(Value *base).  Every trace runs in one fixed native
-- frame (PLAN.md "Trace ABI"): the C entry prologue saves the callee saves,
-- reserves FRAME_BYTES (SPILL_SLOTS slots + alignment) and pins r14 = base.
-- Guards push their snapshot number and jump to one common exit that saves
-- all 16 GPRs and 16 XMMs into ExitState, calls the handler and returns its
-- value.  Trace-to-trace transfers (a patched exit into a side trace, a LINK
-- into a loop trace) are plain jmps to the target's body: the frame, r14 and
-- the spill offsets stay the same, and the last exit unwinds the one frame.
-- A LINK stores the final snapshot's slots (boxed) to the Lua stack first, so
-- the target's pre-roll SLOADs reload them.  A side trace inherits the
-- parent exit snapshot's live values in place: the head moves the parent's
-- registers/spill slots to the registers/slots the side trace's allocator
-- chose (asm_head_side's shuffle).  Internal branches are rel32; external
-- addresses use movabs.
-- Representation: NUM in XMM as the raw double, INT in a GPR (32-bit ops),
-- TAB/STR/FUNC/CDATA/PTR as raw unboxed pointers, NIL/FALSE/TRUE as constants.
-- Allocation: backwards single pass; a register is allocated at the last
-- (backward-first) use and kept until the definition.  When none is free the
-- live value with the farthest next use is evicted: its slot is written at
-- its (earlier) definition and a restore load follows the current
-- instruction; if no eviction is safe the new value gets an 8-byte spill
-- slot.  Constants rematerialize.  Live values are saved to their slots
-- around a call, as the GC stack scan requires.
-- PHIs: a PHI shares its right operand's register when possible, so the body
-- definition writes the loop-carried value in place.  Other back edges get a
-- parallel copy before the jmp, with cycles parked in a temporary slot;
-- entry moves run before the loop label and PHI registers stay reserved until
-- then.
-- FLOAD field ids (asm.FIELD): 1 ARR, 2 ASIZE (32-bit), 3 NODE,
-- 4 HMASK (32-bit), 5 META, 6 UV (up_val), 7 LEN (32-bit), 8 HASH (32-bit),
-- 9 CLOUV.  SLOAD.a / SSTORE.a name the 0-based stack slot [r14+8*a].  HREFK.b is a
-- KSLOT whose a/b are the key ref and node slot index.  AREF.a is a raw array
-- pointer and AREF.b a 0-based index; ALOAD/ASTORE use that address directly,
-- FREF is the address of a field (object + layout offset; used for the
-- Closure.uv pointer array, whose elements are not boxed Values).
-- HLOAD/HSTORE add node_val and ULOAD adds up_val.  CALLN/CALLL/CALLS take
-- their helper name from J.helper[ref] and their arguments from a right-nested
-- CARG chain (outermost CARG = last argument; 6 integer + 8 float max).
-- TNEW/TDUP/SNEW call ctx.helpers tabNew/tabDup/strNew.  TBAR calls
-- gcBarrierTab when the table's GCHead.mark (layout.gc_mark) equals the epoch
-- byte at layout.gc_epoch_addr, or the constant layout.gc_epoch.  Guarding
-- instructions find their snapshot in J.snap[ref] (1-based; the emitted exit
-- number is snap-1).  A KNUM/KINT/KGC/KPTR/KPRI reference is a constant and is
-- never allocated; KGC loads as a raw pointer, and is boxed only on stores
-- and snapshot restores.
local IR = require("lj.trace.ir")
local x64 = require("lj.trace.x64")
local T, OP, NAME = IR.T, IR.OP, IR.NAME
local REF_BIAS, GUARD = IR.REF_BIAS, IR.GUARD
local TWO32 = 4294967296
local QNAN_HI, SIGNQNAN_HI = 0x7FFC0000, 0xFFFC0000
local rawmath = package and package.loaded and package.loaded["lj.rawmath"]
	or math
local floor = rawmath.floor
local asm = {}
asm.FIELD = { ARR = 1, ASIZE = 2, NODE = 3, HMASK = 4, META = 5, UV = 6,
	LEN = 7, HASH = 8, CLOUV = 9, ACAP = 10, CLO_P = 11 }
local FIELD_KEY = {
	[1] = "tab_arr", [2] = "tab_asize", [3] = "tab_node", [4] = "tab_hmask",
	[5] = "tab_meta", [6] = "up_val", [7] = "str_len", [8] = "str_hash",
	[9] = "clo_uv", [10] = "tab_acap", [11] = "clo_p",
	-- FFI: the ctype and the payload/data pointer both live at fixed offsets
	-- in CData, CDataRef and VStruct (PLAN.md §FFI), so one field id serves
	-- all three; STRREF/str_data yields the address of a string's bytes.
	[12] = "cdata_ct", [13] = "cdata_data", [14] = "str_data",
}
-- ExitState layout, kept in sync with the struct in the C side.
local ES_GPR, ES_XMM, ES_SPILL, ES_EXITNO = 0, 128, 256, 264
asm.EXITSTATE = { gpr = ES_GPR, xmm = ES_XMM, spill = ES_SPILL, exitno = ES_EXITNO }
-- Registers.  r11/r10 and xmm14/xmm15 are reserved for temporaries; r14 is
-- BASE and rsp is the stack pointer, so neither is allocatable.
local GPRS = {
	x64.rax, x64.rcx, x64.rdx, x64.rbx, x64.rbp, x64.rsi, x64.rdi,
	x64.r8, x64.r9, x64.r12, x64.r13, x64.r15,
}
local XMMS = {}
for i = 0, 13 do XMMS[#XMMS + 1] = x64["xmm" .. i] end
local SAVE_GPR = { x64.rax, x64.rcx, x64.rdx, x64.rbx, x64.rbp, x64.rsi,
	x64.rdi, x64.r8, x64.r9, x64.r10, x64.r11, x64.r12, x64.r13, x64.r14,
	x64.r15 }
-- Every trace runs in the same native frame (PLAN.md "Trace ABI"): the C
-- entry prologue pushes the callee saves, reserves this fixed spill area and
-- pins r14 = BASE.  Trace-to-trace transfers are plain jmps into another
-- trace's body, so spill slots keep their offsets and a side trace reads the
-- parent's spilled values in place.  A trace that needs more than SPILL_SLOTS
-- slots aborts "nyi:spill".  The reservation is 8 mod 16: entry rsp is
-- 8 mod 16, six pushes leave it there, and the body level must be 16-aligned
-- at the call sites.
local SPILL_SLOTS = 256
local SFRAME = SPILL_SLOTS * 8 + 8
asm.SPILL_SLOTS = SPILL_SLOTS
asm.FRAME_BYTES = SFRAME
local GPR_N = { [0] = x64.rax, [1] = x64.rcx, [2] = x64.rdx, [3] = x64.rbx,
	[4] = x64.rsp, [5] = x64.rbp, [6] = x64.rsi, [7] = x64.rdi,
	[8] = x64.r8, [9] = x64.r9, [10] = x64.r10, [11] = x64.r11,
	[12] = x64.r12, [13] = x64.r13, [14] = x64.r14, [15] = x64.r15 }
local XMM_N = {}
for i = 0, 15 do XMM_N[i] = x64["xmm" .. i] end
local GSCR = { x64.r10, x64.r11 }
local XSCR = { x64.xmm14, x64.xmm15 }
local CC = {
	o = 0, no = 1, b = 2, ae = 3, e = 4, ne = 5, be = 6, a = 7,
	s = 8, ns = 9, p = 10, np = 11, l = 12, ge = 13, le = 14, g = 15,
}
local function nyi(what) error({ nyi = "nyi:" .. what }) end
local function failreg() error({ regalloc = true }) end
local function check(cond, msg) if not cond then error({ asmerr = msg }) end end
local function basetype(t) return t % 32 end
local function isguard(t) return t >= GUARD end
local function classOf(t)
	local b = t % 32
	if b == T.NUM then return "xmm" end
	if b == T.NIL or b == T.FALSE or b == T.TRUE then return "pri" end
	return "gpr"
end
local function le32(v)
	local out = {}
	for k = 1, 4 do
		local lo = v % 256
		out[k] = string.char(lo)
		v = (v - lo) / 256
	end
	return table.concat(out)
end
local function le64(hi, lo) return le32(lo) .. le32(hi) end
--- Split an address-like value into 32-bit halves.  Accepts a number, an
--- {hi=,lo=} table, a "0x..." string, or an 8-byte little-endian string.
local function splitAddress(v)
	if type(v) == "number" then
		local lo = v % TWO32
		return (v - lo) / TWO32, lo
	elseif type(v) == "table" then
		return v.hi or 0, v.lo or 0
	elseif type(v) == "string" then
		local hex = v:match("^0[xX](%x+)$")
		if hex then
			hex = string.rep("0", 16 - #hex) .. hex
			return tonumber(hex:sub(1, 8), 16), tonumber(hex:sub(9, 16), 16)
		elseif #v == 8 then
			return v:byte(5) + v:byte(6) * 256 + v:byte(7) * 65536
				+ v:byte(8) * 16777216,
				v:byte(1) + v:byte(2) * 256 + v:byte(3) * 65536
				+ v:byte(4) * 16777216
		end
	end
	error({ asmerr = "asm: bad address " .. tostring(v) })
end
local function rawAddress(S, v)
	if type(v) == "number" or type(v) == "string" then
		return splitAddress(v)
	elseif type(v) == "table" and (v.hi or v.lo) then
		return splitAddress(v)
	end
	-- A real GC object: ask the caller for its address.
	if S.ctx.addr then
		local ok, r = pcall(S.ctx.addr, v)
		if ok and r ~= nil then return splitAddress(r) end
	end
	nyi("address of a non-numeric constant")
end
--- The boxed Value bits of a GC constant: pointer | SIGN | QNAN.
local function boxedAddress(S, v)
	local hi, lo = rawAddress(S, v)
	return (hi % 65536) + SIGNQNAN_HI, lo
end
local function itemBytes(ib, fn)
	local b = x64.new()
	fn(b)
	ib[#ib + 1] = { t = "b", s = b:bytes() }
end
local function itemJcc(ib, cond, label)
	ib[#ib + 1] = { t = "j", cc = CC[cond], n = label }
end
local function itemJmp(ib, label) ib[#ib + 1] = { t = "j", n = label } end
local function itemLabel(ib, name) ib[#ib + 1] = { t = "l", n = name } end
local function regKey(r) return (r.kind == "xmm" and 16 or 0) + r.n end
local function freeSet(S, cls) return cls == "xmm" and S.freeX or S.freeG end
local function newState(J, ctx)
	local S = {
		J = J, ctx = ctx, layout = ctx.layout,
		reg = {}, slot = {}, next = {},
		body = {}, phi = {}, phiTmp = {}, phiEntry = {},
		phiAdopt = {}, phiCopy = {}, phiSlotOwn = {}, lateSlot = {},
		cross = {},
		loopRef = nil, lastPhi = 0, nslots = 0,
		restores = {}, evictions = 0, slotOps = 0, evictOk = false,
		constVals = {}, const64 = {}, constIndex = {}, snapOut = {},
		snapDone = {}, lbl = 0, link = nil,
		-- Snapshots are per guard (as every exit is): guards that share the
		-- recorder's snapshot number may still have different live locations,
		-- so each guard ref gets its own exit blob entry (and exit stub).
		snapOf = {}, snapUsed = {}, snapSrc = {}, nsnap = #J.snaps,
	}
	S.freeG, S.freeX = {}, {}
	for _, r in ipairs(GPRS) do S.freeG[r.n] = true end
	for _, r in ipairs(XMMS) do S.freeX[r.n] = true end
	return S
end
local function newSlot(S)
	if S.nslots >= SPILL_SLOTS then nyi("spill") end
	local n = S.nslots
	S.nslots = n + 1
	return n
end
local function slotMem(S, slot) return x64.mem(x64.rsp, slot * 8) end
-- Allocate a register for a value used at `pos`.  With no free register the
-- live value with the farthest next use is evicted: its slot is written at its
-- (earlier) definition and a restore load is queued for after the current
-- instruction, exactly like lj_asm.c's ra_restore/ra_spill backwards.
local function alloc(S, cls, pos)
	local list = cls == "xmm" and XMMS or GPRS
	local fs = freeSet(S, cls)
	for _, r in ipairs(list) do
		if fs[r.n] then
			fs[r.n] = nil
			return r
		end
	end
	if S.evictOk and pos then
		local victim, far
		for ref, r in pairs(S.reg) do
			local n = S.next[ref]
			if ref < pos and n and n > pos and not S.phiAdopt[regKey(r)]
				and not S.cross[ref] and not S.lateSlot[ref]
				and classOf(S.J.t[ref]) == cls
				and (not far or n > far) then
				victim, far = ref, n
			end
		end
		if victim then
			local r = S.reg[victim]
			if not S.slot[victim] then S.slot[victim] = newSlot(S) end
			S.reg[victim] = nil
			S.restores[#S.restores + 1] = {
				reg = r, slot = S.slot[victim], cls = classOf(S.J.t[victim]),
			}
			S.evictions = S.evictions + 1
			return r
		end
	end
	return nil
end
local function freeReg(S, r)
	if r then freeSet(S, r.kind)[r.n] = true end
end
local function touch(S, ref, cls, pos)
	if type(ref) ~= "number" then return nil end
	if ref < REF_BIAS then return nil end
	S.next[ref] = pos
	if S.reg[ref] then return S.reg[ref] end
	if S.slot[ref] then return nil end
	local r = alloc(S, cls, pos)
	if r then
		S.reg[ref] = r
	else
		S.slot[ref] = newSlot(S)
	end
	return S.reg[ref]
end
local function scratch(S, cls, used)
	local list = cls == "xmm" and XSCR or GSCR
	for _, r in ipairs(list) do
		if not used[r.n] then
			used[r.n] = true
			return r
		end
	end
	local pool = cls == "xmm" and XMMS or GPRS
	local fs = freeSet(S, cls)
	for _, r in ipairs(pool) do
		if fs[r.n] and not used[r.n] then
			used[r.n] = true
			return r
		end
	end
	failreg()
end
local function isConst(S, ref) return type(ref) == "number" and S.J.kref[ref] == true end
--- Load the boxed Value (or raw pointer for KPTR) of `ref` into GPR `dst`.
local function loadConstGPR(S, b, dst, ref)
	local J = S.J
	local op, v = J.op[ref], J.kvals[ref]
	if op == IR.OP.KINT then
		x64.mov(b, dst, v)
	elseif op == IR.OP.KNUM then
		error({ asmerr = "asm: KNUM in a GPR context" })
	elseif op == IR.OP.KNULL then
		x64.mov(b, dst, 0)
	elseif op == IR.OP.KPRI then
		local n = v == nil and 1 or (v == false and 2 or 3)
		x64.movabs(b, dst, x64.imm64(QNAN_HI, n))
	elseif op == IR.OP.KGC or op == IR.OP.KPTR then
		-- Objects live in GPRs as raw unboxed pointers; addresses are always
		-- materialized with movabs.
		local hi, lo = rawAddress(S, v)
		x64.movabs(b, dst, x64.imm64(hi, lo))
	else
		error({ asmerr = "asm: bad constant " .. tostring(op) })
	end
end
-- A double from C memory or a foreign return must not carry a NaN pattern
-- that collides with lj's Value tags (lj.h NUM_CANON_NAN): the interpreter
-- canonicalises it on the same path, and a raw signalling NaN could otherwise
-- be mistaken for an object once it reaches a stack slot.
local function canonNum(S, ib, reg)
	local skip = "nan" .. (S.lbl + 1)
	S.lbl = S.lbl + 1
	itemBytes(ib, function(b)
		x64.ucomisd(b, reg, reg)
	end)
	itemJcc(ib, "np", skip)
	itemBytes(ib, function(b)
		x64.movabs(b, x64.r11, x64.imm64(0x7FF80000, 0))
		x64.movq(b, reg, x64.r11)
	end)
	itemLabel(ib, skip)
end

local function storeSlot(S, ib, cls, r, slot)
	S.slotOps = S.slotOps + 1
	local m = slotMem(S, slot)
	if cls == "xmm" then
		itemBytes(ib, function(b) x64.movsd(b, m, r) end)
	else
		itemBytes(ib, function(b) x64.mov(b, m, r) end)
	end
end
local function loadSlot(S, ib, cls, r, slot)
	S.slotOps = S.slotOps + 1
	local m = slotMem(S, slot)
	if cls == "xmm" then
		itemBytes(ib, function(b) x64.movsd(b, r, m) end)
	else
		itemBytes(ib, function(b) x64.mov(b, r, m) end)
	end
end
-- fetchInto returns a temporary (not the owner's register) for constants and
-- spilled values; such a temporary may be reused as the operation's target.
local function scratchRef(S, ref)
	return not (type(ref) == "number" and ref >= REF_BIAS and S.reg[ref])
end
-- Spill every live register value (except `exclude`) to its slot and return
-- the saved refs.  Caller-saved registers do not survive a C call, and the
-- GC's conservative stack scan must see every GC reference in memory.
local function saveLive(S, ib, exclude)
	local saved = {}
	for ref = REF_BIAS, S.J.nins - 1 do
		local r = S.reg[ref]
		if r and ref ~= exclude then
			if not S.slot[ref] then S.slot[ref] = newSlot(S) end
			S.lateSlot[ref] = true
			storeSlot(S, ib, classOf(S.J.t[ref]), r, S.slot[ref])
			saved[#saved + 1] = ref
		end
	end
	return saved
end
local function reloadLive(S, ib, saved)
	for _, ref in ipairs(saved) do
		loadSlot(S, ib, classOf(S.J.t[ref]), S.reg[ref], S.slot[ref])
	end
end
-- The real fetch: writes into the current instruction's item list.
local function fetchInto(S, ib, ref, cls, used)
	if isConst(S, ref) then
		local r = scratch(S, cls, used)
		used[r.n] = true
		if cls == "xmm" then
			local hi, lo = IR.numbits(S.J.kvals[ref])
			local g = scratch(S, "gpr", used)
			itemBytes(ib, function(b)
				x64.movabs(b, g, x64.imm64(hi, lo))
				x64.movq(b, r, g)
			end)
		else
			itemBytes(ib, function(b) loadConstGPR(S, b, r, ref) end)
		end
		return r
	end
	local r = S.reg[ref]
	if r then
		if used[r.n] then
			local t = scratch(S, cls, used)
			used[t.n] = true
			itemBytes(ib, function(b)
				if cls == "xmm" then x64.movsd(b, t, r) else x64.mov(b, t, r) end
			end)
			return t
		end
		used[r.n] = true
		return r
	end
	local slot = S.slot[ref]
	if not slot then
		error({ asmerr = "asm: value " .. tostring(ref) .. " has no location" })
	end
	local t = scratch(S, cls, used)
	used[t.n] = true
	loadSlot(S, ib, cls, t, slot)
	return t
end
local function putResult(S, ib, ref, cls, r)
	local d = S.reg[ref]
	local slot = S.slot[ref]
	if d then
		if d.n ~= r.n then
			itemBytes(ib, function(b)
				if cls == "xmm" then x64.movsd(b, d, r) else x64.mov(b, d, r) end
			end)
		end
	elseif slot then
		storeSlot(S, ib, cls, r, slot)
	end
end
local function const64(S, ref)
	local op, v = S.J.op[ref], S.J.kvals[ref]
	if op == IR.OP.KPRI then
		return le64(QNAN_HI, v == nil and 1 or (v == false and 2 or 3))
	elseif op == IR.OP.KGC then
		return le64(boxedAddress(S, v))
	elseif op == IR.OP.KPTR then
		return le64(rawAddress(S, v))
	elseif op == IR.OP.KNUM or op == IR.OP.KINT then
		return le64(IR.numbits(v))
	elseif op == IR.OP.KNULL then
		return le64(0, 0)
	end
	error({ asmerr = "asm: bad snapshot constant" })
end
local function constIndex(S, ref)
	local idx = S.constIndex[ref]
	if idx ~= nil then return idx end
	if not isConst(S, ref) then
		nyi("non-constant frame closure")
	end
	idx = #S.constVals
	S.constVals[idx + 1] = S.J.kvals[ref]
	S.const64[idx + 1] = const64(S, ref)
	S.constIndex[ref] = idx
	return idx
end
--- The exit snapshot number for guard `ref`, given the recorder's snapshot
--- `baseSn`.  The first guard asking for `baseSn` keeps its number; every
--- later guard that shares it gets a fresh entry cloned from the same pc,
--- frames and entry refs, so its own (possibly different) live locations are
--- encoded under its own exit number.
local function snapFor(S, ref, baseSn)
	local sn = S.snapOf[ref]
	if sn then return sn end
	if baseSn < 1 or baseSn > #S.J.snaps then
		error({ asmerr = "asm: bad snapshot index" })
	end
	if not S.snapUsed[baseSn] then
		sn = baseSn
		S.snapUsed[baseSn] = ref
	else
		S.nsnap = S.nsnap + 1
		sn = S.nsnap
	end
	S.snapOf[ref] = sn
	S.snapSrc[sn] = S.J.snaps[baseSn]
	return sn
end

local function snapNo(S, ref)
	local J = S.J
	local s = J.snap and J.snap[ref]
	if not s and J.snapno then s = J.snapno[ref] end
	if not s then nyi("guard without snapshot") end
	return snapFor(S, ref, s)
end
local function exitLabel(sn) return "exit" .. (sn - 1) end
--- Encode one snapshot entry as {slot, kind, loc}.  Allocates a spill slot
--- for a live value that has no location yet (its definition will store).
local function snapEntry(S, slot, ref)
	local J = S.J
	if isConst(S, ref) then
		local op, v = J.op[ref], J.kvals[ref]
		if op == IR.OP.KPRI then
			local n = v == nil and 0 or (v == false and 1 or 2)
			return slot * 65536 + 4096 + n
		end
		return slot * 65536 + constIndex(S, ref)
	end
	local t = J.t[ref]
	local tt = basetype(t)
	local r, sp = S.reg[ref], S.slot[ref]
	if not r and not sp then
		sp = newSlot(S)
		S.slot[ref] = sp
	end
	local kind, loc
	if tt == T.NUM then
		kind, loc = r and 4 or 7, r and r.n or sp
	elseif tt == T.INT then
		kind, loc = r and 3 or 6, r and r.n or sp
	elseif tt == T.NIL or tt == T.FALSE or tt == T.TRUE then
		error({ asmerr = "asm: priority value in a snapshot without a constant" })
	else
		kind, loc = r and 2 or 5, r and r.n or sp
	end
	return slot * 65536 + kind * 4096 + loc
end
--- Encode snapshot `sn` (1-based) as uint32 words, using the current register
--- assignment.  Called at the guard, after touching the snapshot refs.
local function encodeSnap(S, ref, sn)
	if S.snapDone[sn] then return end
	local J = S.J
	local snap = S.snapSrc[sn] or J.snaps[sn]
	local words = { snap.pc, #snap.frames, #snap.entries }
	for _, f in ipairs(snap.frames) do
		local cw = f[1]
		if type(cw) == "number" and cw < 0 then
			-- A frame the recorder entered virtually: its closure is the call
			-- slot's value, restored from that slot's snapshot entry before
			-- the frame is rebuilt (bit 31 marks the slot form, as
			-- vm/trace.c's frameClosure reads it).
			words[#words + 1] = 0x80000000 + (-cw - 1)
		else
			words[#words + 1] = constIndex(S, cw)
		end
		words[#words + 1] = f[2]
		words[#words + 1] = f[3]
	end
	for _, e in ipairs(snap.entries) do
		words[#words + 1] = snapEntry(S, e[1], e[2])
	end
	S.snapOut[sn] = words
	S.snapDone[sn] = true
end
--- Touch every ref a snapshot names, so each gets a register or spill slot.
local function touchSnap(S, ref, sn)
	local entries = (S.snapSrc[sn] or S.J.snaps[sn]).entries
	for _, e in ipairs(entries) do
		local iref = e[2]
		if type(iref) == "number" and iref >= REF_BIAS then
			touch(S, iref, classOf(S.J.t[iref]), ref)
		end
	end
end
local KIND_KEY = { [T.TAB] = "kind_TAB", [T.STR] = "kind_STR",
	[T.FUNC] = "kind_CLO", [T.CDATA] = "kind_CD" }
local function kindField(S, tt)
	local v = S.layout[KIND_KEY[tt]]
	if v == nil then nyi("object kind for " .. tostring(IR.typeName(tt))) end
	return v
end
--- Emit a load of a NaN-boxed Value at [addr + off], checking and converting
--- to the representation of J.t[ref].
local function typedLoad(S, ib, addr, off, ref)
	local J = S.J
	local t = J.t[ref]
	local tt, g = t % 32, isguard(t)
	local d, slot = S.reg[ref], S.slot[ref]
	local exit = g and exitLabel(snapNo(S, ref)) or nil
	local used, m = { [addr.n] = true }, x64.mem(addr, off)
	local function sc()
		local r = scratch(S, "gpr", used)
		used[r.n] = true
		return r
	end
	local function testNum(raw)
		local tmp = sc()
		itemBytes(ib, function(b)
			x64.mov(b, tmp, raw); x64.shr(b, tmp, 48)
			x64.band32(b, tmp, 0x7FFC); x64.cmp32(b, tmp, 0x7FFC)
		end)
		itemJcc(ib, "e", exit)
		return tmp
	end
	if tt == T.NUM then
		local xd = d or (slot and x64.xmm14)
		if g then
			local raw = sc()
			itemBytes(ib, function(b) x64.mov(b, raw, m) end)
			testNum(raw)
			if xd then itemBytes(ib, function(b) x64.movq(b, xd, raw) end) end
		elseif xd then
			itemBytes(ib, function(b) x64.movsd(b, xd, m) end)
		end
		if xd and not d then storeSlot(S, ib, "xmm", xd, slot) end
	elseif tt == T.INT then
		if g then
			local raw = sc()
			itemBytes(ib, function(b) x64.mov(b, raw, m) end)
			local tmp = testNum(raw)
			itemBytes(ib, function(b)
				x64.movq(b, x64.xmm14, raw); x64.cvttsd2si32(b, tmp, x64.xmm14)
				x64.cvtsi2sd32(b, x64.xmm15, tmp); x64.ucomisd(b, x64.xmm15, x64.xmm14)
			end)
			itemJcc(ib, "p", exit); itemJcc(ib, "ne", exit)
			putResult(S, ib, ref, "gpr", tmp)
		else
			local dst = d or (slot and sc())
			if dst then
				itemBytes(ib, function(b) x64.cvttsd2si32(b, dst, m) end)
				if not d then storeSlot(S, ib, "gpr", dst, slot) end
			end
		end
	elseif tt == T.TAB or tt == T.STR or tt == T.FUNC or tt == T.CDATA
		or tt == T.PTR then
		local raw = d or sc()
		itemBytes(ib, function(b) x64.mov(b, raw, m) end)
		local tmp
		if g then
			tmp = sc()
			itemBytes(ib, function(b)
				x64.mov(b, tmp, raw); x64.shr(b, tmp, 48)
				x64.band32(b, tmp, 0xFFFC); x64.cmp32(b, tmp, 0xFFFC)
			end)
			itemJcc(ib, "ne", exit)
		end
		itemBytes(ib, function(b) x64.shl(b, raw, 16); x64.shr(b, raw, 16) end)
		if g and tt == T.FUNC then
			-- T.FUNC covers every callable object kind: Lua closures, C
			-- natives and bound FFI functions (a native function read as a
			-- value must not exit every iteration).
			local k = kindField(S, tt)
			local kn, kf = S.layout.kind_NAT, S.layout.kind_FFN
			if kn == nil or kf == nil then nyi("function kinds") end
			local ok = "k" .. (S.lbl + 1); S.lbl = S.lbl + 1
			itemBytes(ib, function(b)
				x64.movzxb(b, tmp, x64.mem(raw, 0)); x64.cmp32(b, tmp, k, "imm8")
			end)
			itemJcc(ib, "e", ok)
			itemBytes(ib, function(b) x64.cmp32(b, tmp, kn, "imm8") end)
			itemJcc(ib, "e", ok)
			itemBytes(ib, function(b) x64.cmp32(b, tmp, kf, "imm8") end)
			itemJcc(ib, "ne", exit)
			itemLabel(ib, ok)
		elseif g and tt ~= T.PTR then
			local k = kindField(S, tt)
			itemBytes(ib, function(b)
				x64.movzxb(b, tmp, x64.mem(raw, 0)); x64.cmp32(b, tmp, k, "imm8")
			end)
			if tt == T.CDATA and S.layout.kind_CDV ~= nil
				and S.layout.kind_VSTRUCT ~= nil then
				-- Every cdata-like object (owned cdata, a reference view, a
				-- value struct and a ctype used as a constructor) shares the
				-- object kind space; the recorder guards the ctype pointer
				-- itself where it matters.
				local ok = "cd" .. (S.lbl + 1); S.lbl = S.lbl + 1
				itemJcc(ib, "e", ok)
				itemBytes(ib, function(b)
					x64.cmp32(b, tmp, S.layout.kind_CDV, "imm8")
				end)
				itemJcc(ib, "e", ok)
				itemBytes(ib, function(b)
					x64.cmp32(b, tmp, S.layout.kind_VSTRUCT, "imm8")
				end)
				itemJcc(ib, "e", ok)
				if S.layout.kind_CT ~= nil then
					itemBytes(ib, function(b)
						x64.cmp32(b, tmp, S.layout.kind_CT, "imm8")
					end)
					itemJcc(ib, "e", ok)
				end
				itemJcc(ib, "ne", exit)
				itemLabel(ib, ok)
			else
				itemJcc(ib, "ne", exit)
			end
		end
		putResult(S, ib, ref, "gpr", raw)
	elseif tt == T.NIL or tt == T.FALSE or tt == T.TRUE then
		if g then
			local raw, tmp = sc(), sc()
			local n = tt == T.NIL and 1 or (tt == T.FALSE and 2 or 3)
			itemBytes(ib, function(b)
				x64.mov(b, raw, m); x64.movabs(b, tmp, x64.imm64(QNAN_HI, n))
				x64.cmp(b, raw, tmp)
			end)
			itemJcc(ib, "ne", exit)
		end
	else
		nyi("SLOAD type " .. tostring(IR.typeName(tt)))
	end
end

local function typedStore(S, ib, addr, off, vref)
	local tt = S.J.t[vref] % 32
	local m, used = x64.mem(addr, off), { [addr.n] = true }
	if tt == T.NUM then
		local x = fetchInto(S, ib, vref, "xmm", used)
		itemBytes(ib, function(b) x64.movsd(b, m, x) end)
	elseif tt == T.INT then
		local g = fetchInto(S, ib, vref, "gpr", used)
		itemBytes(ib, function(b)
			x64.cvtsi2sd32(b, x64.xmm14, g); x64.movsd(b, m, x64.xmm14)
		end)
	elseif tt == T.TAB or tt == T.STR or tt == T.FUNC or tt == T.CDATA then
		local g = fetchInto(S, ib, vref, "gpr", used)
		local hi, lo = boxedAddress(S, 0)
		local mask = (g.n ~= x64.r11.n and addr.n ~= x64.r11.n)
			and x64.r11 or scratch(S, "gpr", used)
		itemBytes(ib, function(b)
			x64.movabs(b, mask, x64.imm64(hi, lo))
			x64.bor(b, g, mask)
			x64.mov(b, m, g)
		end)
	elseif tt == T.PTR then
		local g = fetchInto(S, ib, vref, "gpr", used)
		itemBytes(ib, function(b) x64.mov(b, m, g) end)
	elseif tt == T.NIL or tt == T.FALSE or tt == T.TRUE then
		local n = tt == T.NIL and 1 or (tt == T.FALSE and 2 or 3)
		local g = scratch(S, "gpr", used)
		itemBytes(ib, function(b)
			x64.movabs(b, g, x64.imm64(QNAN_HI, n)); x64.mov(b, m, g)
		end)
	else
		nyi("store type " .. tostring(IR.typeName(tt)))
	end
end

local handlers = {}
-- Arithmetic: two-operand three-address lowering.
local function binaryGPR(S, ib, ref, opcode, immOk, force)
	local J = S.J
	local a, b = J.a[ref], J.b[ref]
	touch(S, a, "gpr", ref)
	touch(S, b, "gpr", ref)
	local live = S.reg[ref] or S.slot[ref]
	local d = S.reg[ref]
	local used = {}
	if not live and not force then return end
	-- Immediate form when b is a constant and a is not.
	if immOk ~= false and isConst(S, b) and J.op[b] == IR.OP.KINT then
		local imm = J.kvals[b]
		local ar = fetchInto(S, ib, a, "gpr", used)
		local target = d
		if not target then
			if scratchRef(S, a) then target = ar
			else target = scratch(S, "gpr", used); used[target.n] = true end
		end
		itemBytes(ib, function(buf)
			if target.n ~= ar.n then x64.mov(buf, target, ar) end
			opcode(buf, target, imm, "imm8")
		end)
		putResult(S, ib, ref, "gpr", target)
		return
	end
	local ar = fetchInto(S, ib, a, "gpr", used)
	local br = fetchInto(S, ib, b, "gpr", used)
	local target = d
	if not target then
		if scratchRef(S, a) then target = ar
		else target = scratch(S, "gpr", used); used[target.n] = true end
	end
	itemBytes(ib, function(buf)
		if target.n ~= ar.n then x64.mov(buf, target, ar) end
		opcode(buf, target, br)
	end)
	putResult(S, ib, ref, "gpr", target)
end
local function unaryGPR(S, ib, ref, opcode)
	local J = S.J
	local a = J.a[ref]
	touch(S, a, "gpr", ref)
	local live = S.reg[ref] or S.slot[ref]
	if not live then return end
	local d = S.reg[ref]
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local target = d
	if not target then
		if scratchRef(S, a) then target = ar
		else target = scratch(S, "gpr", used) end
	end
	itemBytes(ib, function(buf)
		if target.n ~= ar.n then x64.mov(buf, target, ar) end
		opcode(buf, target)
	end)
	putResult(S, ib, ref, "gpr", target)
end
-- SSE binary op with three-address lowering.
local function binaryXMM(S, ib, ref, opcode)
	local J = S.J
	local a, b = J.a[ref], J.b[ref]
	touch(S, a, "xmm", ref)
	touch(S, b, "xmm", ref)
	local live = S.reg[ref] or S.slot[ref]
	if not live then return end
	local d = S.reg[ref]
	local used = {}
	local ar = fetchInto(S, ib, a, "xmm", used)
	if d then used[d.n] = true end
	local br = fetchInto(S, ib, b, "xmm", used)
	local target = d
	if not target then
		if scratchRef(S, a) then target = ar
		else target = scratch(S, "xmm", used); used[target.n] = true end
	end
	itemBytes(ib, function(buf)
		if target.n ~= ar.n then x64.movsd(buf, target, ar) end
		opcode(buf, target, br)
	end)
	putResult(S, ib, ref, "xmm", target)
end
local function unaryXMM(S, ib, ref, opcode)
	local J = S.J
	local a = J.a[ref]
	touch(S, a, "xmm", ref)
	local live = S.reg[ref] or S.slot[ref]
	if not live then return end
	local d = S.reg[ref]
	local used = {}
	local ar = fetchInto(S, ib, a, "xmm", used)
	local target = d
	if not target then
		if scratchRef(S, a) then target = ar
		else target = scratch(S, "xmm", used) end
	end
	itemBytes(ib, function(buf)
		if target.n ~= ar.n then x64.movsd(buf, target, ar) end
		opcode(buf, target)
	end)
	putResult(S, ib, ref, "xmm", target)
end
--- Number comparison guard.  `name` is the IR op; NaN takes the exit for the
--- ordered comparisons, matching lj_record/LuaJIT.
local function numGuard(S, ib, name, aReg, bReg, exit)
	local lbl = "c" .. (S.lbl + 1); S.lbl = S.lbl + 1
	itemBytes(ib, function(b) x64.ucomisd(b, aReg, bReg) end)
	if name == "LT" then
		itemJcc(ib, "p", exit); itemJcc(ib, "ae", exit)
	elseif name == "GE" then
		itemJcc(ib, "b", exit)
	elseif name == "LE" then
		itemJcc(ib, "p", exit); itemJcc(ib, "a", exit)
	elseif name == "GT" then
		itemJcc(ib, "be", exit)
	elseif name == "EQ" then
		itemJcc(ib, "p", exit); itemJcc(ib, "ne", exit)
	elseif name == "NE" then
		itemJcc(ib, "p", lbl); itemJcc(ib, "e", exit); itemLabel(ib, lbl)
	elseif name == "ULT" then
		itemJcc(ib, "ae", exit)
	elseif name == "UGE" then
		itemJcc(ib, "p", lbl); itemJcc(ib, "b", exit); itemLabel(ib, lbl)
	elseif name == "ULE" then
		itemJcc(ib, "p", lbl); itemJcc(ib, "a", exit); itemLabel(ib, lbl)
	elseif name == "UGT" or name == "ABC" then
		itemJcc(ib, "p", lbl); itemJcc(ib, "be", exit); itemLabel(ib, lbl)
	else
		nyi("compare " .. name)
	end
end
--- Materialize a 0/1 integer compare result (non-guard compares).  Ordered
--- comparisons AND in "not parity" so a NaN result is false; the unordered
--- ones OR in "parity".  The registers are zeroed before the compare because
--- setcc reads the flags and xor would destroy them.
local NUM_BOOL = {
	LT = { "b", "andnp" }, GE = { "ae", "andnp" }, LE = { "be", "andnp" },
	GT = { "a", "andnp" }, EQ = { "e", "andnp" }, NE = { "ne", "orp" },
	ULT = { "b", nil }, UGE = { "ae", "orp" }, ULE = { "be", nil },
	UGT = { "a", "orp" }, ABC = { "a", "orp" },
}
local function materializeNum(S, ib, name, aReg, bReg, d)
	local spec = NUM_BOOL[name]
	if not spec then nyi("compare " .. name) end
	local used = { [d.n] = true }
	local t = spec[2] and scratch(S, "gpr", used) or nil
	itemBytes(ib, function(b)
		x64.bxor32(b, d, d)
		if t then x64.bxor32(b, t, t) end
		x64.ucomisd(b, aReg, bReg)
	end)
	itemBytes(ib, function(b)
		x64.setcc(b, spec[1], d)
		if t then x64.setcc(b, spec[2] == "andnp" and "np" or "p", t) end
	end)
	if spec[2] == "andnp" then
		itemBytes(ib, function(b) x64.band32(b, d, t) end)
	elseif spec[2] == "orp" then
		itemBytes(ib, function(b) x64.bor32(b, d, t) end)
	end
end
local GPR_CMP_FAIL = {
	LT = "ge", GE = "l", LE = "g", GT = "le", EQ = "ne", NE = "e",
	ULT = "ae", UGE = "b", ULE = "a", UGT = "be", ABC = "be",
}
local GPR_CMP_SET = {
	LT = "l", GE = "ge", LE = "le", GT = "g", EQ = "e", NE = "ne",
	ULT = "b", UGE = "ae", ULE = "be", UGT = "a", ABC = "a",
}
local function isPtrType(tt)
	return tt == T.TAB or tt == T.STR or tt == T.FUNC or tt == T.CDATA
		or tt == T.PTR
end
local function isPriType(tt)
	return tt == T.NIL or tt == T.FALSE or tt == T.TRUE
end
local function emitCompare(S, i)
	local J = S.J
	local ib = {}
	S.body[i] = ib
	local name = NAME[J.op[i]]
	local a, b = J.a[i], J.b[i]
	local g = isguard(J.t[i])
	local at, bt = basetype(J.t[a]), basetype(J.t[b])
	local cls
	if at == T.NUM and bt == T.NUM then
		cls = "xmm"
	elseif (at == T.I64 or at == T.U64) and (bt == T.I64 or bt == T.U64) then
		cls = "gpr"
	elseif at == T.INT and bt == T.INT then
		cls = "gpr"
	elseif (isPtrType(at) or isPriType(at))
		and (isPtrType(bt) or isPriType(bt)) then
		cls = "gpr"
		if name ~= "EQ" and name ~= "NE" then nyi("pointer compare " .. name) end
	else
		nyi("compare " .. name .. " operand types")
	end
	local sn, exit
	if g then
		sn = snapNo(S, i)
		exit = exitLabel(sn)
		touchSnap(S, i, sn)
	end
	if isPriType(at) and not isConst(S, a) then nyi("priority value operand") end
	if isPriType(bt) and not isConst(S, b) then nyi("priority value operand") end
	touch(S, a, cls, i)
	touch(S, b, cls, i)
	local d = S.reg[i]
	if not g and not d and not S.slot[i] then return end
	local used = {}
	if d then used[d.n] = true end
	local ar = fetchInto(S, ib, a, cls, used)
	local br = fetchInto(S, ib, b, cls, used)
	local wide = isPtrType(at) or isPtrType(bt) or isPriType(at) or isPriType(bt)
		or at == T.I64 or at == T.U64 or bt == T.I64 or bt == T.U64
	if g then
		if cls == "xmm" then
			numGuard(S, ib, name, ar, br, exit)
		else
			itemBytes(ib, function(b2)
				if wide then x64.cmp(b2, ar, br)
				else x64.cmp32(b2, ar, br) end
			end)
			local fail = GPR_CMP_FAIL[name]
			if not fail then nyi("compare " .. name) end
			itemJcc(ib, fail, exit)
		end
	else
		local gd = d or scratch(S, "gpr", used)
		if cls == "xmm" then
			materializeNum(S, ib, name, ar, br, gd)
		else
			itemBytes(ib, function(b2) x64.bxor32(b2, gd, gd) end)
			itemBytes(ib, function(b2)
				if wide then x64.cmp(b2, ar, br)
				else x64.cmp32(b2, ar, br) end
			end)
			itemBytes(ib, function(b2)
				x64.setcc(b2, GPR_CMP_SET[name], gd)
			end)
		end
		putResult(S, ib, i, "gpr", gd)
	end
	if g then encodeSnap(S, i, sn) end
end
handlers[OP.SLOAD] = function(S, i)
	local ib = {}
	S.body[i] = ib
	local J = S.J
	-- An inherited SLOAD arrives in the parent's register or spill slot; the
	-- side-trace head moves it to the location the allocator chose, so there
	-- is no load and no guard here (PLAN.md "Side traces").
	if J.inherit and J.inherit[i] then return end
	typedLoad(S, ib, x64.r14, J.a[i] * 8, i)
	if isguard(J.t[i]) then encodeSnap(S, i, snapNo(S, i)) end
end
handlers[OP.FLOAD] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, fid = J.a[i], J.b[i]
	local key = FIELD_KEY[fid]
	if not key then nyi("FLOAD field " .. tostring(fid)) end
	local off = S.layout[key]
	if off == nil then error({ asmerr = "asm: layout missing " .. key }) end
	touch(S, a, "gpr", i)
	if not (S.reg[i] or S.slot[i]) then return end
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local tt = basetype(J.t[i])
	local d = S.reg[i]
	if d then
		if tt == T.INT then
			itemBytes(ib, function(b) x64.mov32(b, d, x64.mem(ar, off)) end)
		elseif tt == T.NUM then
			itemBytes(ib, function(b) x64.movsd(b, d, x64.mem(ar, off)) end)
		else
			itemBytes(ib, function(b) x64.mov(b, d, x64.mem(ar, off)) end)
		end
	else
		local t = scratch(S, "gpr", used)
		itemBytes(ib, function(b)
			if tt == T.INT then x64.mov32(b, t, x64.mem(ar, off))
			else x64.mov(b, t, x64.mem(ar, off)) end
		end)
		storeSlot(S, ib, "gpr", t, S.slot[i])
	end
end
handlers[OP.FREF] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, fid = J.a[i], J.b[i]
	local key = FIELD_KEY[fid]
	if not key then nyi("FREF field " .. tostring(fid)) end
	local off = S.layout[key]
	if off == nil then error({ asmerr = "asm: layout missing " .. key }) end
	touch(S, a, "gpr", i)
	if not (S.reg[i] or S.slot[i]) then return end
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local d = S.reg[i] or scratch(S, "gpr", used)
	itemBytes(ib, function(b) x64.lea(b, d, x64.mem(ar, off)) end)
	putResult(S, ib, i, "gpr", d)
end
handlers[OP.AREF] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, b = J.a[i], J.b[i]
	-- Fold `AREF base (SUB idx k)` into the displacement: Lua's 1-based array
	-- index then costs no separate subtract (the inner-loop hot path).
	local scale = J.ascale and J.ascale[i] or 8
	local idx, disp = b, 0
	if scale == 8 and J.op[b] == OP.SUB and basetype(J.t[b]) == T.INT then
		local sb, k = J.a[b], J.b[b]
		if isConst(S, k) and J.op[k] == IR.OP.KINT
			and basetype(J.t[sb]) == T.INT then
			local d = J.kvals[k]
			if type(d) == "number" and d == floor(d)
				and d >= -16777216 and d <= 16777216 then
				idx, disp = sb, -8 * d
			end
		end
	end
	touch(S, a, "gpr", i)
	touch(S, idx, "gpr", i)
	if not (S.reg[i] or S.slot[i]) then return end
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local br = fetchInto(S, ib, idx, "gpr", used)
	if basetype(J.t[b]) == T.NUM then
		local tmp = scratch(S, "gpr", used)
		itemBytes(ib, function(buf) x64.cvttsd2si32(buf, tmp, br) end)
		br = tmp
	end
	if br.n % 8 == 4 then
		-- r12 cannot be a SIB index: copy it to a scratch.
		local tmp = scratch(S, "gpr", used)
		itemBytes(ib, function(buf) x64.mov(buf, tmp, br) end)
		br = tmp
	end
	local d = S.reg[i]
	local target = d
	if not target then target = scratch(S, "gpr", used) end
	local SCL = { [1] = true, [2] = true, [4] = true, [8] = true }
	if SCL[scale] then
		itemBytes(ib, function(buf)
			x64.lea(buf, target, x64.mem(ar, br, scale, disp))
		end)
	else
		-- An element type with an arbitrary size (a struct): idx * size,
		-- then the byte address.
		itemBytes(ib, function(buf)
			x64.mov(buf, target, br)
			x64.imul(buf, target, target, scale)
			x64.add(buf, target, ar)
			if disp ~= 0 then x64.add(buf, target, disp) end
		end)
	end
	putResult(S, ib, i, "gpr", target)
end
-- STRREF is the address of a string's bytes at a 0-based index (STRREF.a is a
-- raw Str pointer, .b an INT index); XLOAD.a is that address and .b a literal
-- byte offset, and the loaded byte comes back as an INT.
handlers[OP.STRREF] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, b = J.a[i], J.b[i]
	touch(S, a, "gpr", i)
	touch(S, b, "gpr", i)
	if not (S.reg[i] or S.slot[i]) then return end
	local off = S.layout.str_data
	if off == nil then error({ asmerr = "asm: layout missing str_data" }) end
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local br = fetchInto(S, ib, b, "gpr", used)
	if br.n % 8 == 4 then
		-- r12 cannot be a SIB index: copy it to a scratch.
		local tmp = scratch(S, "gpr", used)
		itemBytes(ib, function(buf) x64.mov(buf, tmp, br) end)
		br = tmp
	end
	local d = S.reg[i]
	local target = d or scratch(S, "gpr", used)
	used[target.n] = true
	-- Str.data is an inline byte array at str_data: the address is base + off
	-- + index, not a pointer load.
	itemBytes(ib, function(buf)
		x64.lea(buf, target, x64.mem(ar, br, 1, off))
	end)
	putResult(S, ib, i, "gpr", target)
end
-- XLOAD: a raw C load at [address + offset].  J.xkind[i] names the C width
-- and signedness (a scalar ctype), or the floating-point form; absent means
-- the original single unsigned byte (string.byte).  Results are the IR type
-- the recorder chose: INT for i8..u32/bool, I64/U64 for 64-bit integers,
-- NUM for f32/f64 and PTR for pointers.
handlers[OP.XLOAD] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, off = J.a[i], J.b[i]
	local k = J.xkind and J.xkind[i] or { sz = 1 }
	local tt = basetype(J.t[i])
	touch(S, a, "gpr", i)
	if not (S.reg[i] or S.slot[i]) then return end
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local m = x64.mem(ar, off)
	if tt == T.NUM then
		local d = S.reg[i]
		local x = d or (S.slot[i] and scratch(S, "xmm", used))
		if not x then return end
		if k.fp == "f32" then
			itemBytes(ib, function(b) x64.cvtss2sd(b, x, m) end)
		else
			itemBytes(ib, function(b) x64.movsd(b, x, m) end)
		end
		canonNum(S, ib, x)
		if not d then storeSlot(S, ib, "xmm", x, S.slot[i]) end
		return
	end
	local d = S.reg[i] or scratch(S, "gpr", used)
	local sz = k.sz or 1
	local wide = tt == T.I64 or tt == T.U64 or tt == T.PTR
	local sgn = k.sgn
	itemBytes(ib, function(buf)
		if sz == 1 then
			if sgn then
				if wide then x64.movsxb64(buf, d, m) else x64.movsxb(buf, d, m) end
			else x64.movzxb(buf, d, m) end
		elseif sz == 2 then
			if sgn then
				if wide then x64.movsxw64(buf, d, m) else x64.movsxw(buf, d, m) end
			else x64.movzxw(buf, d, m) end
		elseif sz == 4 then
			if sgn and wide then x64.movsxd(buf, d, m)
			else x64.mov32(buf, d, m) end
		else
			x64.mov(buf, d, m)
		end
	end)
	putResult(S, ib, i, "gpr", d)
end
-- XSTORE: a raw C store of J.b[i] at [J.a[i] + J.xoff[i]].  J.xkind[i] names
-- the field's C type.  A widenable INT/I64/U64 truncates to the field width;
-- a bool field takes the interpreter's `value != 0`.
handlers[OP.XSTORE] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, b = J.a[i], J.b[i]
	local off = J.xoff and J.xoff[i] or 0
	local k = J.xkind and J.xkind[i] or { sz = 8 }
	local vt = basetype(J.t[b])
	touch(S, a, "gpr", i)
	touch(S, b, classOf(J.t[b]), i)
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local m = x64.mem(ar, off)
	if k.fp then
		local x = fetchInto(S, ib, b, "xmm", used)
		itemBytes(ib, function(buf)
			if k.fp == "f32" then x64.cvtsd2ss(buf, x64.xmm15, x); x64.movss(buf, m, x64.xmm15)
			else x64.movsd(buf, m, x) end
		end)
		return
	end
	if k.bool then
		if vt == T.NUM then nyi("bool store of a double")
		elseif vt == T.NIL or vt == T.FALSE or vt == T.TRUE then
			local v = vt == T.TRUE and 1 or 0
			itemBytes(ib, function(buf)
				x64.mov(buf, x64.r11, v)
				x64.mov8(buf, m, x64.r11)
			end)
		else
			local g = fetchInto(S, ib, b, "gpr", used)
			local t = scratch(S, "gpr", used)
			itemBytes(ib, function(buf)
				if vt == T.INT then x64.test32(buf, g, g) else x64.test(buf, g, g) end
				x64.setcc(buf, "ne", t)
				x64.mov8(buf, m, t)
			end)
		end
		return
	end
	if vt == T.NUM then nyi("XSTORE num")
	elseif vt == T.NIL or vt == T.FALSE or vt == T.TRUE then
		local v = vt == T.TRUE and 1 or 0
		itemBytes(ib, function(buf)
			x64.mov(buf, x64.r11, v)
			x64.mov32(buf, m, x64.r11)
		end)
		return
	end
	local g = fetchInto(S, ib, b, "gpr", used)
	local sz = k.sz or 8
	itemBytes(ib, function(buf)
		if sz == 1 then x64.mov8(buf, m, g)
		elseif sz == 2 then x64.mov16(buf, m, g)
		elseif sz == 4 then x64.mov32(buf, m, g)
		else x64.mov(buf, m, g) end
	end)
end
handlers[OP.ALOAD] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a = J.a[i]
	touch(S, a, "gpr", i)
	if not (S.reg[i] or S.slot[i] or isguard(J.t[i])) then return end
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	typedLoad(S, ib, ar, 0, i)
	if isguard(J.t[i]) then encodeSnap(S, i, snapNo(S, i)) end
end
-- SSTORE: write a boxed Value to the Lua stack slot at [BASE + 8*a].  It is
-- emitted before a helper that reads live registers through the stack (the
-- closure-capture helper), which the backend's register form does not mirror.
handlers[OP.SSTORE] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local b = J.b[i]
	touch(S, b, classOf(J.t[b]), i)
	typedStore(S, ib, x64.r14, J.a[i] * 8, b)
end
handlers[OP.ASTORE] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, b = J.a[i], J.b[i]
	touch(S, a, "gpr", i)
	touch(S, b, classOf(J.t[b]), i)
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	typedStore(S, ib, ar, 0, b)
end
handlers[OP.HLOAD] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a = J.a[i]
	touch(S, a, "gpr", i)
	if not (S.reg[i] or S.slot[i] or isguard(J.t[i])) then return end
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local off = S.layout.node_val
	if off == nil then error({ asmerr = "asm: layout missing node_val" }) end
	typedLoad(S, ib, ar, off, i)
	if isguard(J.t[i]) then encodeSnap(S, i, snapNo(S, i)) end
end
handlers[OP.HSTORE] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, b = J.a[i], J.b[i]
	touch(S, a, "gpr", i)
	touch(S, b, classOf(J.t[b]), i)
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local off = S.layout.node_val
	typedStore(S, ib, ar, off, b)
end
handlers[OP.ULOAD] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a = J.a[i]
	touch(S, a, "gpr", i)
	if not (S.reg[i] or S.slot[i]) then return end
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local off = S.layout.up_val
	if off == nil then error({ asmerr = "asm: layout missing up_val" }) end
	local tt = basetype(J.t[i])
	if tt == T.NUM then
		if S.reg[i] then
			itemBytes(ib, function(b) x64.movsd(b, S.reg[i], x64.mem(ar, off)) end)
		else
			itemBytes(ib, function(b) x64.movsd(b, x64.xmm14, x64.mem(ar, off)) end)
			storeSlot(S, ib, "xmm", x64.xmm14, S.slot[i])
		end
	elseif tt == T.INT then
		local dst = S.reg[i] or scratch(S, "gpr", used)
		itemBytes(ib, function(b) x64.cvttsd2si32(b, dst, x64.mem(ar, off)) end)
		putResult(S, ib, i, "gpr", dst)
	else
		local raw = S.reg[i] or scratch(S, "gpr", used)
		itemBytes(ib, function(b)
			x64.mov(b, raw, x64.mem(ar, off))
			x64.shl(b, raw, 16)
			x64.shr(b, raw, 16)
		end)
		putResult(S, ib, i, "gpr", raw)
	end
end
handlers[OP.HREFK] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, kref = J.a[i], J.b[i]
	if J.op[kref] ~= OP.KSLOT then
		nyi("HREFK key")
	end
	local key = J.a[kref]
	local slots = J.b[kref]
	local nodeSize = S.layout.node_size
	local keyOff = S.layout.node_key
	if not nodeSize or not keyOff then
		error({ asmerr = "asm: layout missing node fields" })
	end
	local sn = snapNo(S, i)
	local exit = exitLabel(sn)
	touchSnap(S, i, sn)
	touch(S, a, "gpr", i)
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local d = S.reg[i]
	local target = d or scratch(S, "gpr", used)
	if nodeSize ~= 0 then
		itemBytes(ib, function(b)
			x64.lea(b, target, x64.mem(ar, slots * nodeSize))
		end)
	elseif target.n ~= ar.n then
		itemBytes(ib, function(b) x64.mov(b, target, ar) end)
	end
	-- guard node.key == the constant key Value
	local kh, kl
	if isConst(S, key) then
		local op, v = J.op[key], J.kvals[key]
		if op == IR.OP.KPRI then
			local n = v == nil and 1 or (v == false and 2 or 3)
			kh, kl = QNAN_HI, n
		elseif op == IR.OP.KGC then
			kh, kl = boxedAddress(S, v)
		elseif op == IR.OP.KNUM then
			kh, kl = IR.numbits(v)
		elseif op == IR.OP.KINT then
			kh, kl = IR.numbits(v)
		elseif op == IR.OP.KNULL then
			kh, kl = 0, 0
		elseif op == IR.OP.KPTR then
			kh, kl = rawAddress(S, v)
		else
			nyi("HREFK const")
		end
	else
		nyi("HREFK non-constant key")
	end
	local kr = scratch(S, "gpr", used)
	itemBytes(ib, function(b)
		x64.movabs(b, kr, x64.imm64(kh, kl))
		x64.cmp(b, x64.mem(target, keyOff), kr)
	end)
	itemJcc(ib, "ne", exit)
	putResult(S, ib, i, "gpr", target)
	encodeSnap(S, i, sn)
end
handlers[OP.KSLOT] = function(S, i) end -- only consumed by HREFK
-- Arithmetic ---------------------------------------------------------------
local SSE_BIN = { ADD = "addsd", SUB = "subsd", MUL = "mulsd", DIV = "divsd",
	MIN = "minsd", MAX = "maxsd" }
for _, opname in ipairs({ "ADD", "SUB", "MUL", "DIV", "MIN", "MAX" }) do
	local nm = opname
	handlers[OP[nm]] = function(S, i)
		local tt = basetype(S.J.t[i])
		local ib = {}; S.body[i] = ib
		if tt == T.NUM then
			binaryXMM(S, ib, i, function(b, dst, src) x64[SSE_BIN[nm]](b, dst, src) end)
		elseif tt == T.INT and (nm == "ADD" or nm == "SUB" or nm == "MUL") then
			local m = nm == "ADD" and "add32" or (nm == "SUB" and "sub32" or "imul32")
			binaryGPR(S, ib, i, function(b, dst, src) x64[m](b, dst, src) end,
				nm ~= "MUL")
		elseif (tt == T.I64 or tt == T.U64)
			and (nm == "ADD" or nm == "SUB" or nm == "MUL") then
			-- 64-bit integer cdata arithmetic is two's-complement: the low 64
			-- bits of MUL are exact for both signednesses.
			local m = nm == "ADD" and "add" or (nm == "SUB" and "sub" or "imul")
			binaryGPR(S, ib, i, function(b, dst, src) x64[m](b, dst, src) end,
				nm ~= "MUL")
		else
			nyi(nm .. "/" .. IR.typeName(tt))
		end
	end
end
-- INT % positive constant: floor-mod by the classic multiply-high magic with a
-- sign correction and one conditional add.  No C helper and no register
-- spills around a call (the helper cost dominated `if i % 3 == 0` loops).  The
-- only temporaries are r10/r11, which are never allocatable: the dividend's
-- register and every allocated value stay untouched.
handlers[OP.MOD] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	if basetype(J.t[i]) ~= T.INT then nyi("MOD type") end
	local a, b = J.a[i], J.b[i]
	local live = S.reg[i] or S.slot[i]
	touch(S, a, "gpr", i)
	if not live then return end
	if not isConst(S, b) or J.op[b] ~= IR.OP.KINT then
		nyi("MOD non-constant")
	end
	local k = J.kvals[b]
	if type(k) ~= "number" or k < 2 or k > 2147483647 or k ~= floor(k) then
		nyi("MOD divisor")
	end
	local used = {}
	local ar = fetchInto(S, ib, a, "gpr", used)
	local target = S.reg[i]
	if not target then
		if scratchRef(S, a) then target = ar else
			target = scratch(S, "gpr", used); used[target.n] = true
		end
	end
	-- M = ceil(2^32/k) fits imm32 for k >= 3 (powers of two are masked by the
	-- recorder), so the product needs no constant register.
	local M = floor((4294967296 + k - 1) / k)
	itemBytes(ib, function(buf)
		x64.movsxd(buf, x64.r10, ar)
		x64.imul(buf, x64.r10, x64.r10, M)
		x64.sar(buf, x64.r10, 32)      -- floor(x*M / 2^32)
		x64.mov32(buf, x64.r11, x64.r10)
		x64.sar32(buf, x64.r11, 31)    -- -1 when x < 0
		x64.sub32(buf, x64.r10, x64.r11) -- q = trunc(x/k)
		x64.imul32(buf, x64.r11, x64.r10, k)
		if target.n ~= ar.n then x64.mov32(buf, target, ar) end
		x64.sub32(buf, target, x64.r11)  -- truncating remainder
		x64.test32(buf, target, target)
		local ok = x64.newLabel("modp")
		x64.jns(buf, ok)
		x64.add32(buf, target, k)        -- floor-mod correction
		x64.bind(buf, ok)
	end)
	putResult(S, ib, i, "gpr", target)
end
handlers[OP.ADDOV] = function(S, i)
	local ib = {}; S.body[i] = ib
	local sn = snapNo(S, i)
	touchSnap(S, i, sn)
	binaryGPR(S, ib, i, function(b, dst, src) x64.add32(b, dst, src) end, nil, true)
	itemJcc(ib, "o", exitLabel(sn))
	encodeSnap(S, i, sn)
end
handlers[OP.SUBOV] = function(S, i)
	local ib = {}; S.body[i] = ib
	local sn = snapNo(S, i)
	touchSnap(S, i, sn)
	binaryGPR(S, ib, i, function(b, dst, src) x64.sub32(b, dst, src) end, nil, true)
	itemJcc(ib, "o", exitLabel(sn))
	encodeSnap(S, i, sn)
end
handlers[OP.MULOV] = function(S, i)
	local ib = {}; S.body[i] = ib
	local sn = snapNo(S, i)
	touchSnap(S, i, sn)
	binaryGPR(S, ib, i, function(b, dst, src) x64.imul32(b, dst, src) end, nil, true)
	itemJcc(ib, "o", exitLabel(sn))
	encodeSnap(S, i, sn)
end
handlers[OP.NEG] = function(S, i)
	local ib = {}; S.body[i] = ib
	local tt = basetype(S.J.t[i])
	if tt == T.INT then
		unaryGPR(S, ib, i, function(b, dst) x64.neg32(b, dst) end)
	elseif tt == T.NUM then
		unaryXMM(S, ib, i, function(b, dst)
			x64.movabs(b, x64.r11, x64.imm64(0x80000000, 0))
			x64.movq(b, x64.xmm15, x64.r11)
			x64.xorpd(b, dst, x64.xmm15)
		end)
	else
		nyi("NEG type")
	end
end
handlers[OP.ABS] = function(S, i)
	local ib = {}; S.body[i] = ib
	if basetype(S.J.t[i]) ~= T.NUM then nyi("ABS type") end
	unaryXMM(S, ib, i, function(b, dst)
		x64.movabs(b, x64.r11, x64.imm64(0x7FFFFFFF, 0xFFFFFFFF))
		x64.movq(b, x64.xmm15, x64.r11)
		x64.andpd(b, dst, x64.xmm15)
	end)
end
handlers[OP.FPMATH] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local fpm = J.b[i]
	if fpm == IR.FPM.FLOOR then
		unaryXMM(S, ib, i, function(b, dst) x64.roundsd(b, dst, dst, "floor") end)
	elseif fpm == IR.FPM.CEIL then
		unaryXMM(S, ib, i, function(b, dst) x64.roundsd(b, dst, dst, "ceil") end)
	elseif fpm == IR.FPM.TRUNC then
		unaryXMM(S, ib, i, function(b, dst) x64.roundsd(b, dst, dst, "trunc") end)
	elseif fpm == IR.FPM.SQRT then
		unaryXMM(S, ib, i, function(b, dst) x64.sqrtsd(b, dst, dst) end)
	else
		nyi("FPMATH")
	end
end
local BIT_BIN = { BAND = { "band32", "band" }, BOR = { "bor32", "bor" },
	BXOR = { "bxor32", "bxor" } }
for name, method in pairs(BIT_BIN) do
	local nm, meths = name, method
	handlers[OP[nm]] = function(S, i)
		local ib = {}; S.body[i] = ib
		local tt = basetype(S.J.t[i])
		if tt ~= T.INT and tt ~= T.I64 and tt ~= T.U64 then nyi(nm .. " type") end
		local meth = tt == T.INT and meths[1] or meths[2]
		binaryGPR(S, ib, i, function(b, dst, src, style)
			x64[meth](b, dst, src, style)
		end)
	end
end
handlers[OP.BNOT] = function(S, i)
	local ib = {}; S.body[i] = ib
	local tt = basetype(S.J.t[i])
	if tt ~= T.INT and tt ~= T.I64 and tt ~= T.U64 then nyi("BNOT type") end
	unaryGPR(S, ib, i, function(b, dst)
		if tt == T.INT then x64.not32(b, dst) else x64["not"](b, dst) end
	end)
end
local SHIFT = { BSHL = { "shl32", "shl" }, BSHR = { "shr32", "shr" },
	BSAR = { "sar32", "sar" } }
for name, methods in pairs(SHIFT) do
	local opname, meths = name, methods
	handlers[OP[opname]] = function(S, i)
		local J = S.J
		local ib = {}
		S.body[i] = ib
		local tt = basetype(J.t[i])
		if tt ~= T.INT and tt ~= T.I64 and tt ~= T.U64 then nyi(opname .. " type") end
		local wide = tt ~= T.INT
		local meth = wide and meths[2] or meths[1]
		local a, b = J.a[i], J.b[i]
		touch(S, a, "gpr", i)
		touch(S, b, "gpr", i)
		if not (S.reg[i] or S.slot[i]) then return end
		local d = S.reg[i]
		local used = {}
		if d then used[d.n] = true end
		local rcx = x64.rcx
		local imm
		if isConst(S, b) and J.op[b] == IR.OP.KINT then
			imm = J.kvals[b] % (wide and 64 or 32)
		end
		if imm then
			local ar = fetchInto(S, ib, a, "gpr", used)
			local target = d or scratch(S, "gpr", used)
			used[target.n] = true
			itemBytes(ib, function(buf)
				if target.n ~= ar.n then x64.mov(buf, target, ar) end
				x64[meth](buf, target, imm)
			end)
			putResult(S, ib, i, "gpr", target)
			return
		end
		-- The generated count has to be in cl.  Reserve rcx for it.
		used[rcx.n] = true
		local ar = fetchInto(S, ib, a, "gpr", used)
		local target = d
		if target and target.n == rcx.n then target = nil end
		if not target then
			target = scratch(S, "gpr", used)
			used[target.n] = true
		end
		itemBytes(ib, function(buf)
			if target.n ~= ar.n then x64.mov(buf, target, ar) end
		end)
		-- Only a GPR can own rcx: XMM registers share the register *number*
		-- but not the class, and matching one here would move a number value
		-- into a GPR and corrupt its representation.
		local owner
		for r, rr in pairs(S.reg) do
			if rr.n == rcx.n and rr.kind == "gpr" then owner = r; break end
		end
		local saved
		if owner == b then
			-- The count already lives in rcx; nothing to preserve.
		elseif owner == i then
			S.freeG[rcx.n] = true
		elseif owner then
			saved = owner
			if not S.slot[saved] then S.slot[saved] = newSlot(S) end
			storeSlot(S, ib, "gpr", rcx, S.slot[saved])
			S.freeG[rcx.n] = true
			S.reg[saved] = nil
		end
		local br = fetchInto(S, ib, b, "gpr", used)
		if br.n ~= rcx.n then
			itemBytes(ib, function(buf) x64.mov32(buf, rcx, br) end)
		end
		itemBytes(ib, function(buf) x64[meth](buf, target, "cl") end)
		if saved then
			itemBytes(ib, function(buf)
				x64.mov(buf, rcx, slotMem(S, S.slot[saved]))
			end)
			S.reg[saved] = rcx
			S.freeG[rcx.n] = nil
			S.slot[saved] = nil
		elseif owner == i then
			S.freeG[rcx.n] = nil
		end
		putResult(S, ib, i, "gpr", target)
	end
end
handlers[OP.CONV] = function(S, i)
	local J = S.J
	local ib = {}; S.body[i] = ib
	local a, mode = J.a[i], J.b[i]
	local src, dst = mode % 32, floor(mode / 32) % 32
	local g = isguard(J.t[i])
	touch(S, a, src == T.NUM and "xmm" or "gpr", i)
	if not (S.reg[i] or S.slot[i]) and not g then return end
	local used = {}
	local d = S.reg[i]
	if src == T.INT and dst == T.NUM then
		local ar = fetchInto(S, ib, a, "gpr", used)
		local target = d or scratch(S, "xmm", used)
		itemBytes(ib, function(b) x64.cvtsi2sd32(b, target, ar) end)
		putResult(S, ib, i, "xmm", target)
	elseif src == T.NUM and dst == T.INT then
		local exit = g and exitLabel(snapNo(S, i)) or nil
		if g then touchSnap(S, i, snapNo(S, i)) end
		local ar = fetchInto(S, ib, a, "xmm", used)
		local target = d or scratch(S, "gpr", used)
		itemBytes(ib, function(b) x64.cvttsd2si32(b, target, ar) end)
		if g then
			itemBytes(ib, function(b)
				x64.cvtsi2sd32(b, x64.xmm15, target)
				x64.ucomisd(b, x64.xmm15, ar)
			end)
			itemJcc(ib, "p", exit)
			itemJcc(ib, "ne", exit)
		end
		putResult(S, ib, i, "gpr", target)
		if g then encodeSnap(S, i, snapNo(S, i)) end
	elseif src == T.NUM and dst == T.I64 then
		-- ffiNumToI64: a truncating conversion; out-of-range/NaN map to
		-- INT64_MIN, which is what cvttsd2si's indefinite result is.
		local ar = fetchInto(S, ib, a, "xmm", used)
		local target = d or scratch(S, "gpr", used)
		itemBytes(ib, function(b) x64.cvttsd2si(b, target, ar) end)
		putResult(S, ib, i, "gpr", target)
	elseif src == T.NUM and dst == T.INT and (mode >= IR.CONV.ANY) then
		-- An unchecked truncation for an FFI argument (C casts a double).
		local ar = fetchInto(S, ib, a, "xmm", used)
		local target = d or scratch(S, "gpr", used)
		itemBytes(ib, function(b) x64.cvttsd2si32(b, target, ar) end)
		putResult(S, ib, i, "gpr", target)
	elseif src == T.INT and (dst == T.I64 or dst == T.U64) then
		local ar = fetchInto(S, ib, a, "gpr", used)
		local target = d or scratch(S, "gpr", used)
		itemBytes(ib, function(b)
			x64.movsxd(b, target, ar)
		end)
		putResult(S, ib, i, "gpr", target)
	elseif (src == T.I64 or src == T.U64) and dst == T.NUM then
		local ar = fetchInto(S, ib, a, "gpr", used)
		local target = d or scratch(S, "xmm", used)
		itemBytes(ib, function(b) x64.cvtsi2sd(b, target, ar) end)
		putResult(S, ib, i, "xmm", target)
	elseif (src == T.I64 or src == T.U64) and dst == T.INT then
		local ar = fetchInto(S, ib, a, "gpr", used)
		local target = d or scratch(S, "gpr", used)
		itemBytes(ib, function(b) x64.mov32(b, target, ar) end)
		putResult(S, ib, i, "gpr", target)
	else
		nyi("CONV mode")
	end
end
-- Calls --------------------------------------------------------------------
local GARG = { x64.rdi, x64.rsi, x64.rdx, x64.rcx, x64.r8, x64.r9 }
local XARG = { x64.xmm0, x64.xmm1, x64.xmm2, x64.xmm3, x64.xmm4, x64.xmm5,
	x64.xmm6, x64.xmm7 }

-- Arguments are a right-nested CARG chain rooted at the function ref; the
-- outermost CARG holds the last argument.  Without a chain the legacy direct
-- a/b operands are the arguments.
local function callArgs(S, ref)
	local J = S.J
	local got, node = {}, J.a[ref]
	while type(node) == "number" and node >= REF_BIAS and J.op[node] == OP.CARG do
		got[#got + 1] = J.b[node]
		node = J.a[node]
	end
	local list = {}
	if #got > 0 then
		for k = #got, 1, -1 do
			local r = got[k]
			if type(r) == "number" and r ~= 0 then list[#list + 1] = r end
		end
	else
		local direct = { J.a[ref], J.b[ref] }
		for _, r in ipairs(direct) do
			if type(r) == "number" and r ~= 0
				and (r >= REF_BIAS or S.J.kref[r]) then
				list[#list + 1] = r
			end
		end
	end
	return list
end
local function helperAddr(S, ref)
	local J = S.J
	local name = J.helper and J.helper[ref]
	if type(name) ~= "string" then
		name = type(J.a[ref]) == "string" and J.a[ref]
			or (type(J.b[ref]) == "string" and J.b[ref])
	end
	local addr = name and S.ctx.helpers and S.ctx.helpers[name]
	if addr == nil then nyi("helper " .. tostring(name)) end
	return addr
end
local function emitCall(S, i)
	local J = S.J
	local ib = {}
	S.body[i] = ib
	local list = callArgs(S, i)
	local ng, nx = 0, 0
	for _, r in ipairs(list) do
		local cls = classOf(J.t[r])
		if cls == "xmm" then nx = nx + 1 else ng = ng + 1 end
		touch(S, r, cls, i)
	end
	if ng > 6 or nx > 8 then nyi("call arity") end
	local addr = helperAddr(S, i)
	-- Every live register value goes to its slot before the call; the
	-- arguments are then loaded out of those slots into the ABI registers, so
	-- loading one cannot clobber another.
	local saved = saveLive(S, ib, i)
	local g, x = 0, 0
	for _, r in ipairs(list) do
		local cls = classOf(J.t[r])
		if cls == "xmm" then
			x = x + 1
			local target = XARG[x]
			if isConst(S, r) then
				local hi, lo = IR.numbits(J.kvals[r])
				itemBytes(ib, function(b)
					x64.movabs(b, x64.r11, x64.imm64(hi, lo))
					x64.movq(b, target, x64.r11)
				end)
			else
				itemBytes(ib, function(b)
					x64.movsd(b, target, slotMem(S, S.slot[r]))
				end)
			end
		else
			g = g + 1
			local target = GARG[g]
			if isConst(S, r) then
				itemBytes(ib, function(b) loadConstGPR(S, b, target, r) end)
			else
				itemBytes(ib, function(b)
					x64.mov(b, target, slotMem(S, S.slot[r]))
				end)
			end
		end
	end
	local hi, lo = splitAddress(addr)
	itemBytes(ib, function(b)
		x64.movabs(b, x64.rax, x64.imm64(hi, lo)); x64.call(b, x64.rax)
	end)
	-- Move the result out of rax/xmm0 before the reloads clobber rax.
	local tt, d = basetype(J.t[i]), S.reg[i]
	if tt == T.NUM then
		if d and d.n ~= 0 then
			itemBytes(ib, function(b) x64.movsd(b, d, x64.xmm0) end)
		elseif not d and S.slot[i] then
			storeSlot(S, ib, "xmm", x64.xmm0, S.slot[i])
		end
	elseif not (tt == T.NIL or tt == T.FALSE or tt == T.TRUE) then
		if d and d.n ~= 0 then
			itemBytes(ib, function(b) x64.mov(b, d, x64.rax) end)
		elseif not d and S.slot[i] then
			storeSlot(S, ib, "gpr", x64.rax, S.slot[i])
		end
	end
	reloadLive(S, ib, saved)
end
local function xsArgs(S, ref)
	local J = S.J
	local got = {}
	local node = ref
	while type(node) == "number" and node >= REF_BIAS
		and J.op[node] == OP.CARG do
		got[#got + 1] = J.b[node]
		node = J.a[node]
	end
	local list = {}
	for k = #got, 1, -1 do list[#list + 1] = got[k] end
	return list
end

handlers[OP.CALLN] = emitCall
handlers[OP.CALLL] = emitCall
handlers[OP.CALLS] = emitCall

-- CALLXS: an FFI call to the C function pointer in J.a[i] with the CARG-chain
-- arguments in J.b[i].  J.xcall[i] carries the SysV signature:
--   { ret = F_*, args = { F_*, ... }, flagAddr = cbErrorFlag, check = bool }
-- Integer-class arguments are 64-bit GPR values (INT canonical, I64/U64 raw,
-- PTR/CDATA as raw pointers); floating arguments are doubles in XMM (converted
-- to single precision in place for an F_F32 parameter).  The result lands in
-- rax (integer classes, raw pointer) or xmm0 (floating), and an F_F32/F_DOUBLE
-- result is canonicalised to a double.  The pending-callback guard after the
-- call is a plain byte load of the VM's error flag: if a callback raised, the
-- exit handler rethrows the error (PLAN.md §FFI re-entrancy).
handlers[OP.CALLXS] = function(S, i)
	local J = S.J
	local ib = {}
	S.body[i] = ib
	local sig = J.xcall and J.xcall[i]
	if not sig then nyi("CALLXS signature") end
	local fnref = J.b[i]
	local list = xsArgs(S, J.a[i])
	local args = sig.args or {}
	if #list ~= #args then nyi("CALLXS arity") end
	for k = 1, #list do
		-- F_F32 == 5, F_DOUBLE == 6 (ffi.h's signature kinds).
		local cls = (args[k] == 5 or args[k] == 6) and "xmm" or "gpr"
		touch(S, list[k], cls, i)
	end
	touch(S, fnref, "gpr", i)
	local saved = saveLive(S, ib, i)
	local g, x = 0, 0
	for k = 1, #list do
		local r = list[k]
		local kind = args[k]
		if kind == 6 then -- F_DOUBLE
			x = x + 1
			local target = XARG[x]
			if x > 8 then nyi("CALLXS float arity") end
			if isConst(S, r) then
				local hi, lo = IR.numbits(J.kvals[r])
				itemBytes(ib, function(b)
					x64.movabs(b, x64.r11, x64.imm64(hi, lo))
					x64.movq(b, target, x64.r11)
				end)
			else
				itemBytes(ib, function(b)
					x64.movsd(b, target, slotMem(S, S.slot[r]))
				end)
			end
		elseif kind == 5 then -- F_F32
			-- The recorder hands a NUM ref; convert to single on the way in.
			x = x + 1
			local target = XARG[x]
			if x > 8 then nyi("CALLXS float arity") end
			if isConst(S, r) then
				local hi, lo = IR.numbits(J.kvals[r])
				itemBytes(ib, function(b)
					x64.movabs(b, x64.r11, x64.imm64(hi, lo))
					x64.movq(b, target, x64.r11)
				end)
			else
				itemBytes(ib, function(b)
					x64.movsd(b, target, slotMem(S, S.slot[r]))
				end)
			end
			itemBytes(ib, function(b) x64.cvtsd2ss(b, target, target) end)
		else
			g = g + 1
			local target = GARG[g]
			if g > 6 then nyi("CALLXS int arity") end
			if isConst(S, r) then
				itemBytes(ib, function(b) loadConstGPR(S, b, target, r) end)
			else
				itemBytes(ib, function(b)
					x64.mov(b, target, slotMem(S, S.slot[r]))
				end)
			end
		end
	end
	-- The target address is either a constant or a live pointer value.
	if isConst(S, fnref) then
		itemBytes(ib, function(b)
			loadConstGPR(S, b, x64.r11, fnref)
			x64.call(b, x64.r11)
		end)
	else
		itemBytes(ib, function(b)
			x64.mov(b, x64.r11, slotMem(S, S.slot[fnref]))
			x64.call(b, x64.r11)
		end)
	end
	local rt = basetype(J.t[i])
	if rt == T.NUM then
		local d = S.reg[i]
		if sig.ret == 5 then -- F_F32
			local target = d or x64.xmm15
			itemBytes(ib, function(b) x64.cvtss2sd(b, target, x64.xmm0) end)
			canonNum(S, ib, target)
			if not d and S.slot[i] then storeSlot(S, ib, "xmm", target, S.slot[i]) end
		else
			if d then
				itemBytes(ib, function(b) x64.movsd(b, d, x64.xmm0) end)
				canonNum(S, ib, d)
			elseif S.slot[i] then
				canonNum(S, ib, x64.xmm0)
				storeSlot(S, ib, "xmm", x64.xmm0, S.slot[i])
			end
		end
	elseif rt == T.INT then
		local target = S.reg[i] or (S.slot[i] and scratch(S, "gpr", {}))
		if target then
			itemBytes(ib, function(b) x64.mov32(b, target, x64.rax) end)
			if not S.reg[i] then storeSlot(S, ib, "gpr", target, S.slot[i]) end
		end
	elseif rt ~= T.NIL and rt ~= T.FALSE and rt ~= T.TRUE then
		local d = S.reg[i]
		if d then
			itemBytes(ib, function(b) x64.mov(b, d, x64.rax) end)
		elseif S.slot[i] then
			storeSlot(S, ib, "gpr", x64.rax, S.slot[i])
		end
	end
	-- The callback-error flag: a byte set by the trampoline.  A guard (not a
	-- branch) keeps the trace's exit protocol uniform; traceExit rethrows.
	if sig.check then
		local sn = snapNo(S, i)
		touchSnap(S, i, sn)
		local flagRef = J:kptr(sig.flagAddr)
		local used2 = {}
		local ar = scratch(S, "gpr", used2)
		local tmp = scratch(S, "gpr", used2)
		itemBytes(ib, function(b)
			loadConstGPR(S, b, ar, flagRef)
			x64.movzxb(b, tmp, x64.mem(ar, 0))
			x64.test32(b, tmp, tmp)
		end)
		itemJcc(ib, "ne", exitLabel(sn))
		encodeSnap(S, i, sn)
	end
	reloadLive(S, ib, saved)
end
-- HREF/NEWREF are C helper calls whose arguments are the direct a/b operands:
-- the recorder names the helper in J.helper.  HREF returns a Node* (HLOAD
-- reads its val); NEWREF inserts the key and returns the node to store into.
handlers[OP.HREF] = emitCall
handlers[OP.NEWREF] = emitCall
handlers[OP.CARG] = function(S, i) S.body[i] = {} end

-- Allocation helpers: TNEW/TDUP/SNEW call the VM's constructors.  The result
-- is a raw GC reference in rax; the usual call spilling rules apply.
local function emitAlloc(S, i, name, specs)
	local J = S.J
	local ib = {}
	S.body[i] = ib
	for _, sp in ipairs(specs) do
		if sp.ref then touch(S, sp.ref, classOf(J.t[sp.ref]), i) end
	end
	local addr = S.ctx.helpers and S.ctx.helpers[name]
	if addr == nil then nyi("helper " .. name) end
	local saved = saveLive(S, ib, i)
	for k, sp in ipairs(specs) do
		local target = GARG[k]
		if sp.imm ~= nil then
			itemBytes(ib, function(b) x64.mov(b, target, sp.imm) end)
		elseif isConst(S, sp.ref) then
			itemBytes(ib, function(b) loadConstGPR(S, b, target, sp.ref) end)
		else
			itemBytes(ib, function(b)
				x64.mov(b, target, slotMem(S, S.slot[sp.ref]))
			end)
		end
	end
	local hi, lo = splitAddress(addr)
	itemBytes(ib, function(b)
		x64.movabs(b, x64.rax, x64.imm64(hi, lo)); x64.call(b, x64.rax)
	end)
	local d = S.reg[i]
	if d then
		if d.n ~= x64.rax.n then
			itemBytes(ib, function(b) x64.mov(b, d, x64.rax) end)
		end
	elseif S.slot[i] then
		storeSlot(S, ib, "gpr", x64.rax, S.slot[i])
	end
	reloadLive(S, ib, saved)
end
handlers[OP.TNEW] = function(S, i)
	emitAlloc(S, i, "tabNew", { { imm = S.J.a[i] }, { imm = S.J.b[i] } })
end
handlers[OP.TDUP] = function(S, i)
	emitAlloc(S, i, "tabDup", { { ref = S.J.a[i] } })
end
handlers[OP.SNEW] = function(S, i)
	emitAlloc(S, i, "strNew", { { ref = S.J.a[i] }, { ref = S.J.b[i] } })
end

-- CNEW/CNEWI: the FFI constructor allocations (PLAN.md "JIT").  CNEW takes a
-- ctype constant and returns zeroed cdata (or, with J.xnew[i] == "vs", a value
-- struct); CNEWI takes a ctype constant and a 64-bit integer value.  The sink
-- pass removes these when the box never escapes.
local function emitCnew(S, i, name, specs)
	local J = S.J
	local ib = {}
	S.body[i] = ib
	for _, sp in ipairs(specs) do
		if sp.ref then touch(S, sp.ref, classOf(J.t[sp.ref]), i) end
	end
	local addr = S.ctx.helpers and S.ctx.helpers[name]
	if addr == nil then nyi("helper " .. name) end
	local saved = saveLive(S, ib, i)
	for k, sp in ipairs(specs) do
		local target = GARG[k]
		if isConst(S, sp.ref) then
			itemBytes(ib, function(b) loadConstGPR(S, b, target, sp.ref) end)
		else
			itemBytes(ib, function(b)
				x64.mov(b, target, slotMem(S, S.slot[sp.ref]))
			end)
		end
	end
	local hi, lo = splitAddress(addr)
	itemBytes(ib, function(b)
		x64.movabs(b, x64.rax, x64.imm64(hi, lo)); x64.call(b, x64.rax)
	end)
	local d = S.reg[i]
	if d then
		if d.n ~= x64.rax.n then
			itemBytes(ib, function(b) x64.mov(b, d, x64.rax) end)
		end
	elseif S.slot[i] then
		storeSlot(S, ib, "gpr", x64.rax, S.slot[i])
	end
	reloadLive(S, ib, saved)
end
handlers[OP.CNEW] = function(S, i)
	local name = (S.J.xnew and S.J.xnew[i] == "vs") and "vsNew" or "cnew"
	emitCnew(S, i, name, { { ref = S.J.a[i] } })
end
handlers[OP.CNEWI] = function(S, i)
	emitCnew(S, i, "cnewI64", { { ref = S.J.a[i] }, { ref = S.J.b[i] } })
end

-- Record-store barrier.  The parent is old when its GCHead.mark equals the
-- VM's current epoch byte (vm/lj.h gcSet/gcBarrier); only then is the C
-- barrier helper called.  Layout keys: gc_mark (offset), gc_epoch_addr
-- (absolute address of uint8_t gcEpoch) or gc_epoch (a constant), and the
-- helper gcBarrierTab(Table *).
handlers[OP.TBAR] = function(S, i)
	local J = S.J
	local ib = {}
	S.body[i] = ib
	local a = J.a[i]
	touch(S, a, "gpr", i)
	local used = {}
	local t = fetchInto(S, ib, a, "gpr", used)
	local markOff = S.layout.gc_mark
	local epochAddr = S.layout.gc_epoch_addr
	local epochConst = S.layout.gc_epoch
	if markOff == nil or (epochAddr == nil and epochConst == nil) then
		nyi("TBAR layout")
	end
	used[t.n] = true
	local m = scratch(S, "gpr", used)
	itemBytes(ib, function(b) x64.movzxb(b, m, x64.mem(t, markOff)) end)
	if epochAddr ~= nil then
		local e = scratch(S, "gpr", used)
		local hi, lo = splitAddress(epochAddr)
		itemBytes(ib, function(b)
			x64.movabs(b, e, x64.imm64(hi, lo))
			x64.movzxb(b, e, x64.mem(e, 0))
			x64.cmp32(b, m, e)
		end)
	else
		itemBytes(ib, function(b) x64.cmp32(b, m, epochConst, "imm8") end)
	end
	local skip = "tbar" .. (S.lbl + 1)
	S.lbl = S.lbl + 1
	itemJcc(ib, "ne", skip)
	local addr = S.ctx.helpers and S.ctx.helpers.gcBarrierTab
	if addr == nil then nyi("helper gcBarrierTab") end
	local saved = saveLive(S, ib, i)
	itemBytes(ib, function(b) x64.mov(b, x64.rdi, t) end)
	local hi, lo = splitAddress(addr)
	itemBytes(ib, function(b)
		x64.movabs(b, x64.rax, x64.imm64(hi, lo)); x64.call(b, x64.rax)
	end)
	reloadLive(S, ib, saved)
	itemLabel(ib, skip)
end
handlers[OP.LOOP] = function(S, i)
	local ib = {}
	-- All PHI entry moves happen once, before the loop label; the back edge
	-- jumps past them to the label.  The PHI registers stay reserved until
	-- here so an entry value can never be allocated onto one of them.
	for _, phi in ipairs(S.phi) do
		local e = S.phiEntry[phi]
		if e then for _, it in ipairs(e) do ib[#ib + 1] = it end end
	end
	itemLabel(ib, "loop")
	S.body[i] = ib
	for _, phi in ipairs(S.phi) do
		local r = S.reg[phi]
		if r then
			S.phiAdopt[regKey(r)] = nil
			freeReg(S, r)
			S.reg[phi] = nil
		end
	end
end
handlers[OP.PHI] = function(S, i)
	local J = S.J
	local cls = classOf(J.t[i])
	local a = J.a[i]
	S.body[i] = {}
	touch(S, a, cls, i)
	local ib = {}
	local used = {}
	local ar = fetchInto(S, ib, a, cls, used)
	local d = S.reg[i]
	if d then
		if d.n ~= ar.n then
			itemBytes(ib, function(b)
				if cls == "xmm" then x64.movsd(b, d, ar) else x64.mov(b, d, ar) end
			end)
		end
	else
		storeSlot(S, ib, cls, ar, S.slot[i])
	end
	S.phiEntry[i] = ib
end
-- Side-trace endings --------------------------------------------------------
-- LINK: store every slot of the final snapshot (boxed Values) to the Lua
-- stack, then the fall block unwinds this trace's frame and tail-jumps to the
-- target trace's entry with rdi = BASE.  The target address is a reloc so a
-- flush before install cannot leave a stale pointer.
handlers[OP.LINK] = function(S, i)
	local J = S.J
	local ib = {}
	S.body[i] = ib
	local sn = J.b[i]
	local snap = J.snaps[sn]
	if not snap then error({ asmerr = "asm: LINK without snapshot" }) end
	touchSnap(S, i, sn)
	for _, e in ipairs(snap.entries) do
		local slot = e[1]
		if slot >= 0 then typedStore(S, ib, x64.r14, slot * 8, e[2]) end
	end
	S.link = { target = J.a[i] }
end

-- EXIT: unconditional exit to the interpreter through snapshot a.
handlers[OP.EXIT] = function(S, i)
	local ib = {}
	S.body[i] = ib
	local sn = S.J.a[i]
	-- A function-entry root trace ends at its start frame's RET with no side
	-- snapshot number: it tags the instruction's snapshot instead.  Either
	-- way the guard/EXIT gets its own exit entry (per-guard locations).
	if type(sn) ~= "number" or sn < 1 or sn > #S.J.snaps then
		sn = snapNo(S, i)
	else
		sn = snapFor(S, i, sn)
	end
	touchSnap(S, i, sn)
	encodeSnap(S, i, sn)
	itemJmp(ib, exitLabel(sn))
end

-- Pure ops with no code -----------------------------------------------------
handlers[OP.NOP] = function(S, i) S.body[i] = {} end
handlers[OP.BASE] = function(S, i) S.body[i] = {} end
local function flatten(S, prologue, tail)
	local list = {}
	for _, it in ipairs(prologue) do list[#list + 1] = it end
	for ref = REF_BIAS, S.J.nins - 1 do
		local items = S.body[ref]
		if items then for _, it in ipairs(items) do list[#list + 1] = it end end
	end
	if tail then for _, it in ipairs(tail) do list[#list + 1] = it end end
	return list
end
local function popFrame(b, Ssize)
	x64.add(b, x64.rsp, Ssize)
	x64.pop(b, x64.r15); x64.pop(b, x64.r14)
	x64.pop(b, x64.r13); x64.pop(b, x64.r12)
	x64.pop(b, x64.rbp); x64.pop(b, x64.rbx)
end
local function epilogue(b, Ssize)
	popFrame(b, Ssize)
	x64.ret(b)
end
local function assembleCode(list)
	local off, labels, relocs = 0, {}, {}
	for _, it in ipairs(list) do
		if it.t == "b" then off = off + #it.s
		elseif it.t == "l" then
			if labels[it.n] then error({ asmerr = "asm: duplicate label " .. it.n }) end
			labels[it.n] = off
		elseif it.t == "j" then off = off + (it.cc and 6 or 5)
		elseif it.t == "rel" then off = off + 10 end
	end
	local out = {}
	off = 0
	for _, it in ipairs(list) do
		if it.t == "rel" then
			-- movabs r10, <8-byte address>; the address is patched at install.
			-- r10 is neither allocatable nor a parent register location, so a
			-- side trace's inherited rax survives the curTrace store.
			out[#out + 1] = string.char(0x49, 0xBA) .. string.rep("\0", 8)
			relocs[#relocs + 1] = { off = off + 2, no = it.no }
			off = off + 10
		elseif it.t == "b" then
			out[#out + 1] = it.s
			off = off + #it.s
		elseif it.t == "j" then
			local target = labels[it.n]
			if target == nil then error({ asmerr = "asm: undefined label " .. it.n }) end
			local size = it.cc and 6 or 5
			local rel = target - (off + size)
			if it.cc then
				out[#out + 1] = string.char(0x0F, 0x80 + it.cc) .. le32(rel)
			else
				out[#out + 1] = string.char(0xE9) .. le32(rel)
			end
			off = off + size
		end
	end
	return table.concat(out), labels, relocs
end
-- Give every PHI the register of its right operand when possible: one
-- register then carries the value across the loop and the body definition
-- writes it directly.  PHIs whose back edge is another PHI (or whose right
-- operand's register is already claimed) get their own register and a copy at
-- the back edge; under pressure they share the right operand's spill slot or
-- get a slot of their own.
-- Ops that call into C and therefore save/reload every live register (see
-- saveLive).  A PHI must not adopt the register of such an instruction's
-- result: the reload after the call would put the pre-call value back over it.
local CALLISH = {
	[OP.CALLN] = true, [OP.CALLL] = true, [OP.CALLS] = true, [OP.CALLXS] = true,
	[OP.TNEW] = true, [OP.TDUP] = true, [OP.SNEW] = true, [OP.CNEW] = true,
	[OP.CNEWI] = true, [OP.HREF] = true, [OP.NEWREF] = true,
}

-- A guard that writes its result before testing it (ADDOV/SUBOV/MULOV and a
-- guarded CONV) must not share its register with the PHI it feeds: a snapshot
-- at that guard restores the left PHI, and the trap path would otherwise see
-- the already-clobbered result (e.g. the wrapped int of a failing ADDOV).
local function noAdopt(J, b)
	if type(b) ~= "number" or b < REF_BIAS then return false end
	local op = J.op[b]
	if CALLISH[op] then return true end
	if op == OP.ADDOV or op == OP.SUBOV or op == OP.MULOV then return true end
	if op == OP.CONV and isguard(J.t[b]) then return true end
	-- A typed load stores the raw Value into its destination before testing
	-- it (and unboxes in place), and HREFK writes its pointer before the
	-- node-key compare: a PHI sharing that register would be clobbered on the
	-- guard's exit path, whose snapshot restores the PHI.
	if op == OP.SLOAD or op == OP.ALOAD or op == OP.HLOAD
		or op == OP.ULOAD or op == OP.HREFK then
		return true
	end
	return false
end

local function classifyPhis(S, endPos)
	local slotOwn = {}
	-- A PHI used as another PHI's back edge must keep its loop value in a
	-- register of its own: adopting its body definition's register would
	-- overwrite that value before the dependent back-edge copy reads it (the
	-- classic swap `a, b = b, a + b`).
	local phiAsRight = {}
	for _, phi in ipairs(S.phi) do
		local b = S.J.b[phi]
		if type(b) == "number" and b >= REF_BIAS and S.J.op[b] == OP.PHI then
			phiAsRight[b] = true
		end
	end
	--- A PHI may share its right operand's register/slot only while the body
	--- still needs the PHI's own (entry) value: the right operand's definition
	--- overwrites that location, so any later use of the PHI -- an instruction
	--- operand or a snapshot entry of a later guard -- would read the next
	--- iteration's value.  LuaJIT's backward allocator avoids this by keeping
	--- the PHI register live; here the scan is explicit.
	local function usedAfter(phi, after)
		local J = S.J
		for r = after + 1, J.nins - 1 do
			if J.op[r] ~= OP.PHI and J.op[r] ~= OP.NOP then
				if J.a[r] == phi or J.b[r] == phi then return true end
			end
			local sn = J.snap and J.snap[r] or J.snapno and J.snapno[r]
			if sn then
				for _, e in ipairs(J.snaps[sn].entries) do
					if e[2] == phi then return true end
				end
			end
		end
		return false
	end
	for _, phi in ipairs(S.phi) do
		local cls = classOf(S.J.t[phi])
		local b = S.J.b[phi]
		local isPhiB = type(b) == "number" and b >= REF_BIAS
			and S.J.op[b] == OP.PHI
		local isCallB = noAdopt(S.J, b)
		local validB = type(b) == "number"
			and (b >= REF_BIAS or S.J.kref[b] == true)
		local late = validB and b >= REF_BIAS and usedAfter(phi, b)
		local rb, bs
		if validB and not isPhiB and not isCallB then
			if classOf(S.J.t[b]) ~= cls then nyi("PHI class mismatch") end
			touch(S, b, cls, endPos)
			rb, bs = S.reg[b], S.slot[b]
		elseif validB and isCallB then
			-- No adoption for a call or a write-then-guard result, but the
			-- back-edge copy still reads it, so it needs a location.
			if classOf(S.J.t[b]) ~= cls then nyi("PHI class mismatch") end
			touch(S, b, cls, endPos)
		end
		local function own()
			local rp = alloc(S, cls, nil)
			if rp then
				S.reg[phi] = rp
				S.phiAdopt[regKey(rp)] = phi
			else
				S.slot[phi] = newSlot(S)
			end
		end
		local ownIt = phiAsRight[phi]
		if not ownIt and type(b) == "number" and b >= REF_BIAS
			and usedAfter(phi, b) then
			ownIt = true
		end
		if ownIt then
			own()
			if validB and b ~= phi then S.phiCopy[phi] = true end
		elseif rb and not late and not S.phiAdopt[regKey(rb)] then
			S.reg[phi] = rb
			S.phiAdopt[regKey(rb)] = phi
		elseif rb then
			own()
			S.phiCopy[phi] = true
		elseif bs then
			if not late and not slotOwn[bs] then
				S.slot[phi] = bs
				slotOwn[bs] = phi
			else
				own()
				S.phiCopy[phi] = true
			end
		else
			own()
			if validB and b ~= phi then S.phiCopy[phi] = true end
		end
	end
	for _, phi in ipairs(S.phi) do
		if S.phiCopy[phi] then S.phiTmp[phi] = newSlot(S) end
	end
end
-- Parallel register copy for the loop back edge (asm_phi_shuffle's job).
-- A register destination must not be a source of a pending move; a cycle is
-- broken by parking one destination in a temporary slot (a scratch location).
local function parallelCopy(S, ib, moves)
	-- Register numbers are per class: GPR 0 (rax) and XMM 0 share the number
	-- but not the register.  regKey() makes the comparison class-aware.
	local function conflict(k)
		local d = regKey(moves[k].dst)
		for j, o in ipairs(moves) do
			if j ~= k and o.srcReg and regKey(o.srcReg) == d then return true end
		end
		return false
	end
	for k = #moves, 1, -1 do
		local m = moves[k]
		if m.srcReg and regKey(m.srcReg) == regKey(m.dst) then
			table.remove(moves, k)
		end
	end
	while #moves > 0 do
		local progress = false
		for k = #moves, 1, -1 do
			local m = moves[k]
			if not conflict(k) then
				if m.srcReg then
					itemBytes(ib, function(b)
						if m.cls == "xmm" then x64.movsd(b, m.dst, m.srcReg)
						else x64.mov(b, m.dst, m.srcReg) end
					end)
				elseif m.srcSlot then
					loadSlot(S, ib, m.cls, m.dst, m.srcSlot)
				elseif isConst(S, m.b) then
					itemBytes(ib, function(b)
						if m.cls == "xmm" then
							local hi, lo = IR.numbits(S.J.kvals[m.b])
							x64.movabs(b, x64.r11, x64.imm64(hi, lo))
							x64.movq(b, m.dst, x64.r11)
						else
							loadConstGPR(S, b, m.dst, m.b)
						end
					end)
				else
					loadSlot(S, ib, m.cls, m.dst, S.slot[m.b])
				end
				table.remove(moves, k)
				progress = true
			end
		end
		if not progress then
			local m = moves[1]
			local slot = newSlot(S)
			storeSlot(S, ib, m.cls, m.dst, slot)
			for _, o in ipairs(moves) do
				if o.srcReg and regKey(o.srcReg) == regKey(m.dst) then
					o.srcReg = nil
					o.b = nil
					o.srcSlot = slot
				end
			end
		end
	end
end
local function emitPhiTail(S, tail)
	local copies = {}
	for _, phi in ipairs(S.phi) do
		if S.phiCopy[phi] then
			copies[#copies + 1] = {
				phi = phi, b = S.J.b[phi], cls = classOf(S.J.t[phi]),
				dstReg = S.reg[phi], dstSlot = S.slot[phi],
			}
		end
	end
	if #copies == 0 then return end
	local slotDst = {}
	for _, c in ipairs(copies) do
		if c.dstSlot then slotDst[c.dstSlot] = true end
	end
	local needMem = false
	for _, c in ipairs(copies) do
		local b = c.b
		if type(b) == "number" and b >= REF_BIAS and not S.reg[b]
			and S.slot[b] and slotDst[S.slot[b]] then needMem = true end
	end
	if needMem then
		-- Two-phase copy through the per-PHI temp slot: no ordering hazards.
		for _, c in ipairs(copies) do
			local used = {}
			local src = fetchInto(S, tail, c.b, c.cls, used)
			storeSlot(S, tail, c.cls, src, S.phiTmp[c.phi])
		end
		for _, c in ipairs(copies) do
			local used = {}
			local tmp = scratch(S, c.cls, used)
			loadSlot(S, tail, c.cls, tmp, S.phiTmp[c.phi])
			if c.dstReg then
				itemBytes(tail, function(b)
					if c.cls == "xmm" then x64.movsd(b, c.dstReg, tmp)
					else x64.mov(b, c.dstReg, tmp) end
				end)
			else
				storeSlot(S, tail, c.cls, tmp, c.dstSlot)
			end
		end
		return
	end
	-- Slot destinations first: they read values the parallel move overwrites.
	for _, c in ipairs(copies) do
		if c.dstSlot then
			local used = {}
			local src = fetchInto(S, tail, c.b, c.cls, used)
			storeSlot(S, tail, c.cls, src, c.dstSlot)
		end
	end
	local moves = {}
	for _, c in ipairs(copies) do
		if c.dstReg then
			local sr
			if type(c.b) == "number" and c.b >= REF_BIAS then sr = S.reg[c.b] end
			moves[#moves + 1] = {
				dst = c.dstReg, cls = c.cls, srcReg = sr, b = c.b,
			}
		end
	end
	parallelCopy(S, tail, moves)
end
local function flushRestores(S, i)
	if #S.restores == 0 then return end
	local ib = S.body[i]
	if not ib then
		ib = {}
		S.body[i] = ib
	end
	for _, rs in ipairs(S.restores) do
		loadSlot(S, ib, rs.cls, rs.reg, rs.slot)
	end
	S.restores = {}
end
-- Side-trace head: an inherited value arrives in the parent's register or
-- spill slot (the shared frame keeps spill offsets identical).  Move each one
-- to the location the side trace's allocator chose.  Destinations and sources
-- can overlap (a swap), so emit in parallel-copy order: a move whose
-- destination is no remaining source is safe; a cycle is broken by parking one
-- source in a scratch register or a fresh spill slot (asm_head_side's shuffle;
-- r10/r11 and xmm14/xmm15 are never allocatable, so no parent location or
-- allocated target can be one).
local function emitInheritHead(S, ib)
	local J = S.J
	if not J.inherit then return end
	local moves = {}
	for ref = REF_BIAS, J.nins - 1 do
		local inh = J.inherit[ref]
		local dreg, dslot = S.reg[ref], S.slot[ref]
		if inh and (dreg or dslot) then
			local cls = classOf(J.t[ref])
			local src
			local k = inh.kind
			if k == 2 or k == 3 then
				src = { kind = "reg", r = GPR_N[inh.loc] }
			elseif k == 4 then
				src = { kind = "reg", r = XMM_N[inh.loc] }
			elseif k == 5 or k == 6 or k == 7 then
				src = { kind = "slot", s = inh.loc }
			else
				nyi("inherit kind " .. tostring(k))
			end
			if src.kind == "reg" then
				if not src.r then nyi("inherit register") end
				if src.r.kind ~= (cls == "xmm" and "xmm" or "gpr") then
					nyi("inherit class")
				end
			end
			local dst = dreg and { kind = "reg", r = dreg }
				or { kind = "slot", s = dslot }
			local self = (dst.kind == "reg" and src.kind == "reg"
				and dst.r.n == src.r.n)
				or (dst.kind == "slot" and src.kind == "slot"
					and dst.s == src.s)
			if not self then
				moves[#moves + 1] = { cls = cls, dst = dst, src = src }
			end
		end
	end
	if #moves == 0 then return end
	local function same(a, b)
		if a.kind ~= b.kind then return false end
		if a.kind == "reg" then
			return a.r.kind == b.r.kind and a.r.n == b.r.n
		end
		return a.s == b.s
	end
	local function move(m)
		local dst, src, cls = m.dst, m.src, m.cls
		if src.kind == "reg" and dst.kind == "reg" then
			itemBytes(ib, function(b)
				if cls == "xmm" then x64.movsd(b, dst.r, src.r)
				else x64.mov(b, dst.r, src.r) end
			end)
		elseif src.kind == "reg" then
			storeSlot(S, ib, cls, src.r, dst.s)
		elseif dst.kind == "reg" then
			loadSlot(S, ib, cls, dst.r, src.s)
		else
			local scr = cls == "xmm" and x64.xmm15 or x64.r10
			loadSlot(S, ib, cls, scr, src.s)
			storeSlot(S, ib, cls, scr, dst.s)
		end
	end
	while #moves > 0 do
		local progressed = false
		for k = #moves, 1, -1 do
			local m = moves[k]
			local blocked = false
			for j, o in ipairs(moves) do
				if j ~= k and same(o.src, m.dst) then blocked = true; break end
			end
			if not blocked then
				move(m)
				table.remove(moves, k)
				progressed = true
			end
		end
		if not progressed then
			local m = moves[1]
			local sc
			if m.src.kind == "slot" then
				sc = { kind = "slot", s = newSlot(S) }
				local scr = m.cls == "xmm" and x64.xmm15 or x64.r10
				loadSlot(S, ib, m.cls, scr, m.src.s)
				storeSlot(S, ib, m.cls, scr, sc.s)
			elseif m.cls == "xmm" then
				sc = { kind = "reg", r = x64.xmm14 }
				itemBytes(ib, function(b) x64.movsd(b, x64.xmm14, m.src.r) end)
			else
				sc = { kind = "reg", r = x64.r10 }
				itemBytes(ib, function(b) x64.mov(b, x64.r10, m.src.r) end)
			end
			for _, o in ipairs(moves) do
				if same(o.src, m.src) then o.src = sc end
			end
		end
	end
end
local function realAssemble(J, ctx)
	check(type(J) == "table" and J.nins, "asm: bad trace")
	check(type(ctx) == "table" and type(ctx.layout) == "table", "asm: missing layout")
	check(ctx.exitState ~= nil and ctx.exitHandler ~= nil, "asm: missing exit addresses")
	local S = newState(J, ctx)
	-- Pre-scan the loop shape.
	for ref = REF_BIAS, J.nins - 1 do
		local op = J.op[ref]
		if op == OP.LOOP then
			if S.loopRef then nyi("multiple LOOP") end
			S.loopRef = ref
		elseif op == OP.PHI then
			S.phi[#S.phi + 1] = ref
		end
	end
	if #S.phi > 0 and not S.loopRef then nyi("PHI without LOOP") end
	if S.loopRef and S.phi[1] and S.phi[1] < S.loopRef then nyi("PHI before LOOP") end
	S.lastPhi = S.phi[#S.phi] or 0
	classifyPhis(S, J.nins)
	-- A pre-roll value used by the loop body (or restored by a body snapshot)
	-- must stay in its register across the back edge: the backward allocator's
	-- straight-line liveness would otherwise reuse it for a body instruction
	-- that runs after the use but before the next iteration's use.  Pin those
	-- refs up front, exactly like the PHIs.
	local function markCross(x)
		if type(x) == "number" and x >= REF_BIAS and x < S.loopRef then
			S.cross[x] = true
		end
	end
	if S.loopRef then
		for ref = S.loopRef + 1, J.nins - 1 do
			-- A PHI's left operand is only read by the entry moves before the
			-- loop label, and its right one by the back-edge copy (whose
			-- location classifyPhis already reserved); neither crosses the
			-- loop body.
			if J.op[ref] ~= OP.PHI then
				markCross(J.a[ref])
				markCross(J.b[ref])
			end
			local sn = J.snap and J.snap[ref]
			if sn then
				for _, e in ipairs(J.snaps[sn].entries) do markCross(e[2]) end
			end
		end
		local pinned = {}
		for ref in pairs(S.cross) do pinned[#pinned + 1] = ref end
		table.sort(pinned)
		for _, ref in ipairs(pinned) do
			if not S.reg[ref] and not S.slot[ref] then
				local r = alloc(S, classOf(J.t[ref]), nil)
				if r then S.reg[ref] = r else S.slot[ref] = newSlot(S) end
			end
		end
	end
	-- The loop back edge copies only the PHIs that could not share a register
	-- with their right operand; then it jumps back to the loop label.
	local tail
	if S.loopRef then
		tail = {}
		emitPhiTail(S, tail)
		itemJmp(tail, "loop")
	end
	-- Backwards single pass.  Registers are allocated on the first (backward)
	-- use and released at the definition.
	local ALWAYS = {
		[OP.ASTORE] = true, [OP.HSTORE] = true, [OP.ADDOV] = true,
		[OP.NEWREF] = true,
		[OP.SUBOV] = true, [OP.CALLN] = true, [OP.CALLL] = true,
		[OP.CALLS] = true, [OP.TNEW] = true, [OP.TDUP] = true,
		[OP.SNEW] = true, [OP.TBAR] = true, [OP.NOP] = true,
		[OP.BASE] = true, [OP.HREFK] = true, [OP.LINK] = true,
		[OP.EXIT] = true, [OP.SSTORE] = true, [OP.XSTORE] = true,
		[OP.CALLXS] = true, [OP.CNEW] = true, [OP.CNEWI] = true,
	}
	local COMPARE = {
		[OP.LT] = true, [OP.GE] = true, [OP.LE] = true, [OP.GT] = true,
		[OP.ULT] = true, [OP.UGE] = true, [OP.ULE] = true, [OP.UGT] = true,
		[OP.EQ] = true, [OP.NE] = true, [OP.ABC] = true,
	}
	for i = J.nins - 1, REF_BIAS, -1 do
		local op = J.op[i]
		S.evictOk = i > (S.lastPhi > 0 and S.lastPhi or (S.loopRef or 0))
		if COMPARE[op] then
			emitCompare(S, i)
		elseif op == OP.PHI or op == OP.LOOP or op == OP.KSLOT then
			local h = handlers[op]
			if h then h(S, i) end
		else
			local h = handlers[op]
			if not h then nyi(NAME[op] or ("op" .. tostring(op))) end
			if (S.reg[i] or S.slot[i]) or isguard(J.t[i]) or ALWAYS[op] then
				h(S, i)
			else
				S.body[i] = {}
			end
		end
		flushRestores(S, i)
		local r = S.reg[i]
		if r then
			local owner = S.phiAdopt[regKey(r)]
			if owner == i then
				-- A PHI register stays reserved until LOOP releases it.
			elseif owner then
				-- The right operand of a PHI: still owned by the PHI.
				S.reg[i] = nil
			elseif S.cross[i] or (J.inherit and J.inherit[i]) then
				-- A loop-invariant value used by the body (pinned across the
				-- back edge) or a side trace's inherited value (the head move
				-- writes it before any body instruction): never handed out
				-- again.
			else
				freeReg(S, r)
				S.reg[i] = nil
			end
		end
	end
	-- Snapshot blob (before sizing: snapEntry can still hand out spill slots
	-- for values that only a snapshot names).
	local snap = {}
	for sn = 1, S.nsnap do
		local words = S.snapOut[sn]
		if not words then
			-- Unreferenced snapshot: keep its index but do not decode entries.
			local s = S.snapSrc[sn] or J.snaps[sn]
			words = { s.pc, #s.frames, 0 }
			for _, f in ipairs(s.frames) do
				words[#words + 1] = constIndex(S, f[1])
				words[#words + 1] = f[2]
				words[#words + 1] = f[3]
			end
		end
		for _, w in ipairs(words) do snap[#snap + 1] = w % TWO32 end
	end
	-- Layout.  Every trace body runs in the same fixed native frame; only a
	-- trace entered from C (a root, or a side trace whose parent snapshot the
	-- inherited path cannot express) carries an entry prologue.  A side trace
	-- with an inherit list starts at its body: the parent's patched exit jmps
	-- straight there and the shared frame still holds the parent's registers
	-- and spill slots, so no epilogue/prologue runs on the transfer.
	local prologue = {}
	local inherit = (J.inherit ~= nil) and J.sideInfo and J.sideInfo.psnap
	if J.sideInfo and not inherit then
		-- Fallback entry: a parent snapshot the inherited path cannot express
		-- (more than one frame).  Save ExitState, let C restore the snapshot
		-- into the Lua stack and return BASE, unwind the parent frame, then
		-- enter this trace through its normal prologue.
		local exHi, exLo = splitAddress(ctx.exitState)
		local fnAddr = ctx.helpers and ctx.helpers.exitToSide
		if fnAddr == nil then nyi("helper exitToSide") end
		local fHi, fLo = splitAddress(fnAddr)
		local exitno = J.sideInfo.exit
		itemLabel(prologue, "sideStub")
		itemBytes(prologue, function(b)
			x64.movabs(b, x64.r11, x64.imm64(exHi, exLo))
			for _, r in ipairs(SAVE_GPR) do
				x64.mov(b, x64.mem(x64.r11, ES_GPR + 8 * r.n), r)
			end
		end)
		for n = 0, 15 do
			itemBytes(prologue, function(b)
				x64.movsd(b, x64.mem(x64.r11, ES_XMM + 8 * n), x64["xmm" .. n])
			end)
		end
		itemBytes(prologue, function(b)
			x64.mov(b, x64.mem(x64.r11, ES_SPILL), x64.rsp)
			x64.mov32(b, x64.mem(x64.r11, ES_EXITNO), exitno)
			x64.mov(b, x64.rdi, x64.r11)
			x64.movabs(b, x64.rax, x64.imm64(fHi, fLo))
			x64.call(b, x64.rax)
			-- The handler restored the snapshot and returns BASE.
			x64.mov(b, x64.rdi, x64.rax)
			x64.movabs(b, x64.r11, x64.imm64(exHi, exLo))
			x64.mov(b, x64.rsp, x64.mem(x64.r11, ES_SPILL))
			x64.add(b, x64.rsp, SFRAME)
			x64.pop(b, x64.r15); x64.pop(b, x64.r14)
			x64.pop(b, x64.r13); x64.pop(b, x64.r12)
			x64.pop(b, x64.rbp); x64.pop(b, x64.rbx)
		end)
		itemJmp(prologue, "entry")
	end
	if not inherit then
		itemLabel(prologue, "entry")
		itemBytes(prologue, function(b)
			for _, r in ipairs({ x64.rbx, x64.rbp, x64.r12, x64.r13, x64.r14,
				x64.r15 }) do x64.push(b, r) end
			x64.sub(b, x64.rsp, SFRAME)
			x64.mov(b, x64.r14, x64.rdi)
		end)
	else
		itemLabel(prologue, "entry")
	end
	itemLabel(prologue, "body")
	if inherit then
		-- Make this trace current (its own exits restore against its
		-- snapshots; the number is patched at install), then move the
		-- inherited values to the registers/slots the allocator chose.
		local ctHi, ctLo = splitAddress(ctx.curTrace)
		itemBytes(prologue, function(b)
			x64.movabs(b, x64.r11, x64.imm64(ctHi, ctLo))
		end)
		prologue[#prologue + 1] = { t = "rel", no = -1 }
		itemBytes(prologue, function(b)
			x64.mov32(b, x64.mem(x64.r11, 0), x64.r10)
		end)
		emitInheritHead(S, prologue)
	end
	local suffix = {}
	-- Exit stubs: push n and jump to the common exit.
	for n = 0, S.nsnap - 1 do
		itemLabel(suffix, "exit" .. n)
		itemBytes(suffix, function(b) x64.pushImm(b, n) end)
		itemJmp(suffix, "common")
	end
	-- Common exit: save everything, call the handler, restore and return.
	itemLabel(suffix, "common")
	local exitHi, exitLo = splitAddress(ctx.exitState)
	local handleHi, handleLo = splitAddress(ctx.exitHandler)
	itemBytes(suffix, function(b)
		x64.movabs(b, x64.r11, x64.imm64(exitHi, exitLo))
		for _, r in ipairs(SAVE_GPR) do
			x64.mov(b, x64.mem(x64.r11, ES_GPR + 8 * r.n), r)
		end
	end)
	for n = 0, 15 do
		itemBytes(suffix, function(b)
			x64.movsd(b, x64.mem(x64.r11, ES_XMM + 8 * n), x64["xmm" .. n])
		end)
	end
	itemBytes(suffix, function(b)
		x64.lea(b, x64.rax, x64.mem(x64.rsp, 8))
		x64.mov(b, x64.mem(x64.r11, ES_GPR + 8 * 4), x64.rax)
		x64.mov(b, x64.mem(x64.r11, ES_SPILL), x64.rax)
		x64.mov32(b, x64.rax, x64.mem(x64.rsp, 0))
		x64.mov32(b, x64.mem(x64.r11, ES_EXITNO), x64.rax)
		x64.sub(b, x64.rsp, 8)
		x64.mov(b, x64.rdi, x64.r11)
		x64.movabs(b, x64.rax, x64.imm64(handleHi, handleLo))
		x64.call(b, x64.rax)
		x64.add(b, x64.rsp, 8)   -- undo the call alignment
		x64.add(b, x64.rsp, 8)   -- discard the pushed exit number
		epilogue(b, SFRAME)
	end)
	local fall = {}
	if not S.loopRef then
		if S.link then
			-- LINK: the snapshot's slots were already stored (boxed) to the
			-- Lua stack; make the target the current trace (its exits restore
			-- against its own snapshots) and tail-jump into its body.  The
			-- shared frame is not unwound: the target's pre-roll SLOADs reload
			-- the slots and its guards exit normally.
			local linkNo, linkTarget = S.link.target, S.ctx.curTrace
			if linkTarget == nil then nyi("ctx.curTrace") end
			local ctHi, ctLo = splitAddress(linkTarget)
			itemBytes(fall, function(b)
				x64.movabs(b, x64.r11, x64.imm64(ctHi, ctLo))
				x64.mov32(b, x64.mem(x64.r11, 0), linkNo)
			end)
			fall[#fall + 1] = { t = "rel", no = linkNo }
			itemBytes(fall, function(b) x64.jmpReg(b, x64.r10) end)
		else
			itemBytes(fall, function(b) x64.bxor32(b, x64.rax, x64.rax) end)
			itemBytes(fall, function(b) epilogue(b, SFRAME) end)
		end
	end
	local all = flatten(S, prologue)
	for _, it in ipairs(fall) do all[#all + 1] = it end
	if tail then for _, it in ipairs(tail) do all[#all + 1] = it end end
	for _, it in ipairs(suffix) do all[#all + 1] = it end
	local code, labels, relocs = assembleCode(all)
	local exitOff = {}
	for n = 0, S.nsnap - 1 do exitOff[n + 1] = labels["exit" .. n] end
	return {
		code = code,
		loop = labels["loop"],
		entry = labels["entry"],
		body = labels["body"],
		exits = exitOff,
		relocs = relocs,
		ssize = SFRAME,
		consts = S.constVals,
		consts64 = S.const64,
		snap = snap,
		nexit = S.nsnap,
		slotops = S.slotOps,
		evictions = S.evictions,
	}
end
--- Assemble a trace.  Returns the output table, or nil and a reason.
function asm.assemble(J, ctx)
	local ok, res = pcall(realAssemble, J, ctx)
	if ok then return res end
	if type(res) == "table" and res.nyi then return nil, res.nyi end
	if type(res) == "table" and res.regalloc then return nil, "regalloc" end
	if type(res) == "table" and res.asmerr then error(res.asmerr, 0) end
	error(res, 0)
end
return asm
-- jit.analysis.luainline — J3c: the methods inline chain.
--
-- A hot loop's `p:add(q):dot(q)` is three Lua calls and one fresh Point per
-- iteration.  The two region CALLs can be replaced by their callees' bodies
-- when every piece of the chain is known and guardable:
--
--   add  = p:add resolved from the live receiver at compile time; at run time
--          the closure the SELF actually produced is guarded by **proto**, so
--          a rebound method falls back to the generic call while a fresh
--          closure of the same proto (a loop function called again, building
--          its own Point table) stays inlined;
--   new  = the live closure's upvalue table's `new` field, read at the use
--          site and guarded by proto the same way;
--   dot  = the live metatable's `dot`, guarded by proto at the second call;
--          its `__index` must still be the metatable itself, because only
--          then does the dropped SELF mean "look dot up in Point";
--   setmetatable = the native, guarded at region entry through the same
--          globals table the interpreter's R0 holds.
--
-- Protos are pinned at compile time (reflect.pinAt), and every upvalue (the
-- Point table the constructor receives, the metatable the constructor sets)
-- is read from the live closure, never from a baked address.  That is what
-- makes the pass sound for closures of the analysed protos whose upvalues
-- differ from the ones seen at compile time.
--
-- The callee bodies must be straight-line and exactly the known shapes: add
-- computing `self.x + o.x, self.y + o.y`, new building `{x = x, y = y}` and
-- calling setmetatable, dot computing `self.x*o.x + self.y*o.y`.  Anything
-- else is refused.  The inline expansion uses private frame slots for the
-- callees' temporaries (mapped through frame.compute), never the caller's
-- live registers, so a guard failure can always resume at the caller CALL
-- (or, for the dropped SELF, at that SELF) and re-run the original ops.
--
-- The constructor result is scalar-replaced: its x/y fields live in private
-- slots and the fresh table is materialized by emit/luainline.lua at the
-- region's cold exits.  `LJ_NOLUAINLINE=1` refuses the whole pass and
-- `LJ_NOLUAINLINESINK=1` keeps the inlining but allocates the table, the
-- bisection knobs for the two halves.
--
-- J5 LICM: when the chain's receiver and argument are region-entry values and
-- nothing in the region can write a table or run Lua code, the whole chain is
-- loop-invariant.  It is then evaluated once, in the region prologue, and the
-- body keeps only the result load, the accumulator add and the loop control.
-- Every guard the per-iteration form ran still runs -- once, at entry -- and a
-- failure bails to the FPREP, which is where the interpreter re-enters the
-- loop.  `LJ_NOLICM=1` keeps the per-iteration inlining.

local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local reflect = require("lj.jit.reflect")
local ffi = require("ffi")

local liveMethod = reflect.liveMethod
local liveRegister = reflect.liveRegister
local valuePtr = reflect.valuePtr
local peek4, peekPtr = reflect.peek4, reflect.peekPtr
local reflectProto = reflect.reflectProto
local objectValueU64 = reflect.objectValueU64
local objectValueAt = reflect.objectValueAt
local loadU64 = reflect.loadU64
local tableField = reflect.tableField
local pinAt = reflect.pinAt
local calls = require("lj.jit.analysis.calls")

local onLj = type(ffi) == "table" and type(ffi.lib) == "function"
-- Enabled by default now that the chain is verified end to end;
-- LJ_NOLUAINLINE=1 refuses it for bisection.  LJ_LUAINLINE=1 remains accepted
-- as an explicit enable for older experiments.
local noInline = os.getenv("LJ_NOLUAINLINE") ~= nil
local noLicm = os.getenv("LJ_NOLICM") ~= nil

local M = {}

--- The u64 Value whose bytes are the eight-byte constant Value `s`.
local function bytesU64(s)
	if type(s) ~= "string" or #s < 8 then return nil end
	local v = ffi.u64()
	ffi.copy(ffi.addr(v) + 32, s, 8)
	return v
end

local function kindOf(v)
	if type(v) ~= "cdata" then return nil end
	local b = ffi.cast(ffi.ptr(ffi.u8), ffi.addr(v) + 32)
	if b[6] ~= 0xFC or b[7] ~= 0xFF then return nil end
	return peek4(valuePtr(v), 0) % 256
end

local function isNil(v)
	local b = ffi.cast(ffi.ptr(ffi.u8), ffi.addr(v) + 32)
	return b[0] == 1 and b[6] == 0xFC and b[7] == 0x7F
end

--- The address of upvalue `idx`'s slot for the boxed closure `closure`.
local function upSlot(closure, idx)
	local upvals = peekPtr(valuePtr(closure), 24)
	if ffi.cast(ffi.u64, upvals) == 0 then return nil end
	local upv = peekPtr(upvals, 8 * (idx - 1))
	if ffi.cast(ffi.u64, upv) == 0 then return nil end
	return peekPtr(upv, 16)
end

--- The boxed Value in upvalue `idx` of `closure`.
local function upValue(closure, idx)
	local s = upSlot(closure, idx)
	return s and loadU64(s, 0)
end

--- The whole-function proto of a closure Value, pinned for the lifetime of
--- the emitted code (the ops were read from it at compile time).
local function closureProto(v)
	if kindOf(v) ~= 2 then return nil end
	local p = peekPtr(valuePtr(v), 16)
	if ffi.cast(ffi.u64, p) == 0 then return nil end
	if not pinAt(p) then return nil end
	return reflectProto(p)
end

local function named(proto, k, name)
	return type(k) == "number" and proto.strs[k] == name
end

--- One x/y field-read pair: two GETFIELDs (the historical shape) or the fused
--- GETFIELD2 that reads both in one op.  Returns the index after the pair and
--- the key constant, or nil when the pair is not the shape this pass expects.
---@param p table  the callee proto
---@param o table  its ops
---@param at integer
---@param r1 integer  first destination; the second is r1 + 1
---@param name string
---@return integer? nextIndex
---@return integer? key
local function readPair(p, o, at, r1, name)
	local f1 = o[at]
	if not f1 then return nil end
	if f1[1] == Op.GETFIELD2 then
		-- Fused: the first table is param 1, the second is param 2, and the
		-- two destinations are r1 and r1 + 1.
		local packed = f1[4]
		local other, key = packed % 16, (packed - packed % 16) / 16
		if f1[2] == r1 and f1[3] == 1 and other == 2 and named(p, key, name) then
			return at + 1, key
		end
		return nil
	end
	local f2 = o[at + 1]
	if not f2 then return nil end
	if f1[1] == Op.GETFIELD and f1[2] == r1 and f1[3] == 1
	   and f2[1] == Op.GETFIELD and f2[2] == r1 + 1 and f2[3] == 2
	   and f1[4] == f2[4] and named(p, f1[4], name) then
		return at + 2, f1[4]
	end
	return nil
end

--- One field-read pair followed by its arithmetic: the fused FIELDADD/FIELDMUL
--- (which carries the operation) or the historical pair plus the separate op.
---@return integer? nextIndex
---@return integer? key
local function readPairArith(p, o, at, r1, name, arith)
	local f = o[at]
	if not f then return nil end
	if f[1] == Op.FIELDADD or f[1] == Op.FIELDMUL then
		-- The fused op names the arithmetic itself: ADD -> FIELDADD, MUL ->
		-- FIELDMUL, with the second table in c's low nibble.
		local fusedOp = arith == Op.ADD and Op.FIELDADD or Op.FIELDMUL
		local packed = f[4]
		local other, key = packed % 16, (packed - packed % 16) / 16
		if f[1] == fusedOp and f[2] == r1 and f[3] == 1 and other == 2
		   and named(p, key, name) then
			return at + 1, key
		end
		return nil
	end
	local n, key = readPair(p, o, at, r1, name)
	if not n then return nil end
	local op = o[n]
	if not op or op[1] ~= arith or op[2] ~= r1 or op[3] ~= r1
	   or op[4] ~= r1 + 1 then return nil end
	return n + 1, key
end

--- `Point.add`: the constructor's callee load (GETUPVFIELD or GETUPV;GETFIELD),
--- then the x and y field sums, CALL, dynamic RET.
local function checkAdd(p)
	if p.numParams ~= 2 or p.hasVararg or p.numUpvals ~= 1 then return nil end
	local o = p.ops
	local at, newKey
	if o[1] and o[1][1] == Op.GETUPVFIELD and o[1][2] == 3 and o[1][3] == 1 then
		at, newKey = 2, o[1][4]
	elseif o[1] and o[1][1] == Op.GETUPV and o[1][2] == 4 and o[1][3] == 1
	   and o[2] and o[2][1] == Op.GETFIELD and o[2][2] == 3 and o[2][3] == 4 then
		at, newKey = 3, o[2][4]
	elseif o[1] and o[1][1] == Op.GETUPV and o[1][2] == 3 and o[1][3] == 1
	   and o[2] and o[2][1] == Op.GETFIELD and o[2][2] == 3 and o[2][3] == 3 then
		-- expr.lua loads the upvalue directly into the final destination, so
		-- the unfused JIT view is GETUPV R3; GETFIELD R3,R3 rather than the
		-- historical R4 -> R3 copy.
		at, newKey = 3, o[2][4]
	else
		return nil
	end
	if not named(p, newKey, "new") then return nil end
	local n1, kx = readPairArith(p, o, at, 4, "x", Op.ADD)
	if not n1 then return nil end
	local n2, ky = readPairArith(p, o, n1, 5, "y", Op.ADD)
	if not n2 then return nil end
	local c, r = o[n2], o[n2 + 1]
	if not c or c[1] ~= Op.CALL or c[2] ~= 3 or c[3] ~= 3 or c[4] ~= 0 then return nil end
	if not r or r[1] ~= Op.RET or r[2] ~= 3 or r[3] ~= 0 then return nil end
	if n2 + 1 ~= #o then return nil end
	return { newKey = newKey, kx = kx, ky = ky }
end

--- `Point.new`: GETFIELD setmetatable; NEWTAB; SETFIELD x/y; GETUPV; CALL;
--- dynamic RET of the call.
local function checkNew(p)
	if p.numParams ~= 2 or p.hasVararg or p.numUpvals ~= 1 then return nil end
	local o = p.ops
	if o[1][1] ~= Op.GETFIELD or o[1][2] ~= 3 or o[1][3] ~= 0
	   or not named(p, o[1][4], "setmetatable") then return nil end
	-- The table is either the historical NEWTAB plus its two stores, or the
	-- fused NEWTAB2 (b = x | kx << 4, c = y | ky << 4, hash part exactly 2).
	local kx, ky, asize, hsize, at
	if o[2][1] == Op.NEWTAB2 and o[2][2] == 4 then
		local c1, c2 = o[2][3], o[2][4]
		if c1 % 16 ~= 1 or c2 % 16 ~= 2 then return nil end
		kx, ky = (c1 - c1 % 16) / 16, (c2 - c2 % 16) / 16
		asize, hsize, at = 0, 2, 3
	elseif o[2][1] == Op.NEWTAB and o[2][2] == 4 then
		kx, ky = o[3][4], o[4][4]
		if o[3][1] ~= Op.SETFIELD or o[3][2] ~= 4 or o[3][3] ~= 1 or o[3][4] ~= kx then return nil end
		if o[4][1] ~= Op.SETFIELD or o[4][2] ~= 4 or o[4][3] ~= 2 or o[4][4] ~= ky then return nil end
		asize, hsize, at = o[2][3], o[2][4], 5
	else
		return nil
	end
	if not named(p, kx, "x") or not named(p, ky, "y") then return nil end
	if #o ~= at + 2 then return nil end
	if o[at][1] ~= Op.GETUPV or o[at][2] ~= 5 or o[at][3] ~= 1 then return nil end
	if o[at + 1][1] ~= Op.CALL or o[at + 1][2] ~= 3 or o[at + 1][3] ~= 3
	   or o[at + 1][4] ~= 0 then return nil end
	if o[at + 2][1] ~= Op.RET or o[at + 2][2] ~= 3 or o[at + 2][3] ~= 0 then return nil end
	return { ksm = o[1][4], asize = asize, hsize = hsize,
	         kx = kx, ky = ky }
end

--- `Point.dot`: x*y sums, fixed one-result RET.
local function checkDot(p)
	if p.numParams ~= 2 or p.hasVararg or p.numUpvals ~= 0 then return nil end
	local o = p.ops
	local n1, kx = readPairArith(p, o, 1, 3, "x", Op.MUL)
	if not n1 then return nil end
	local n2, ky = readPairArith(p, o, n1, 4, "y", Op.MUL)
	if not n2 then return nil end
	local add, r = o[n2], o[n2 + 1]
	if not add or add[1] ~= Op.ADD or add[2] ~= 3 or add[3] ~= 3 or add[4] ~= 4 then return nil end
	if not r or r[1] ~= Op.RET or r[2] ~= 3 or r[3] ~= 2 then return nil end
	if n2 + 1 ~= #o then return nil end
	return { kx = kx, ky = ky }
end

--- The SELF op that last wrote register `a` before CALL `i`, or nil.
local function selfAt(ops, writeBase, writeCount, first, i, a)
	for j = i - 1, first, -1 do
		local wc = writeCount[j]
		if wc == nil then return nil end
		if wc < 0 then return nil end
		if wc > 0 and a >= writeBase[j] and a < writeBase[j] + wc then
			local o = ops[j]
			if wc > 0 and o[1] == Op.SELF and o[2] == a then
				return j, o[3], o[4]
			end
			return nil
		end
	end
	return nil
end

--- Ops a region may still contain for the hoisted chain to stay sound: none
--- of them can write a table or call Lua code, so nothing between iterations
--- can change what the chain reads.  A SELF is accepted only for the two
--- chain sites (emitted by the prologue with a fast-path-only lookup that
--- bails instead of running a metamethod), and a CALL only for the two
--- inlined sites.  Everything else -- GETFIELD/SETFIELD/GETTAB/SETTAB/LEN/
--- CONCAT, comparisons (__eq/__lt/__le), a generic CALL -- refuses the hoist.
local PURE_LICM = {
	[Op.MOVE] = true, [Op.LOADK] = true, [Op.JMP] = true,
	[Op.FPREP] = true, [Op.FLOOP] = true, [Op.FFLOOP] = true,
	[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
	[Op.IDIV] = true, [Op.MOD] = true, [Op.POW] = true,
	[Op.UNM] = true, [Op.NOT] = true, [Op.BNOT] = true,
	[Op.BAND] = true, [Op.BOR] = true, [Op.BXOR] = true,
	[Op.SHL] = true, [Op.SHR] = true, [Op.SAR] = true,
	[Op.ADDK] = true, [Op.SUBK] = true, [Op.MULK] = true, [Op.MODK] = true,
}

--- True when any op in the region writes register `r`.
local function writesReg(plan, r)
	local writeBase, writeCount = plan.writeBase, plan.writeCount
	for j = plan.first, plan.last do
		local wc = writeCount[j]
		if wc == nil or wc < 0 then return true end
		if wc > 0 and r >= writeBase[j] and r < writeBase[j] + wc then return true end
	end
	return false
end

--- The region-entry register that holds register `r`'s value just before op
--- `upto`, or nil when that value is not loop-invariant.  The last writer
--- before `upto` must be a MOVE or a SELF's object copy (the only two ways a
--- chain argument is set up), and its source must never be written anywhere
--- in the region: then the value is the same in every iteration, so one
--- evaluation before the loop stands for all of them.
local function invariantSource(plan, r, upto)
	local ops, writeBase, writeCount, first = plan.ops, plan.writeBase, plan.writeCount, plan.first
	local src
	for j = upto - 1, first, -1 do
		local wc = writeCount[j]
		if wc == nil or wc < 0 then return nil end
		if wc > 0 and r >= writeBase[j] and r < writeBase[j] + wc then
			local ins = ops[j]
			if ins[1] == Op.MOVE then src = ins[3]
			elseif ins[1] == Op.SELF and r == ins[2] + 1 then src = ins[3]
			else return nil end
			break
		end
	end
	if not src then
		if writesReg(plan, r) then return nil end
		return r
	end
	if src == r or writesReg(plan, src) then return nil end
	return src
end

--- The LICM proof for the two-call chain, or nil.  Needs the scalar-replaced
--- constructor (the sunk fields are what the hoisted dot reads) and a region.
local function proveLicm(plan, c1, c2)
	local ops, first, last = plan.ops, plan.first, plan.last
	for i = first, last do
		local ins = ops[i]
		local op = ins[1]
		if not PURE_LICM[op] then
			local chainSelf = op == Op.SELF and (i == c1.s or i == c2.s)
			local chainCall = op == Op.CALL and (i == c1.i or i == c2.i)
			if not chainSelf and not chainCall then return nil end
		end
	end
	local a1, a2 = ops[c1.i][2], ops[c2.i][2]
	local pReg = invariantSource(plan, a1 + 1, c1.i)   -- the receiver table
	local qReg = invariantSource(plan, a1 + 2, c1.i)   -- add's argument
	local dReg = invariantSource(plan, a2 + 2, c2.i)   -- dot's argument
	if not (pReg and qReg and dReg) then return nil end
	return { pReg = pReg, qReg = qReg, dReg = dReg, resultSlot = 17 }
end

---@param plan table
function M.analyze(plan)
	if noInline or not onLj then return end
	local region, live, rt = plan.region, plan.live, plan.rt
	if not region or not live or not rt or not pinAt then return end
	local ops, consts, strs = plan.ops, plan.consts, plan.strs
	local first, last = plan.first, plan.last
	local writeBase, writeCount = plan.writeBase, plan.writeCount
	local mmname = rt.mmname
	if mmname == nil then return end

	-- Exactly two two-argument one-result calls, each fed by a SELF.
	local sites = {}
	for i = first, last do
		local ins = ops[i]
		if ins[1] == Op.CALL and ins[3] == 3 and ins[4] == 2 then
			local s, recv, key = selfAt(ops, writeBase, writeCount, first, i, ins[2])
			if s then sites[#sites + 1] = { i = i, s = s, recv = recv, key = key } end
		end
	end
	if #sites ~= 2 then return end
	local c1, c2 = sites[1], sites[2]
	-- The second receiver is the first call's result register.
	if c2.recv ~= ops[c1.i][2] then return end
	local key1 = type(c1.key) == "number" and consts[c1.key]
	local key2 = type(c2.key) == "number" and consts[c2.key]
	if type(key1) ~= "string" or type(key2) ~= "string" then return end

	local addValue = liveMethod(live.regs, live.nregs, c1.recv, key1, mmname)
	if not addValue then return end
	local addProto = closureProto(addValue)
	local addShape = addProto and checkAdd(addProto)
	if not addShape then return end

	local pointValue = upValue(addValue, addProto.numUpvals)
	if not pointValue or kindOf(pointValue) ~= 1 then return end
	local newKey = bytesU64(addProto.consts[addShape.newKey])
	local newValue = newKey and tableField(pointValue, newKey)
	if not newValue or kindOf(newValue) ~= 2 then return end
	local newProto = closureProto(newValue)
	local newShape = newProto and checkNew(newProto)
	if not newShape then return end

	local dotKey = bytesU64(key2)
	local dotValue = dotKey and tableField(pointValue, dotKey)
	if not dotValue or kindOf(dotValue) ~= 2 then return end
	local dotProto = closureProto(dotValue)
	local dotShape = dotProto and checkDot(dotProto)
	if not dotShape then return end

	-- The receiver of the dropped dot SELF is the fresh constructor result;
	-- its metatable is the Point the entry guards pin.  Entry guards prove the
	-- __index key the second receiver's dropped SELF would have walked, and
	-- the setmetatable native the constructor calls.
	local indexKey, indexStr
	for k = 1, #consts do
		if strs[k] == "__index" then indexKey = bytesU64(consts[k]); indexStr = k break end
	end
	if not indexKey then return end
	local smKey = bytesU64(newProto.consts[newShape.ksm])
	if not smKey then return end
	local smFn = reflect.resolveGlobal("setmetatable")
	local smValue = smFn ~= nil and calls.metaFastCallee(smFn) or nil
	if not smValue then return end
	local g = liveRegister(live.regs, 0, live.nregs)
	if not g or g.kind ~= "table" then return end
	local globalsValue = objectValueAt(g.addr)

	-- The callee closures are guarded by proto, not by identity: a region is
	-- shared by every call that re-runs the loop, and a call that builds its
	-- own Point table (the benchmark harness wraps the whole chunk in
	-- `function(n) ... end`) hands the region fresh closures of the very same
	-- protos.  The bodies then read upvalues (the Point table, the metatable)
	-- from the live closure, so the fresh closures are equally valid.  The
	-- only baked identity left is the setmetatable native, read through the
	-- frame's globals slot, which is process-stable.
	local guards = {
		{ key = "setmetatable", keyValue = smKey, tabValue = globalsValue, want = objectValueU64(smFn) },
	}
	local addProtoAddr = peekPtr(valuePtr(addValue), 16)
	local newProtoAddr = peekPtr(valuePtr(newValue), 16)
	local dotProtoAddr = peekPtr(valuePtr(dotValue), 16)

	local sink = os.getenv("LJ_NOLUAINLINESINK") == nil
	local li = {
		sites = { [c1.i] = true, [c2.i] = true },
		skip = { [c2.s] = true },
		c1 = c1.i, c2 = c2.i, s1 = c1.s, s2 = c2.s,
		result1Reg = ops[c1.i][2], result2Reg = ops[c2.i][2],
		addProto = addProto, addShape = addShape,
		newProto = newProto, newShape = newShape,
		dotProto = dotProto, dotShape = dotShape,
		addProtoAddr = addProtoAddr, newProtoAddr = newProtoAddr,
		dotProtoAddr = dotProtoAddr, indexKey = indexKey, dotKey = dotKey,
		guards = guards, sink = sink,
		asize = newShape.asize, hsize = newShape.hsize,
		key1Idx = c1.key, key1Name = strs[c1.key],
	}
	plan.luaInline = li
	-- add regs 3..6 -> 1..4, new regs 3..5 -> 1,5,6, dot 3..5 -> 7..9,
	-- guard temp 10, meta 11, state 12, saved rax 13, fields 14/15,
	-- J5: hoisted callee 16, hoisted result 17.
	local licm = not noLicm and sink and proveLicm(plan, c1, c2) or nil
	if licm then
		li.licm = licm
		-- The first SELF's lookup moves into the prologue with the rest of
		-- the chain; the second was already skipped.
		li.skip[c1.s] = true
	end
	if os.getenv("LJ_LIDBG") then io.stderr:write("addShape kx=", tostring(addShape.kx), " s=", tostring(addProto.strs[addShape.kx]), " ky=", tostring(addShape.ky), " s=", tostring(addProto.strs[addShape.ky]), " newk=", tostring(addShape.newKey), " s=", tostring(addProto.strs[addShape.newKey]), "\n") io.stderr:write("luainline on: point=", tostring(pointValue), " new=", tostring(newValue), " dot=", tostring(dotValue), " guards=", #guards, " sink=", tostring(sink), " licm=", tostring(licm ~= nil), "\n") end
	plan.inlineSlotCount = 17
end

return M

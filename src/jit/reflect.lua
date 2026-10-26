
-- Captured at load time from the table the standard library stashed before any
-- user code ran: user code can shadow math.floor while reflection runs.
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor, ceil = rawmath.floor, rawmath.ceil
-- Captured for the live-register reflector: it decodes a number Value by
-- reinterpreting its eight bytes as an f64 cdata and converting that to a Lua
-- number.  The compiler may run after user code has shadowed the global.
local tonumber = tonumber

local opcode = require("lj.jit.opcode")
local Op, DST = opcode.Op, opcode.DST
local bytecode = require("lj.jit.bytecode")
local decodeOps = bytecode.decodeOps
local NIL_BYTES, FALSE_BYTES, TRUE_BYTES = bytecode.NIL_BYTES, bytecode.FALSE_BYTES, bytecode.TRUE_BYTES
local ffi = require("ffi")

-- The VM's process-lifetime root for an FFun resolved through an upvalue:
-- jit._pinAt(addr).  The native jit table exists before the bundle loads, so
-- this module can capture it exactly as jit/init.lua captures on/off/rt; the
-- host toolchain's LuaJIT jit table has no _pinAt, and there the pure
-- code-generation tests simply compile without a pin.
local pinAt
do
	local g = type(jit) == "table" and jit or nil
	if g and g.version == nil then
		local pin = g._pinAt
		if type(pin) == "function" then pinAt = pin end
	end
end

local u8p, u32p
local function ptrTypes()
	if not u8p then u8p, u32p = ffi.ptr(ffi.u8), ffi.ptr(ffi.u32) end
end

local function ptrU64(p) return ffi.cast(ffi.u64, p) end

local function loadU64(base, off)
	local v = ffi.u64()
	ffi.copy(ffi.addr(v) + 32, base + off, 8)
	return v
end
local function objectValueU64(x)
	ptrTypes()
	local v, p = ffi.u64(), ffi.addr(x)
	ffi.copy(ffi.addr(v) + 32, ffi.addr(p) + 32, 6)
	local bytes = ffi.cast(u8p, ffi.addr(v) + 32)
	bytes[6], bytes[7] = 0xFC, 0xFF
	return v
end

local function peek4(base, off)
	ptrTypes()
	return ffi.cast(u32p, base + off)[0]
end

local function peek2(base, off)
	ptrTypes()
	local p = ffi.cast(u8p, base + off)
	return p[0] + p[1] * 256
end

local function peekPtr(base, off)
	return ffi.cast(ffi.ptr, loadU64(base, off))
end

local function peekObjPtr(base, off)
	ptrTypes()
	local v = loadU64(base, off)
	local bytes = ffi.cast(u8p, ffi.addr(v) + 32)
	bytes[6], bytes[7] = 0, 0
	return ffi.cast(ffi.ptr, v)
end

local function peekStr(addr, n)
	return ffi.string(ffi.cast(ffi.ptr, addr), n)
end

-- Per-compile `resolveGlobal` memo (J3): analysis.analyze resets it before
-- each compile, so a global rebound between compiles is seen again.  A
-- distinct sentinel records "missing" because a global may hold nil or false.
local MISSING = {}
local globalCache = {}

local function resolveGlobal(name)
	if not name:match("^[%a_][%w_]*$") then return nil end
	local hit = globalCache[name]
	if hit ~= nil then
		if hit == MISSING then return nil end
		return hit
	end
	local f = load("return " .. name)
	local v
	if f then
		local ok, r = pcall(f)
		if ok then v = r end
	end
	if v == nil then globalCache[name] = MISSING else globalCache[name] = v end
	return v
end

local F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR =
	0, 1, 2, 3, 4, 5, 6, 7, 8

local planCache = setmetatable({}, { __mode = "k" })

-- A strong root for the FFuns that codegen baked into machine code as raw
-- pointers: the emitted call target (plan.addr) and the boxed Value the
-- runtime helper is handed (inlineInfo.callee) are not traced by the GC --
-- the Jit struct only marks its fallback -- so the resolved global function
-- has to be kept here.  It is deliberately write-only: a pin needs no reader,
-- and the entries are process-lifetime like the compiled code.  FFuns
-- resolved through an upvalue have no Lua value to key here, so they are
-- pinned by address in the VM instead (pinAt above).
local bakedFns = {}

local function traceCall(ops, strs, consts, i)
	local ins = ops[i]
	local a, b, c = ins[2], ins[3], ins[4]
	if b < 1 or b > 9 then return nil end   -- dynamic, or more than 8 arguments
	if c > 2 then return nil end            -- at most one result used
	local hops, r = nil, a
	local j, guard = i - 1, 0
	while j >= 1 do
		local o = ops[j]
		local op = o[1]
		local fusedWrite = op == Op.MOVE2 or op == Op.GETUPV2 or op == Op.GETUPVSELF
		if fusedWrite and (r == o[2] or r == o[2] + 1) then return nil end
		if DST[op] and o[2] == r then
			if op ~= Op.MOVE then break end
			guard = guard + 1
			if guard > 2 then return nil end
			hops = hops or {}
			table.insert(hops, 1, j)
			r = o[3]
			j = j - 1
		else
			j = j - 1
		end
	end
	if j < 1 then return nil end
	local function shape(t)
		local set, list = {}, {}
		local function add(p)
			if not set[p] then set[p] = true list[#list + 1] = p end
		end
		for p = t.first, t.last do add(p) end
		for _, p in ipairs(hops or {}) do add(p) end
		table.sort(list)
		t.skip, t.hops = list, hops
		return t
	end
	local g2 = ops[j]
	if g2[1] == Op.GETFIELD and g2[2] == r and g2[3] == 0 and strs[g2[4]] then
		return shape({ lib = "_G", name = strs[g2[4]], first = j, last = j })
	end
	if j < 2 then return nil end
	local g1 = ops[j - 1]
	if g2[1] == Op.GETFIELD and g2[2] == r and g2[3] == r + 1 and strs[g2[4]] and
	   g1[1] == Op.GETFIELD and g1[2] == r + 1 and g1[3] == 0 and strs[g1[4]] then
		return shape({ lib = strs[g1[4]], name = strs[g2[4]], first = j - 1, last = j })
	end
	if g2[1] == Op.GETFIELD and g2[2] == r and g2[3] == r and strs[g2[4]] and
	   g1[1] == Op.GETUPV and g1[2] == r and consts and consts[g2[4]] then
		-- The same pair written into one register (GETUPV dst; GETFIELD
		-- dst,dst), which is what the compiler emits for an upvalue field
		-- before optimize.lua fuses it.
		return shape({ upv = g1[3], keyIdx = g2[4], name = strs[g2[4]], first = j - 1, last = j })
	end
	if g2[1] == Op.GETFIELD and g2[2] == r and g2[3] == r + 1 and strs[g2[4]] and
	   g1[1] == Op.GETUPV and g1[2] == r + 1 and consts and consts[g2[4]] then
		return shape({ upv = g1[3], keyIdx = g2[4], name = strs[g2[4]], first = j - 1, last = j })
	end
	if g2[1] == Op.GETUPV and g2[2] == r then
		return shape({ upvdirect = g2[3], first = j, last = j })
	end
	if j >= 4 then
		local k2, k1 = ops[j - 2], ops[j - 3]
		if g2[1] == Op.GETTAB and g2[2] == r and g2[3] == r + 1 and g2[4] == r + 2 and
		   k2[1] == Op.LOADK and k2[2] == r + 2 and strs[k2[3]] and
		   g1[1] == Op.GETTAB and g1[2] == r + 1 and g1[3] == 0 and g1[4] == r + 2 and
		   k1[1] == Op.LOADK and k1[2] == r + 2 and strs[k1[3]] then
			return shape({ lib = strs[k1[3]], name = strs[k2[3]], first = j - 3, last = j })
		end
	end
	return nil
end

local function objPtr(v)
	ptrTypes()
	local b = ffi.cast(u8p, ffi.addr(v) + 32)
	b[6], b[7] = 0, 0
	return ffi.cast(ffi.ptr, v)
end

-- Boxes the raw object address a pointer cdata carries as a Value.  This is
-- not objectValueU64: that one boxes the Lua object the cdata *is*, which for
-- a pointer cdata would box the temporary pointer object rather than its
-- target.  The bytes are copied rather than converted so the 48-bit address
-- survives intact.
local function objectValueAt(addr)
	ptrTypes()
	local v = ffi.cast(ffi.u64, addr)
	local b = ffi.cast(u8p, ffi.addr(v) + 32)
	b[6], b[7] = 0xFC, 0xFF   -- the object Value's QNAN|SIGN tag
	return v
end

-- Object kinds, in vm/value.h's O_* order (O_UPV never appears in a register).
local KIND_NAMES = {
	"string", "table", "function", "native", "proto", "foreign", "ctype", "cdata",
}

--- Reads one Value out of a live register array without modifying it.
---
--- `regs` is the address the hot trigger handed to jit._hotloop / jit._hot
--- (see vm/jithot.c): for a loop trigger the array is the interpreter's
--- register base, so `i` is a VM register number (0 is the frame's globals
--- slot, 1.. are the Lua registers, exactly the bytecode's indexing); for the
--- whole-function trigger from a call it is the call's argument vector, so
--- `i` is argument `i + 1`.  Nothing is written and no pointer outlives the
--- call.
---
--- Returns nil when no frame was fed (LJ_NOREGFEEDBACK=1, a direct call, or an
--- index outside `nregs`).  Otherwise a descriptor:
---   { kind = "nil"|"boolean"|"number"|"string"|"table"|"function"|...,
---     value = <the Lua value>, addr = <object address as a number> }
--- `value` is set for numbers, booleans and strings; `addr` only for objects.
--- The address is a plain number because pointers are 48 bits, well inside a
--- double's exact integer range, and two reads can be compared with `==`.
---@param regs number|nil  live array address
---@param i number  index into that array
---@param nregs number|nil  its length; nil means one full frame (256 slots)
---@return table|nil
local function liveRegister(regs, i, nregs)
	if type(regs) ~= "number" or regs == 0 then return nil end
	if type(i) ~= "number" or i < 0 or i % 1 ~= 0 then return nil end
	local count = type(nregs) == "number" and nregs or 256
	if i >= count then return nil end
	ptrTypes()
	local base = ffi.cast(ffi.ptr(ffi.u8), regs)
	base = base + i * 8
	local v = loadU64(base, 0)
	local b = ffi.cast(u8p, ffi.addr(v) + 32)
	if b[6] == 0xFC and b[7] == 0xFF then
		-- an object: VALUE = SIGN | QNAN | 48-bit pointer
		local addr, scale = 0, 1
		for k = 0, 5 do
			addr = addr + b[k] * scale
			scale = scale * 256
		end
		local p = ffi.cast(ffi.ptr(ffi.u8), addr)
		local kind = peek4(p, 0) % 256
		local out = { kind = KIND_NAMES[kind + 1] or "object", addr = addr }
		if kind == 0 then   -- O_STR: the bytes are cheap to read and useful
			out.value = peekStr(peekPtr(p, 24), peek4(p, 16))
		end
		return out
	end
	if b[6] == 0xFC then
		-- QNAN tag, no sign: NIL / FALSE / TRUE are low bytes 1 / 2 / 3
		local lo = b[0]
		if lo == 1 then return { kind = "nil" } end
		return { kind = "boolean", value = lo == 3 }
	end
	-- a double: reinterpret the same bytes, never a numeric conversion
	local d = ffi.f64(0)
	ffi.copy(ffi.addr(d) + 32, base, 8)
	return { kind = "number", value = tonumber(d) }
end

local function ffunPlanAt(base)
	ptrTypes()
	if peek4(base, 0) % 256 ~= 5 then return nil end   -- O_FFN
	local sig = peek4(base, 16)
	local ret, na = sig % 256, floor(sig / 65536) % 65536
	local args = {}
	local w = ffi.cast(u8p, base + 32)
	for i = 0, na - 1 do args[i + 1] = w[i] end
	return { addr = loadU64(base, 24), ret = ret, args = args, nargs = na }
end

--- The foreign-call plan for a Lua function value, cached per function.
---@param fn any
---@return table?
local function ffunPlan(fn)
	if type(fn) ~= "function" then return nil end
	local cached = planCache[fn]
	if cached ~= nil then return cached or nil end
	local plan = ffunPlanAt(ffi.addr(fn))
	planCache[fn] = plan or false
	return plan
end

-- The 48-bit object pointer of a boxed Value, without touching the Value's
-- storage: objPtr clears the cdata's tag bytes in place, and a Value that is
-- still needed (a key probed twice, the method this pass bakes) must keep them.
---@param v any  a u64 cdata holding one Value
---@return any  an ffi.ptr
local function valuePtr(v)
	ptrTypes()
	local b = ffi.cast(u8p, ffi.addr(v) + 32)
	local addr, scale = 0, 1
	for k = 0, 5 do
		addr = addr + b[k] * scale
		scale = scale * 256
	end
	return ffi.cast(ffi.ptr, addr)
end

local function tabGetValue(tabValue, keyValue)
	ptrTypes()
	local tp = ffi.cast(u8p, valuePtr(tabValue))
	if peek4(tp, 0) % 256 ~= 1 then return nil end   -- O_TAB
	local cap = ffi.cast(ffi.ptr(ffi.u32), tp + 20)[0]
	if cap == 0 then return nil end
	local slots = ffi.cast(ffi.ptr, ffi.cast(ffi.ptr(ffi.u64), tp + 40)[0])
	local kp32 = ffi.cast(u32p, ffi.addr(keyValue) + 32)
	local k0, k1 = kp32[0], kp32[1]
	local kp = ffi.cast(ffi.ptr(ffi.u8), valuePtr(keyValue))
	local hash = ffi.cast(ffi.ptr(ffi.u32), kp + 20)[0]   -- Str.hash
	local i = hash & (cap - 1)
	for _ = 0, cap do
		local s = ffi.cast(ffi.ptr(ffi.u8), slots) + 16 * i
		local b = ffi.cast(u8p, s)
		if b[0] == 1 and b[6] == 0xFC and b[7] == 0x7F then return nil end
		local sp = ffi.cast(u32p, s)
		if sp[0] == k0 and sp[1] == k1 then return loadU64(s, 8) end
		i = (i + 1) & (cap - 1)
	end
	return nil
end

-- ============================================================================
-- Method resolution (J6): the devirtualization proof.
--
-- A region's `SELF a b K; ...; CALL a, b+1, 2` can bake the method closure,
-- but only if the compiler can name one.  It resolves it through the live
-- receiver J1 fed (liveRegister): receiver[K], then the __index chain exactly
-- as index() walks it (tables only -- a function __index is not a constant
-- method, so it refuses).  The emitted code re-checks the closure it is
-- actually handed, so this resolution is a profitability heuristic, never a
-- correctness premise: a wrong guess only costs the generic call path.
-- ============================================================================

--- True for the boxed NIL Value.  The u64 is compared bytewise: NIL is
--- 0x7FFC000000000001, which a Lua double cannot hold exactly.
---@param v any  a u64 cdata holding one Value
---@return boolean
local function isNilValue(v)
	ptrTypes()
	local b = ffi.cast(u8p, ffi.addr(v) + 32)
	return b[0] == 1 and b[6] == 0xFC and b[7] == 0x7F
end

--- The O_* kind of a boxed Value, or nil for a non-object (number/nil/bool).
---@param v any  a u64 cdata holding one Value
---@return number|nil
local function valueObjKind(v)
	ptrTypes()
	local b = ffi.cast(u8p, ffi.addr(v) + 32)
	if b[6] ~= 0xFC or b[7] ~= 0xFF then return nil end
	return peek4(valuePtr(v), 0) % 256
end

--- Resolves `receiver[KK]` through the live receiver's __index chain, the way
--- index() does for tables.  `keyBytes` is the 8-byte interned-string Value of
--- the SELF's constant key; `mmname` is the VM's mmName array address, whose
--- first entry is the interned "__index" key.  Returns the method Value (a u64
--- cdata) when the chain ends at a Lua closure, nil otherwise.
---@param regs number|nil
---@param nregs number|nil
---@param reg number  the SELF's receiver register
---@param keyBytes string|false
---@param mmname any  the address of mmName (from jit.rt)
---@return any|nil
local function liveMethod(regs, nregs, reg, keyBytes, mmname)
	if type(regs) ~= "number" or regs == 0 then return nil end
	if type(reg) ~= "number" or reg < 0 or reg % 1 ~= 0 then return nil end
	local count = type(nregs) == "number" and nregs or 256
	if reg >= count then return nil end
	if type(keyBytes) ~= "string" or #keyBytes < 8 then return nil end
	if mmname == nil then return nil end
	ptrTypes()
	local base = ffi.cast(ffi.ptr(ffi.u8), regs) + reg * 8
	local t = loadU64(base, 0)
	local key = loadU64(ffi.cast(ffi.ptr, keyBytes), 0)
	if valueObjKind(key) ~= 0 then return nil end        -- only interned-string keys
	-- mmname arrives as a u64 (jit.rt publishes addresses that way); loadU64
	-- needs a pointer base, since a u64 base would be arithmetic.
	local mmIndex = loadU64(ffi.cast(ffi.ptr(ffi.u8), mmname), 0)
	-- index() walks at most 64 links; 16 is already far past any real chain.
	for _ = 1, 16 do
		if valueObjKind(t) ~= 1 then return nil end      -- every hop must be a table
		local v = tabGetValue(t, key)
		if v and not isNilValue(v) then
			if valueObjKind(v) ~= 2 then return nil end  -- not a Lua closure
			return v
		end
		local meta = peekPtr(objPtr(t), 112)
		if ffi.cast(ffi.u64, meta) == 0 then return nil end
		local h = tabGetValue(objectValueAt(meta), mmIndex)
		if not h or isNilValue(h) then return nil end
		t = h
	end
	return nil
end

local function resolveUpvalueCallee(closure, idx, keyBytes)
	ptrTypes()
	local upvals = peekPtr(ffi.addr(closure), 24)
	local upv = peekPtr(upvals, 8 * (idx - 1))
	local tabValue = loadU64(peekPtr(upv, 16), 0)
	if ffi.cast(u8p, ffi.addr(tabValue) + 32)[7] ~= 0xFF then return nil end
	local keyValue = loadU64(ffi.cast(ffi.ptr, keyBytes), 0)
	if jit and jit._dbg then
		local kb = ffi.cast(u8p, ffi.addr(keyValue) + 32)
		io.stderr:write("  RUC keyBytes=", tostring(keyBytes), " keyValue=",
			kb[0], ",", kb[1], ",", kb[2], ",", kb[3], ",", kb[4], ",", kb[5], ",", kb[6], ",", kb[7], "\n")
	end
	local v = tabGetValue(tabValue, keyValue)
	if jit and jit._dbg then
		if v then
			local vb = ffi.cast(u8p, ffi.addr(v) + 32)
			io.stderr:write("  RUC got=", vb[0], ",", vb[1], ",", vb[2], ",", vb[3], ",", vb[4], ",", vb[5], ",", vb[6], ",", vb[7], "\n")
		else
			io.stderr:write("  RUC got=nil\n")
		end
	end
	if not v then return nil end
	local bp = ffi.cast(u8p, objPtr(v))
	if bp[0] % 256 ~= 5 then return nil end   -- only FFUNs inline
	return objPtr(v)
end

local function resolveUpvalueFFun(closure, idx)
	ptrTypes()
	local upvals = peekPtr(ffi.addr(closure), 24)
	if ffi.cast(ffi.u64, upvals) == 0 then return nil end
	local upv = peekPtr(upvals, 8 * (idx - 1))
	if ffi.cast(ffi.u64, upv) == 0 then return nil end
	local v = loadU64(peekPtr(upv, 16), 0)
	if ffi.cast(u8p, ffi.addr(v) + 32)[7] ~= 0xFF then return nil end
	local p = objPtr(v)
	if ffi.cast(u8p, p)[0] % 256 ~= 5 then return nil end   -- only FFUNs inline
	return p
end

--- The boxed Value of the field `keyBytes` on the table held in upvalue
--- `idx` of `closure`, or nil when the upvalue is not a table (or not a live
--- Value) or the field is absent.  Read-only reflection: no Lua runs and no
--- metamethod is consulted, so this can never have a side effect.
---@param closure function
---@param idx number
---@param keyBytes string
---@return any?  a u64 cdata holding one Value
local function resolveUpvalueField(closure, idx, keyBytes)
	ptrTypes()
	local upvals = peekPtr(ffi.addr(closure), 24)
	if ffi.cast(ffi.u64, upvals) == 0 then return nil end
	local upv = peekPtr(upvals, 8 * (idx - 1))
	if ffi.cast(ffi.u64, upv) == 0 then return nil end
	local tabValue = loadU64(peekPtr(upv, 16), 0)
	if ffi.cast(u8p, ffi.addr(tabValue) + 32)[7] ~= 0xFF then return nil end
	local keyValue = loadU64(ffi.cast(ffi.ptr, keyBytes), 0)
	return tabGetValue(tabValue, keyValue)
end

local function reflectProto(base)
	local heads = peek4(base, 16)   -- numParams, hasVararg, numRegs, pad
	local nupvals = peek2(base, 20)
	local nconsts = peek2(base, 22)
	local nops = peek2(base, 24)
	ptrTypes()
	local caddr = peekPtr(base, 40)
	local raw = ffi.cast(u8p, caddr)
	local consts, strs = {}, {}
	for i = 1, nconsts do
		local o = i * 8   -- byte offset of consts[i] in the buffer
		if raw[o + 6] == 0xFC and raw[o + 7] == 0xFF then
			local addr = peekObjPtr(caddr, o)
			local kind = peek4(addr, 0) % 256
			if kind == 0 then   -- O_STR
				strs[i] = peekStr(peekPtr(addr, 24), peek4(addr, 16))
				consts[i] = peekStr(caddr + o, 8)
			elseif kind == 4 then   -- O_PRO
				consts[i] = peekStr(caddr + o, 8)
			else
				consts[i] = false
			end
		elseif raw[o + 6] ~= 0xFC or raw[o + 7] ~= 0x7F then
			consts[i] = peekStr(caddr + o, 8)   -- a number: the bytes are the Value
		else
			local lo = raw[o]
			if lo == 1 or lo == 2 or lo == 3 then
				consts[i] = lo == 1 and NIL_BYTES or lo == 2 and FALSE_BYTES or TRUE_BYTES
			else
				consts[i] = false
			end
		end
	end
	return {
		numParams = heads % 256, hasVararg = floor(heads / 256) % 256 ~= 0,
		numRegs = floor(heads / 65536) % 256,
		numUpvals = nupvals, consts = consts, strs = strs,
		-- One string copy for the whole op array: indexing cdata bytes is a
		-- C call per byte, and decodeOps over a string is a plain Lua loop.
		-- A Lua string is 1-based, so the slice starts at 1.
		ops = decodeOps(peekStr(peekPtr(base, 48), nops * 4), 1, nops),
	}
end

--- Starts a fresh per-compile global-name memo (UNITS.md U23).
---@return nil
local function resetGlobalCache() globalCache = {} end

return {
	ptrTypes = ptrTypes,
	ptrU64 = ptrU64,
	objectValueU64 = objectValueU64,
	peek4 = peek4,
	peek2 = peek2,
	peekPtr = peekPtr,
	peekObjPtr = peekObjPtr,
	peekStr = peekStr,
	resolveGlobal = resolveGlobal,
	resetGlobalCache = resetGlobalCache,
	F_VOID = F_VOID, F_BOOL = F_BOOL, F_INT = F_INT, F_I64 = F_I64, F_U64 = F_U64,
	F_F32 = F_F32, F_DOUBLE = F_DOUBLE, F_STR = F_STR, F_PTR = F_PTR,
	ffunPlan = ffunPlan,
	ffunPlanAt = ffunPlanAt,
	resolveUpvalueCallee = resolveUpvalueCallee,
	resolveUpvalueFFun = resolveUpvalueFFun,
	resolveUpvalueField = resolveUpvalueField,
	objectValueAt = objectValueAt,
	liveRegister = liveRegister,
	liveMethod = liveMethod,
	valuePtr = valuePtr,
	bakedFns = bakedFns,
	pinAt = pinAt,
	traceCall = traceCall,
	reflectProto = reflectProto,
	loadU64 = loadU64,
	tableField = tabGetValue,
	valueObjKind = valueObjKind,
}

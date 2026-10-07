-- Live-VM reflection and inlinable foreign calls (lj VM only).
--
-- A call like `math.floor(x)` compiles to a chain the jit can recognize:
--
--   LOADK  a+2, K"lib"        GETTAB a+1, R[0] (globals), a+2
--   LOADK  a+2, K"name"       GETTAB a,   a+1, a+2
--
-- followed by the argument setup and CALL a. When the chain resolves to a
-- bound foreign function (an FFun) whose arguments and result are all f64,
-- the CALL becomes a bare SysV call to the function's address and the chain
-- ops drop out. Resolution reads the current globals at compile time; a
-- shadowed global resolves to something that is not an FFun and the chunk
-- stays a compile error, never a wrong result.
--
-- The reflection half reads live VM objects (protos, functions) through
-- ffi.addr at explicit byte offsets, producing the same decoded Proto shape
-- the ljbc image reader produces. The offsets mirror vm/value.h.

-- Code generation runs when user code may have shadowed the math library;
-- capture the unshadowed functions at load time, before any user code runs.
-- (The signature reflection uses floor; a shadowed math.floor must never
-- corrupt the emitted immediates.)
local floor = math.floor

local opcode = require("lj.jit.opcode")
local Op, DST = opcode.Op, opcode.DST
local bytecode = require("lj.jit.bytecode")
local decodeOpsRaw = bytecode.decodeOpsRaw
local NIL_BYTES, FALSE_BYTES, TRUE_BYTES = bytecode.NIL_BYTES, bytecode.FALSE_BYTES, bytecode.TRUE_BYTES
local ffi = require("ffi")

-- Reflection reads VM objects through ffi.addr at explicit byte offsets
-- (ffi.struct does not reproduce C's natural layout, so no struct mirrors).
-- Reads index refined pointers; u32 words are exactly representable in a
-- double, pointers are read as two u32 halves. The pointer types are built
-- lazily: this module also loads on the host toolchain, where lj's ffi
-- does not exist.
local u8p, u32p
local function ptrTypes()
	if not u8p then u8p, u32p = ffi.ptr(ffi.u8), ffi.ptr(ffi.u32) end
end

-- Addresses passed to the assembler must stay as ffi.u64 cdata. Converting a
-- pointer through a Lua number truncates its low bits once ASLR places it
-- above 2^53.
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

--- 4 bytes at base+off as a number.
local function peek4(base, off)
	ptrTypes()
	return ffi.cast(u32p, base + off)[0]
end

--- A little-endian uint16 at base+off. This avoids coupling reflected field
--- counts to a packed 32-bit read.
local function peek2(base, off)
	ptrTypes()
	local p = ffi.cast(u8p, base + off)
	return p[0] + p[1] * 256
end

--- The pointer at base+off, kept as cdata so ASLR addresses never pass
--- through a Lua double.
local function peekPtr(base, off)
	return ffi.cast(ffi.ptr, loadU64(base, off))
end

--- An object Value at base+off, unboxed to its raw pointer.
local function peekObjPtr(base, off)
	ptrTypes()
	local v = loadU64(base, off)
	local bytes = ffi.cast(u8p, ffi.addr(v) + 32)
	bytes[6], bytes[7] = 0, 0
	return ffi.cast(ffi.ptr, v)
end

--- n bytes at addr as a string.
local function peekStr(addr, n)
	return ffi.string(ffi.cast(ffi.ptr, addr), n)
end

--- The current value of a global, read at compile time. Names that are not
--- plain identifiers cannot have come from a `lib.name` expression.
---@return any
local function resolveGlobal(name)
	if not name:match("^[%a_][%w_]*$") then return nil end
	local f = load("return " .. name)
	if not f then return nil end
	local ok, v = pcall(f)
	if ok then return v end
	return nil
end

-- The F_* signature type codes (vm/ffi.h).
local F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR =
	0, 1, 2, 3, 4, 5, 6, 7, 8

-- Inlining plans for bound foreign functions, cached by the function value:
-- the signature reflection reads VM memory, so it happens once per FFun no
-- matter how many chunks calling it are compiled.
local planCache = setmetatable({}, { __mode = "k" })

--- If fn is a bound foreign function, returns its inlining plan:
--- { addr, ret, args, nargs }, with one F_* code per argument. Anything
--- else: nil. The FFun layout is in vm/value.h.
---@return table?
local function ffunPlan(fn)
	if type(fn) ~= "function" then return nil end
	local cached = planCache[fn]
	if cached ~= nil then return cached or nil end
	ptrTypes()
	local plan = false
	local base = ffi.addr(fn)
	if peek4(base, 0) % 256 == 5 then   -- O_FFN
		local sig = peek4(base, 16)
		local ret, na = sig % 256, floor(sig / 65536) % 65536
		local args = {}
		local w = ffi.cast(u8p, base + 32)   -- sig[1..na], one F_* byte each
		for i = 0, na - 1 do args[i + 1] = w[i] end
		plan = { addr = loadU64(base, 24), ret = ret, args = args, nargs = na }
	end
	planCache[fn] = plan
	return plan or nil
end

-- Callee Values baked into generated code as immediates (the slow path of
-- an inlined foreign call). Anchored strongly: an immediate is invisible
-- to the GC, so the function must never be collected.
local bakedFns = {}

--- Traces a CALL op back through its callee chain. Returns the resolution
--- path and the pcs that set the callee up, or nil when the shape doesn't
--- match.
---
--- The chain is one of:
---   lib = "_G"      R[r] = _G[K]                (type, rawget, ...)
---   lib = <name>     R[r] = _G[lib][K]           (math.floor, ...)
---   upv = k          R[r] = upvalue(k)[K]        (libc.memcpy, ...)
---   upvdirect = k    R[r] = upvalue(k)           the callee is the upvalue
---
--- `r` is the call's base register unless the callee is a *local*, in which
--- case the compiler copies it into the base register first:
--- `local floor = math.floor` at the top level of a chunk compiles to
--- `GETFIELD R1, R2, K; MOVE R7, R1; CALL R7, ...`.  The MOVE hops are
--- followed here and reported in `hops`; `skip` is everything the compiled
--- code must not emit — the chain ops and those hops, and nothing else,
--- because a call's argument ops sit between them.
local function traceCall(ops, strs, consts, i)
	local ins = ops[i]
	local a, b, c = ins[2], ins[3], ins[4]
	if b < 1 or b > 9 then return nil end   -- dynamic, or more than 8 arguments
	if c > 2 then return nil end            -- at most one result used
	-- The op that produced the callee, over the argument setup.  A MOVE is
	-- a hop: step over it and keep looking for the real producer.
	local hops, r = nil, a
	local j, guard = i - 1, 0
	while j >= 1 do
		local o = ops[j]
		if DST[o[1]] and o[2] == r then
			if o[1] ~= Op.MOVE then break end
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
	-- One `skip` list for every shape: the chain pcs plus the MOVE hops.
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
	-- The single-op shape: R[r] = _G[K] — a bare global call (type, rawget,
	-- ...), where the callee is the global itself.
	if g2[1] == Op.GETFIELD and g2[2] == r and g2[3] == 0 and strs[g2[4]] then
		return shape({ lib = "_G", name = strs[g2[4]], first = j, last = j })
	end
	if j < 2 then return nil end
	local g1 = ops[j - 1]
	-- The common shape: R[r] = R[r+1][K] and R[r+1] = _G[K], both GETFIELD
	-- (the compiler's constant-key form; the key index must be a string).
	if g2[1] == Op.GETFIELD and g2[2] == r and g2[3] == r + 1 and strs[g2[4]] and
	   g1[1] == Op.GETFIELD and g1[2] == r + 1 and g1[3] == 0 and strs[g1[4]] then
		return shape({ lib = strs[g1[4]], name = strs[g2[4]], first = j - 1, last = j })
	end
	-- The upvalue shape: R[r] = R[r+1][K] with R[r+1] = upvalue k (a
	-- module-local like libc.memcpy).  keyIdx is the string constant; the
	-- caller resolves the upvalue's value through the live closure.
	if g2[1] == Op.GETFIELD and g2[2] == r and g2[3] == r + 1 and strs[g2[4]] and
	   g1[1] == Op.GETUPV and g1[2] == r + 1 and consts and consts[g2[4]] then
		return shape({ upv = g1[3], keyIdx = g2[4], name = strs[g2[4]], first = j - 1, last = j })
	end
	-- The bare upvalue shape: R[r] = upvalue k — the callee *is* the upvalue.
	-- This is how a foreign function is normally reached (`local floor =
	-- math.floor`, then `floor(x)`), and the two table forms above do not
	-- cover it: there is no GETFIELD in the chain at all, so the call used
	-- to fall through to the generic runtime call.  The caller resolves the
	-- upvalue through the live closure.
	if g2[1] == Op.GETUPV and g2[2] == r then
		return shape({ upvdirect = g2[3], first = j, last = j })
	end
	-- The fallback shape: LOADK of the key into a register, then GETTAB
	-- (a constant index wider than a byte).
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

-- The object pointer behind a boxed Value (SIGN|QNAN|ptr48), kept as cdata.
local function objPtr(v)
	ptrTypes()
	local b = ffi.cast(u8p, ffi.addr(v) + 32)
	b[6], b[7] = 0, 0
	return ffi.cast(ffi.ptr, v)
end

-- The boxed Value of an object address (the inverse of objPtr).  The
-- address arrives as a ptr cdata, so the boxed value copies the cdata's
-- payload bytes (the low 48 bits of the address), not the object's own
-- bytes — reading the object would pick up its kind byte and padding.
local function objectValueAt(addr)
	ptrTypes()
	local v = ffi.u64()
	local p = ffi.cast(u8p, ffi.addr(v) + 32)
	local ap = ffi.cast(u8p, ffi.addr(addr) + 32)
	for i = 0, 5 do p[i] = ap[i] end
	p[6], p[7] = 0xFC, 0xFF
	return v
end

-- The FFun's call plan from its raw address (the reflection half of
-- ffunPlan, for values resolved through upvalues).  The FFun layout is in
-- vm/value.h: ret@16, nargs@18, fn@24, args@32.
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

-- A raw table lookup (tabGet without metamethods), from a table's boxed
-- Value and a string key's boxed Value; returns the field's boxed Value as
-- u64 cdata, or nil on a miss.  Mirrors findSlot's open-addressing probe.
local function tabGetValue(tabValue, keyValue)
	ptrTypes()
	local tp = ffi.cast(u8p, objPtr(tabValue))
	if peek4(objPtr(tabValue), 0) % 256 ~= 1 then return nil end   -- O_TAB
	local cap = ffi.cast(ffi.ptr(ffi.u32), tp + 20)[0]
	if cap == 0 then return nil end
	local slots = ffi.cast(ffi.ptr, ffi.cast(ffi.ptr(ffi.u64), tp + 40)[0])
	-- objPtr zeroes the key's tag bytes in place, which would break the slot
	-- comparison below; snapshot the pristine boxed value first.  Two u32
	-- halves, never u64: the VM's cdata == coerces u64 to double, which is
	-- lossy above 2^53 — pointer values near 2^48 that round to the same
	-- double would compare equal and resolve the wrong table slot.
	local kp32 = ffi.cast(u32p, ffi.addr(keyValue) + 32)
	local k0, k1 = kp32[0], kp32[1]
	local kp = ffi.cast(ffi.ptr(ffi.u8), objPtr(keyValue))
	local hash = ffi.cast(ffi.ptr(ffi.u32), kp + 20)[0]   -- Str.hash
	local i = hash & (cap - 1)
	for _ = 0, cap do
		local s = ffi.cast(ffi.ptr(ffi.u8), slots) + 16 * i
		local b = ffi.cast(u8p, s)
		-- The nil key (QNAN|1) ends the probe; other non-matching keys probe on.
		if b[0] == 1 and b[6] == 0xFC and b[7] == 0x7F then return nil end
		local sp = ffi.cast(u32p, s)
		if sp[0] == k0 and sp[1] == k1 then return loadU64(s, 8) end
		i = (i + 1) & (cap - 1)
	end
	return nil
end

--- Resolves an upvalue-based callee chain: upvalue idx of closure holds a
--- table, and the field named by the string constant keyBytes (its boxed
--- Value bytes) holds the callee.  Returns the callee's address (as cdata)
--- when it is an FFun, else nil.
local function resolveUpvalueCallee(closure, idx, keyBytes)
	ptrTypes()
	local upvals = peekPtr(ffi.addr(closure), 24)
	local upv = peekPtr(upvals, 8 * (idx - 1))
	local tabValue = loadU64(peekPtr(upv, 16), 0)
	-- The upvalue must hold a boxed object: SIGN|QNAN|ptr48, whose top byte
	-- is 0xFF (NIL/FALSE are QNAN|1/2 with a 0x7F top byte).  objPtr would
	-- zero the value's tag bytes, so read the byte before unboxing.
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

--- Resolves a bare-upvalue callee: upvalue idx of closure *is* the function.
--- Returns its address (as cdata) when it is an FFun, else nil.  Used by the
--- `local floor = math.floor; floor(x)` shape, where the call has no table
--- walk in front of it.
local function resolveUpvalueFFun(closure, idx)
	ptrTypes()
	local upvals = peekPtr(ffi.addr(closure), 24)
	if ffi.cast(ffi.u64, upvals) == 0 then return nil end
	local upv = peekPtr(upvals, 8 * (idx - 1))
	if ffi.cast(ffi.u64, upv) == 0 then return nil end
	local v = loadU64(peekPtr(upv, 16), 0)
	-- The value must be a boxed object: SIGN|QNAN|ptr48, whose top byte is
	-- 0xFF (NIL/FALSE are QNAN|1/2 with a 0x7F top byte).  Read that byte
	-- before unboxing — objPtr zeroes the tag in place.
	if ffi.cast(u8p, ffi.addr(v) + 32)[7] ~= 0xFF then return nil end
	local p = objPtr(v)
	if ffi.cast(u8p, p)[0] % 256 ~= 5 then return nil end   -- only FFUNs inline
	return p
end

--- Reads a live Proto into the same decoded shape readChunk produces for an
--- ljbc image. The Proto layout is in vm/value.h.
---@param base number  the Proto's address
---@return lj.jit.Proto
local function reflectProto(base)
	local heads = peek4(base, 16)   -- numParams, hasVararg, numRegs, pad
	local nupvals = peek2(base, 20)
	local nconsts = peek2(base, 22)
	local nops = peek2(base, 24)
	-- The constant Values as raw bytes; consts[0] (nil) sits at offset 1.
	ptrTypes()
	local caddr = peekPtr(base, 40)
	local raw = ffi.cast(u8p, caddr)
	local consts, strs = {}, {}
	for i = 1, nconsts do
		local o = i * 8   -- byte offset of consts[i] in the buffer
		if raw[o + 6] == 0xFC and raw[o + 7] == 0xFF then
			-- An object (SIGN|QNAN|ptr48): strings are usable, as text for
			-- the call-chain tracer; nested protos keep their raw Value
			-- bytes, which the CLOSURE op's generated code needs (the GC
			-- traces the proto through the chunk's own constant, so the
			-- blob's copy stays valid).
			local addr = peekObjPtr(caddr, o)
			local kind = peek4(addr, 0) % 256
			if kind == 0 then   -- O_STR
				strs[i] = peekStr(peekPtr(addr, 24), peek4(addr, 16))
				-- Interned strings are immortal and the GC never moves them,
				-- so the blob can carry the boxed Value itself and LOADK
				-- becomes a plain load instead of an intern call per use.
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
		numUpvals = nupvals, consts = consts, strs = strs,
		ops = decodeOpsRaw(ffi.cast(u8p, peekPtr(base, 48)), 0, nops),
	}
end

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
	F_VOID = F_VOID, F_BOOL = F_BOOL, F_INT = F_INT, F_I64 = F_I64, F_U64 = F_U64,
	F_F32 = F_F32, F_DOUBLE = F_DOUBLE, F_STR = F_STR, F_PTR = F_PTR,
	ffunPlan = ffunPlan,
	ffunPlanAt = ffunPlanAt,
	resolveUpvalueCallee = resolveUpvalueCallee,
	resolveUpvalueFFun = resolveUpvalueFFun,
	objectValueAt = objectValueAt,
	bakedFns = bakedFns,
	traceCall = traceCall,
	reflectProto = reflectProto,
}

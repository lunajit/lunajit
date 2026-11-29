-- The tracing JIT IR: a struct-of-arrays SSA form over per-trace Lua tables.
--
-- Refs at or above REF_BIAS index instructions and grow upwards; refs below
-- REF_BIAS are interned constants and grow downwards from REF_BIAS-1.  A
-- ref small enough to be a literal operand (0, a CONV mode, a FLOAD field,
-- ...) also lives below REF_BIAS, so `isk` alone cannot tell a constant from
-- a literal: `J.kref[ref]` can (and the constant ops of the arrays can).
--
-- Everything here is plain Lua 5.1: no ffi, no jit.*, no string.pack, no
-- goto.  The one place exact IEEE-754 bits are needed (number interning, the
-- TOBIT trick) they are reconstructed arithmetically, without a bit library
-- or math.frexp (lj's math library has neither).

local IR = {}

-- Captured before user code can shadow math.floor.
local rawmath = package and package.loaded and package.loaded["lj.rawmath"]
	or math
local floor = rawmath.floor
local huge = 1/0

IR.REF_BIAS = 0x8000
IR.GUARD = 0x80

local T = {
	NIL = 0, FALSE = 1, TRUE = 2, STR = 3, TAB = 4, FUNC = 5, CDATA = 6,
	NUM = 7, INT = 8, PTR = 9, I64 = 10, U64 = 11,
}
IR.T = T
IR.TNAME = {
	[0] = "nil", [1] = "false", [2] = "true", [3] = "str", [4] = "tab",
	[5] = "func", [6] = "cdata", [7] = "num", [8] = "int", [9] = "ptr",
	[10] = "i64", [11] = "u64",
}

--- The type name of `t` without its GUARD bit, for dumps and diagnostics.
function IR.typeName(t) return IR.TNAME[t % 32] end

-- Ops in PLAN.md "IR" order.  Numeric ids start at 0, as in LuaJIT.
local OPNAMES = {
	-- guards / compare
	"LT", "GE", "LE", "GT", "ULT", "UGE", "ULE", "UGT", "EQ", "NE",
	"ABC", "RETF",
	-- arith
	"ADD", "SUB", "MUL", "DIV", "MOD", "POW", "NEG", "ABS", "FPMATH",
	"MIN", "MAX", "ADDOV", "SUBOV", "MULOV", "CONV", "TOBIT", "TOSTR",
	"STRTO",
	-- bit
	"BNOT", "BAND", "BOR", "BXOR", "BSHL", "BSHR", "BSAR", "BROL", "BROR",
	"BSWAP",
	-- memory
	"SLOAD", "ULOAD", "FLOAD", "ALOAD", "HLOAD", "XLOAD", "AREF", "HREFK",
	"HREF", "NEWREF", "UREFO", "UREFC", "FREF", "STRREF", "ASTORE",
	"HSTORE", "USTORE", "FSTORE", "XSTORE", "TBAR", "OBAR",
	-- alloc
	"TNEW", "TDUP", "CNEW", "CNEWI", "SNEW",
	-- calls
	"CALLN", "CALLL", "CALLS", "CALLXS",
	-- misc
	"LOOP", "PHI", "NOP", "BASE", "KGC", "KNUM", "KINT", "KPTR", "KNULL",
	"KPRI", "KSLOT",
	-- appended for side traces: LINK jumps to another trace's entry after
	-- storing the snapshot slots (a = trace number, b = snapshot number);
	-- EXIT is an unconditional exit to the interpreter (a = snapshot number,
	-- or 0 with J.snap[ref] set by a function-entry root trace's close).
	"LINK", "EXIT",
	-- appended after the PLAN order: a right-nested call argument chain node
	"CARG",
	-- store a value to a frame stack slot (SLOAD's counterpart), used before a
	-- helper that reads live registers through the Lua stack (closure capture)
	"SSTORE",
}
IR.OP = {}
IR.NAME = {}
for i, name in ipairs(OPNAMES) do
	IR.OP[name] = i - 1
	IR.NAME[i - 1] = name
end
IR.OPN = #OPNAMES

-- FPMATH sub-functions in LuaJIT's IRFPM order (the b operand is the literal).
IR.FPM = {
	FLOOR = 0, CEIL = 1, TRUNC = 2, SQRT = 3, LOG = 4, LOG2 = 5, OTHER = 6,
}

-- CONV mode word, as LuaJIT's IRCONV_*: source type in the low 5 bits,
-- destination type at bit 5, plus the high check bits.
IR.CONV = {
	SRCMASK = 0x1f, DSTMASK = 0x3e0, DSH = 5, SEXT = 0x800,
	MODEMASK = 0xfff, TOBIT = 0, ANY = 0x1000, INDEX = 0x2000,
	CHECK = 0x3000,
}
--- The CONV mode word for converting `src` to `dst` with optional `flags`.
function IR.convmode(src, dst, flags)
	return src + dst * 32 + (flags or 0)
end

-- Opcode descriptor: operand kinds (`a`, `b` one of "ref", "lit", "none")
-- and the flags the optimizer and DCE consult.  "cse" means the op is safe
-- to common and worth searching for; guards are CSE-able, loads/stores are
-- not (a store has a side effect and a load may be invalidated by one).
local MODE = {}
IR.MODE = MODE
local FLAGS = {
	"guard", "store", "alloc", "call", "commutative", "cse",
}

local function mode(name, a, b, flags)
	local m = {
		a = a, b = b, guard = false, store = false, alloc = false,
		call = false, commutative = false, cse = false, load = false,
	}
	for _, flag in ipairs(flags or {}) do m[flag] = true end
	local id = IR.OP[name]
	if id == nil then error("ir: unknown op " .. tostring(name), 2) end
	MODE[id] = m
	MODE[name] = m -- convenience for callers that have the name
end

for _, name in ipairs({
	"LT", "GE", "LE", "GT", "ULT", "UGE", "ULE", "UGT", "EQ", "NE", "ABC",
}) do
	mode(name, "ref", "ref", { "guard", "cse" })
end
mode("RETF", "ref", "ref", { "store" })

mode("ADD", "ref", "ref", { "commutative", "cse" })
mode("SUB", "ref", "ref", { "cse" })
mode("MUL", "ref", "ref", { "commutative", "cse" })
mode("DIV", "ref", "ref", { "cse" })
mode("MOD", "ref", "ref", { "cse" })
mode("POW", "ref", "ref", { "cse" })
mode("NEG", "ref", "ref", { "cse" })
mode("ABS", "ref", "ref", { "cse" })
mode("FPMATH", "ref", "lit", { "cse" })
mode("MIN", "ref", "ref", { "cse" })
mode("MAX", "ref", "ref", { "cse" })
mode("ADDOV", "ref", "ref", { "guard", "commutative", "cse" })
mode("SUBOV", "ref", "ref", { "guard", "cse" })
mode("MULOV", "ref", "ref", { "guard", "commutative", "cse" })
mode("CONV", "ref", "lit", { "cse" })
mode("TOBIT", "ref", "ref", { "cse" })
mode("TOSTR", "ref", "lit", { "cse" })
mode("STRTO", "ref", "none", { "cse" })

mode("BNOT", "ref", "none", { "cse" })
mode("BSWAP", "ref", "none", { "cse" })
for _, name in ipairs({ "BAND", "BOR", "BXOR" }) do
	mode(name, "ref", "ref", { "commutative", "cse" })
end
for _, name in ipairs({ "BSHL", "BSHR", "BSAR", "BROL", "BROR" }) do
	mode(name, "ref", "ref", { "cse" })
end

mode("SLOAD", "lit", "lit")
-- a=stack slot, b=value; a store, so DCE keeps it and loads cannot pass it
mode("SSTORE", "lit", "ref", { "store" })
mode("ULOAD", "ref", "none", { "load" })
mode("FLOAD", "ref", "lit", { "load" })
mode("ALOAD", "ref", "none", { "load" })
mode("HLOAD", "ref", "none", { "load" })
mode("XLOAD", "ref", "lit", { "load" })
mode("AREF", "ref", "ref", { "cse" })
mode("HREFK", "ref", "ref", { "cse" })
mode("HREF", "ref", "ref")
mode("NEWREF", "ref", "ref", { "store" })
mode("UREFO", "ref", "lit")
mode("UREFC", "ref", "lit")
mode("FREF", "ref", "lit", { "cse" })
mode("STRREF", "ref", "ref", { "cse" })
for _, name in ipairs({
	"ASTORE", "HSTORE", "USTORE", "FSTORE", "XSTORE",
}) do
	mode(name, "ref", "ref", { "store" })
end
mode("TBAR", "ref", "none", { "store" })
mode("OBAR", "ref", "ref", { "store" })

mode("TNEW", "lit", "lit", { "alloc" })
mode("TDUP", "ref", "none", { "alloc" })
mode("CNEW", "ref", "ref", { "alloc" })
mode("CNEWI", "ref", "ref", { "alloc", "cse" })
mode("SNEW", "ref", "ref", { "alloc", "cse" })

mode("CALLN", "ref", "lit", { "call" })
mode("CALLL", "ref", "lit", { "call" })
mode("CALLS", "ref", "lit", { "call", "store" })
mode("CALLXS", "ref", "ref", { "call", "store" })

mode("LOOP", "none", "none")
mode("PHI", "ref", "ref")
mode("NOP", "none", "none")
mode("BASE", "lit", "lit")
mode("KGC", "lit", "none")
mode("KNUM", "lit", "none")
mode("KINT", "lit", "none")
mode("KPTR", "lit", "none")
mode("KNULL", "none", "none")
mode("KPRI", "lit", "none")
mode("KSLOT", "ref", "lit", { "cse" })
-- CARG.a is the previous chain node (or the call's function ref) and CARG.b
-- the argument value; CALL* walks the chain from its a operand.
mode("CARG", "ref", "ref")
-- LINK is terminal: it stores the snapshot's slots and tail-jumps into another
-- trace.  EXIT is terminal too: it always exits to the interpreter (a side
-- trace uses operand a; a function-entry root trace tags J.snap[ref] instead).
mode("LINK", "lit", "lit", { "store" })
mode("EXIT", "lit", "none", { "store" })

-- ---------------------------------------------------------------- constants

local TWO32 = 4294967296
local TWO20 = 1048576
local TWO52 = 4503599627370496
local TWO_N32 = 2 ^ -32

-- math.frexp is not part of lj's math library; normalize with exact
-- multiplications by powers of two instead.  Chunking by 2^32 keeps this to
-- a handful of iterations even for subnormals and huge numbers.
local function frexp(x)
	local e = 0
	if x >= 1 then
		while x >= TWO32 do
			x, e = x / TWO32, e + 32
		end
		while x >= 1 do
			x, e = x / 2, e + 1
		end
	else
		while x < TWO_N32 do
			x, e = x * TWO32, e - 32
		end
		while x < 0.5 do
			x, e = x * 2, e - 1
		end
	end
	return x, e
end

--- The exact IEEE-754 binary64 bit pattern of `x` as two 32-bit halves.
--- Arithmetic only: this must run inside lj, whose math library has no
--- frexp.  All NaNs intern to one canonical quiet NaN (J:knum's rule).
function IR.numbits(x)
	if x ~= x then return 0x7ff80000, 0 end
	local sign = 0
	if x < 0 or (x == 0 and 1 / x < 0) then
		sign = 0x80000000
		x = -x
	end
	if x == 0 then return sign, 0 end
	if x == huge then return sign + 0x7ff00000, 0 end
	local m, e = frexp(x) -- x = m * 2^e, 0.5 <= m < 1
	if e + 1022 > 0 then
		-- Normal: biased exponent e+1022, mantissa (2m-1) * 2^52.
		local mant = (2 * m - 1) * TWO52
		return sign + (e + 1022) * TWO20 + floor(mant / TWO32),
			mant % TWO32
	else
		-- Subnormal: mantissa m * 2^(e+1074), which is exact and < 2^52.
		local mant = m * 2 ^ (e + 1074)
		return sign + floor(mant / TWO32), mant % TWO32
	end
end

local function toint32(n)
	n = n % TWO32
	if n >= 0x80000000 then n = n - TWO32 end
	return n
end
IR.toint32 = toint32

-- ------------------------------------------------------------- trace object

local JMT = {}
JMT.__index = JMT

--- A fresh trace: instruction arrays plus the constant intern tables.
function IR.new()
	local J = {
		op = {}, t = {}, a = {}, b = {}, prev = {},
		nins = IR.REF_BIAS,
		nk = IR.REF_BIAS - 1,
		chain = {},
		snaps = {},
		kref = {},
		kvals = {},
		kkey = {},
		gcmap = {},
		primap = {},
	}
	for id = 0, IR.OPN - 1 do J.chain[id] = 0 end
	return setmetatable(J, JMT)
end

local function opid(op)
	if type(op) == "number" then return op end
	local id = IR.OP[op]
	if id == nil then error("ir: unknown op " .. tostring(op), 3) end
	return id
end

--- Append an instruction without folding.  Returns its ref.
function JMT:emit(op, t, a, b)
	op = opid(op)
	local ref = self.nins
	self.nins = ref + 1
	self.op[ref] = op
	self.t[ref] = t or T.NIL
	self.a[ref] = a or 0
	self.b[ref] = b or 0
	self.prev[ref] = self.chain[op]
	self.chain[op] = ref
	-- A new key inserts into a table's node array, and a side-effecting call
	-- may grow it: an HREFK taken before either can point at a moved node, so
	-- later HREFKs must not common against earlier ones.
	if op == IR.OP.NEWREF or op == IR.OP.CALLS then
		self.chain[IR.OP.HREFK] = 0
	end
	return ref
end

--- Allocate a new constant node at the next (downward) constant ref.
local function newconst(J, op, t, value)
	local ref = J.nk
	J.nk = ref - 1
	J.op[ref] = op
	J.t[ref] = t
	J.a[ref] = value
	J.b[ref] = 0
	J.prev[ref] = 0
	J.kref[ref] = true
	J.kvals[ref] = value
	return ref
end

local function intern(J, key, op, t, value)
	local ref = J.kkey[key]
	if ref then return ref end
	ref = newconst(J, op, t, value)
	J.kkey[key] = ref
	return ref
end

--- Intern a 32-bit signed integer constant.
function JMT:kint(i)
	if type(i) ~= "number" or i ~= floor(i) then
		error("ir: kint expects an integer, got " .. tostring(i), 2)
	end
	local n = toint32(i)
	return intern(self, "i" .. n, IR.OP.KINT, T.INT, n)
end

--- Intern a number constant.  Keyed by exact bits, so 0.0 and -0.0 differ
--- and every NaN maps to one canonical constant.
function JMT:knum(x)
	if type(x) ~= "number" then
		error("ir: knum expects a number, got " .. tostring(x), 2)
	end
	local hi, lo = IR.numbits(x)
	return intern(self, "n" .. hi .. ":" .. lo, IR.OP.KNUM, T.NUM, x)
end

--- Intern a GC object constant, typed STR, TAB, FUNC or CDATA.
function JMT:kgc(obj, t)
	if obj == nil then error("ir: kgc of nil", 2) end
	if t == nil then
		t = type(obj) == "string" and T.STR or T.TAB
	end
	local sub = self.gcmap[t]
	if not sub then
		sub = {}
		self.gcmap[t] = sub
	end
	local ref = sub[obj]
	if ref then return ref end
	ref = newconst(self, IR.OP.KGC, t, obj)
	sub[obj] = ref
	return ref
end

--- Intern a pointer constant (an integer address).
function JMT:kptr(addr)
	if type(addr) ~= "number" then
		error("ir: kptr expects an integer address", 2)
	end
	return intern(self, "p" .. addr, IR.OP.KPTR, T.PTR, addr)
end

local PRIVAL = { [T.NIL] = nil, [T.FALSE] = false, [T.TRUE] = true }

--- Intern nil, false or true as a KPRI constant of type `t`.
function JMT:kpri(t)
	if t ~= T.NIL and t ~= T.FALSE and t ~= T.TRUE then
		error("ir: kpri expects T.NIL, T.FALSE or T.TRUE", 2)
	end
	local ref = self.primap[t]
	if ref then return ref end
	ref = newconst(self, IR.OP.KPRI, t, PRIVAL[t])
	self.primap[t] = ref
	return ref
end

--- Intern the null pointer constant.
function JMT:knull()
	return intern(self, "null", IR.OP.KNULL, T.PTR, nil)
end

--- Intern a hash-node slot constant: `keyref` is the constant key and `slot`
--- the node index the recorder found it in.  Only HREFK consumes it; the
--- backend reads J.a[kref] and J.b[kref] (the KSLOT instructions are never a
--- value and never appear in a snapshot).
function JMT:kslot(keyref, slot)
	local key = "k" .. tostring(keyref) .. ":" .. tostring(slot)
	local ref = self.kkey[key]
	if ref then return ref end
	ref = self.nk
	self.nk = ref - 1
	self.op[ref] = IR.OP.KSLOT
	self.t[ref] = T.PTR
	self.a[ref] = keyref
	self.b[ref] = slot
	self.prev[ref] = 0
	self.kref[ref] = true
	self.kkey[key] = ref
	return ref
end

--- True for a ref below REF_BIAS: a constant or a literal operand.
function JMT:isk(ref)
	return type(ref) == "number" and ref < IR.REF_BIAS
end

--- True only for a real interned constant (not a literal).
function JMT:isconst(ref) return self.kref[ref] == true end

--- The Lua value of constant `ref`.
function JMT:kval(ref)
	if not self.kref[ref] then
		error("ir: ref " .. tostring(ref) .. " is not a constant", 2)
	end
	return self.kvals[ref]
end

-- --------------------------------------------------------------- snapshots

--- Record a snapshot at `pc`.  `entries` is an array of {slot, ref} and
--- `frames` an array of {closureRef, pc, baseOffset}; both are copied.
--- Returns the 1-based snapshot number stored in J.snaps.
function JMT:snapshot(pc, entries, frames)
	local e = {}
	for i = 1, #(entries or {}) do
		local entry = entries[i]
		e[i] = { entry[1], entry[2] }
	end
	local f = {}
	for i = 1, #(frames or {}) do
		local frame = frames[i]
		f[i] = { frame[1], frame[2], frame[3] }
	end
	local snap = { pc = pc, nslots = #e, entries = e, frames = f }
	self.snaps[#self.snaps + 1] = snap
	return #self.snaps
end

-- ------------------------------------------------------------------- dump

local function constStr(J, ref)
	local op = J.op[ref]
	if op == IR.OP.KINT or op == IR.OP.KNUM then
		return tostring(J.kvals[ref])
	elseif op == IR.OP.KPRI then
		return tostring(J.kvals[ref])
	elseif op == IR.OP.KGC then
		local obj = J.kvals[ref]
		if type(obj) == "string" then return string.format("%q", obj) end
		return IR.typeName(J.t[ref]) .. ":" .. tostring(obj)
	elseif op == IR.OP.KPTR then
		return "0x" .. tostring(J.kvals[ref])
	elseif op == IR.OP.KNULL then
		return "NULL"
	end
	return "K" .. tostring(IR.REF_BIAS - ref)
end

local function operandStr(J, v)
	if type(v) ~= "number" then return tostring(v) end
	if v >= IR.REF_BIAS then return string.format("%04d", v - IR.REF_BIAS + 1) end
	if J.kref[v] then return constStr(J, v) end
	return "+" .. tostring(v)
end

--- One line per instruction in -jdump shape, e.g.
--- "0001 >  num ADD    0003 0004".  Constant and literal operands are shown
--- by value ("+0" marks a literal, a bare value an interned constant).  The
--- ">" column is the fixed instruction marker of that format.
function JMT:dump()
	local out = {}
	for ref = IR.REF_BIAS, self.nins - 1 do
		local id = self.op[ref]
		local m = MODE[id]
		-- The marker column flags guards only, as in -jdump.
		local guard = self.t[ref] % 0x100 >= IR.GUARD and ">" or " "
		local parts = {
			string.format("%04d %s  %-3s %-6s",
				ref - IR.REF_BIAS + 1, guard,
				IR.typeName(self.t[ref]), IR.NAME[id]),
		}
		if m and m.a ~= "none" then
			parts[#parts + 1] = " " .. operandStr(self, self.a[ref])
			if m.b ~= "none" then
				parts[#parts + 1] = " " .. operandStr(self, self.b[ref])
			end
		end
		out[#out + 1] = (table.concat(parts):gsub(" +$", ""))
	end
	return table.concat(out, "\n")
end

return IR

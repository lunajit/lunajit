-- Instructions are stored as flat 4-element arrays (no named fields) so they
-- live entirely in the table's array part. This avoids hash-part allocation and
-- the per-field hashing cost, which dominated codegen time and GC pressure.
--
-- Slot layout:
--   [1] op
--   [2] a  -- destination register (or first source, for the store ops)
--   [3] b  -- second operand; for WIDE ops this holds a full 16-bit value
--   [4] c  -- third operand (0 when unused; always 0 for WIDE ops)
--
-- Encoded form is a fixed 4 bytes: op, a, b, c. WIDE ops (LOADK, JMP, JF,
-- CLOSURE) instead encode b as a little-endian 16-bit field over bytes 3-4,
-- signed for the two jumps.
--
-- Constants are 1-based. Index 0 always reads back as nil, so there is no
-- LOADNIL/LOADBOOL: `LOADK dst, 0` is the nil load.
--
---@alias lj.Instruction { [1]: number, [2]: number, [3]: number, [4]: number }

-- `bit` resolves both under LuaJIT (native) and on the lj VM (the pure-Lua
-- implementation in src/stdlib/init.lua). ffi only exists under LuaJIT, so
-- serialize() falls back to a pure-Lua f64 encoder there; both paths produce
-- byte-identical output.
local bit = require("bit")
-- Only LuaJIT's ffi has cdef; lj's own ffi library (vm.c) does not, and the
-- pure-Lua f64 encoder below is used there instead.
local hasFfi, ffi = pcall(require, "ffi")
hasFfi = hasFfi and type(ffi.cdef) == "function"
if hasFfi then
	ffi.cdef("typedef union { double d; uint8_t b[8]; } dbl_u;")
end

-- Constants are encoded when a chunk is compiled, which can happen while
-- user code has shadowed math.floor (jit.compile of source); capture the
-- unshadowed function at load time so the encoded bytes are always exact.
local floor = math.floor

--- Little-endian IEEE-754 encoding of `v` as 8 bytes, without ffi.
---@return string
local function f64bytes(v)
	local sign = 0
	-- lj's ==/~= compare raw Value bits, so the usual NaN (`v ~= v`) and
	-- zero (`v == 0`) tests do not work when this runs on the VM; use
	-- numeric comparisons instead.
	if not (v > 0 or v <= 0) then
		-- NaN: emit the canonical quiet NaN (what x86 0/0 produces).
		return string.char(0, 0, 0, 0, 0, 0, 0xF8, 0x7F)
	end
	if v <= 0 and v >= 0 then
		if 1 / v < 0 then sign = 0x80 end
		return string.char(0, 0, 0, 0, 0, 0, 0, sign)
	end
	if v < 0 then sign = 0x80 v = -v end
	if v == math.huge then
		return string.char(0, 0, 0, 0, 0, 0, 0xF0, 0x7F + sign)
	end

	-- frexp: v = m * 2^e with m in [0.5, 1)
	local m, e = v, 0
	while m >= 1 do m = m / 2 e = e + 1 end
	while m < 0.5 do m = m * 2 e = e - 1 end

	local biased = e + 1022
	if biased <= 0 then return string.char(0, 0, 0, 0, 0, 0, 0, sign) end -- flush denormals to zero

	local frac = m * 2 - 1
	local hi = floor(frac * 2 ^ 20)
	local lo = floor((frac * 2 ^ 20 - hi) * 2 ^ 32 + 0.5)
	if lo == 2 ^ 32 then lo = 0 hi = hi + 1 end

	return string.char(
		lo % 256, floor(lo / 256) % 256, floor(lo / 65536) % 256, floor(lo / 16777216) % 256,
		hi % 256, floor(hi / 256) % 256,
		floor(hi / 65536) % 16 + (biased % 16) * 16,
		floor(biased / 16) + sign
	)
end

local Op = {
	MOVE    = 0,  -- R[a] = R[b]
	LOADK   = 1,  -- R[a] = K[b]                        (WIDE)
	GETTAB  = 2,  -- R[a] = R[b][R[c]]
	SETTAB  = 3,  -- R[a][R[b]] = R[c]
	GETFIELD = 4, -- R[a] = R[b][K[c]]
	SETFIELD = 5, -- R[a][K[c]] = R[b]
	NEWTAB  = 6,  -- R[a] = {}
	LEN     = 7,  -- R[a] = #R[b]
	NOT     = 8,  -- R[a] = not R[b]
	UNM     = 9,  -- R[a] = -R[b]
	BNOT    = 10,  -- R[a] = ~R[b]
	ADD     = 11,  -- R[a] = R[b] + R[c]
	SUB     = 12,
	MUL     = 13,
	DIV     = 14,
	IDIV    = 15,
	MOD     = 16,
	POW     = 17,
	BAND    = 18,
	BOR     = 19,
	BXOR    = 20,
	SHL     = 21,
	SHR     = 22, -- logical right shift
	SAR     = 23, -- arithmetic right shift
	CONCAT  = 24, -- R[a] = R[b] .. R[c]
	EQ      = 25, -- R[a] = R[b] == R[c]
	LT      = 26, -- R[a] = R[b] < R[c]
	LE      = 27, -- R[a] = R[b] <= R[c]
	JMP     = 28, -- pc += b                             (WIDE, signed)
	JF      = 29, -- if not R[a] then pc += b            (WIDE, signed)
	CALL    = 30, -- R[a],... = R[a](R[a+1]..R[a+b-1]); b/c biased, see :call
	RET     = 31, -- return R[a]..R[a+b-2]; b biased, see :ret
	CLOSURE = 32, -- R[a] = closure(K[b])                (WIDE)
	GETUPV  = 33, -- R[a] = upvalue[b]
	SETUPV  = 34, -- upvalue[a] = R[b]
	CLOSE   = 35, -- close every open upvalue pointing at R[a] or above
	VARARG  = 36, -- R[a],... = ...; b biased, see :vararg
	SETLIST = 37, -- R[a][R[c] + i] = R[b + i] for every value up to the stack top
	FPREP   = 38, -- numeric-for entry: if R[a] crosses limit R[a+1] (step R[a+2]), pc += b  (WIDE, signed)
	FLOOP   = 39, -- R[a] += R[a+2]; while R[a] has not crossed R[a+1], pc += b  (WIDE, signed)
	ADDK    = 40, -- R[a] = R[b] + K[c]
	SUBK    = 41, -- R[a] = R[b] - K[c]
	MULK    = 42, -- R[a] = R[b] * K[c]
	FFLOOP  = 43, -- like FLOOP, but the body cannot write R[a..a+2]: the FPREP's
	              -- coerced numbers survive, so the interpreter skips its type checks  (WIDE, signed)
	MODK    = 44, -- R[a] = R[b] %% K[c]
	SELF    = 45, -- R[a] = R[b][K[c]]; R[a+1] = R[b]   (a method call's two halves)
	SETLISTK = 46, -- R[a][1..c] = R[b..b+c-1], a known count (table literal prefix)
	NEWREC  = 47, -- R[a+1] = record(R[a], R[a+2..a+1+b], K[c])  (see Proto:newRecord)
}

--- Ops whose b operand is a 16-bit field spanning encoded bytes 3-4.
local WIDE = {
	[Op.LOADK] = true,
	[Op.JMP] = true,
	[Op.JF] = true,
	[Op.FPREP] = true,
	[Op.FLOOP] = true,
	[Op.FFLOOP] = true,
	[Op.CLOSURE] = true,
}

local NAMES = {}
for name, code in pairs(Op) do NAMES[code] = name end

---@class lj.Proto  compiled bytecode for a function or top-level chunk
---@field constants any[]
---@field ops lj.Instruction[]
---@field opCount number
---@field numParams number
---@field hasVararg boolean
---@field numRegs? number  registers the chunk can touch (0 = unknown, VM clears all)
---@field upvalues number[]  positive = enclosing register, negative = enclosing upvalue index
local Proto = {}
Proto.__index = Proto

Proto.Op = Op
Proto.WIDE = WIDE

---@param constants? any[]
function Proto.new(constants)
	return setmetatable({ ops = {}, constants = constants or {}, opCount = 0, lines = {}, cols = {} }, Proto)
end

---@private
function Proto:emit(op, a, b, c)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { op, a or 0, b or 0, c or 0 }
	-- Debug info: the position most recently set with :mark applies to every
	-- op emitted until the next mark (0,0 = no information).
	self.lines[i] = self._markLine or 0
	self.cols[i] = self._markCol or 0
	return self
end

--- Records the source position subsequently emitted ops belong to.
---@param line integer
---@param col integer
function Proto:mark(line, col)
	self._markLine, self._markCol = line, col
	return self
end

--- R[dst] = R[src]
---
--- A move onto itself is dropped rather than emitted.  The code generator has
--- several places that copy a value into the register a caller asked for, and
--- whether that copy is needed depends on where the value was computed, which
--- they do not always know; `MOVE Rx, Rx` was 1,149 of the instructions in the
--- project's own sources, doing nothing but costing the interpreter a dispatch
--- and the JIT a load and a store.  Dropping it here rather than guarding each
--- caller also means the jump patching is unaffected: `applyPatches` records
--- absolute op indexes, and an emitted-then-dropped instruction never gets
--- one.
function Proto:move(dst, src)
	if dst == src then return self end
	return self:emit(Op.MOVE, dst, src)
end

--- R[dst] = K[idx]  (idx 0 loads nil)
function Proto:loadConstant(dst, idx) return self:emit(Op.LOADK, dst, idx) end

--- R[dst] = nil
function Proto:loadNil(dst) return self:emit(Op.LOADK, dst, 0) end

--- R[dst] = R[tbl][R[key]]
function Proto:getTable(dst, tbl, key) return self:emit(Op.GETTAB, dst, tbl, key) end

--- R[tbl][R[key]] = R[val]
function Proto:setTable(tbl, key, val) return self:emit(Op.SETTAB, tbl, key, val) end

--- R[dst] = R[tbl][K[k]]  (k must be 1..255)
function Proto:getFieldConst(dst, tbl, k) return self:emit(Op.GETFIELD, dst, tbl, k) end

--- R[tbl][K[k]] = R[val]  (k must be 1..255)
function Proto:setFieldConst(tbl, val, k) return self:emit(Op.SETFIELD, tbl, val, k) end

--- R[dst] = R[tbl][K[k]] and R[dst+1] = R[tbl]  (k must be 1..255)
---
--- The two halves of a method call in one instruction.  `t:m(...)` needs the
--- method in the call's base register and the receiver in the slot after it,
--- which without this opcode is a MOVE plus a GETFIELD -- 642 of them across
--- this project's own sources.  Lua 5.4 carries the same opcode as SELF.
---
--- The receiver is stored as the table itself, not as the result of the
--- lookup: a method reached through __index still receives the original
--- object as self.
function Proto:selfGet(dst, tbl, k) return self:emit(Op.SELF, dst, tbl, k) end

--- R[dst] = {}, with room for `asize` array entries and `hsize` hash entries.
---
--- The hints are what put a table literal's fields in the right half.  Without
--- them every field is a separate SETTAB that grows the table, and growth only
--- appends a *non-nil* value to the array part (see tabSet) -- so one nil among
--- the fields pushes that element and every element after it into the hash
--- part, where the JIT's inline array path can never reach them.  Both fields
--- are one byte; a larger table is hinted at 255 and grows as usual.
function Proto:newTableSized(dst, asize, hsize)
	return self:emit(Op.NEWTAB, dst, math.min(asize, 255), math.min(hsize, 255))
end

--- R[dst] = {} with no size hint.
function Proto:newTable(dst) return self:emit(Op.NEWTAB, dst, 0, 0) end

--- R[dst] = #R[src]
function Proto:length(dst, src) return self:emit(Op.LEN, dst, src) end

--- R[dst] = not R[src]
function Proto:logicalNot(dst, src) return self:emit(Op.NOT, dst, src) end

--- R[dst] = -R[src]
function Proto:unm(dst, src) return self:emit(Op.UNM, dst, src) end

--- R[dst] = ~R[src]
function Proto:bnot(dst, src) return self:emit(Op.BNOT, dst, src) end

for name, op in pairs({
	add = Op.ADD, sub = Op.SUB, mul = Op.MUL, div = Op.DIV, idiv = Op.IDIV,
	mod = Op.MOD, pow = Op.POW, band = Op.BAND, bor = Op.BOR, bxor = Op.BXOR,
	shl = Op.SHL, shr = Op.SHR, sar = Op.SAR, concat = Op.CONCAT,
	equals = Op.EQ, lessThan = Op.LT, lessEqual = Op.LE,
}) do
	--- R[dst] = R[a] <op> R[b]
	Proto[name] = function(self, dst, a, b) return self:emit(op, dst, a, b) end
end

-- Constant-operand arithmetic: R[dst] = R[a] <op> K[k].  The compiler emits
-- these instead of loadConstant + <op> when the constant index fits a byte,
-- so a hot loop never re-loads the constant.  k must be 1..255 (0 reads nil,
-- like LOADK, and is left to the register form).
for name, op in pairs({ addK = Op.ADDK, subK = Op.SUBK, mulK = Op.MULK, modK = Op.MODK }) do
	Proto[name] = function(self, dst, a, k) return self:emit(op, dst, a, k) end
end

--- pc += offset
function Proto:jmp(offset) return self:emit(Op.JMP, 0, offset) end

--- Numeric-for entry: R[a] is the counter, R[a+1] the limit, R[a+2] the step;
--- skip the body (pc += offset) when the range is empty.
function Proto:fprep(a, offset) return self:emit(Op.FPREP, a, offset) end

--- Numeric-for step: R[a] += R[a+2] and loop back (pc += offset) while the
--- limit R[a+1] has not been crossed.
function Proto:floop(a, offset) return self:emit(Op.FLOOP, a, offset) end

--- Numeric-for step with a body that cannot write the loop state: the
--- interpreter skips FLOOP's per-iteration type checks (see vm/interp.c).
function Proto:ffloop(a, offset) return self:emit(Op.FFLOOP, a, offset) end

--- if not R[cond] then pc += offset end
function Proto:jmpIfFalse(cond, offset) return self:emit(Op.JF, cond, offset) end

--- R[base], ... = R[base](R[base+1], ..., R[base+nargs])
---@param base number   function register, also the first result register
---@param nargs number  argument count, or -1 for "everything up to the stack top"
---@param nres number   result count, or -1 for "all results" (sets the stack top)
function Proto:call(base, nargs, nres) return self:emit(Op.CALL, base, nargs + 1, nres + 1) end

--- return R[base], ..., R[base+n-1]
---@param base number
---@param n number  value count, or -1 for "everything up to the stack top"
function Proto:ret(base, n) return self:emit(Op.RET, base, n + 1) end

--- R[dst] = closure(K[idx])
function Proto:closure(dst, idx) return self:emit(Op.CLOSURE, dst, idx) end

--- R[dst] = upvalue[idx]
function Proto:getUpval(dst, idx) return self:emit(Op.GETUPV, dst, idx) end

--- upvalue[idx] = R[src]
function Proto:setUpval(idx, src) return self:emit(Op.SETUPV, idx, src) end

--- Close every open upvalue pointing at R[reg] or a higher register.
function Proto:closeUpval(reg) return self:emit(Op.CLOSE, reg) end

--- R[dst], ... = ...
---@param dst number
---@param n number  wanted count, -1 for "all" (sets the stack top), 0 to pack them into a table
function Proto:vararg(dst, n) return self:emit(Op.VARARG, dst, n + 1) end

--- R[tbl][1..n] = R[src..src+n-1]: a table literal's positional prefix, whose
--- count the compiler knows.  The table was allocated with room for it (see
--- Proto:newTableSized), so the values go straight into the array part.
function Proto:setListK(tbl, src, n) return self:emit(Op.SETLISTK, tbl, src, n) end

--- R[dst + 1] = the record `R[dst] { name = v, ... }`: the field values are in
--- R[dst+2..dst+1+n] and K[k..k+n-1] are their (already interned) names.
---
--- `X { foo = 5 }` is a constructor call, and the table it used to build
--- existed only to be read back by the ctype's __call.  This opcode hands the
--- values straight to the struct, so a struct ctype is filled in place and no
--- table is allocated at all, while a callee that is not a struct ctype gets
--- exactly the table it always did (see newRecord in vm/cdata.c).  The record
--- lands one slot above the callee -- where the call's single argument belongs
--- -- so an ordinary CALL follows and nothing else about the call changes.
function Proto:newRecord(dst, n, k) return self:emit(Op.NEWREC, dst, n, k) end

--- Append every value from R[src] up to the stack top to the table in R[tbl],
--- starting at the integer index held in R[idx].
---@param tbl number
---@param src number
---@param idx number
function Proto:setList(tbl, src, idx) return self:emit(Op.SETLIST, tbl, src, idx) end

---@param v any
---@param out string[]
local function write(v, out)
	if v == nil then
		out[#out + 1] = 'nil'
	elseif type(v) == 'boolean' then
		out[#out + 1] = v and 'true' or 'false'
	elseif type(v) == 'number' then
		out[#out + 1] = tostring(v)
	elseif type(v) == 'string' then
		out[#out + 1] = string.format('%q', v)
	elseif v.ops then
		local c = v.constants
		out[#out + 1] = '{constants={'
		for i = 1, #c do
			if i > 1 then out[#out + 1] = ',' end
			write(c[i], out)
		end
		out[#out + 1] = '},ops={'
		for i, ins in ipairs(v.ops) do
			if i > 1 then out[#out + 1] = ',' end
			out[#out + 1] = '{' .. ins[1] .. ',' .. ins[2] .. ',' .. ins[3] .. ',' .. ins[4] .. '}'
		end
		out[#out + 1] = '},opCount=' .. v.opCount .. ',numParams=' .. (v.numParams or 0)
		out[#out + 1] = ',hasVararg=' .. tostring(v.hasVararg or false)
		out[#out + 1] = ',numRegs=' .. (v.numRegs or 0)
		if v.lines then
			out[#out + 1] = ',lines={' .. table.concat(v.lines, ',') .. '}'
		end
		if v.cols then
			out[#out + 1] = ',cols={' .. table.concat(v.cols, ',') .. '}'
		end
		if v.upvalues and #v.upvalues > 0 then
			out[#out + 1] = ',upvalues={' .. table.concat(v.upvalues, ',') .. '}'
		end
		out[#out + 1] = '}'
	else
		error('cannot serialize ' .. type(v))
	end
end

--- Serialize this proto to the ljbc binary format (without the leading magic).
---
---   proto := u8 numParams, u8 hasVararg, u8 numRegs, u16 nupvals, u16 nconsts, u16 nops,
---            nupvals * i16, nconsts * const, nops * 4 bytes, runs(debug)
---   const := u8 tag  -- 0 nil, 1 false, 2 true, 3 f64, 4 string (u16 len), 5 proto
---   debug := run*       -- until nops ops are covered
---   run   := leb128 count, zigzag-leb128 dline, zigzag-leb128 dcol
---
--- Debug info is the source position of each op, for error tracebacks; 0,0
--- means no information.  It is run-length encoded because the compiler marks
--- once per statement (see Proto:mark) and a statement is many ops, so long
--- runs of one position are the common case: the fixed u32 line + u32 col
--- pair this replaces cost 8 bytes per op, and encoding the same data as runs
--- of position deltas costs about 0.5.  That ratio is what the embedded
--- images are made of, so it is worth the encoding.
---
---@return string
function Proto:serialize()
	local buf = {}
	local function w8(v)  buf[#buf+1] = string.char(bit.band(v, 0xFF)) end
	local function w16(v) buf[#buf+1] = string.char(bit.band(v, 0xFF), bit.band(bit.rshift(v, 8), 0xFF)) end
	--- Unsigned LEB128: 7 bits per byte, high bit set on every byte but the last.
	local function wvar(v)
		while v >= 0x80 do
			buf[#buf+1] = string.char(bit.bor(bit.band(v, 0x7F), 0x80))
			v = bit.rshift(v, 7)
		end
		buf[#buf+1] = string.char(bit.band(v, 0x7F))
	end
	--- Zigzag then LEB128: a delta either way maps to a small unsigned number.
	local function wzig(v)
		wvar(v >= 0 and v * 2 or -v * 2 - 1)
	end
	local wf64
	if hasFfi then
		wf64 = function(v)
			local u = ffi.new("dbl_u")
			u.d = v
			buf[#buf+1] = ffi.string(u.b, 8)
		end
	else
		wf64 = function(v) buf[#buf+1] = f64bytes(v) end
	end

	local function writeProto(p)
		w8(p.numParams or 0) w8(p.hasVararg and 1 or 0) w8(p.numRegs or 0)
		w16(#(p.upvalues or {})) w16(#(p.constants or {})) w16(p.opCount or 0)

		for _, uv in ipairs(p.upvalues or {}) do
			w16(uv)
		end

		for _, c in ipairs(p.constants or {}) do
			if type(c) == "boolean" then w8(c and 2 or 1)
			elseif type(c) == "number" then w8(3) wf64(c)
			elseif type(c) == "string" then w8(4) w16(#c) buf[#buf+1] = c
			elseif type(c) == "table" and c.ops then w8(5) writeProto(c)
			else w8(0)
			end
		end

		for i = 1, p.opCount do
			local ins = p.ops[i]
			w8(ins[1]) w8(ins[2])
			if WIDE[ins[1]] then w16(ins[3]) else w8(ins[3]) w8(ins[4]) end
		end

		-- Debug info: one run per maximal stretch of ops sharing a position,
		-- each a count and the position as a delta from the previous run's.
		local at, prevLine, prevCol = 1, 0, 0
		while at <= p.opCount do
			local line = p.lines and p.lines[at] or 0
			local col = p.cols and p.cols[at] or 0
			local last = at
			while last < p.opCount
				and (p.lines and p.lines[last + 1] or 0) == line
				and (p.cols and p.cols[last + 1] or 0) == col do
				last = last + 1
			end
			wvar(last - at + 1)
			wzig(line - prevLine)
			wzig(col - prevCol)
			prevLine, prevCol = line, col
			at = last + 1
		end
	end

	writeProto(self)
	return table.concat(buf)
end

--- Serialize to a complete, loadable ljbc image.
---
--- The magic carries a format version: "ljb2" is the run-length-encoded debug
--- table above, "ljbc" the fixed u32 line/col pairs it replaced.  The version
--- is here so an image from an older build fails loudly at the magic instead
--- of misreading the debug table as bytecode.
---@return string
function Proto:bytecode()
	return "ljb2" .. self:serialize()
end

---@return string
function Proto:dump()
	local out = { 'return ' }
	write(self, out)
	return table.concat(out)
end

--- Human-readable listing, for debugging the compiler.
---@return string
function Proto:disasm(name)
	local out = { (name or "main") .. ": " .. (self.numParams or 0) .. " params, "
		.. #(self.upvalues or {}) .. " upvals" }
	for i = 1, self.opCount do
		local ins = self.ops[i]
		local line = string.format("  %4d  %-8s %3d %5d %3d", i, NAMES[ins[1]] or "?", ins[2], ins[3], ins[4])
		if ins[1] == Op.LOADK or ins[1] == Op.CLOSURE then
			local k = self.constants[ins[3]]
			line = line .. "  ; " .. (type(k) == "string" and string.format("%q", k) or tostring(k))
		elseif ins[1] == Op.NEWREC then
			local ns = {}
			for j = 0, ins[3] - 1 do ns[#ns + 1] = tostring(self.constants[ins[4] + j]) end
			line = line .. "  ; " .. table.concat(ns, ", ")
		elseif ins[1] == Op.GETFIELD or ins[1] == Op.SETFIELD or ins[1] == Op.SELF then
			local k = self.constants[ins[4]]
			line = line .. "  ; " .. (type(k) == "string" and string.format("%q", k) or tostring(k))
		elseif ins[1] == Op.JMP or ins[1] == Op.JF then
			line = line .. "  ; -> " .. (i + 1 + ins[3])
		end
		out[#out + 1] = line
	end
	for i, k in ipairs(self.constants) do
		if type(k) == "table" and k.ops then
			out[#out + 1] = k:disasm((name or "main") .. "/" .. i)
		end
	end
	return table.concat(out, "\n")
end

---@param str string
---@return lj.Proto?
---@return string? err
function Proto.load(str)
	local fn, err = load(str, '=proto')
	if not fn then return nil, err end
	local ok, val = pcall(fn)
	if not ok then return nil, val end
	return setmetatable(val, Proto)
end

return Proto

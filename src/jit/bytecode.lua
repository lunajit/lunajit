-- ljbc image decoding: turns the bytecode images src/compiler emits (and
-- vm/interp.c feeds the embedded jit) into the decoded Proto shape the code
-- generator compiles.
--
-- A decoded proto keeps every number constant as its raw 8 bytes: a number's
-- Value bits are the double itself, so the bytes go into the consts buffer
-- verbatim. Nil and booleans keep their boxed Value bytes; string constants
-- are false in consts, with their text in strs (the call-chain tracer needs
-- the names); proto constants are false.

-- The NaN-boxed nil/false/true as little-endian bytes (see vm/value.h).
local NIL_BYTES   = "\1\0\0\0\0\0\xFC\x7F"
local FALSE_BYTES = "\2\0\0\0\0\0\xFC\x7F"
local TRUE_BYTES  = "\3\0\0\0\0\0\xFC\x7F"

local opcode = require("lj.jit.opcode")
local WIDE, SIGNED = opcode.WIDE, opcode.SIGNED

---@class lj.jit.Proto
---@field numParams number
---@field hasVararg boolean
---@field numUpvals number
---@field consts (string|false)[]
---@field strs (string|nil)[]
---@field ops lj.Instruction[]

--- Decodes nops instructions from s starting at the byte offset off
--- (1-based). Shared by the ljbc image reader and the proto reflection.
local function decodeOps(s, off, nops)
	local ops = {}
	for i = 1, nops do
		local o = off + 4 * (i - 1)
		local op, a, b, c = s:byte(o, o + 3)
		if WIDE[op] then
			local w = b + c * 256
			if SIGNED[op] and w >= 32768 then w = w - 65536 end
			ops[i] = { op, a, w, 0 }
		else
			ops[i] = { op, a, b, c }
		end
	end
	return ops
end

--- Decodes nops instructions from a raw byte pointer (the lj VM's live proto
--- image), with a 0-based byte offset.  Same shape as decodeOps, but skips
--- the intermediate string and the s:byte() call per instruction.
local function decodeOpsRaw(raw, off, nops)
	local ops = {}
	for i = 1, nops do
		local o = off + 4 * (i - 1)
		local op = raw[o]
		local a = raw[o + 1]
		local b = raw[o + 2]
		local c = raw[o + 3]
		if WIDE[op] then
			local w = b + c * 256
			if SIGNED[op] and w >= 32768 then w = w - 65536 end
			ops[i] = { op, a, w, 0 }
		else
			ops[i] = { op, a, b, c }
		end
	end
	return ops
end

---@param img string  a complete ljbc image
---@return lj.jit.Proto
local function readChunk(img)
	if img:sub(1, 4) ~= "ljbc" then error("jit: not an ljbc image", 0) end
	local p = 5
	local function u8()
		local v = img:byte(p)
		p = p + 1
		return v
	end
	local function u16()
		local lo, hi = img:byte(p, p + 1)
		p = p + 2
		return lo + hi * 256
	end
	local function readProto()
		local numParams = u8()
		local hasVararg = u8() ~= 0
		u8()               -- numRegs; the jit manages its own frame
		local nupv, nconsts, nops = u16(), u16(), u16()
		p = p + nupv * 2   -- upvalue descriptors; the jit rejects upvalues anyway
		local consts, strs = {}, {}
		for i = 1, nconsts do
			local tag = u8()
			if tag == 3 then          -- f64
				consts[i] = img:sub(p, p + 7)
				p = p + 8
			elseif tag == 4 then      -- string
				local len = u16()
				strs[i] = img:sub(p, p + len - 1)
				p = p + len
				consts[i] = false
			elseif tag == 5 then      -- nested proto: skip; CLOSURE is unsupported anyway
				readProto()
				consts[i] = false
			else                      -- 0 nil, 1 false, 2 true: the boxed Value bytes
				consts[i] = tag == 0 and NIL_BYTES or tag == 1 and FALSE_BYTES or TRUE_BYTES
			end
		end
		local ops = decodeOps(img, p, nops)
		p = p + nops * 4
		p = p + nops * 8   -- per-op line/col debug info; the jit doesn't use it
		return {
			numParams = numParams, hasVararg = hasVararg, numUpvals = nupv,
			consts = consts, strs = strs, ops = ops,
		}
	end
	return readProto()
end

return {
	decodeOps = decodeOps,
	decodeOpsRaw = decodeOpsRaw,
	readChunk = readChunk,
	NIL_BYTES = NIL_BYTES,
	FALSE_BYTES = FALSE_BYTES,
	TRUE_BYTES = TRUE_BYTES,
}

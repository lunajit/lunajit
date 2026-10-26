
local NIL_BYTES   = "\1\0\0\0\0\0\xFC\x7F"
local FALSE_BYTES = "\2\0\0\0\0\0\xFC\x7F"
local TRUE_BYTES  = "\3\0\0\0\0\0\xFC\x7F"

local opcode = require("lj.jit.opcode")
local WIDE, SIGNED, SIGNED_C = opcode.WIDE, opcode.SIGNED, opcode.SIGNED_C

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
			if SIGNED_C[op] and c >= 128 then c = c - 256 end
			ops[i] = { op, a, b, c }
		end
	end
	return ops
end

local function readChunk(img)
	local magic = img:sub(1, 4)
	if magic ~= "ljb2" and magic ~= "ljb3" then
		error("jit: not an ljbc image", 0)
	end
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
	local function varint()
		local v, shift = 0, 1
		while true do
			local b = img:byte(p)
			if not b then error("jit: truncated bytecode", 0) end
			p = p + 1
			v = v + (b % 0x80) * shift
			if b < 0x80 then return v end
			shift = shift * 128
		end
	end
	local hasDebug, pool = true, nil
	if magic == "ljb3" then
		local flags = u8()
		hasDebug = flags % 2 == 1
		local count = u16()
		pool = {}
		for i = 1, count do
			local len = u16()
			pool[i] = img:sub(p, p + len - 1)
			p = p + len
		end
	end
	local function readProto()
		local numParams = u8()
		local hasVararg = u8() ~= 0
		local numRegs = u8()   -- the frame size; also the first register a
		                       -- lowering may use as scratch (see expand.lua)
		local nupv, nconsts, nops = u16(), u16(), u16()
		p = p + nupv * 2   -- upvalue descriptors; the jit rejects upvalues anyway
		local consts, strs = {}, {}
		for i = 1, nconsts do
			local tag = u8()
			if tag == 3 then          -- f64
				consts[i] = img:sub(p, p + 7)
				p = p + 8
			elseif tag == 4 then      -- string
				if pool then
					local index = u16()
					strs[i] = pool[index]
					if not strs[i] then error("jit: bad string index", 0) end
				else
					local len = u16()
					strs[i] = img:sub(p, p + len - 1)
					p = p + len
				end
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
		if hasDebug then
			local covered = 0
			while covered < nops do
				local count = varint()
				if count == 0 then error("jit: bad debug info", 0) end
				varint()       -- dline
				varint()       -- dcol
				covered = covered + count
			end
		end
		return {
			numParams = numParams, hasVararg = hasVararg, numUpvals = nupv,
			numRegs = numRegs,
			consts = consts, strs = strs, ops = ops,
		}
	end
	return readProto()
end

return {
	decodeOps = decodeOps,
	readChunk = readChunk,
	NIL_BYTES = NIL_BYTES,
	FALSE_BYTES = FALSE_BYTES,
	TRUE_BYTES = TRUE_BYTES,
}

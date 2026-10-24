-- The LuaJIT bit library over ffi u32 cdata: the 32-bit wraparound a raw
-- double cannot represent, and results back as signed Lua numbers.
local unsigned32, signed32 = ffi.u32, ffi.i32

local function toSigned32(value) return tonumber(signed32(value)) end

bit = {}

function bit.tobit(value) return toSigned32(unsigned32(value)) end

function bit.band(first, ...values)
	local accumulator = unsigned32(first)
	for i = 1, values.n do accumulator = accumulator & unsigned32(values[i]) end
	return toSigned32(accumulator)
end

function bit.bor(first, ...values)
	local accumulator = unsigned32(first)
	for i = 1, values.n do accumulator = accumulator | unsigned32(values[i]) end
	return toSigned32(accumulator)
end

function bit.bxor(first, ...values)
	local accumulator = unsigned32(first)
	for i = 1, values.n do accumulator = accumulator ~ unsigned32(values[i]) end
	return toSigned32(accumulator)
end

function bit.bnot(value) return toSigned32(~unsigned32(value)) end

-- Shift counts wrap modulo 32, matching LuaJIT.
function bit.lshift(value, count) return toSigned32(unsigned32(value) << (count % 32)) end
function bit.rshift(value, count) return toSigned32(unsigned32(value) >> (count % 32)) end   -- logical
function bit.arshift(value, count) return toSigned32(signed32(value) ~>> (count % 32)) end   -- arithmetic

function bit.rol(value, count)
	count = count % 32
	return bit.bor(bit.lshift(value, count), bit.rshift(value, 32 - count))
end

function bit.ror(value, count) return bit.rol(value, -count) end

-- A small x86-64 assembler in pure Lua: emitters append bytes, labels are
-- names, and bytes() patches the forward references.
--
-- Registers are `{ n = 0..15 }` in encoding order (rax=0, rcx=1, ...), so an
-- emitter can tell a register from an immediate. xmm0-15 are the same numbers
-- in SSE instructions. Integer operands are 64-bit.
--
-- Implementation is split by concern (UNITS.md U28):
--   buffer.lua  byte storage and the output stage (bytes/hex/size)
--   encode.lua  REX/ModRM/SIB primitives shared by the emitters
--   mem.lua     data movement and integer ALU
--   sse.lua     scalar-double and conversion emitters
--   control.lua stack, calls, jumps and labels
-- init.lua assembles them into this module and adds the register table.  The
-- emitters bind the low-level helpers once at load time, so the hot path does
-- not pay a cross-module table lookup per emitted byte.

local buffer  = require("lj.asm.buffer")
local encode  = require("lj.asm.encode")
local mem     = require("lj.asm.mem")
local sse     = require("lj.asm.sse")
local control = require("lj.asm.control")

local M = {}
M.__index = M

for i, name in ipairs({
	"rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
	"r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15",
}) do
	M[name] = { n = i - 1 }
end

-- Start a buffer for one code chunk.
---@return table
function M.new()
	return setmetatable(buffer.new(), M)
end

M.size = buffer.size
M.bytes = buffer.bytes
M.hex = buffer.hex

-- encode.lua has no public emitters; its helpers are internal to the others.
for _, mod in ipairs({ mem, sse, control }) do
	for name, fn in pairs(mod) do M[name] = fn end
end

return M

-- The assembler's SSE emitters: scalar-double arithmetic, the folded-memory
-- forms, and the scalar conversions.  Helper and byte-sink lookups are bound
-- to locals at load time, so emitting an instruction never indexes another
-- module's table.
--
-- UNITS.md U28.  init.lua merges this table into `lj.asm`.

local buffer = require("lj.asm.buffer")
local encode = require("lj.asm.encode")

local u8, rn = buffer.u8, buffer.rn
local rx, mform = encode.rx, encode.mform

local M = {}

-- Scalar-double reg-reg: F2 0F xx /r with mod=11.
local function sse(a, prefix, op, dst, src)
	u8(a, prefix)
	local rnD, rnS = rn(dst), rn(src)
	rx(a, false, rnD, rnS)
	u8(a, 0x0F) u8(a, op)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
end

-- The same op with a memory source, [base + disp]: folds the load into the
-- operation instead of spending a register on it.
local function sseMem(a, prefix, op, dst, base, disp)
	u8(a, prefix)
	rx(a, false, rn(dst), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, op)
	mform(a, rn(dst), base, disp or 0)
end

function M.movsd(a, dst, src) sse(a, 0xF2, 0x10, dst, src) end
function M.movsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x10, dst, base, disp) end
function M.addsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x58, dst, base, disp) end
function M.subsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x5C, dst, base, disp) end
function M.mulsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x59, dst, base, disp) end
function M.divsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x5E, dst, base, disp) end
function M.addsd(a, dst, src) sse(a, 0xF2, 0x58, dst, src) end
function M.subsd(a, dst, src) sse(a, 0xF2, 0x5C, dst, src) end
function M.mulsd(a, dst, src) sse(a, 0xF2, 0x59, dst, src) end
function M.divsd(a, dst, src) sse(a, 0xF2, 0x5E, dst, src) end
function M.sqrtsd(a, dst, src) sse(a, 0xF2, 0x51, dst, src) end
function M.ucomisd(a, dst, src) sse(a, 0x66, 0x2E, dst, src) end
function M.cvtsd2ss(a, dst, src) sse(a, 0xF2, 0x5A, dst, src) end
function M.cvtss2sd(a, dst, src) sse(a, 0xF3, 0x5A, dst, src) end

--- roundsd dst, src, imm (SSE4.1; imm: 0 nearest, 1 floor, 2 ceil, 3 trunc).
function M.roundsd(a, dst, src, imm)
	local rnD, rnS = rn(dst), rn(src)
	u8(a, 0x66)
	rx(a, false, rnD, rnS)
	u8(a, 0x0F) u8(a, 0x3A) u8(a, 0x0B)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
	u8(a, imm)
end

--- loadsd dst, [base + disp].
function M.loadsd(a, dst, base, disp)
	u8(a, 0xF2)
	rx(a, false, rn(dst), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, 0x10)
	mform(a, rn(dst), base, disp or 0)
end

--- storesd [base + disp], src.
function M.storesd(a, base, disp, src)
	u8(a, 0xF2)
	rx(a, false, rn(src), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, 0x11)
	mform(a, rn(src), base, disp or 0)
end

--- movapd dst, src: a full 128-bit register move (66 0F 28).
---
--- Use this, not movsd, for register-to-register copies.  The legacy
--- `movsd xmm, xmm` form merges: it leaves the destination's upper 64 bits
--- untouched, so the renamer must chain it to whatever last wrote that
--- register.  In a loop whose temporaries are reused every iteration that
--- turns an independent long-latency op (divsd, roundsd) into a loop-carried
--- dependency worth its full latency per iteration.  movapd overwrites the
--- whole register, so it breaks the chain; both are pure copies here because
--- nothing ever reads the upper half of a scalar temporary.
function M.movapd(a, dst, src)
	local rnD, rnS = rn(dst), rn(src)
	u8(a, 0x66)
	rx(a, false, rnD, rnS)
	u8(a, 0x0F) u8(a, 0x28)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
end

--- movq xmm, r64: the raw bits of `src` into `dst` (SSE2, 66 REX.W 0F 6E:
--- ModRM.reg is the XMM register, the r/m field the GPR).
function M.movqGprXmm(a, dst, src)
	local x, g = rn(dst), rn(src)
	u8(a, 0x66)
	rx(a, true, x, g)
	u8(a, 0x0F) u8(a, 0x6E)
	u8(a, 192 + (x % 8) * 8 + (g % 8))
end

--- movq r64, xmm: the raw bits of `src` into `dst` (SSE2, 66 REX.W 0F 7E).
function M.movqXmmGpr(a, dst, src)
	local g, x = rn(dst), rn(src)
	u8(a, 0x66)
	rx(a, true, x, g)
	u8(a, 0x0F) u8(a, 0x7E)
	u8(a, 192 + (x % 8) * 8 + (g % 8))
end

--- cvtsi2sd xmm, r64.
function M.cvtsi2sd(a, dst, src)
	local rnD, rnS = rn(dst), rn(src)
	u8(a, 0xF2)
	rx(a, true, rnD, rnS)
	u8(a, 0x0F) u8(a, 0x2A)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
end

--- cvttsd2si r64, xmm (truncate toward zero).
function M.cvttsd2si(a, dst, src)
	local rnD, rnS = rn(dst), rn(src)
	u8(a, 0xF2)
	rx(a, true, rnD, rnS)
	u8(a, 0x0F) u8(a, 0x2C)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
end

return M

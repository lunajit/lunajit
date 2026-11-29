-- The x86-64 assembler (src/trace/x64.lua): golden encodings, the addressing and
-- REX edge cases, label patching, and a disassembly cross-check of a generated
-- blob (objdump or llvm-mc; skipped when neither exists).  The last case loads
-- the module inside the lj VM itself, so the assembler is exercised on both
-- hosts the JIT runs on.
local test = require("lde-test")
local x64 = require("lj.trace.x64")
local vm = require("tests.support.vm")

local rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi =
	x64.rax, x64.rcx, x64.rdx, x64.rbx, x64.rsp, x64.rbp, x64.rsi, x64.rdi
local r8, r9, r10, r11, r12, r13, r14, r15 =
	x64.r8, x64.r9, x64.r10, x64.r11, x64.r12, x64.r13, x64.r14, x64.r15
local xmm0, xmm1, xmm2, xmm3, xmm7, xmm8, xmm9, xmm15 =
	x64.xmm0, x64.xmm1, x64.xmm2, x64.xmm3, x64.xmm7, x64.xmm8, x64.xmm9, x64.xmm15
local mem = x64.mem

--- Encodes with `fn` and returns the spaced-hex encoding.
local function h(fn)
	local a = x64.new()
	fn(a)
	return a:hex()
end

--- The error message from encoding with `fn`.
local function err(fn)
	local a = x64.new()
	local ok, message = pcall(fn, a)
	test.falsy(ok, "expected an encoding error")
	return tostring(message)
end

-- ------------------------------------------------------------------- mov

test.it("mov register to register", function()
	test.equal(h(function(a) a:mov(rax, rbx) end), "48 89 d8")
	test.equal(h(function(a) a:mov(r8, r9) end), "4d 89 c8")
	test.equal(h(function(a) a:mov(rbp, rsp) end), "48 89 e5")
end)

test.it("mov reg, imm32 uses C7 /0 and sign-extends", function()
	test.equal(h(function(a) a:mov(rax, 0) end), "48 c7 c0 00 00 00 00")
	test.equal(h(function(a) a:mov(rax, 42) end), "48 c7 c0 2a 00 00 00")
	test.equal(h(function(a) a:mov(rax, -1) end), "48 c7 c0 ff ff ff ff")
	test.equal(h(function(a) a:mov(r15, 7) end), "49 c7 c7 07 00 00 00")
end)

test.it("mov uses movabs past imm32 and for exact 64-bit immediates", function()
	test.equal(h(function(a) a:mov(rax, "0x20000000000002") end),
		"48 b8 02 00 00 00 00 00 20 00")
	test.equal(h(function(a) a:mov(r9, 2147483648) end),
		"49 b9 00 00 00 80 00 00 00 00")
	test.equal(h(function(a) a:mov(rax, -1099511627776) end),
		"48 b8 00 00 00 00 00 ff ff ff")
	test.equal(h(function(a) a:mov(rax, "0xFFFC000000000000") end),
		"48 b8 00 00 00 00 00 00 fc ff")
	test.equal(h(function(a) a:mov(rax, x64.imm64(0x12345678, 0x9abcdef0)) end),
		"48 b8 f0 de bc 9a 78 56 34 12")
end)

test.it("movabs rejects values a double cannot hold exactly", function()
	test.includes(err(function(a) a:mov(rax, 2 ^ 60) end), "x64:")
	test.includes(err(function(a) a:mov(rax, 1.5) end), "x64:")
	test.includes(err(function(a) a:mov(rax, "0x123456789abcdef01") end), "x64:")
end)

test.it("load with every displacement form", function()
	test.equal(h(function(a) a:mov(rax, mem(rbx, 0)) end), "48 8b 03")
	test.equal(h(function(a) a:mov(rax, mem(rbx, 8)) end), "48 8b 43 08")
	test.equal(h(function(a) a:mov(rax, mem(rbx, -8)) end), "48 8b 43 f8")
	test.equal(h(function(a) a:mov(rax, mem(rbx, 128)) end), "48 8b 83 80 00 00 00")
	test.equal(h(function(a) a:mov(rax, mem(rbx, 256)) end), "48 8b 83 00 01 00 00")
end)

test.it("load handles the SIB and rbp/r13 special cases", function()
	test.equal(h(function(a) a:mov(rax, mem(rsp, 0)) end), "48 8b 04 24")
	test.equal(h(function(a) a:mov(rax, mem(rsp, 8)) end), "48 8b 44 24 08")
	test.equal(h(function(a) a:mov(rax, mem(rbp, 0)) end), "48 8b 45 00")
	test.equal(h(function(a) a:mov(rax, mem(rbp, 8)) end), "48 8b 45 08")
	test.equal(h(function(a) a:mov(r8, mem(r12, 16)) end), "4d 8b 44 24 10")
	test.equal(h(function(a) a:mov(r8, mem(r13, 0)) end), "4d 8b 45 00")
end)

test.it("load supports an index, a negative disp and no base", function()
	test.equal(h(function(a) a:mov(rax, mem(rbx, rcx, 8, 16)) end), "48 8b 44 cb 10")
	test.equal(h(function(a) a:mov(rax, mem(r13, r10, 4, -8)) end), "4b 8b 44 95 f8")
	test.equal(h(function(a) a:mov(rax, mem(nil, rcx, 8, 16)) end),
		"48 8b 04 cd 10 00 00 00")
	test.equal(h(function(a) a:mov(rax, mem(nil, 0x1234)) end),
		"48 8b 04 25 34 12 00 00")
end)

test.it("store r and imm32 to memory", function()
	test.equal(h(function(a) a:mov(mem(rbx, 8), rax) end), "48 89 43 08")
	test.equal(h(function(a) a:mov(mem(rbp, 0), rax) end), "48 89 45 00")
	test.equal(h(function(a) a:mov(mem(r10, 0), r9) end), "4d 89 0a")
	test.equal(h(function(a) a:mov(mem(rsp, 16), rdi) end), "48 89 7c 24 10")
	test.equal(h(function(a) a:mov(mem(rbx, 0), 7) end), "48 c7 03 07 00 00 00")
end)

test.it("movzxb loads", function()
	test.equal(h(function(a) a:movzxb(rax, mem(rbx, 1)) end), "0f b6 43 01")
	test.equal(h(function(a) a:movzxb(r9, mem(r10, 0)) end), "45 0f b6 0a")
end)

test.it("byte-register sources force a REX prefix", function()
	test.equal(h(function(a) a:movzxb(rax, rsp) end), "40 0f b6 c4") -- spl
end)

-- -------------------------------------------------------------------- lea

test.it("lea with an index and with rsp", function()
	test.equal(h(function(a) a:lea(rax, mem(rbx, rcx, 8, 16)) end), "48 8d 44 cb 10")
	test.equal(h(function(a) a:lea(r10, mem(rsp, -32)) end), "4c 8d 54 24 e0")
end)

-- --------------------------------------------------------------- ALU forms

test.it("alu register to register", function()
	test.equal(h(function(a) a:add(rax, rbx) end), "48 01 d8")
	test.equal(h(function(a) a:sub(rdx, rcx) end), "48 29 ca")
	test.equal(h(function(a) a:band(rax, rbx) end), "48 21 d8")
	test.equal(h(function(a) a:bor(rax, rbx) end), "48 09 d8")
	test.equal(h(function(a) a:bxor(rax, rbx) end), "48 31 d8")
	test.equal(h(function(a) a:cmp(rax, rbx) end), "48 39 d8")
	test.equal(h(function(a) a:test(rax, rax) end), "48 85 c0")
end)

test.it("alu register and imm32", function()
	test.equal(h(function(a) a:add(rax, 5) end), "48 81 c0 05 00 00 00")
	test.equal(h(function(a) a:add(rax, -5) end), "48 81 c0 fb ff ff ff")
	test.equal(h(function(a) a:add(r8, 1000) end), "49 81 c0 e8 03 00 00")
	test.equal(h(function(a) a:sub(rsi, 77) end), "48 81 ee 4d 00 00 00")
	test.equal(h(function(a) a:band(rax, 255) end), "48 81 e0 ff 00 00 00")
	test.equal(h(function(a) a:bor(rax, 1) end), "48 81 c8 01 00 00 00")
	test.equal(h(function(a) a:bxor(rax, -1) end), "48 81 f0 ff ff ff ff")
	test.equal(h(function(a) a:cmp(rax, 0) end), "48 81 f8 00 00 00 00")
	test.equal(h(function(a) a:test(rax, 1) end), "48 f7 c0 01 00 00 00")
end)

test.it("alu memory source, memory destination and memory imm32", function()
	test.equal(h(function(a) a:add(rax, mem(rbx, 8)) end), "48 03 43 08")
	test.equal(h(function(a) a:add(mem(rbx, 8), rax) end), "48 01 43 08")
	test.equal(h(function(a) a:add(mem(rbx, 8), 5) end), "48 81 43 08 05 00 00 00")
	test.equal(h(function(a) a:cmp(r8, mem(r9, 8)) end), "4d 3b 41 08")
	test.equal(h(function(a) a:test(mem(rbx, 0), rax) end), "48 85 03")
	test.equal(h(function(a) a:test(mem(rbx, 0), 1) end), "48 f7 03 01 00 00 00")
end)

test.it("inc/dec and the shift forms", function()
	test.equal(h(function(a) a:inc(rax) end), "48 ff c0")
	test.equal(h(function(a) a:dec(r9) end), "49 ff c9")
	test.equal(h(function(a) a:inc(mem(rbx, 0)) end), "48 ff 03")
	test.equal(h(function(a) a:shl(rax, 3) end), "48 c1 e0 03")
	test.equal(h(function(a) a:shr(r8, 1) end), "49 c1 e8 01")
	test.equal(h(function(a) a:sar(rax, 63) end), "48 c1 f8 3f")
	test.equal(h(function(a) a:shl(rax, "cl") end), "48 d3 e0")
	test.equal(h(function(a) a:shr(rcx, rcx) end), "48 d3 e9")
	test.equal(h(function(a) a:sar(r8, "cl") end), "49 d3 f8")
end)

test.it("alu imm8 short forms", function()
	test.equal(h(function(a) a:add(rax, 5, "imm8") end), "48 83 c0 05")
	test.equal(h(function(a) a:add(rax, 200, "imm8") end), "48 81 c0 c8 00 00 00")
	test.equal(h(function(a) a:sub(r9, -5, "imm8") end), "49 83 e9 fb")
	test.equal(h(function(a) a:cmp(r8, 100, "imm8") end), "49 83 f8 64")
	test.equal(h(function(a) a:band(rax, 127, "imm8") end), "48 83 e0 7f")
	test.equal(h(function(a) a:bor(rax, -128, "imm8") end), "48 83 c8 80")
	test.equal(h(function(a) a:bxor(rax, 1, "imm8") end), "48 83 f0 01")
	test.equal(h(function(a) a:add(mem(rbx, 0), 5, "imm8") end), "48 83 03 05")
	test.equal(h(function(a) a:test(rax, 1, "imm8") end), "48 f7 c0 01 00 00 00")
end)

test.it("32-bit alu forms", function()
	test.equal(h(function(a) a:add32(rax, rbx) end), "01 d8")
	test.equal(h(function(a) a:sub32(r9, 5, "imm8") end), "41 83 e9 05")
	test.equal(h(function(a) a:band32(r8, r9) end), "45 21 c8")
	test.equal(h(function(a) a:bor32(rax, 1, "imm8") end), "83 c8 01")
	test.equal(h(function(a) a:bxor32(rax, rax) end), "31 c0")
	test.equal(h(function(a) a:cmp32(rax, 7, "imm8") end), "83 f8 07")
	test.equal(h(function(a) a:cmp32(r9, mem(r10, 4)) end), "45 3b 4a 04")
	test.equal(h(function(a) a:test32(rax, rax) end), "85 c0")
	test.equal(h(function(a) a:add32(mem(rbx, 0), 5, "imm8") end), "83 03 05")
	test.equal(h(function(a) a:imul32(rax, rbx) end), "0f af c3")
	test.equal(h(function(a) a:imul32(r9, r10, 3) end), "45 69 ca 03 00 00 00")
end)

test.it("32-bit move, movsxd, neg and not", function()
	test.equal(h(function(a) a:mov32(rax, rbx) end), "89 d8")
	test.equal(h(function(a) a:mov32(rax, 0xFFFFFFFF) end), "b8 ff ff ff ff")
	test.equal(h(function(a) a:mov32(r9, 1) end), "41 c7 c1 01 00 00 00")
	test.equal(h(function(a) a:movsxd(rax, rcx) end), "48 63 c1")
	test.equal(h(function(a) a:movsxd(r9, mem(r10, 8)) end), "4d 63 4a 08")
	test.equal(h(function(a) a:neg(rax) end), "48 f7 d8")
	test.equal(h(function(a) a:neg(mem(rbx, 0)) end), "48 f7 1b")
	test.equal(h(function(a) a["not"](a, r9) end), "49 f7 d1")
	test.equal(h(function(a) a:neg32(rax) end), "f7 d8")
	test.equal(h(function(a) a:not32(r9) end), "41 f7 d1")
end)

test.it("32-bit inc/dec and memory moves", function()
	test.equal(h(function(a) a:inc32(rax) end), "ff c0")
	test.equal(h(function(a) a:dec32(r9) end), "41 ff c9")
	test.equal(h(function(a) a:mov32(r9, mem(rbx, 8)) end), "44 8b 4b 08")
	test.equal(h(function(a) a:mov32(mem(rbx, 8), r9) end), "44 89 4b 08")
end)

test.it("32-bit shift forms", function()
	test.equal(h(function(a) a:shl32(rax, 3) end), "c1 e0 03")
	test.equal(h(function(a) a:shr32(r9, "cl") end), "41 d3 e9")
	test.equal(h(function(a) a:sar32(rax, 31) end), "c1 f8 1f")
end)

test.it("push, pop, ret and nop", function()
	test.equal(h(function(a) a:push(rax) end), "50")
	test.equal(h(function(a) a:push(r8) end), "41 50")
	test.equal(h(function(a) a:pop(rcx) end), "59")
	test.equal(h(function(a) a:pop(r13) end), "41 5d")
	test.equal(h(function(a) a:ret() end), "c3")
	test.equal(h(function(a) a:nop() end), "90")
end)

test.it("push imm32", function()
	test.equal(h(function(a) a:pushImm(7) end), "68 07 00 00 00")
	test.equal(h(function(a) a:pushImm(-1) end), "68 ff ff ff ff")
end)

test.it("every condition code is encodable", function()
	local expect = {
		o = 0x80, no = 0x81, b = 0x82, ae = 0x83, e = 0x84, ne = 0x85,
		be = 0x86, a = 0x87, s = 0x88, ns = 0x89, p = 0x8a, np = 0x8b,
		l = 0x8c, ge = 0x8d, le = 0x8e, g = 0x8f,
	}
	for cond, opcode in pairs(expect) do
		local hex = h(function(a)
			local done = a:newLabel("done")
			a:jcc(cond, done)
			a:bind(done)
		end)
		test.equal(hex, string.format("0f %02x 00 00 00 00", opcode))
	end
	test.equal(h(function(a)
		local done = a:newLabel("done")
		a:jg(done)
		a:bind(done)
	end), "0f 8f 00 00 00 00")
	test.includes(err(function(a) a:jcc("q", a:newLabel("x")) end), "condition")
end)

test.it("setcc writes the low byte and cmovcc moves conditionally", function()
	test.equal(h(function(a) a:setcc("l", rax) end), "0f 9c c0")
	test.equal(h(function(a) a:setcc("g", r9) end), "41 0f 9f c1")
	test.equal(h(function(a) a:setcc("b", rsp) end), "40 0f 92 c4")
	test.equal(h(function(a) a:setcc("e", r8) end), "41 0f 94 c0")
	test.equal(h(function(a) a:cmovcc("ne", rax, rbx) end), "48 0f 45 c3")
	test.equal(h(function(a) a:cmovcc("g", r9, r10) end), "4d 0f 4f ca")
	test.equal(h(function(a) a:cmovcc("ae", r8, mem(r9, 8)) end), "4d 0f 43 41 08")
end)

-- --------------------------------------------------------- calls and jumps

test.it("call through registers and memory", function()
	test.equal(h(function(a) a:call(rax) end), "ff d0")
	test.equal(h(function(a) a:call(r11) end), "41 ff d3")
	test.equal(h(function(a) a:call(mem(rax, 8)) end), "ff 50 08")
	test.equal(h(function(a) a:call(mem(rbx, rcx, 8, 16)) end), "ff 54 cb 10")
end)

test.it("an absolute call loads rax with movabs and calls it", function()
	test.equal(h(function(a) a:call("0x1122334455667788") end),
		"48 b8 88 77 66 55 44 33 22 11 ff d0")
	test.equal(h(function(a) a:callAbs(0x1000) end),
		"48 b8 00 10 00 00 00 00 00 00 ff d0")
end)

test.it("backward and forward label jumps", function()
	test.equal(h(function(a)
		local top = a:newLabel("top")
		a:bind(top)
		a:dec(rax)
		a:jne(top)
		a:ret()
	end), "48 ff c8 0f 85 f7 ff ff ff c3")
	test.equal(h(function(a)
		local done = a:newLabel("done")
		a:jmp(done)
		a:nop()
		a:bind(done)
		a:ret()
	end), "e9 01 00 00 00 90 c3")
	test.equal(h(function(a)
		local f = a:newLabel("f")
		a:call(f)
		a:bind(f)
		a:ret()
	end), "e8 00 00 00 00 c3")
end)

test.it("labels report their offsets and catch misuse", function()
	local a = x64.new()
	local entry = a:newLabel("entry")
	test.equal(a:bind(entry), 0)
	a:mov(rax, 1)
	local body = a:newLabel("body")
	test.equal(a:bind(body), 7)
	test.equal(a:labelPos(entry), 0)
	test.equal(a:labelPos(body), 7)
	test.equal(a:pos(), 7)
	test.includes(err(function(b) b:bind(entry) end), "bound twice")
	test.includes(err(function(b) b:labelPos(b:newLabel("unbound")) end), "not bound")
end)

test.it("undefined labels are errors", function()
	local a = x64.new()
	a:jmp(a:newLabel("nowhere"))
	test.includes(tostring(select(2, pcall(function() a:bytes() end))), "undefined label")
end)

-- --------------------------------------------------------------------- SSE

test.it("movsd register, load and store", function()
	test.equal(h(function(a) a:movsd(xmm0, xmm1) end), "f2 0f 10 c1")
	test.equal(h(function(a) a:movsd(xmm0, mem(rax, 0)) end), "f2 0f 10 00")
	test.equal(h(function(a) a:movsd(xmm8, mem(r9, 24)) end), "f2 45 0f 10 41 18")
	test.equal(h(function(a) a:movsd(mem(rax, 0), xmm1) end), "f2 0f 11 08")
	test.equal(h(function(a) a:movsd(mem(rsp, 8), xmm8) end), "f2 44 0f 11 44 24 08")
end)

test.it("scalar double arithmetic", function()
	test.equal(h(function(a) a:addsd(xmm0, xmm1) end), "f2 0f 58 c1")
	test.equal(h(function(a) a:subsd(xmm0, xmm1) end), "f2 0f 5c c1")
	test.equal(h(function(a) a:mulsd(xmm0, xmm1) end), "f2 0f 59 c1")
	test.equal(h(function(a) a:divsd(xmm0, xmm1) end), "f2 0f 5e c1")
	test.equal(h(function(a) a:sqrtsd(xmm0, xmm1) end), "f2 0f 51 c1")
	test.equal(h(function(a) a:ucomisd(xmm0, xmm1) end), "66 0f 2e c1")
	test.equal(h(function(a) a:addsd(xmm8, xmm9) end), "f2 45 0f 58 c1")
	test.equal(h(function(a) a:addsd(xmm0, mem(rbx, 8)) end), "f2 0f 58 43 08")
	test.equal(h(function(a) a:movsd(xmm15, xmm0) end), "f2 44 0f 10 f8")
end)

test.it("xorpd", function()
	test.equal(h(function(a) a:xorpd(xmm0, xmm1) end), "66 0f 57 c1")
	test.equal(h(function(a) a:xorpd(xmm15, mem(rbx, 0)) end), "66 44 0f 57 3b")
end)

test.it("minsd, maxsd, cmpsd and andpd", function()
	test.equal(h(function(a) a:minsd(xmm0, xmm1) end), "f2 0f 5d c1")
	test.equal(h(function(a) a:maxsd(xmm8, mem(r9, 8)) end), "f2 45 0f 5f 41 08")
	test.equal(h(function(a) a:cmpsd(xmm0, xmm1, 2) end), "f2 0f c2 c1 02")
	test.equal(h(function(a) a:cmpsd(xmm7, mem(rsp, 8), 1) end), "f2 0f c2 7c 24 08 01")
	test.equal(h(function(a) a:andpd(xmm0, xmm1) end), "66 0f 54 c1")
	test.equal(h(function(a) a:andpd(xmm9, mem(r10, 0)) end), "66 45 0f 54 0a")
	test.includes(err(function(a) a:cmpsd(xmm0, xmm1, 8) end), "predicate")
end)

test.it("movq moves the raw bits both ways", function()
	test.equal(h(function(a) a:movq(xmm0, rax) end), "66 48 0f 6e c0")
	test.equal(h(function(a) a:movq(rax, xmm0) end), "66 48 0f 7e c0")
	test.equal(h(function(a) a:movq(xmm8, r9) end), "66 4d 0f 6e c1")
	test.equal(h(function(a) a:movq(r9, xmm8) end), "66 4d 0f 7e c1")
end)

test.it("cvtsi2sd and cvttsd2si use 64-bit operands", function()
	test.equal(h(function(a) a:cvtsi2sd(xmm0, rax) end), "f2 48 0f 2a c0")
	test.equal(h(function(a) a:cvtsi2sd(xmm9, r10) end), "f2 4d 0f 2a ca")
	test.equal(h(function(a) a:cvtsi2sd(xmm0, mem(rax, 0)) end), "f2 48 0f 2a 00")
	test.equal(h(function(a) a:cvttsd2si(rax, xmm0) end), "f2 48 0f 2c c0")
	test.equal(h(function(a) a:cvttsd2si(r9, xmm8) end), "f2 4d 0f 2c c8")
	test.equal(h(function(a) a:cvttsd2si(rax, mem(rbx, 8)) end), "f2 48 0f 2c 43 08")
end)

test.it("32-bit integer/double conversions", function()
	test.equal(h(function(a) a:cvtsi2sd32(xmm0, rax) end), "f2 0f 2a c0")
	test.equal(h(function(a) a:cvtsi2sd32(xmm8, r9) end), "f2 45 0f 2a c1")
	test.equal(h(function(a) a:cvtsi2sd32(xmm0, mem(rax, 0)) end), "f2 0f 2a 00")
	test.equal(h(function(a) a:cvttsd2si32(rax, xmm0) end), "f2 0f 2c c0")
	test.equal(h(function(a) a:cvttsd2si32(r9, xmm8) end), "f2 45 0f 2c c8")
	test.equal(h(function(a) a:cvttsd2si32(rax, mem(rbx, 8)) end), "f2 0f 2c 43 08")
end)

test.it("roundsd takes mode names and raw imm8 values", function()
	test.equal(h(function(a) a:roundsd(xmm3, xmm2, "floor") end), "66 0f 3a 0b da 01")
	test.equal(h(function(a) a:roundsd(xmm7, xmm0, "ceil") end), "66 0f 3a 0b f8 02")
	test.equal(h(function(a) a:roundsd(xmm1, xmm9, "trunc") end), "66 41 0f 3a 0b c9 03")
	test.equal(h(function(a) a:roundsd(xmm1, xmm9, 3) end), "66 41 0f 3a 0b c9 03")
	test.equal(h(function(a) a:roundsd(xmm1, mem(rbx, 8), "nearest") end),
		"66 0f 3a 0b 4b 08 00")
	test.includes(err(function(a) a:roundsd(xmm0, xmm1, "sideways") end), "mode")
end)

-- ------------------------------------------------------------- validation

test.it("malformed operands are rejected", function()
	test.includes(err(function() x64.mem(rax, rsp) end), "index")
	test.includes(err(function() x64.mem(rbx, rcx, 3, 0) end), "scale")
	test.includes(err(function() x64.mem(rbx, 2 ^ 40) end), "disp32")
	test.includes(err(function(a) a:mov(mem(rbx, 0), "0x1") end), "imm32")
	test.includes(err(function(a) a:mov(xmm0, rax) end), "destination")
	test.includes(err(function(a) a:add(rax, xmm0) end), "expected")
	test.includes(err(function(a) a:add(rax, 2147483648) end), "imm32")
	test.includes(err(function(a) a:jcc("q", a:newLabel("x")) end), "condition")
	test.includes(err(function(a) a:lea(rax, rax) end), "memory")
end)

-- -------------------------------------------------------- buffer growth

test.it("immediates survive a buffer grow", function()
	local a = x64.new()
	for i = 1, 600 do a:mov(rax, i) end
	a:add(rax, -5)
	local bytes = a:bytes()
	test.equal(#bytes, 600 * 7 + 7)
	test.equal(bytes:sub(585 * 7 + 1, 585 * 7 + 7),
		string.char(0x48, 0xC7, 0xC0, 0x4A, 0x02, 0x00, 0x00))
	local hex = a:hex()
	test.equal(hex:sub(1, 20), "48 c7 c0 01 00 00 00")
	test.equal(hex:sub(-20), "48 81 c0 fb ff ff ff")
end)

-- --------------------------------------------------------- disassembly

local function shell(command)
	local pipe = io.popen(command)
	if not pipe then return nil end
	local output = pipe:read("*a")
	pipe:close()
	return output
end

local function hasTool(name)
	local output = shell("command -v " .. name .. " 2>/dev/null")
	return output ~= nil and output ~= ""
end

--- The blob the disassembler checks: covers REX, SIB, SSE and roundsd.
local function blob()
	local a = x64.new()
	a:mov(rax, rbx)
	a:mov(r8, mem(r13, r10, 4, -8))
	a:movzxb(r9, mem(r10, 1))
	a:addsd(xmm8, xmm9)
	a:roundsd(xmm1, xmm9, "trunc")
	a:movabs(rax, "0xfffc000000000000")
	a:ret()
	return a:bytes()
end

local disassembler = hasTool("objdump") and "objdump" or (hasTool("llvm-mc") and "llvm-mc" or nil)
local itDis = test.skipIf(disassembler == nil)

itDis("a generated blob disassembles to the intended instructions", function()
	local path = os.tmpname()
	local data = blob()
	local file = assert(io.open(path, "wb"))
	file:write(data)
	file:close()
	local text
	if disassembler == "objdump" then
		text = shell("objdump -D -b binary -m i386:x86-64 -Mintel " .. path)
	else
		local hexPath = path .. ".hex"
		local hexFile = assert(io.open(hexPath, "w"))
		for i = 1, #data do hexFile:write(string.format("0x%02x ", data:byte(i))) end
		hexFile:close()
		text = shell("llvm-mc -disassemble -triple=x86_64 < " .. hexPath)
		os.remove(hexPath)
	end
	os.remove(path)
	test.truthy(text and text ~= "", "no disassembly output")
	text = text:gsub("%s+", " ")
	if disassembler == "objdump" then
		test.includes(text, "mov rax,rbx")
		test.includes(text, "mov r8,QWORD PTR [r13+r10*4-0x8]")
		test.includes(text, "addsd xmm8,xmm9")
		test.includes(text, "roundsd xmm1,xmm9,0x3")
		test.includes(text, "movabs rax,0xfffc000000000000")
	else
		test.includes(text, "movq %rbx, %rax")
		test.includes(text, "movq -8(%r13,%r10,4), %r8")
		test.includes(text, "addsd %xmm9, %xmm8")
		test.includes(text, "roundsd $3, %xmm9, %xmm1")
		test.includes(text, "movabsq $-1125899906842624, %rax")
	end
end)

-- ------------------------------------------------------ inside the lj VM

-- The body a second time inside the lj VM: load the assembler source with the
-- VM's own compiler, encode there, and compare the hex with the host result.
local BODY = [[
local x64 = ...
local rax, rbx, r9, r10 = x64.rax, x64.rbx, x64.r9, x64.r10
local xmm0, xmm8, xmm9 = x64.xmm0, x64.xmm8, x64.xmm9
local a = x64.new()
local done = a:newLabel("done")
a:mov(rax, rbx)
a:mov(r9, x64.mem(r10, -8))
a:movsd(xmm8, x64.mem(rbx, 24))
a:addsd(xmm8, xmm9)
a:roundsd(xmm0, xmm8, "floor")
a:cmp(rax, 5)
a:jne(done)
a:mov(rax, x64.imm64(0x12345678, 0x9abcdef0))
a:bind(done)
return a:hex()
]]

test.it("the assembler runs inside the lj VM and matches the host encoding", function()
	local want = assert(load(BODY))(x64)
	local path = os.tmpname()
	local file = assert(io.open(path, "w"))
	file:write(BODY)
	file:close()
	local driver = string.format([[
local x64 = assert(load(io.readfile("src/trace/x64.lua"), "x64"))()
local body = assert(load(io.readfile(%q), "body"))
print(body(x64))
]], path)
	local code, stdout, stderr = vm.run(driver)
	os.remove(path)
	test.equal(code, 0, stderr)
	test.equal((stdout:gsub("\n$", "")), want)
end)

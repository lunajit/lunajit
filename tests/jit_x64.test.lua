-- The x86-64 assembler (src/jit/x64.lua): golden encodings, the addressing and
-- REX edge cases, label patching, and a disassembly cross-check of a generated
-- blob (objdump or llvm-mc; skipped when neither exists).  The last case loads
-- the module inside the lj VM itself, so the assembler is exercised on both
-- hosts the JIT runs on.
local test = require("lde-test")
local x64 = require("lj.jit.x64")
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

test.it("movzx and movsx loads", function()
	test.equal(h(function(a) a:movzxb(rax, mem(rbx, 1)) end), "0f b6 43 01")
	test.equal(h(function(a) a:movzxb(r9, mem(r10, 0)) end), "45 0f b6 0a")
	test.equal(h(function(a) a:movzxw(rax, mem(rbx, 2)) end), "0f b7 43 02")
	test.equal(h(function(a) a:movsxb(rax, mem(rbx, 3)) end), "48 0f be 43 03")
	test.equal(h(function(a) a:movsxw(r8, mem(r9, 4)) end), "4d 0f bf 41 04")
	test.equal(h(function(a) a:movsxd(rax, mem(rbx, 0)) end), "48 63 03")
	test.equal(h(function(a) a:movsxd(r11, r12) end), "4d 63 dc")
end)

test.it("byte-register sources and destinations force a REX prefix", function()
	test.equal(h(function(a) a:movzxb(rax, rsp) end), "40 0f b6 c4") -- spl
	test.equal(h(function(a) a:movsxb(rax, rbp) end), "48 0f be c5") -- bpl
	test.equal(h(function(a) a:sete(rsp) end), "40 0f 94 c4")
	test.equal(h(function(a) a:setne(r9) end), "41 0f 95 c1")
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

test.it("imul, inc/dec and the shift forms", function()
	test.equal(h(function(a) a:imul(rax, rbx) end), "48 0f af c3")
	test.equal(h(function(a) a:imul(r8, mem(r9, 8)) end), "4d 0f af 41 08")
	test.equal(h(function(a) a:imul(rax, rbx, 7) end), "48 69 c3 07 00 00 00")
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

test.it("push, pop, ret and nop", function()
	test.equal(h(function(a) a:push(rax) end), "50")
	test.equal(h(function(a) a:push(r8) end), "41 50")
	test.equal(h(function(a) a:pop(rcx) end), "59")
	test.equal(h(function(a) a:pop(r13) end), "41 5d")
	test.equal(h(function(a) a:ret() end), "c3")
	test.equal(h(function(a) a:nop() end), "90")
end)

-- ------------------------------------------------------- setcc / cmovcc

test.it("setcc uses the right condition and the byte-register REX rules", function()
	test.equal(h(function(a) a:sete(rax) end), "0f 94 c0")
	test.equal(h(function(a) a:setne(r9) end), "41 0f 95 c1")
	test.equal(h(function(a) a:setg(mem(rbx, 0)) end), "0f 9f 03")
	test.equal(h(function(a) a:setcc("l", rax) end), "0f 9c c0")
	test.equal(h(function(a) a:setcc(4, rdx) end), "0f 94 c2")
end)

test.it("cmovcc register and memory sources", function()
	test.equal(h(function(a) a:cmove(rax, rbx) end), "48 0f 44 c3")
	test.equal(h(function(a) a:cmovne(r9, mem(r10, 8)) end), "4d 0f 45 4a 08")
	test.equal(h(function(a) a:cmovcc("ge", r15, r14) end), "4d 0f 4d fe")
end)

-- --------------------------------------------------------- calls and jumps

test.it("call and jmp through registers and memory", function()
	test.equal(h(function(a) a:call(rax) end), "ff d0")
	test.equal(h(function(a) a:call(r11) end), "41 ff d3")
	test.equal(h(function(a) a:call(mem(rax, 8)) end), "ff 50 08")
	test.equal(h(function(a) a:call(mem(rbx, rcx, 8, 16)) end), "ff 54 cb 10")
	test.equal(h(function(a) a:jmp(rax) end), "ff e0")
	test.equal(h(function(a) a:jmp(r9) end), "41 ff e1")
	test.equal(h(function(a) a:jmp(mem(rbx, rcx, 8, 16)) end), "ff 64 cb 10")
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

test.it("rel8 jumps patch forward and backward", function()
	test.equal(h(function(a)
		local t = a:newLabel("t")
		a:bind(t)
		a:ret()
		a:je(t, true)
	end), "c3 74 fd")
	test.equal(h(function(a)
		local t = a:newLabel("t")
		a:jne(t, true)
		a:nop()
		a:bind(t)
	end), "75 01 90")
	test.equal(h(function(a)
		local t = a:newLabel("t")
		a:jmp(t, true)
		a:nop()
		a:bind(t)
	end), "eb 01 90")
end)

test.it("every condition alias encodes its condition code", function()
	local cases = {
		e = 4, z = 4, ne = 5, nz = 5, b = 2, c = 2, nae = 2,
		ae = 3, nb = 3, nc = 3, be = 6, na = 6, a = 7, nbe = 7,
		s = 8, ns = 9, p = 10, pe = 10, np = 11, po = 11,
		l = 12, nge = 12, ge = 13, nl = 13, le = 14, ng = 14,
		g = 15, nle = 15, o = 0, no = 1,
	}
	for name, code in pairs(cases) do
		local a = x64.new()
		local t = a:newLabel(name)
		a:bind(t)
		a["j" .. name](a, t)
		test.equal(a:hex(), string.format("0f %02x fa ff ff ff", 0x80 + code))
		test.equal(h(function(b) b:jcc(name, t) end), string.format("0f %02x fa ff ff ff", 0x80 + code))
	end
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

test.it("undefined labels and out-of-range short jumps are errors", function()
	local a = x64.new()
	a:jmp(a:newLabel("nowhere"))
	test.includes(tostring(select(2, pcall(function() a:bytes() end))), "undefined label")
	local b = x64.new()
	local far = b:newLabel("far")
	b:jmp(far, true)
	for _ = 1, 200 do b:nop() end
	b:bind(far)
	test.includes(tostring(select(2, pcall(function() b:bytes() end))), "out of range")
end)

-- --------------------------------------------------------------- alignment

test.it("align pads with multi-byte NOPs", function()
	test.equal(h(function(a) a:align(16) end), "")
	test.equal(h(function(a) a:nop() a:align(8) end), "90 0f 1f 80 00 00 00 00")
	test.equal(h(function(a)
		for _ = 1, 6 do a:nop() end
		a:align(16)
	end), "90 90 90 90 90 90 66 0f 1f 84 00 00 00 00 00 90")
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
	test.equal(h(function(a) a:minsd(xmm0, xmm1) end), "f2 0f 5d c1")
	test.equal(h(function(a) a:maxsd(xmm0, xmm1) end), "f2 0f 5f c1")
	test.equal(h(function(a) a:ucomisd(xmm0, xmm1) end), "66 0f 2e c1")
	test.equal(h(function(a) a:addsd(xmm8, xmm9) end), "f2 45 0f 58 c1")
	test.equal(h(function(a) a:addsd(xmm0, mem(rbx, 8)) end), "f2 0f 58 43 08")
	test.equal(h(function(a) a:movsd(xmm15, xmm0) end), "f2 44 0f 10 f8")
end)

test.it("xorpd and andpd", function()
	test.equal(h(function(a) a:xorpd(xmm0, xmm1) end), "66 0f 57 c1")
	test.equal(h(function(a) a:andpd(xmm0, xmm1) end), "66 0f 54 c1")
	test.equal(h(function(a) a:xorpd(xmm15, mem(rbx, 0)) end), "66 44 0f 57 3b")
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
	a:setne(r9)
	a:sete(rsp)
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
		test.includes(text, "setne r9b")
		test.includes(text, "sete spl")
		test.includes(text, "movabs rax,0xfffc000000000000")
	else
		test.includes(text, "movq %rbx, %rax")
		test.includes(text, "movq -8(%r13,%r10,4), %r8")
		test.includes(text, "addsd %xmm9, %xmm8")
		test.includes(text, "roundsd $3, %xmm9, %xmm1")
		test.includes(text, "setne %r9b")
		test.includes(text, "sete %spl")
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
local x64 = assert(load(io.readfile("src/jit/x64.lua"), "x64"))()
local body = assert(load(io.readfile(%q), "body"))
print(body(x64))
]], path)
	local code, stdout, stderr = vm.run(driver)
	os.remove(path)
	test.equal(code, 0, stderr)
	test.equal((stdout:gsub("\n$", "")), want)
end)

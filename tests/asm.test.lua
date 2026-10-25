-- The x86-64 assembler (src/asm/*.lua).
--
-- Two layers of tests:
--
--   1. Golden encodings: every emitter is compared against exact machine
--      code bytes (cross-checked with GNU as). Note the assembler always
--      uses the imm32 form (81) where gas would pick the shorter imm8 form
--      (83); both are valid, the tests pin the imm32 form.
--   2. Execution: generated code is mmap'd, made executable, and called
--      through LuaJIT's ffi. Skipped when the ffi is not available.

local test = require("lde-test")
local asm  = require("lj.asm")

local rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi =
      asm.rax, asm.rcx, asm.rdx, asm.rbx, asm.rsp, asm.rbp, asm.rsi, asm.rdi
local r8, r9, r10, r11, r12, r13, r14, r15 =
      asm.r8, asm.r9, asm.r10, asm.r11, asm.r12, asm.r13, asm.r14, asm.r15

-- Encodes with `fn` and returns the hex string.
local function h(fn)
	local a = asm.new()
	fn(a)
	return a:hex()
end

-- ------------------------------------------------------------ mov

test.it("mov reg, reg", function()
	test.equal(h(function(a) a:mov(rax, rbx) end), "48 89 d8")
	test.equal(h(function(a) a:mov(r8, r9) end), "4d 89 c8")
	test.equal(h(function(a) a:mov(rbp, rsp) end), "48 89 e5")
end)

test.it("mov reg, imm32", function()
	test.equal(h(function(a) a:mov(rax, 0) end), "48 c7 c0 00 00 00 00")
	test.equal(h(function(a) a:mov(rax, 42) end), "48 c7 c0 2a 00 00 00")
	test.equal(h(function(a) a:mov(rax, -1) end), "48 c7 c0 ff ff ff ff")
	test.equal(h(function(a) a:mov(r15, 7) end), "49 c7 c7 07 00 00 00")
end)

test.it("mov reg, imm64 uses movabs past imm32 range", function()
	test.equal(h(function(a) a:mov(rax, 0x20000000000002) end),
		"48 b8 02 00 00 00 00 00 20 00")
	test.equal(h(function(a) a:mov(r9, 2147483648) end),
		"49 b9 00 00 00 80 00 00 00 00")
	test.equal(h(function(a) a:mov(rax, -1099511627776) end),
		"48 b8 00 00 00 00 00 ff ff ff")
end)

test.it("load with every displacement form", function()
	test.equal(h(function(a) a:load(rax, rbx, 0) end), "48 8b 03")
	test.equal(h(function(a) a:load(rax, rbx, 8) end), "48 8b 43 08")
	test.equal(h(function(a) a:load(rax, rbx, -8) end), "48 8b 43 f8")
	test.equal(h(function(a) a:load(rax, rbx, 128) end), "48 8b 83 80 00 00 00")
	test.equal(h(function(a) a:load(rax, rbx, 256) end), "48 8b 83 00 01 00 00")
end)

test.it("load handles the SIB and rbp special cases", function()
	test.equal(h(function(a) a:load(rax, rsp, 0) end), "48 8b 04 24")
	test.equal(h(function(a) a:load(rax, rsp, 8) end), "48 8b 44 24 08")
	test.equal(h(function(a) a:load(rax, rbp, 0) end), "48 8b 45 00")
	test.equal(h(function(a) a:load(rax, rbp, 8) end), "48 8b 45 08")
	test.equal(h(function(a) a:load(r8, r12, 16) end), "4d 8b 44 24 10")
	test.equal(h(function(a) a:load(r8, r13, 0) end), "4d 8b 45 00")
end)

test.it("load absolute address with no base", function()
	test.equal(h(function(a) a:load(rax, nil, 0x1234) end), "48 8b 04 25 34 12 00 00")
end)

test.it("store", function()
	test.equal(h(function(a) a:store(rbx, 8, rax) end), "48 89 43 08")
	test.equal(h(function(a) a:store(rbp, 0, rax) end), "48 89 45 00")
	test.equal(h(function(a) a:store(r10, 0, r9) end), "4d 89 0a")
	test.equal(h(function(a) a:store(rsp, 16, rdi) end), "48 89 7c 24 10")
end)

test.it("loadb is movzx", function()
	test.equal(h(function(a) a:loadb(rax, rbx, 1) end), "0f b6 43 01")
	test.equal(h(function(a) a:loadb(r9, r10, 0) end), "45 0f b6 0a")
end)

-- ------------------------------------------------------- arithmetic

test.it("alu reg, reg", function()
	test.equal(h(function(a) a:add(rax, rbx) end), "48 01 d8")
	test.equal(h(function(a) a:sub(rdx, rcx) end), "48 29 ca")
	test.equal(h(function(a) a:band(rax, rbx) end), "48 21 d8")
	test.equal(h(function(a) a:bor(rax, rbx) end), "48 09 d8")
	test.equal(h(function(a) a:bxor(rax, rbx) end), "48 31 d8")
	test.equal(h(function(a) a:cmp(rax, rbx) end), "48 39 d8")
	test.equal(h(function(a) a:test(rax, rax) end), "48 85 c0")
end)

test.it("alu reg, imm32", function()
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

test.it("imul idiv cqo neg bnot inc dec", function()
	test.equal(h(function(a) a:imul(rax, rbx) end), "48 0f af c3")
	test.equal(h(function(a) a:idiv(rbx) end), "48 f7 fb")
	test.equal(h(function(a) a:cqo() end), "48 99")
	test.equal(h(function(a) a:neg(rax) end), "48 f7 d8")
	test.equal(h(function(a) a:bnot(rax) end), "48 f7 d0")
	test.equal(h(function(a) a:inc(rax) end), "48 ff c0")
	test.equal(h(function(a) a:dec(r9) end), "49 ff c9")
end)

test.it("shifts", function()
	test.equal(h(function(a) a:shl(rax, 3) end), "48 c1 e0 03")
	test.equal(h(function(a) a:shr(r8, 1) end), "49 c1 e8 01")
	test.equal(h(function(a) a:sar(rax, 63) end), "48 c1 f8 3f")
	-- By cl: the D3 form, for variable shift counts.
	test.equal(h(function(a) a:shl(rax, "cl") end), "48 d3 e0")
	test.equal(h(function(a) a:shr(rax, "cl") end), "48 d3 e8")
	test.equal(h(function(a) a:sar(r8, "cl") end), "49 d3 f8")
end)

-- ------------------------------------------------------- control flow

test.it("push pop ret nop syscall call reg", function()
	test.equal(h(function(a) a:push(rax) end), "50")
	test.equal(h(function(a) a:push(r8) end), "41 50")
	test.equal(h(function(a) a:pop(rcx) end), "59")
	test.equal(h(function(a) a:pop(r13) end), "41 5d")
	test.equal(h(function(a) a:ret() end), "c3")
	test.equal(h(function(a) a:nop() end), "90")
	test.equal(h(function(a) a:syscall() end), "0f 05")
	test.equal(h(function(a) a:call(rax) end), "ff d0")
	test.equal(h(function(a) a:call(r11) end), "41 ff d3")
end)

test.it("backward jump to a label", function()
	test.equal(h(function(a)
		a:label("top")
		a:dec(rax)
		a:jne("top")
		a:ret()
	end), "48 ff c8 0f 85 f7 ff ff ff c3")
end)

test.it("forward jump over an instruction", function()
	test.equal(h(function(a)
		a:jmp("done")
		a:nop()
		a:label("done")
		a:ret()
	end), "e9 01 00 00 00 90 c3")
end)

test.it("call to a label", function()
	test.equal(h(function(a)
		a:call("f")
		a:label("f")
		a:ret()
	end), "e8 00 00 00 00 c3")
end)

test.it("conditional jumps use the right condition codes", function()
	local function jcc(m) return h(function(a) a:label("x") a[m](a, "x") end) end
	test.equal(jcc("je"), "0f 84 fa ff ff ff")
	test.equal(jcc("jne"), "0f 85 fa ff ff ff")
	test.equal(jcc("jb"), "0f 82 fa ff ff ff")
	test.equal(jcc("jae"), "0f 83 fa ff ff ff")
	test.equal(jcc("jl"), "0f 8c fa ff ff ff")
	test.equal(jcc("jge"), "0f 8d fa ff ff ff")
	test.equal(jcc("jg"), "0f 8f fa ff ff ff")
	test.equal(jcc("jz"), "0f 84 fa ff ff ff")  -- alias of je
	test.equal(jcc("jnz"), "0f 85 fa ff ff ff") -- alias of jne
end)

test.it("undefined labels are an error", function()
	local a = asm.new()
	a:jmp("nowhere")
	local ok, err = pcall(function() a:bytes() end)
	test.falsy(ok)
	test.includes(err, "undefined label")
end)

-- -------------------------------------------------------- buffer growth

test.it("immediates survive a buffer grow", function()
	local a = asm.new()
	-- 600 seven-byte mov imm32 instructions is 4200 bytes, past the 4096
	-- initial buffer; the 586th write straddles that boundary.
	for i = 1, 600 do a:mov(rax, i) end
	a:add(rax, -5)
	local bytes = a:bytes()
	test.equal(#bytes, 600 * 7 + 7)
	-- The instruction whose immediate crossed the boundary is intact.
	test.equal(bytes:sub(585 * 7 + 1, 585 * 7 + 7),
		string.char(0x48, 0xC7, 0xC0, 0x4A, 0x02, 0x00, 0x00))
	local h = a:hex()
	test.equal(h:sub(1, 20), "48 c7 c0 01 00 00 00")
	test.equal(h:sub(-20), "48 81 c0 fb ff ff ff")
end)

-- ---------------------------------------------------------------- SSE

test.it("movsd loadsd storesd", function()
	test.equal(h(function(a) a:movsd(0, 1) end), "f2 0f 10 c1")
	test.equal(h(function(a) a:loadsd(0, rax, 0) end), "f2 0f 10 00")
	test.equal(h(function(a) a:loadsd(3, r9, 24) end), "f2 41 0f 10 59 18")
	test.equal(h(function(a) a:storesd(rax, 0, 2) end), "f2 0f 11 10")
	test.equal(h(function(a) a:storesd(rsp, 8, 8) end), "f2 44 0f 11 44 24 08")
end)

test.it("scalar double arithmetic", function()
	test.equal(h(function(a) a:addsd(0, 1) end), "f2 0f 58 c1")
	test.equal(h(function(a) a:subsd(0, 1) end), "f2 0f 5c c1")
	test.equal(h(function(a) a:mulsd(0, 1) end), "f2 0f 59 c1")
	test.equal(h(function(a) a:divsd(0, 1) end), "f2 0f 5e c1")
	test.equal(h(function(a) a:sqrtsd(0, 1) end), "f2 0f 51 c1")
	test.equal(h(function(a) a:ucomisd(0, 1) end), "66 0f 2e c1")
	-- roundsd: checked against GNU as (roundsd $1, %xmm2, %xmm3 etc.)
	test.equal(h(function(a) a:roundsd(3, 2, 1) end), "66 0f 3a 0b da 01")
	test.equal(h(function(a) a:roundsd(7, 0, 2) end), "66 0f 3a 0b f8 02")
	test.equal(h(function(a) a:roundsd(1, 9, 3) end), "66 41 0f 3a 0b c9 03")
end)

test.it("int double conversions", function()
	test.equal(h(function(a) a:cvtsi2sd(0, rax) end), "f2 48 0f 2a c0")
	test.equal(h(function(a) a:cvttsd2si(rax, 0) end), "f2 48 0f 2c c0")
	test.equal(h(function(a) a:cvtsi2sd(9, r10) end), "f2 4d 0f 2a ca")
end)

test.it("xmm8-15 need a REX", function()
	test.equal(h(function(a) a:addsd(9, 10) end), "f2 45 0f 58 ca")
	test.equal(h(function(a) a:movsd(15, 0) end), "f2 44 0f 10 f8")
end)

-- ------------------------------------------------------------ execution
--
-- Generated code runs through LuaJIT's ffi: mmap RW, copy, mprotect RX,
-- cast to a function pointer, call. Skipped without the ffi.

local hasFfi, ffi = pcall(require, "ffi")
local canExec = hasFfi and ffi and jit and jit.arch == "x64"
if canExec then
	local ok = pcall(function()
		ffi.cdef[[
			void *mmap(void *, size_t, int, int, int, long);
			int mprotect(void *, size_t, int);
		]]
		ffi.C.mmap(nil, 4096, 3, 0x22, -1, 0)
	end)
	canExec = ok
end

--- Compiles `fn` and calls the code with the given arguments.
local function run(ctype, fn, ...)
	local a = asm.new()
	fn(a)
	local code = a:bytes()
	local p = ffi.C.mmap(nil, #code, 3, 0x22, -1, 0) -- PROT_READ|WRITE, PRIVATE|ANON
	assert(tonumber(ffi.cast("intptr_t", p)) ~= -1, "mmap failed")
	ffi.copy(p, code, #code)
	ffi.C.mprotect(p, #code, 5) -- PROT_READ|EXEC
	return ffi.cast(ctype, p)(...)
end

local it = test.skipIf(not canExec)

it("executes: add two integers", function()
	test.equal(run("int64_t (*)(int64_t, int64_t)", function(a)
		a:mov(rax, rdi)
		a:add(rax, rsi)
		a:ret()
	end, 2, 3), 5)
end)

it("executes: a loop summing 1..n", function()
	test.equal(run("int64_t (*)(int64_t)", function(a)
		a:mov(rax, 0)
		a:mov(rcx, rdi)
		a:label("top")
		a:add(rax, rcx)
		a:dec(rcx)
		a:jne("top")
		a:ret()
	end, 100), 5050)
end)

it("executes: max via conditional jump", function()
	local max = function(a)
		a:mov(rax, rdi)
		a:cmp(rax, rsi)
		a:jge("done")
		a:mov(rax, rsi)
		a:label("done")
		a:ret()
	end
	test.equal(run("int64_t (*)(int64_t, int64_t)", max, 3, 7), 7)
	test.equal(run("int64_t (*)(int64_t, int64_t)", max, 9, 1), 9)
	test.equal(run("int64_t (*)(int64_t, int64_t)", max, -5, -9), -5)
end)

it("executes: byte load, like string.byte", function()
	test.equal(run("int64_t (*)(const char *)", function(a)
		a:loadb(rax, rdi, 2) -- s[3], 0-based
		a:ret()
	end, "hello"), string.byte("l"))
end)

it("executes: call and return through the stack", function()
	test.equal(run("int64_t (*)(void)", function(a)
		a:mov(rax, 5)
		a:call("sub")
		a:ret()
		a:label("sub")
		a:add(rax, 37)
		a:ret()
	end), 42)
end)

it("executes: memory round-trip through a pointer", function()
	test.equal(run("int64_t (*)(int64_t *, int64_t)", function(a)
		a:store(rdi, 0, rsi)
		a:load(rax, rdi, 0)
		a:ret()
	end, ffi.new("int64_t[1]"), 99), 99)
end)

it("executes: double arithmetic in xmm registers", function()
	test.equal(run("double (*)(double, double)", function(a)
		a:addsd(0, 1)
		a:ret()
	end, 1.5, 2.25), 3.75)
end)

it("executes: int to double to int round-trip", function()
	test.equal(run("int64_t (*)(int64_t)", function(a)
		a:cvtsi2sd(0, rdi)
		a:addsd(0, 0) -- double the value
		a:cvttsd2si(rax, 0)
		a:ret()
	end, 21), 42)
end)

it("executes: multiply and divide through the stack frame", function()
	test.equal(run("int64_t (*)(int64_t, int64_t)", function(a)
		a:push(rbp)
		a:mov(rbp, rsp)
		a:mov(rax, rdi)
		a:imul(rax, rsi)
		a:mov(rcx, 6)
		a:cqo()
		a:idiv(rcx)
		a:pop(rbp)
		a:ret()
	end, 7, 12), 14) -- (7*12)/6
end)

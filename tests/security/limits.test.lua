-- Phase 0 compiler/serializer limits and stdlib length hardening.
--
-- The compiler must never emit a register outside the frame: the register
-- operand is one byte and the VM's frame is REGS registers, so an unchecked
-- count wraps R[256] onto R[0] (globals).  The serializer's fixed-width
-- counts must be checked before writing, and stdlib byte/count arguments must
-- never reach a size_t conversion or an allocation unbounded.
--
-- Every child VM run has a deadline: these cases used to hang or corrupt
-- state, so a regression must fail the test instead of stalling the suite.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local Proto   = require("lj.compiler.opcode")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

local function mkdirp(dir)
	dir = dir:gsub("[/\\]+$", "")
	if package.config:sub(1, 1) == "\\" then
		os.execute("mkdir " .. dir:gsub("/", "\\") .. " 2>nul")
	else
		os.execute("mkdir -p " .. dir)
	end
end

--- Compiles `src` on the host, throwing on a compiler limit.
local function compileSource(src)
	return compile(parse(lex(src, "<limits>"), "<limits>"))
end

--- Asserts that `src` is rejected by the compiler and returns the error text.
local function compileError(src)
	local ok, err = pcall(compileSource, src)
	test.falsy(ok, "expected the compiler to reject the chunk")
	return tostring(err)
end

local function runImage(image)
	local code, stdout, stderr = process.exec("timeout", { "5", VM, "-" },
		{ stdin = image })
	if code ~= 0 then
		error(type(stderr) == "string" and stderr ~= "" and stderr
			or "vm failed (exit " .. tostring(code) .. ")")
	end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Runs a source file through the VM's embedded compiler.  Returns the exit
--- code and stderr; the caller asserts that a limit error exits cleanly (no
--- signal, no timeout).
local function runSourceFile(name, src)
	mkdirp("target/modules")
	local path = "target/modules/security_limits_" .. name .. ".lua"
	local file = assert(io.open(path, "w"))
	file:write(src)
	file:close()
	local code, _, stderr = process.exec("timeout", { "5", VM, path })
	return code, stderr or ""
end

--- A clean limit failure: exited nonzero, was not killed by timeout/SIGSEGV.
local function assertCleanFailure(code, stderr, what)
	test.truthy(code, what .. ": VM failed to spawn")
	if not code then return end
	test.truthy(code ~= 0, what .. ": expected a nonzero exit")
	test.notEqual(code, 124, what .. ": timed out instead of failing")
	test.truthy(code > 0 and code < 128,
		what .. ": died from a signal (exit " .. tostring(code) .. "): " .. stderr)
end

-- ============================================================================
-- Register budget (P0-13)
-- ============================================================================

test.it("a 200-argument call inside the register budget still runs", function()
	local args = {}
	for i = 1, 200 do args[i] = tostring(i) end
	local source = "local function f(...) return select('#', ...) end "
		.. "local n = f(" .. table.concat(args, ",") .. ") print(n)"
	local proto = compileSource(source)
	test.equal(runImage(proto:bytecode()), "200")
end)

test.it("a frame may use exactly 250 registers and round-trip", function()
	local names, values = {}, {}
	for i = 1, 249 do
		names[i] = "a" .. i
		values[i] = "1"
	end
	local proto = compileSource("local " .. table.concat(names, ",")
		.. " = " .. table.concat(values, ","))
	test.equal(proto.numRegs, 250)
	test.equal(runImage(proto:bytecode()), "")
end)

test.it("a 200-field record constructor still works within budget", function()
	local fields = {}
	for i = 1, 200 do fields[i] = "n" .. i .. " = " .. i end
	local source = "local function f(t) return t.n198 end print(f{"
		.. table.concat(fields, ",") .. "})"
	test.equal(runImage(compileSource(source):bytecode()), "198")
end)

test.it("99 locals plus a 200-field struct literal compiles and runs", function()
	-- The struct literal is an ordinary call with a table argument, so the
	-- 200 field values live in the table, not in 200 frame registers.  The
	-- call site still reaches the register ceiling with 99 locals in scope:
	-- the point of the case is that this shape stays legal and correct now
	-- that the record opcode is gone.
	local locals, values, fields = {}, {}, {}
	for i = 1, 99 do
		locals[i] = "a" .. i
		values[i] = "1"
	end
	for i = 1, 200 do fields[i] = "n" .. i .. " = a1" end
	local source = "local " .. table.concat(locals, ",") .. " = " .. table.concat(values, ",")
		.. " local function f(t) return t.n200 end"
		.. " local r = f{" .. table.concat(fields, ",") .. "}"
		.. " print(r)"
	test.equal(runImage(compileSource(source):bytecode()), "1")
end)

test.it("260 parameters fail with a compiler limit, not a wrapped field", function()
	local params = {}
	for i = 1, 260 do params[i] = "p" .. i end
	local source = "local function f(" .. table.concat(params, ",") .. ") return p1 end"
	local err = compileError(source)
	test.includes(err, "too many registers")

	local code, stderr = runSourceFile("params", source)
	assertCleanFailure(code, stderr, "260 parameters")
end)

test.it("a 200-argument call above the budget fails cleanly", function()
	local locals, values = {}, {}
	for i = 1, 99 do
		locals[i] = "a" .. i
		values[i] = "1"
	end
	local args = {}
	for i = 1, 200 do args[i] = "a1" end
	local source = "local " .. table.concat(locals, ",") .. " = " .. table.concat(values, ",")
		.. " local function g(...) return select('#', ...) end"
		.. " local r = g(" .. table.concat(args, ",") .. ")"
	local err = compileError(source)
	test.includes(err, "too many registers")

	local code, stderr = runSourceFile("call", source)
	assertCleanFailure(code, stderr, "200-argument call")
end)

test.it("the compiler still works after a limit error", function()
	local params = {}
	for i = 1, 260 do params[i] = "p" .. i end
	pcall(compileSource, "local function f(" .. table.concat(params, ",") .. ") end")
	local proto = compileSource("print('still-ok')")
	test.equal(runImage(proto:bytecode()), "still-ok")
end)

-- ============================================================================
-- Serializer fixed-width limits (P1-22)
-- ============================================================================

test.it("a 65535-byte string literal round-trips through an image", function()
	local literal = string.rep("x", 65535)
	local proto = compileSource("local s = '" .. literal .. "' return #s")
	local image = proto:bytecode()
	test.equal(runImage(image), "65535")
end)

test.it("a 70KB string literal is retained by the compiler but rejected by the serializer", function()
	local literal = string.rep("x", 70000)
	local proto = compileSource("local s = '" .. literal .. "' return #s")
	local kept = false
	for _, constant in ipairs(proto.constants) do
		if type(constant) == "string" and #constant == 70000 then kept = true break end
	end
	test.truthy(kept, "the compiler must not truncate the literal")

	local ok, err = pcall(function() return proto:bytecode() end)
	test.falsy(ok, "an image cannot encode a >65535-byte string")
	test.includes(tostring(err), "string constant too long")

	local okLegacy, legacyErr = pcall(function() return proto:serialize() end)
	test.falsy(okLegacy)
	test.includes(tostring(legacyErr), "string constant too long")

	local code, stderr = runSourceFile("literal", "local s = '" .. literal .. "' return #s")
	assertCleanFailure(code, stderr, "70KB literal")
	test.includes(stderr, "string constant too long")
end)

--- A minimal manually built proto, so the serializer checks can be exercised
--- without the compiler refusing to produce the oversized shape.
local function fakeProto(fields)
	local proto = { constants = {}, upvalues = {}, ops = {}, opCount = 0,
		numParams = 0, numRegs = 1 }
	for key, value in pairs(fields) do proto[key] = value end
	return setmetatable(proto, Proto)
end

test.it("rejects more than 65535 constants before writing", function()
	local constants = {}
	for i = 1, 65536 do constants[i] = i end
	local ok, err = pcall(function() return fakeProto({ constants = constants }):bytecode() end)
	test.falsy(ok)
	test.includes(tostring(err), "too many constants")
end)

test.it("rejects more than 65535 instructions before writing", function()
	local ok, err = pcall(function() return fakeProto({ opCount = 65536 }):bytecode() end)
	test.falsy(ok)
	test.includes(tostring(err), "too many instructions")
end)

test.it("rejects more than 65535 upvalues before writing", function()
	local upvalues = {}
	for i = 1, 65536 do upvalues[i] = 0 end
	local ok, err = pcall(function() return fakeProto({ upvalues = upvalues }):bytecode() end)
	test.falsy(ok)
	test.includes(tostring(err), "too many upvalues")
end)

test.it("rejects a register count above the compiler cap", function()
	local ok, err = pcall(function() return fakeProto({ numRegs = 251 }):bytecode() end)
	test.falsy(ok)
	test.includes(tostring(err), "too many registers")
end)

test.it("rejects a parameter count that does not fit a byte", function()
	local ok, err = pcall(function() return fakeProto({ numParams = 256 }):bytecode() end)
	test.falsy(ok)
	test.includes(tostring(err), "too many parameters")
end)

-- ============================================================================
-- string.rep (P1-38)
-- ============================================================================

test.it("string.rep rejects huge counts without looping or allocating", function()
	local output = runImage(compileSource([[
		print(string.rep("", 1e10) == "")
		print((pcall(string.rep, "", 1e10, "-")))
		print((pcall(string.rep, "x", 1e10)))
		print((pcall(string.rep, "x", 0/0)))
		print((pcall(string.rep, "x", 1/0)))
		print(string.rep("ab", 3, "-"))
	]]):bytecode())
	test.equal(output, table.concat({
		"true",
		"false",
		"false",
		"false",
		"false",
		"ab-ab-ab",
	}, "\n"))
end)

-- ============================================================================
-- io.read counts (P1-39)
-- ============================================================================

test.it("file:read rejects NaN, negative and overflowing counts", function()
	mkdirp("target/modules")
	local output = runImage(compileSource([[
		local TMP = "target/modules/security_limits_read.txt"
		io.writefile(TMP, "abcdef")
		local f = assert(io.open(TMP))
		print((pcall(function() return f:read(0/0) end)))
		print((pcall(function() return f:read(-1) end)))
		print((pcall(function() return f:read(1/0) end)))
		print((pcall(function() return f:read(1e10) end)))
		print(f:read(0) == "")
		print(f:read(2.9))
		f:close()
	]]):bytecode())
	test.equal(output, table.concat({
		"false",
		"false",
		"false",
		"false",
		"true",
		"ab",
	}, "\n"))
end)

test.it("read(n) grows the shared buffer above its 4 KiB start", function()
	mkdirp("target/modules")
	local output = runImage(compileSource([[
		local TMP = "target/modules/security_limits_read_big.txt"
		io.writefile(TMP, string.rep("z", 6000))
		local f = assert(io.open(TMP))
		local chunk = f:read(5000)
		print(chunk and #chunk, f:read(1))
		f:close()
	]]):bytecode())
	test.equal(output, "5000\tz")
end)

-- ============================================================================
-- string.sub non-finite indices (P2-54)
-- ============================================================================
test.it("string.sub defines NaN and infinite index behavior", function()
	local output = runImage(compileSource([[
		print(string.sub("abc", 0/0))
		print(string.sub("abc", 1, 0/0) == "")
		print(string.sub("abc", 1/0) == "")
		print(string.sub("abc", -1/0))
		print(string.sub("abc", 1, 1/0))
		print(string.sub("abc", 1e300) == "")
		print(string.sub("abc", 1, 1e300))
		print(string.sub("abc", -1e300))
	]]):bytecode())
	test.equal(output, table.concat({ "abc", "true", "true", "abc", "abc",
		"true", "abc", "abc" }, "\n"))
end)

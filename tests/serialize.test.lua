-- Bytecode serialization: the ljbc binary image the C VM loads, and the
-- Lua-source dump/load pair used for debugging.

local test    = require("lde-test")
local Proto   = require("lj.compiler.opcode")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local comp    = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return lj.Proto
local function compile(src)
	return comp(parse(lex(src, src), src))
end

--- Run a raw ljbc image, returning its exit code and trimmed stdout.
---@param image string
---@return number code, string stdout
local function exec(image)
	local code, stdout = process.exec(VM, { "-" }, { stdin = image })
	return code, ((stdout or ""):gsub("\n$", ""))
end

--- Run a proto through the VM and return what it printed.
---@param proto lj.Proto
---@return string
local function runProto(proto)
	local code, stdout = exec(proto:bytecode())
	if code ~= 0 then error("VM exited with " .. tostring(code)) end
	return stdout
end

-- ============================================================================
-- ljbc images
-- ============================================================================

test.it("bytecode starts with the ljbc magic", function()
	test.equal(compile("return 1"):bytecode():sub(1, 4), "ljbc")
end)

test.it("serialize omits the magic so nested protos can embed", function()
	local proto = compile("return 1")
	test.equal(proto:bytecode(), "ljbc" .. proto:serialize())
end)

test.it("the header records the parameter count and vararg flag", function()
	local proto = compile("local function f(a, b, ...) return a end return f(1)")
	local bytes = proto:serialize()
	-- Top-level chunk: 0 parameters, not vararg.
	test.equal(bytes:byte(1), 0)
	test.equal(bytes:byte(2), 0)
end)

test.it("runs a serialized integer", function()
	test.equal(runProto(compile("return 42")), "42")
end)

test.it("round-trips a float with full precision", function()
	test.equal(runProto(compile("return 0.1 + 0.2")), tostring(0.1 + 0.2))
end)

test.it("round-trips negative numbers", function()
	test.equal(runProto(compile("return -3.14")), "-3.14")
end)

test.it("round-trips string constants with escapes", function()
	test.equal(runProto(compile([[return "hello\nworld"]])), "hello\nworld")
end)

test.it("round-trips an empty string constant", function()
	test.equal(runProto(compile([[return "" .. "x"]])), "x")
end)

test.it("round-trips boolean constants", function()
	test.equal(runProto(compile("return true")), "true")
	test.equal(runProto(compile("return false")), "false")
end)

test.it("round-trips nil", function()
	test.equal(runProto(compile("return nil")), "nil")
end)

test.it("round-trips nested protos", function()
	test.equal(runProto(compile("local function f() return 3 end return f()")), "3")
end)

test.it("round-trips protos nested two levels deep", function()
	local src = "local function a() local function b() return 7 end return b() end return a()"
	test.equal(runProto(compile(src)), "7")
end)

test.it("round-trips upvalue descriptors", function()
	local src = [[
		local x = 1
		local function f()
			local function g() return x + 2 end
			return g()
		end
		return f()
	]]
	test.equal(runProto(compile(src)), "3")
end)

test.it("encodes constant indexes wider than a byte", function()
	-- More than 256 distinct constants forces the 16-bit LOADK operand.
	local parts = { "local s = 0" }
	for i = 1, 300 do parts[#parts + 1] = ("s = s + %d.5"):format(i) end
	parts[#parts + 1] = "return s"
	test.equal(runProto(compile(table.concat(parts, "\n"))), "45300")
end)

test.it("encodes backward jumps as signed offsets", function()
	test.equal(runProto(compile("local n = 0 while n < 500 do n = n + 1 end return n")), "500")
end)

-- ============================================================================
-- Rejecting bad input
-- ============================================================================

test.it("rejects an image without the magic", function()
	local code = exec("not bytecode at all")
	test.notEqual(code, 0)
end)

test.it("rejects an empty image", function()
	local code = exec("")
	test.notEqual(code, 0)
end)

test.it("rejects a truncated image", function()
	local image = compile("local x = 1 + 2 return x"):bytecode()
	local code = exec(image:sub(1, #image - 4))
	test.notEqual(code, 0)
end)

-- ============================================================================
-- dump / load  (Lua source form, for debugging)
-- ============================================================================

test.it("dumps a chunk as loadable Lua source", function()
	local dump = compile("return 42"):dump()
	test.includes(dump, "return {")
	test.includes(dump, "opCount=")
	test.includes(dump, "42")
end)

test.it("round-trips a chunk through dump/load", function()
	local proto = compile("return 1 + 2 * 3")
	local loaded = Proto.load(proto:dump())
	test.truthy(loaded)
	test.equal(loaded.opCount, proto.opCount)
	test.equal(loaded.numParams, proto.numParams)
	test.equal(loaded.hasVararg, proto.hasVararg)
	test.equal(runProto(loaded), "7")
end)

test.it("a reloaded chunk serializes identically", function()
	local proto = compile("local t = {a = 1} return t.a")
	local loaded = Proto.load(proto:dump())
	test.equal(loaded:serialize(), proto:serialize())
end)

test.it("dump/load keeps nested protos", function()
	local proto = compile("local x = 1 local function f() return x + 2 end return f()")
	local loaded = Proto.load(proto:dump())
	test.truthy(loaded)

	local hasChild = false
	for _, c in ipairs(loaded.constants) do
		if type(c) == "table" and c.ops then hasChild = true break end
	end
	test.truthy(hasChild)
	test.equal(runProto(loaded), "3")
end)

test.it("load returns nil plus an error on invalid input", function()
	local proto, err = Proto.load("this is not valid lua code !!!")
	test.falsy(proto)
	test.truthy(err)
end)

-- ============================================================================
-- disasm
-- ============================================================================

test.it("disassembles a chunk", function()
	local text = compile("return 1 + 2"):disasm()
	test.includes(text, "LOADK")
	-- Constant folding turns `1 + 2` into LOADK 3, so no ADD remains.
	test.falsy(text:find("ADD"))
	test.includes(text, "RET")
end)

test.it("constant folding: arithmetic, comparisons, concat, const locals", function()
	-- Folded expressions produce a single LOADK each; `x` is a const local
	-- propagated through `x * 3 + 1`.
	local ops = compile("const x = 2 return x * 3 + 1, 1 < 2, 'a' .. 'b', 0 / 0"):disasm()
	test.falsy(ops:find("MUL"))
	test.falsy(ops:find("ADD"))
	test.falsy(ops:find("LT"))
	test.falsy(ops:find("CONCAT"))
end)

test.it("disassembles nested protos", function()
	local text = compile("local function f() return 9 end return f()"):disasm()
	test.includes(text, "CLOSURE")
	test.includes(text, "main/")
end)

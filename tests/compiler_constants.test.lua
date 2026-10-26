-- Constant interning uses table sentinels for NaN and -0.0, the two numbers a
-- Lua table cannot key directly.  String keys would collide with real string
-- constants such as "nan": the string and the number would share one slot.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return lj.Proto
local function compileSrc(src)
	return compile(parse(lex(src, "<test>"), "<test>"))
end

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compileSrc(src)
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- Everything the program wrote to stdout, minus the trailing newline.
---@param src string
---@return string
local function out(src)
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src) })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

--- NaN survives neither comparison, but so does ±0.0; its reciprocal does not.
local function isNaN(value)
	return type(value) == "number"
		and not (value > 0 or value < 0)
		and not ((1 / value) > 0 or (1 / value) < 0)
end

local function isPositiveZero(value)
	return type(value) == "number" and not (value > 0 or value < 0) and (1 / value) > 0
end

local function isNegativeZero(value)
	return type(value) == "number" and not (value > 0 or value < 0) and (1 / value) < 0
end

test.it("a NaN constant and the string \"nan\" stay separate", function()
	local constants = compileSrc([[return "nan", 0/0]]).constants
	test.equal(#constants, 2)
	test.equal(constants[1], "nan")
	test.truthy(isNaN(constants[2]))
end)

test.it("a -0.0 constant and the string \"-0.0\" stay separate", function()
	local constants = compileSrc([[return "-0.0", -0.0]]).constants
	test.equal(#constants, 2)
	test.equal(constants[1], "-0.0")
	test.truthy(isNegativeZero(constants[2]))
end)

test.it("+0.0 and -0.0 intern as different constants", function()
	local constants = compileSrc([[return 0.0, -0.0]]).constants
	test.equal(#constants, 2)
	test.truthy(isPositiveZero(constants[1]))
	test.truthy(isNegativeZero(constants[2]))
end)

test.it("repeated NaN constants still intern once", function()
	local constants = compileSrc([[return 0/0, 0/0]]).constants
	test.equal(#constants, 1)
	test.truthy(isNaN(constants[1]))
end)

test.it("repeated -0.0 constants still intern once", function()
	local constants = compileSrc([[return -0.0, -0.0]]).constants
	test.equal(#constants, 1)
	test.truthy(isNegativeZero(constants[1]))
end)

test.it("a real string \"nan\" is not loaded as the NaN constant", function()
	test.equal(out([=[
		local a, b = "nan", 0/0
		print(a, type(a), type(b))
	]=]), "nan\tstring\tnumber")
end)

test.it("a real string \"-0.0\" is not loaded as the -0.0 constant", function()
	test.equal(out([=[
		local a, b = "-0.0", -0.0
		print(type(a), type(b), 1/b)
	]=]), "string\tnumber\t-inf")
end)

test.it("+0.0 and -0.0 keep their signs at runtime", function()
	test.equal(out([=[
		local a, b = 0.0, -0.0
		print(1/a, 1/b)
	]=]), "inf\t-inf")
end)

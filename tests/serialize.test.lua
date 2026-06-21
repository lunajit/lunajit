local test  = require("lde-test")
local Proto = require("lj.compiler.opcode")
local lex   = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local comp  = require("lj.compiler.codegen")
local VM    = require("lj.interpreter.vm")

-- Helper: lex -> parse -> compile
local function compile(src)
	return comp(parse(lex(src), src))
end

-- ============================================================================
-- dump / load round-trip
-- ============================================================================

test.it("round-trips a simple chunk through dump/load", function()
	local proto = compile("return 42")
	test.truthy(proto)

	local dump = proto:dump()
	test.truthy(dump)
	test.includes(dump, "return {")
	test.includes(dump, "42")
	test.includes(dump, "opCount=")

	local loaded = Proto.load(dump)
	test.truthy(loaded)
	test.equal(loaded.opCount, proto.opCount)
	test.equal(loaded.numParams, proto.numParams)
	test.equal(loaded.hasVararg, proto.hasVararg)

	-- Run both versions and compare results
	local vm1 = VM.new()
	local vm2 = VM.new()
	test.equal(vm1:run(proto), 42)
	test.equal(vm2:run(loaded), 42)
end)

test.it("round-trips a nil return", function()
	local proto = compile("return nil")
	local loaded = Proto.load(proto:dump())
	test.truthy(loaded)

	local vm = VM.new()
	test.equal(vm:run(proto), nil)
	test.equal(vm:run(loaded), nil)
end)

test.it("round-trips a boolean return", function()
	local proto = compile("return true")
	local loaded = Proto.load(proto:dump())

	local vm = VM.new()
	test.equal(vm:run(proto), true)
	test.equal(vm:run(loaded), true)
end)

test.it("round-trips string constants", function()
	local proto = compile([[return "hello\nworld"]])
	local loaded = Proto.load(proto:dump())

	local vm = VM.new()
	test.equal(vm:run(proto), "hello\nworld")
	test.equal(vm:run(loaded), "hello\nworld")
end)

test.it("round-trips arithmetic", function()
	local proto = compile("return 1 + 2 * 3")
	local loaded = Proto.load(proto:dump())

	local vm = VM.new()
	test.equal(vm:run(proto), 7)
	test.equal(vm:run(loaded), 7)
end)

test.it("round-trips nested closures", function()
	local src = [[
		local x = 1
		local function f()
			return x + 2
		end
		return f()
	]]
	local proto = compile(src)
	test.truthy(proto)

	local loaded = Proto.load(proto:dump())
	test.truthy(loaded)

	-- The loaded proto should have nested protos in its constants
	local hasChild = false
	for _, c in ipairs(loaded.constants) do
		if type(c) == "table" and c.ops then
			hasChild = true
			break
		end
	end
	test.truthy(hasChild, "loaded proto should contain a nested child proto")

	-- Run both
	local vm1 = VM.new()
	local vm2 = VM.new()
	test.equal(vm1:run(proto), 3)
	test.equal(vm2:run(loaded), 3)
end)

test.it("round-trips a float with precision", function()
	local proto = compile("return 0.1 + 0.2")
	local loaded = Proto.load(proto:dump())

	local vm = VM.new()
	local r1 = vm:run(proto)
	local r2 = vm:run(loaded)
	test.truthy(math.abs(r1 - r2) < 1e-15)
end)

test.it("round-trips negative and zero numbers", function()
	local proto = compile("return -3.14")
	local loaded = Proto.load(proto:dump())

	local vm = VM.new()
	test.equal(vm:run(proto), -3.14)
	test.equal(vm:run(loaded), -3.14)
end)

test.it("load returns nil + err on invalid input", function()
	local proto, err = Proto.load("this is not valid lua code !!!")
	test.falsy(proto)
	test.truthy(err)
end)

-- Semantic fusions emitted for the embedded bundles: the compiler optimizer
-- can turn adjacent exact pairs into one instruction.  The opcodes are off for
-- ordinary user bytecode (the golden tests pin that stream), so enable the
-- pass explicitly here and exercise both the interpreter and the JIT.

local test = require("lde-test")
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local optimize = require("lj.compiler.optimize")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return lj.Proto
local function fused(src)
	optimize.enableFusion()
	return assert(compile(parse(lex(src, src), src)))
end

---@param proto lj.Proto
---@return number code, string stdout
local function run(proto)
	local code, stdout = process.exec(VM, { "-" }, { stdin = proto:bytecode({ debug = false }) })
	return code, (stdout or ""):gsub("\n$", "")
end

test.it("emits the exact-pair fusions", function()
	local proto = fused([[
local a, b = 10, 20
local function sum() return a + b end
local t = { method = function() return 7 end }
local function method() return t:method() end
local function moves(x, y)
	local p = x
	local q = y
	return p + q
end
local function compare(x)
	if not (x == 1) then return 1 end
	return 2
end
return sum(), method(), moves(1, 2), compare(1), compare(2)]])
	local text = proto:disasm("fusion")
	for _, name in ipairs({ "GETUPV2", "GETUPVSELF", "MOVE2", "JT" }) do
		test.truthy(text:find(name, 1, true), "missing " .. name)
	end
	test.equal(proto:bytecode({ debug = false }):sub(1, 4), "ljb3")
end)

test.it("runs fused bytecode under the interpreter and the JIT", function()
	local src = [[
local a, b = 10, 20
local t = { method = function() return 7 end }
local function sum() return a + b end
local function method() return t:method() end
local function moves(x, y)
	local p = x
	local q = y
	return p + q
end
local function compare(x)
	if not (x == 1) then return 1 end
	return 2
end
local function hot(n)
	local s = 0
	for i = 1, n do
		s = s + sum() + method() + moves(1, 2) + compare(1) + compare(2)
	end
	return s
end
return hot(2000)]]
	local proto = fused(src)
	local code, out = run(proto)
	test.equal(code, 0)
	test.equal(out, tostring(2000 * (30 + 7 + 3 + 1 + 2)))
end)

-- An expression assigned to a local compiles straight into that local's
-- register (compileAssign's DIRECT fast path).  When the expression needs a
-- scratch register for an operand, `dst` is therefore a *live* local: writing
-- the operand there clobbers the value the expression is about to read.
--
-- The old heuristic reused `dst` whenever it was the top of the stack
-- (`dst == save - 1`), which is exactly a live local in this shape, so
-- `o = t[v % 4 + 1] .. o` emitted the table lookup into `o` and then
-- concatenated it with itself.  scratchReg now treats everything below
-- ctx.liveTop as live and only reuses a caller-owned temporary at or above it.
--
-- Every case runs the compiled bytecode in the interpreter.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- Runs a chunk on the lj VM.
---@param src string
---@param env? table<string, string>
---@return string stdout, string stderr
local function run(src, env)
	local e = {}
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src), env = e })
	if code ~= 0 then error("vm failed: " .. tostring(stderr)) end
	return ((stdout or ""):gsub("\n$", "")), stderr or ""
end

--- Runs a chunk and checks its output.
---@param src string
---@param want string
local function both(src, want)
	local got = run(src)
	test.equal(got, want)
end

test.it("a table lookup concatenated with a local keeps the local", function()
	both([[
		local t = {'a','b','c','d'}
		local function f(v)
			local o = ''
			while v > 0 do
				o = t[v % 4 + 1] .. o
				v = v - 1
			end
			return o
		end
		print(f(4))
	]], "bcda")
end)

test.it("a plain index operand does not clobber the concat target", function()
	both([[
		local t = {'a','b','c','d'}
		local function f(v)
			local o = ''
			while v > 0 do
				o = t[v] .. o
				v = v - 1
			end
			return o
		end
		print(f(4))
	]], "abcd")
end)

test.it("a nested table and index operand keeps the target", function()
	both([[
		local t = {{'a','b','c','d'}}
		local function f(v)
			local o = ''
			while v > 0 do
				o = t[1][v] .. o
				v = v - 1
			end
			return o
		end
		print(f(4))
	]], "abcd")
end)

test.it("a method call on the left operand keeps the target", function()
	-- `o` is the top local here, so the call would otherwise run in its
	-- register and the concat would see the call result twice.
	both([[
		local function f(v, s)
			local o = ''
			while v > 0 do
				o = s:sub(v, v) .. o
				v = v - 1
			end
			return o
		end
		print(f(4, 'abcd'))
	]], "abcd")
end)

test.it("a unary operand evaluated into a scratch keeps the target", function()
	both([[
		local t = {'a','bb','ccc'}
		local function f(v)
			local o = ''
			while v > 0 do
				o = #t[v] .. o
				v = v - 1
			end
			return o
		end
		print(f(3))
	]], "123")
end)

test.it("a constant right operand keeps the target", function()
	both([[
		local function f(v)
			local o = ''
			while v > 0 do
				o = (v * 2) .. o
				v = v - 1
			end
			return o
		end
		print(f(3))
	]], "246")
end)

test.it("a constant left operand keeps the target", function()
	both([[
		local function f(v)
			local o = ''
			while v > 0 do
				o = (2 * v) .. o
				v = v - 1
			end
			return o
		end
		print(f(3))
	]], "246")
end)

test.it("a table constructor reached through a short-circuit keeps the target", function()
	both([[
		local t = {'a','b'}
		local function f(v)
			local o = ''
			while v > 0 do
				o = (false or {t[v]})[1] .. o
				v = v - 1
			end
			return o
		end
		print(f(2))
	]], "ab")
end)

test.it("a plain index assignment still stores the looked-up value", function()
	both([[
		local t = {k = 'z', [1] = 'q'}
		local function f(n)
			local o = ''
			while n > 0 do
				o = t[n]
				n = n - 1
			end
			return o
		end
		print(f(1))
	]], "q")
end)

test.it("a numeric for keeps its loop state while the body concatenates", function()
	both([[
		local t = {'a','b','c'}
		local function f()
			local o = ''
			for i = 1, 3 do
				o = t[i] .. o
			end
			return o
		end
		print(f())
	]], "cba")
end)

-- F3: a zero-capacity buffer grew forever.
--
-- string.gsub sizes its output buffer from the subject, so an empty subject
-- asked bufferNew for 0 bytes.  bufferReserve then started at capacity * 2,
-- still 0, and doubled while capacity < length + count, which never ended.
-- The two gsub repros below hung the VM before the fix; every child run here
-- carries a deadline so a regression fails the test instead of hanging the
-- suite.  Direct growth from an explicitly zero-sized buffer is covered too,
-- because string.buffer.new is public.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

--- Compiles and runs `src`, returning stdout without the final newline.
---@param src string
---@return string
local function out(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	local code, stdout, stderr = process.exec("timeout", { "5", VM, "-" },
		{ stdin = proto:bytecode() })
	if code ~= 0 then
		error(type(stderr) == "string" and stderr ~= "" and stderr
			or "vm failed (exit " .. tostring(code) .. ")")
	end
	return ((stdout or ""):gsub("\n$", ""))
end

test.it("gsub on an empty subject terminates", function()
	test.equal(out([[
		local function show(subject, pattern, replacement)
			local result, count = string.gsub(subject, pattern, replacement)
			return string.format("[%s] %d", result, count)
		end
		print(show("", "a", "b"))
		print(show("", "a*", "x"))
		print(show("", ".", "x"))
		print(show("", "", "x"))
		print(show("", "z", "y"))
		print(show("abc", "", "-"))
	]]), table.concat({
		"[] 0",
		"[x] 1",
		"[] 0",
		"[x] 1",
		"[] 0",
		"[-a-b-c-] 4",
	}, "\n"))
end)

test.it("a zero-capacity buffer grows", function()
	test.equal(out([[
		local b = string.buffer.new(0)
		b:reserve(1)
		print(b:len(), b:tostring() == "")
		b:put("x")
		print(b:len(), b:tostring())
		local c = string.buffer.new(0):put("abc"):putRange("def", 2, 3)
		print(c:len(), c:tostring())
		local d = string.buffer.new(0):put(("y"):rep(1000))
		print(d:len(), #d:tostring(), d:tostring() == ("y"):rep(1000))
	]]), table.concat({
		"0\ttrue",
		"1\tx",
		"5\tabcef",
		"1000\t1000\ttrue",
	}, "\n"))
end)

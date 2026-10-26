-- User goto labels are scoped to the block that declares them.  A flat,
-- function-wide label namespace resolves a sibling block's goto against the
-- *last* definition of the name, so the first block falls into the second.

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

--- Everything the program wrote to stdout, minus the trailing newline.
---@param src string
---@return string
local function out(src)
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src) })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

test.it("the same forward label in sibling blocks resolves within its block", function()
	test.equal(out([=[
		local a = 0
		do goto x ::x:: a = a + 1 end
		do goto x ::x:: a = a + 10 end
		print(a)
	]=]), "11")
end)

test.it("a backward label survives a reuse of its name in a later block", function()
	test.equal(out([=[
		local a = 0
		do ::x:: a = a + 1 if a < 2 then goto x end end
		do ::x:: a = a + 10 end
		print(a)
	]=]), "12")
end)

test.it("a goto sees a label in an enclosing block", function()
	test.equal(out([=[
		local a = 0
		::top::
		a = a + 1
		do
			if a < 3 then goto top end
		end
		print(a)
	]=]), "3")
end)

test.it("a forward goto in a nested block resolves an enclosing label", function()
	test.equal(out([=[
		local a = 0
		do
			do goto done end
			a = a + 1
			::done::
		end
		print(a)
	]=]), "0")
end)

test.it("a label in a repeat body is local to that body", function()
	test.equal(out([=[
		local a = 0
		repeat
			::again::
			a = a + 1
			if a < 3 then goto again end
		until true
		do goto again2 ::again2:: a = a + 10 end
		print(a)
	]=]), "13")
end)

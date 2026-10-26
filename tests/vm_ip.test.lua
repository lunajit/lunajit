-- V12: a hot-loop region's traceback position belongs to the frame that is
-- running it.  The L_JMP region path used to write the base run() frame's
-- record (`ef.ip`) instead of the current frame's (`curEf->ip`).  When the
-- region ran inside an inline callee, the callee's frame reported no position
-- and the base frame reported a pc from the callee's code.
--
-- The program runs on the lj VM with the JIT on and a one-back-edge hot
-- threshold, so the error is thrown from machine code the region path started.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

local src = [=[
local function inner(n)
	local s = 0
	local i = 0
	while i < n do
		i = i + 1
		s = s + i
		if i == n then error("boom") end
	end
	return s
end
local function outer()
	return inner(1000)
end
outer()  -- the top-level call
]=]

--- The 1-based line of the first line containing `needle`.
---@param text string
---@param needle string
---@return integer
local function lineOf(text, needle)
	local n = 0
	for line in (text .. "\n"):gmatch("(.-)\n") do
		n = n + 1
		if line:find(needle, 1, true) then return n end
	end
	error("test source has no line containing " .. needle)
end

--- Compiles the program and returns the VM's stderr for the uncaught error.
---@return string
local function stderr()
	local proto = compile(parse(lex(src), src))
	if not proto then error("compilation produced no chunk") end
	local code, _, err = process.exec(VM, { "-" }, {
		stdin = proto:bytecode(),
		env = { LJ_JIT_HOT = "1" },
	})
	if code == 0 then error("expected the program to fail") end
	return err or ""
end

test.it("a region's traceback names the callee's line, not the base frame's", function()
	local err = stderr()
	-- The region path sets the current frame's ip to the loop back edge, whose
	-- source position is the error statement (the last marked statement before
	-- the jump).  The enclosing frames keep their own CALL sites.
	test.includes(err, "at -:" .. lineOf(src, 'error("boom")') .. ":")
	test.includes(err, "at -:" .. lineOf(src, "return inner(1000)") .. ":")
	test.includes(err, "at -:" .. lineOf(src, "-- the top-level call") .. ":")
	test.falsy(err:find("unknown position", 1, true),
		"the traceback lost a frame's ip:\n" .. err)
	test.equal(select(2, err:gsub("\n  at ", "")), 3)
end)

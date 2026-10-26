-- A hot-loop region may span a loop that contains other loops: the region
-- compiler must handle nested FPREP/FLOOP pairs, not just a leaf loop.  This
-- is what lets an outer loop (rounds, etc.) compile as one region instead of
-- each inner loop getting its own.  The compile needs the VM's jit.rt
-- helpers (GETTAB/SETTAB regions), so these run end-to-end on the lj VM.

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

---@param src string
---@return string  stdout minus the trailing newline
local function out(src)
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src) })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

test.it("an outer loop with nested loops compiles as one region", function()
	test.equal(out([=[
		local bc = loadbc([[
			for r = 1, 3 do
				local t = {}
				for i = 1, 100 do t[i] = i end
				for i = 1, 100 do local x = t[i] end
			end
		]])
		local proto = jit._decode(bc)
		local ops = proto.ops
		local hi = #ops - 1              -- the outer FLOOP precedes the chunk RET
		local lo = hi + ops[hi][3]       -- the FLOOP's back-edge target: the FPREP
		local ok, err = pcall(function()
			local code = jit._compileProto(proto, { lo = lo, hi = hi })
			return #code > 0
		end)
		if ok then print("OK") else print("FAILED: " .. tostring(err)) end
	]=]), "OK")
end)

test.it("a leaf loop still compiles as a region", function()
	test.equal(out([=[
		local bc = loadbc([[
			local s = 0
			for i = 1, 100 do s = s + i end
			return s
		]])
		local proto = jit._decode(bc)
		local ops = proto.ops
		local hi = #ops - 1
		local lo = hi + ops[hi][3]
		local ok, err = pcall(function()
			local code = jit._compileProto(proto, { lo = lo, hi = hi })
			return #code > 0
		end)
		if ok then print("OK") else print("FAILED: " .. tostring(err)) end
	]=]), "OK")
end)

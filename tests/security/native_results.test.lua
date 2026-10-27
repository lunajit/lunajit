-- P0-11 / P0-16 and xpcall/assert result semantics.
--
-- A native used to be limited to 64 results (NRET) regardless of the frame at
-- the call site: unpack(t,1,100) returned 64, pcall(r) with r returning 100
-- returned 65, string.byte(s,1,-1) stopped at 64.  The generic call path also
-- copied those results into the caller's slots before checking the frame
-- bound, so a native call at the top of a frame wrote past stack[STACK].
--
-- NRET is now the frame size and a native's physical result capacity is passed
-- with each dispatch (nativeRetCap).  Variable-result natives fill what fits
-- and raise "too many results" instead of truncating or overflowing.  The
-- cases below pin exact counts well past 64, the clean error near the frame
-- top, and the LuaJIT result shapes of xpcall (all function results on success,
-- exactly one handler result on error) and assert (all arguments).
--
-- Both engines run every case; the interpreter and the JIT share the natives
-- and the generic call path but not the call site, so both are exercised.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

local function bytecode(src)
	local proto = compile(parse(lex(src, "<native-results>"), "<native-results>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

local function run(src, env)
	local e = {}
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec("timeout", { "30", VM, "-" }, {
		stdin = bytecode(src),
		env = e,
	})
	return code or -1, ((stdout or ""):gsub("\n$", "")), stderr or ""
end

local function both(src, want)
	local code, out, err = run(src, { LJ_NOJIT = "1" })
	test.equal(code, 0, "interpreter died (exit " .. code .. "):\n" .. err)
	test.equal(out, want, "interpreter output; stderr:\n" .. err)
	code, out, err = run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
	test.equal(code, 0, "JIT died (exit " .. code .. "):\n" .. err)
	test.equal(out, want, "JIT output; stderr:\n" .. err)
end

-- ============================================================================
-- Exact result counts past the old 64-value cap
-- ============================================================================

test.it("unpack fills the frame and pcall carries every result", function()
	both([[
		local t = {}
		for i = 1, 250 do t[i] = i end
		local function r() return unpack(t, 1, 100) end
		print(select('#', r()))
		print(select('#', pcall(r)))
		print(select('#', unpack(t, 1, 100)))
		-- 200 still fits a low result register in the outer call.
		local function wide() return unpack(t, 1, 200) end
		print(select('#', wide()))
	]], "100\n101\n100\n200")
end)

test.it("string.byte returns the whole requested range", function()
	both([[
		local s = string.rep("A", 100)
		print(select('#', string.byte(s, 1, -1)))
		print(select('#', string.byte(s, 1, 100)))
		print(string.byte("abc", 1, -1))
	]], "100\n100\n97\t98\t99")
end)

test.it("unpack arguments still reach a vararg callee", function()
	both([[
		local t = {}
		for i = 1, 120 do t[i] = i end
		local function count(...) return select('#', ...) end
		local function sum(...) local s = 0
			for i = 1, select('#', ...) do s = s + select(i, ...) end
			return s end
		print(count(unpack(t, 1, 100)), sum(unpack(t, 1, 100)))
	]], "100\t5050")
end)

-- ============================================================================
-- P0-16: the destination bound is checked before the native runs
-- ============================================================================

test.it("a native near the frame top fails cleanly instead of overflowing", function()
	-- 244 locals put the call's result register at R[246]; the frame has ten
	-- slots left.  Ten results fit, twenty cannot: the old generic path copied
	-- all twenty and wrote past the frame.
	local locals = {}
	for i = 1, 244 do locals[i] = "local v" .. i .. " = " .. i end
	local src = "local t = {}\nfor i = 1, 20 do t[i] = i end\nlocal function f(n)\n"
		.. table.concat(locals, "\n")
		.. "\nif n == 10 then return unpack(t, 1, 10) end\nreturn unpack(t, 1, 20)\nend\n"
		.. "local ok, a = pcall(f, 10)\nprint(ok, a)\n"
		.. "local ok2, err = pcall(f, 20)\nprint(ok2, err)\n"
	both(src, "true\t1\nfalse\ttoo many results")
end)

-- ============================================================================
-- xpcall and assert result semantics
-- ============================================================================

test.it("xpcall returns every function result on success", function()
	both([[
		local function three() return 1, 2, 3 end
		print(select('#', xpcall(three, error)))
		print(xpcall(three, error))
		local ok, a, b, c = xpcall(three, error)
		print(ok, a, b, c)
	]], "4\ntrue\t1\t2\t3\ntrue\t1\t2\t3")
end)

test.it("xpcall returns exactly one handler result on error", function()
	both([[
		local function boom() error("x") end
		local function handler(e) return "handled", "second", "third" end
		print(select('#', xpcall(boom, handler)))
		print(xpcall(boom, handler))
	]], "2\nfalse\thandled")
end)

test.it("assert returns every argument and keeps a number message", function()
	both([[
		print(select('#', assert(1, 2, 3)))
		print(assert(1, 2, 3))
		print(pcall(assert, false, 42))
		print(pcall(assert, false))
	]], "3\n1\t2\t3\nfalse\t42\nfalse\tassertion failed!")
end)

test.it("xpcall and assert still use the pinned error values", function()
	both([[
		local ok, e = xpcall(function() error({ code = 7 }) end, function(v) return v end)
		print(ok, type(e), e.code)
		print(pcall(assert, false, "nope"))
	]], "false\ttable\t7\nfalse\tnope")
end)

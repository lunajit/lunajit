-- The native fast paths the interpreter work added: the intern table's inline
-- string comparison, table.concat in C, type()'s start-up-cached names, and the
-- ffi argument marshaller's scalar fast paths.
--
-- Every guard test asserts the slow path still raises the original message: a
-- fast path that silently accepts the wrong value is worse than the call it
-- saved, so the rejections are part of the contract, not an optimisation
-- detail.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string
local function out(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Runs `expr` through print() so multiple results are visible.
---@param expr string
---@param prelude? string
local function p(expr, prelude)
	return out((prelude or "") .. " print(" .. expr .. ")")
end

-- ============================================================================
-- Intern table: the inlined comparison
-- ============================================================================

test.it("interned strings compare correctly at every short length", function()
	-- Lengths 1..40 cover the inline paths (8- and 4-byte loads, the byte tail)
	-- and the memcmp fallback above 16 bytes, with two strings that differ only
	-- in the last byte: a comparison that read past `len` or stopped early
	-- would either merge them or split an equal pair.
	test.equal(out([[
		local base = "0123456789abcdefghijklmnopqrstuvwxyzABCDEF"
		local bad = 0
		for n = 1, #base do
			local left = base:sub(1, n)
			local other = base:sub(1, n - 1) .. string.char(string.byte(base, n) + 1)
			if #left ~= #other then bad = bad + 1 end
			if left == other then bad = bad + 1 end
			if base:sub(1, n) ~= left then bad = bad + 1 end
		end
		print(bad)
	]]), "0")
end)

test.it("equal strings built by different paths are the same interned value", function()
	test.equal(out([[
		local a = "item" .. 42
		local b = ("item42" .. ""):sub(1)
		local c = table.concat({"item", "42"})
		print(a == b, b == c, rawequal(a, b), rawequal(a, c))
	]]), "true\ttrue\ttrue\ttrue")
end)

test.it("strings of the empty and single-byte shapes stay distinct", function()
	test.equal(out([[
		print("" == ("" .. ""), "" == "0", "0" == "a",
			("a"):sub(1, 0) == "", #(""):sub(1, 0))
	]]), "true\tfalse\tfalse\ttrue\t0")
end)

-- ============================================================================
-- table.concat (native)
-- ============================================================================

test.it("table.concat reads raw and renders like rawtostring", function()
	test.equal(out([[
		local t = setmetatable({ "a", 2, true, nil, "e" }, { __index = function() return "NO" end })
		print(table.concat(t, "-"))
		print(table.concat({ 1, nil, 3 }, ",", 1, 3))
		print(table.concat({ "x", "y", "z" }, ",", 2))
		print(table.concat({ "x", "y" }, ",", -2, 1) == "")
		print(table.concat({ "x" }, 5))
		print(table.concat({}))
		print(#table.concat({ 1, 2, 3 }, ",", 2.9, 3.9))
	]]), "a-2-true-nil-e\n1,nil,3\ny,z\ntrue\nx\n\n3")
end)

test.it("table.concat coerces indices and separators like the Lua version", function()
	test.equal(out([[
		print(table.concat({ "a", "b", "c" }, ",", "2", "3"))
		print(table.concat({ "a", "b", "c" }, nil, 2, 3))
		print(table.concat({ "a" }, true))
		print(table.concat({ "a", "b" }, "", 1, 2))
		print(table.concat({ "a", "b" }, 2.5))
	]]), "b,c\nbc\na\nab\na2.5b")
end)

test.it("table.concat keeps the interpreter's out-of-range index behaviour", function()
	-- A NaN bound still runs one iteration (interp.c's FPREP does not skip on a
	-- false comparison) and the separator is emitted because NaN ~= NaN; an
	-- infinity bound is coerced the same way.  A reversed range is empty, and a
	-- negative one wraps into the unsigned 32-bit range, so -5..-1 walks five
	-- nil reads rather than counting down.
	test.equal(out([[
		print(("[" .. table.concat({1}, ",", 0/0) .. "]"))
		print(("[" .. table.concat({1}, ",", 1/0) .. "]"))
		print(("[" .. table.concat({1, 2}, ",", 1, 0) .. "]"))
		print(("[" .. table.concat({1, 2}, ",", -5, -1) .. "]"))
	]]), "[,nil]\n[,nil]\n[]\n[nil,nil,nil,nil,nil]")
end)

test.it("table.concat rejects the same arguments with the same messages", function()
	test.equal(p("select(2, pcall(table.concat, 5))"), "table.concat expects a table")
	test.equal(p("select(2, pcall(table.concat, 's'))"), "table.concat expects a table")
	test.equal(p("select(2, pcall(table.concat, {}, ',', 'x'))"), "table.concat index expects a number")
	test.equal(p("select(2, pcall(table.concat, {}, ',', 1, 'x'))"), "table.concat index expects a number")
	test.equal(p("select(2, pcall(table.concat, {}, ',', {}))"), "table.concat index expects a number")
end)

test.it("table.concat keeps large joins exact and interned", function()
	test.equal(out([[
		local parts = {}
		for i = 1, 5000 do parts[i] = "item" .. i end
		local joined = table.concat(parts, ",")
		local total, count = 0, 0
		for word in string.gmatch(joined, "[^,]+") do total = total + #word; count = count + 1 end
		print(#joined, count, count == #parts, joined == table.concat(parts, ","))
	]]), "43892\t5000\ttrue\ttrue")
end)

-- ============================================================================
-- type(): cached names must survive allocation churn
-- ============================================================================

test.it("type names stay valid across collections", function()
	-- The names are interned once at start-up and rooted; the intern table is
	-- weak, so an unrooted cache would let the sweep free the very strings
	-- type() returns.  The churn below forces collections after they exist.
	test.equal(out([[
		local names = { type(nil), type(1), type(true), type("s"), type({}), type(print) }
		local junk = {}
		for i = 1, 200000 do
			junk[i] = "churn" .. i
			if i % 4 == 0 then junk[i] = nil end
		end
		junk = nil
		local again = { type(nil), type(1), type(true), type("s"), type({}), type(print) }
		print(table.concat(names, ","), table.concat(again, ","),
			names[1] == again[1] and names[2] == again[2] and names[3] == again[3]
			and names[4] == again[4] and names[5] == again[5] and names[6] == again[6])
	]]), "nil,number,boolean,string,table,function\tnil,number,boolean,string,table,function\ttrue")
end)

test.it("type names every value kind", function()
	-- The same kind -> name selection ljTypeName exposes for CALLG1: every Value
	-- shape the VM can hold, including the three object kinds that need their
	-- own name (string, table) or share one (cdata and ctype), and the three
	-- object kinds that are all "function" (closure, native, foreign function).
	test.equal(out([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", { strlen = ffi.fn({ ffi.str }, ffi.u64) })
		local function closure() end
		local names = {
			type(nil),                 -- nil
			type(true), type(false),   -- boolean, both Values
			type(0), type(-0.0), type(0/0), type(1/0), type(1.5),  -- number
			type(""), type("nil"), type(string.rep("x", 40)),        -- string
			type({}), type(setmetatable({}, {})),                    -- table
			type(closure), type(print), type(libc.strlen),           -- function
			type(ffi.i32(3)),          -- cdata
			type(ffi.ptr), type(ffi.u32),  -- ctype
		}
		print(table.concat(names, ","))
	]]), "nil,boolean,boolean,number,number,number,number,number,"
		.. "string,string,string,table,table,function,function,function,cdata,cdata,cdata")
end)

test.it("type keeps its argument rules", function()
	test.equal(out([[
		-- No argument reads nil, extra arguments are ignored, and only the first
		-- one decides the name: the native's ARG(0) contract.
		print(type(), type(1, 2, 3), type(nil, "x"), select("#", type(1)))
		-- Rebinding the global must be observed: a fast path may only answer for
		-- the native itself, never for whatever the global points at now.  The
		-- shadow is read into a local and printed after `type` is restored,
		-- because the io module itself calls the global type().
		local native = type
		type = function() return "shadowed" end
		local shadowed = type(1)
		type = native
		print(native(1), shadowed, type({}))
	]]), "nil\tnumber\tnil\t1\nnumber\tshadowed\ttable")
end)

-- ============================================================================
-- ffi argument marshalling: fast paths and their guards
-- ============================================================================

test.it("ffi marshals scalars through the fast paths", function()
	test.equal(out([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", {
			strlen = ffi.fn({ ffi.str }, ffi.u64),
			memset = ffi.fn({ ffi.ptr, ffi.i32, ffi.u64 }, ffi.ptr),
			fabs = ffi.fn({ ffi.f64 }, ffi.f64),
		})
		-- string -> pointer, nil -> NULL, a number pointer, a cdata pointer
		print(libc.strlen("hello"))
		print(libc.memset(nil, 0, 0) == nil)
		print(libc.memset(0, 0, 0) == nil)
		print(libc.memset(ffi.cast(ffi.ptr, 0), 0, 0) == nil)
		-- the coercion fallback: numeric strings reach toInt/toNum
		print(libc.memset(0, "65", 0) == nil)
		print(libc.fabs(2.5), libc.fabs("2.5"))
	]]), "5\ntrue\ntrue\ntrue\ntrue\n2.5\t2.5")
end)

test.it("ffi marshalling keeps its type guards", function()
	test.equal(out([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", {
			strlen = ffi.fn({ ffi.str }, ffi.u64),
			memset = ffi.fn({ ffi.ptr, ffi.i32, ffi.u64 }, ffi.ptr),
			fabs = ffi.fn({ ffi.f64 }, ffi.f64),
		})
		print(pcall(libc.strlen, {}))
		print(pcall(libc.memset, {}, 0, 0))
		print(pcall(libc.memset, nil, {}, 0))
		print(pcall(libc.fabs, {}))
		print(pcall(libc.strlen))
	]]), "false\tffi: a string argument expected\nfalse\tffi: a pointer must be a string, cdata, number or nil\n"
		.. "false\tffi: a number argument expected\nfalse\tffi: a number argument expected\n"
		.. "false\tffi: wrong number of arguments")
end)

-- ============================================================================
-- string scans and byte/sub conversions
-- ============================================================================

test.it("string.sub and string.byte coerce numeric-string arguments", function()
	test.equal(out([[
		print(string.byte("abc", "2"), string.sub("abcdef", "2", "3"),
			string.sub("abcdef", nil, nil), string.byte("abc"))
		print(select(2, pcall(string.sub, "a", {})))
		print(select(2, pcall(string.byte, "a", {})))
	]]), "98\tbc\tabcdef\t97\nstring.sub expects a number\nstring.byte expects a number")
end)

test.it("gmatch's single-range scanner keeps its match sequence", function()
	test.equal(out([[
		local parts = {}
		for w in string.gmatch("a,bb,,ccc", "[^,]+") do parts[#parts + 1] = w .. #w end
		print(table.concat(parts, "|"))
		local stars = {}
		for w in string.gmatch("x1y22z", "%d*") do stars[#stars + 1] = "[" .. w .. "]" end
		print(table.concat(stars))
	]]), "a1|bb2|ccc3\n[][1][][22][][]")
end)

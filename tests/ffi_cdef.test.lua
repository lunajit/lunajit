-- The ffi.compat C declaration front-end: typedefs, structs, unions, enums,
-- fixed arrays, pointers, function declarations, layout, construction and
-- lazy library binding.
--
-- The front-end is deliberately scoped: unsupported constructs must fail with
-- a located error rather than produce a wrong layout.  When LJ_FFI_COMPAT is
-- enabled the LuaJIT spellings are installed on `ffi` too; `ffi.cdef` is a
-- capability, not a lj-vs-LuaJIT runtime marker (use `type(lj) == "table"`).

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

--- Runs `expr` through print() so multiple results are visible.  A multi-line
--- body is already a chunk; it runs as-is.
---@param expr string
---@param prelude? string
---@return string
local function p(expr, prelude)
	if expr:find("\n", 1, true) then return out((prelude or "") .. expr) end
	return out((prelude or "") .. " print(" .. expr .. ")")
end

-- The front-end is optional (LJ_FFI_COMPAT=0): skip this whole file rather
-- than failing its cases on a build that deliberately omits it.
local okCompat, compatFlag = pcall(out, "local ffi = require('ffi') print(ffi._compat_enabled)")
local compatEnabled = okCompat and compatFlag == "true"
local it = test.skipIf(not compatEnabled)

-- The declarations most cases share.  P is 16/8, S is 24/8 (i at 4, p at 8),
-- U is 8/8, I4 is 16/4.
local BASE = [=[
local ffi = require('ffi')
local compat = ffi.compat
compat.cdef[[
typedef struct { int x; double y; } P;
struct S { char c; int i; P p; };
typedef union { int i; double d; } U;
typedef int I4[4];
typedef struct S *Sptr;
typedef int (*binop)(int, int);
typedef int fn_t(int);
enum E { E_A = 3, E_B, E_C = E_B << 2 };
int abs(int);
size_t strlen(const char *s);
]]
]=]

-- ============================================================================
-- Installation and feature detection
-- ============================================================================

it("ffi.compat is installed and the LuaJIT names are aliases", function()
	test.equal(p("type(ffi.compat), type(ffi.compat.cdef), type(ffi.cdef), type(ffi.new)",
		"local ffi = require('ffi') "), "table\tfunction\tfunction\tfunction")
	test.equal(p("type(ffi.compat.new), type(ffi.compat.typeof), type(ffi.compat.C)",
		"local ffi = require('ffi') "), "function\tfunction\ttable")
end)

-- ============================================================================
-- Declarations, layout and canonical types
-- ============================================================================

it("typedefs, structs, unions and fixed arrays lay out like C", function()
	test.equal(out(BASE .. [[
		print(compat.sizeof('P'), compat.alignof('P'), compat.offsetof('P', 'y'))
		print(compat.sizeof('struct S'), compat.offsetof('struct S', 'i'),
			compat.offsetof('struct S', 'p'))
		print(compat.sizeof('U'), compat.alignof('U'), compat.offsetof('U', 'd'))
		print(compat.sizeof('I4'), compat.alignof('I4'))
		print(compat.sizeof('Sptr'), compat.sizeof('binop'))
	]]), "16\t8\t8\n24\t4\t8\n8\t8\t0\n16\t4\n8\t8")
end)

it("multiple declarations, comments and integer specifiers parse", function()
	test.equal(p([=[
		compat.cdef[[
			/* block comment */
			typedef unsigned short ushort_t;   // line comment
			typedef signed long long sll_t;
			typedef struct Node2 { int v; } *NodePtr;
			int m_a, *m_b, m_c[3];
		]]
		print(compat.sizeof('ushort_t'), compat.sizeof('sll_t'),
			compat.sizeof('NodePtr'), compat.typeof('NodePtr') == compat.typeof('struct Node2 *'))
	]=], "local ffi = require('ffi') local compat = ffi.compat\n"),
		"2\t8\t8\ttrue")
end)

it("typeof returns canonical ctypes for names, typedefs and declarations", function()
	test.equal(out(BASE .. [[
		print(compat.typeof('int') == ffi.i32, compat.typeof('unsigned int') == ffi.u32,
			compat.typeof('long') == ffi.i64, compat.typeof('size_t') == ffi.u64)
		print(compat.typeof('P') == compat.typeof('P'),
			compat.typeof('I4') == compat.typeof('int[4]'),
			compat.typeof('Sptr') == compat.typeof('struct S *'),
			compat.typeof('binop') == compat.typeof('int(*)(int,int)'))
		print(compat.typeof('enum E') == ffi.i32, type(compat.typeof('P')),
			tostring(compat.typeof('P')):sub(1, 6))
	]]), "true\ttrue\ttrue\ttrue\ntrue\ttrue\ttrue\ttrue\ntrue\tcdata\tctype<")
end)

it("sizeof/alignof support arrays, pointers and function types", function()
	test.equal(out(BASE .. [[
		print(compat.sizeof('void'), compat.sizeof('fn_t'), compat.sizeof('binop'))
		print(compat.sizeof('int'), compat.sizeof('char'), compat.sizeof('double'))
		print(compat.alignof('struct S'), compat.alignof('I4'), compat.alignof('U'))
	]]), "nil\tnil\t8\n4\t1\t8\n8\t4\t8")
end)

-- ============================================================================
-- Construction, casts and identity
-- ============================================================================

it("new constructs scalars, structs, unions, arrays and byte strings", function()
	test.equal(out(BASE .. [[
		local P = compat.typeof('P')
		local p = compat.new(P, { x = 3, y = 2.5 })
		print(p.x, p.y, compat.istype(P, p), compat.istype('P', p))
		print(compat.typeof(p) == P)
		local q = compat.new('P')
		print(q.x, q.y)

		local a = compat.new('I4', { 10, 20, 30, 40 })
		print(a[0], a[3], compat.sizeof(a), compat.istype('I4', a),
			compat.typeof(a) == compat.typeof('I4'))
		a[1] = 99
		print(a[1])

		local s = compat.new('char[6]', 'hi')
		print(ffi.string(s), compat.sizeof(s), s[0], s[2])

		local c = compat.new('struct S')
		c.c = 65
		c.i = 7
		c.p.x = 4
		print(c.c, c.i, c.p.x, c.p.y)

		local u = compat.new('U', { d = 2.5 })
		print(u.d, compat.sizeof(u), compat.offsetof('U', 'i'))
		print(compat.new('int', 42), compat.new('int'))
	]]), "3\t2.5\ttrue\ttrue\ntrue\n0\t0\n10\t40\t16\ttrue\ttrue\n99\nhi\t6\t104\t0\n"
		.. "65\t7\t4\t0\n2.5\t8\t0\n42\t0")
end)

it("cast converts scalars, pointers and aggregate values", function()
	test.equal(out(BASE .. [[
		print(compat.cast('int', 3.9), compat.cast('unsigned char', 258))
		local c = compat.new('struct S')
		c.i = 7
		local pp = compat.cast('Sptr', c)
		print(pp.i, compat.istype('Sptr', pp))
		local cs = compat.cast('const char *', 'hello')
		print(type(cs), ffi.string(cs), compat.istype('char *', cs))
	]]), "3\t2\n7\ttrue\ncdata\thello\ttrue")
end)

-- ============================================================================
-- Lazy binding through ffi.compat.load / ffi.compat.C
-- ============================================================================

it("declared functions bind lazily through ffi.compat.C and load", function()
	test.equal(out(BASE .. [[
		local C = ffi.compat.C
		print(type(C.strlen), C.strlen('hello'))
		local abs = ffi.compat.load('c').abs
		print(abs(-5))
		print(C.strlen == C.strlen, C.E_A, C.E_B, C.E_C)
	]]), "function\t5\n5\ntrue\t3\t4\t16")
end)

it("missing, undeclared and data symbols fail clearly", function()
	test.equal(out([=[
		local ffi = require('ffi')
		local compat = ffi.compat
		compat.cdef[[
			int definitely_missing_symbol_xyz(int);
			extern int compat_errno_xyz;
		]]
		local ok1, e1 = pcall(function() return compat.C.definitely_missing_symbol_xyz end)
		local ok2, e2 = pcall(function() return compat.C.compat_errno_xyz end)
		local ok3, e3 = pcall(function() return compat.C.not_declared_xyz end)
		print(ok1, e1:find('not found', 1, true) ~= nil)
		print(ok2, e2:find('data symbol', 1, true) ~= nil)
		print(ok3, e3:find('not declared', 1, true) ~= nil)
	]=]), "false\ttrue\nfalse\ttrue\nfalse\ttrue")
end)

-- ============================================================================
-- Re-declaration rules
-- ============================================================================

it("identical redefinitions are idempotent and conflicts are located", function()
	test.equal(out([=[
		local ffi = require('ffi')
		local compat = ffi.compat
		compat.cdef[[ typedef int MyInt; int idfn(int); ]]
		compat.cdef[[ typedef int MyInt; ]]       -- identical redefinition
		compat.cdef[[ int idfn(int x); ]]          -- same signature
		print(compat.sizeof('MyInt'))
		local ok, err = pcall(compat.cdef, 'typedef long MyInt;')
		print(ok, err:find('conflicting redefinition', 1, true) ~= nil,
			err:find('line', 1, true) ~= nil)
		local ok2, err2 = pcall(compat.cdef, 'double idfn(int);')
		print(ok2, err2:find('conflicting declaration', 1, true) ~= nil,
			err2:find('line', 1, true) ~= nil)
	]=]), "4\nfalse\ttrue\ttrue\nfalse\ttrue\ttrue")
end)

-- ============================================================================
-- Rejected constructs: a located error, never a silent layout
-- ============================================================================

it("bitfields, VLA, attributes and other unsupported syntax fail clearly", function()
	test.equal(out([[
		local ffi = require('ffi')
		local compat = ffi.compat
		local function bad(f, needle)
			local ok, err = pcall(f)
			if ok then return 'NOERROR' end
			return tostring(err:find(needle, 1, true) ~= nil) .. ':' ..
				tostring(err:find('line', 1, true) ~= nil)
		end
		print(bad(function() compat.cdef('struct B { int x : 3; };') end, 'bitfield'))
		print(bad(function() compat.cdef('typedef int V[?];') end, 'variable-length array'))
		print(bad(function() compat.typeof('int[?]') end, 'variable-length array'))
		print(bad(function() compat.cdef('struct __attribute__((packed)) X { int a; };') end, 'attribute'))
		print(bad(function() compat.cdef('int f(int, ...);') end, 'variadic'))
		print(bad(function() compat.cdef('struct R { struct R *next; };') end, 'recursive'))
		print(bad(function() compat.cdef('struct Q { struct Missing m; };') end, 'incomplete'))
		print(bad(function() compat.cdef('long double ld;') end, 'long double'))
		print(bad(function() compat.cdef('typedef int A[];') end, 'unsized array'))
		print(bad(function() compat.cdef('#define X 1') end, 'preprocessor'))
		print(bad(function() compat.cdef('struct Anon { struct { int x; }; };') end, 'anonymous'))
	]]), "true:true\ntrue:true\ntrue:true\ntrue:true\ntrue:true\ntrue:true\n"
		.. "true:true\ntrue:true\ntrue:true\ntrue:true\ntrue:true")
end)

it("forward declarations parse; using an opaque pointer is an explicit error", function()
	test.equal(out([[
		local ffi = require('ffi')
		local compat = ffi.compat
		print(pcall(compat.cdef, 'struct Fwd;'))
		local ok, err = pcall(compat.cdef, 'struct O { struct Fwd *p; };')
		print(ok, err:find('incomplete', 1, true) ~= nil, err:find('line', 1, true) ~= nil)
		local ok2, err2 = pcall(compat.typeof, 'struct Fwd *')
		print(ok2, err2:find('incomplete', 1, true) ~= nil)
	]]), "true\nfalse\ttrue\ttrue\nfalse\ttrue")
end)

-- ============================================================================
-- offsetof error paths
-- ============================================================================

it("offsetof rejects unknown fields and non-aggregate types", function()
	test.equal(out(BASE .. [[
		local ok, err = pcall(compat.offsetof, 'P', 'nope')
		print(ok, err:find("has no field", 1, true) ~= nil)
		local ok2, err2 = pcall(compat.offsetof, 'int', 'x')
		print(ok2, err2:find("struct or union", 1, true) ~= nil)
	]]), "false\ttrue\nfalse\ttrue")
end)

-- FFI callbacks (PLAN.md §FFI): ffi.callback turns a Lua function into a C
-- function pointer from a fixed pool of trampolines, and ffi.freecallback
-- returns the slot.  A callback may run while the interpreter is inside an FFI
-- call, nested C -> Lua -> C to any depth; a Lua error is caught by the
-- trampoline and rethrown by the enclosing ffiCall, never longjmping across
-- foreign C frames.
--
-- Callbacks are the VM's bound-function objects: they are callable from Lua
-- like any FFI function, and pass anywhere a function pointer is expected.

local test = require("lde-test")
local vm   = require("tests.support.vm")

local out = vm.out

local vmArch = (function()
	local ok, value = pcall(vm.p, "ffi.arch", "local ffi = require('ffi')")
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local nativeOnly = test.skipIf(vmArch == "wasm32")

--- FNV-1a over the source, so an edited library gets a new file.
---@param s string
---@return string
local function hash(s)
	local h = 2166136261
	for i = 1, #s do
		h = ((h ~ (s:byte(i))) * 16777619) % 4294967296
	end
	return string.format("%08x", h)
end

--- Compiles `src` as a shared library and returns its path.
---@param name string
---@param src string
---@return string
local function sharedLib(name, src)
	local dir = "target/ffi_tests"
	os.execute("mkdir -p " .. dir)
	local base = dir .. "/" .. name .. "_" .. hash(src)
	local path, cpath = base .. ".so", base .. ".c"
	local have = io.open(path, "rb")
	if have then have:close() return path end
	local f = assert(io.open(cpath, "wb"))
	f:write(src)
	f:close()
	local cmd = string.format("clang -shared -fPIC -O1 -o '%s' '%s' 2>'%s.err'", path, cpath, base)
	if not os.execute(cmd) then
		local e = io.open(base .. ".err", "rb")
		local msg = e and e:read("*a") or ""
		if e then e:close() end
		error("failed to build the test C library:\n" .. msg)
	end
	return path
end

local CBSRC = [[
int call_int(int (*f)(int, int), int a, int b) { return f(a, b); }
double call_double(double (*f)(double, double), double a, double b) { return f(a, b); }
void call_void(void (*f)(int), int x) { f(x); }
int nest(int (*f)(int), int x) { return f(x); }
]]

--- Prelude binding the helper library.
---@param lib string
---@return string
local function bind(lib)
	return "local ffi = require('ffi') local lib = ffi.lib('" .. lib .. [[', {
		call_int = ffi.fn({ ffi.ptr(ffi.fn({ ffi.i32, ffi.i32 }, ffi.i32)), ffi.i32, ffi.i32 }, ffi.i32),
		call_double = ffi.fn({ ffi.ptr(ffi.fn({ ffi.f64, ffi.f64 }, ffi.f64)), ffi.f64, ffi.f64 }, ffi.f64),
		call_void = ffi.fn({ ffi.ptr(ffi.fn({ ffi.i32 }, ffi.void)), ffi.i32 }, ffi.void),
		nest = ffi.fn({ ffi.ptr(ffi.fn({ ffi.i32 }, ffi.i32)), ffi.i32 }, ffi.i32),
	}) ]]
end

local LIBC_QSORT = [[
local libc = ffi.lib('c', {
	qsort = ffi.fn({ ffi.ptr, ffi.u64, ffi.u64, ffi.ptr(ffi.fn({ ffi.ptr, ffi.ptr }, ffi.i32)) }, ffi.void),
})
]]

-- ============================================================================
-- Return and argument classes
-- ============================================================================

nativeOnly("int and double returning callbacks are callable through C and from Lua", function()
	local LIB = sharedLib("callback", CBSRC)
	test.equal(out(bind(LIB) .. [[
		local add = ffi.callback(ffi.fn({ ffi.i32, ffi.i32 }, ffi.i32), function(a, b) return a + b end)
		print(lib.call_int(add, 20, 22), add(3, 4))
		print(type(add), ffi.istype(ffi.fn({ ffi.i32, ffi.i32 }, ffi.i32), add))
		local div = ffi.callback(ffi.fn({ ffi.f64, ffi.f64 }, ffi.f64), function(a, b) return a / b end)
		print(lib.call_double(div, 7.5, 2.5), div(9, 2))
		local got
		local vcb = ffi.callback(ffi.fn({ ffi.i32 }, ffi.void), function(x) got = x end)
		lib.call_void(vcb, 12)
		print(got)
		-- A float argument rides in the low half of its double register.
		local fcb = ffi.callback(ffi.fn({ ffi.f32 }, ffi.f64), function(x) return x * 2 end)
		print(fcb(1.5))
	]]), "42\t7\ncdata\ttrue\n3\t4.5\n12\n3")
end)

nativeOnly("qsort uses a Lua comparator", function()
	local LIB = sharedLib("callback", CBSRC)
	test.equal(out(bind(LIB) .. LIBC_QSORT .. [[
		local A = ffi.array(ffi.i32, 6)
		local a = A({ 5, 3, 9, 1, 7, 2 })
		local calls = 0
		local cmp = ffi.callback(ffi.fn({ ffi.ptr, ffi.ptr }, ffi.i32), function(pa, pb)
			calls = calls + 1
			local ia = ffi.cast(ffi.ptr(ffi.i32), pa)
			local ib = ffi.cast(ffi.ptr(ffi.i32), pb)
			return ia[0] - ib[0]
		end)
		libc.qsort(a, 6, ffi.sizeof(ffi.i32), cmp)
		local t = {}
		for i = 0, 5 do t[i + 1] = a[i] end
		print(table.concat(t, ' '), calls > 0)
	]]), "1 2 3 5 7 9\ttrue")
end)

test.it("a callback takes six integer and eight float arguments", function()
	test.equal(out([[
		local ffi = require('ffi')
		local F6 = ffi.fn({ ffi.i32, ffi.i32, ffi.i32, ffi.i32, ffi.i32, ffi.i32 }, ffi.i32)
		print(ffi.callback(F6, function(a, b, c, d, e, f) return a + b + c + d + e + f end)(1, 2, 3, 4, 5, 6))
		local F14 = ffi.fn({
			ffi.i32, ffi.i32, ffi.i32, ffi.i32, ffi.i32, ffi.i32,
			ffi.f64, ffi.f64, ffi.f64, ffi.f64, ffi.f64, ffi.f64, ffi.f64, ffi.f64,
		}, ffi.f64)
		local cb = ffi.callback(F14, function(a, b, c, d, e, f, g, h, i, j, k, l, m, n)
			return a + b + c + d + e + f + g + h + i + j + k + l + m + n
		end)
		print(cb(1, 2, 3, 4, 5, 6, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5))
	]]), "21\n61")
end)

-- ============================================================================
-- Re-entrancy: C -> Lua -> C -> Lua at depth
-- ============================================================================

nativeOnly("a callback calls back into C that calls another callback (depth 3)", function()
	local LIB = sharedLib("callback", CBSRC)
	test.equal(out(bind(LIB) .. [[
		local F1 = ffi.fn({ ffi.i32 }, ffi.i32)
		local c3 = ffi.callback(F1, function(x) return x + 3 end)
		local c2 = ffi.callback(F1, function(x) return lib.nest(c3, x) * 2 end)
		local c1 = ffi.callback(F1, function(x) return lib.nest(c2, x) + 1 end)
		print(lib.nest(c1, 5))
	]]), "17")
end)

-- ============================================================================
-- Errors: caught by the trampoline, rethrown by the outer FFI call
-- ============================================================================

nativeOnly("an error inside a callback surfaces from the outer call with its message", function()
	local LIB = sharedLib("callback", CBSRC)
	test.equal(out(bind(LIB) .. [[
		local bad = ffi.callback(ffi.fn({ ffi.i32, ffi.i32 }, ffi.i32), function(a, b)
			error('callback boom')
		end)
		print(pcall(function() return lib.call_int(bad, 1, 2) end))
		-- The error crosses two C frames but neither is unwound by a longjmp
		-- from inside the trampoline.
		local F1 = ffi.fn({ ffi.i32 }, ffi.i32)
		local deep = ffi.callback(F1, function(x) error('deep boom ' .. x) end)
		local wrap = ffi.callback(F1, function(x) return lib.nest(deep, x) + 1 end)
		print(pcall(function() return lib.nest(wrap, 7) end))
	]]), "false\tcallback boom\nfalse\tdeep boom 7")
end)

nativeOnly("C may keep calling after a callback error; the outer call still throws", function()
	local LIB = sharedLib("callback", CBSRC)
	test.equal(out(bind(LIB) .. LIBC_QSORT .. [[
		local A = ffi.array(ffi.i32, 6)
		local a = A({ 5, 3, 9, 1, 7, 2 })
		local calls = 0
		local bad = ffi.callback(ffi.fn({ ffi.ptr, ffi.ptr }, ffi.i32), function(pa, pb)
			calls = calls + 1
			error('sort boom')
		end)
		print(pcall(function() libc.qsort(a, 6, ffi.sizeof(ffi.i32), bad) end))
		print(calls >= 1 and calls <= 6)
	]]), "false\tsort boom\ntrue")
end)

-- ============================================================================
-- GC during a callback
-- ============================================================================

nativeOnly("collectgarbage inside a callback keeps outer frames and the callback alive", function()
	local LIB = sharedLib("callback", CBSRC)
	test.equal(out(bind(LIB) .. [[
		local keep = {}
		local gcb = ffi.callback(ffi.fn({ ffi.i32, ffi.i32 }, ffi.i32), function(a, b)
			local t = { a = a, b = b }
			keep[#keep + 1] = t
			collectgarbage()
			return t.a + t.b
		end)
		local outside = { secret = 42 }
		local text = 'live-' .. 'string'
		print(lib.call_int(gcb, 20, 22), outside.secret, text, #keep, keep[1].a)
	]]), "42\t42\tlive-string\t1\t20")
end)

-- ============================================================================
-- Lifecycle: freecallback and the slot pool
-- ============================================================================

test.it("freecallback returns the slot and reuse hands out the same pointer", function()
	test.equal(out([[
		local ffi = require('ffi')
		local F0 = ffi.fn({}, ffi.i32)
		local a = ffi.callback(F0, function() return 1 end)
		local pa = ffi.cast(ffi.ptr, a)
		ffi.freecallback(a)
		local b = ffi.callback(F0, function() return 2 end)
		print(ffi.cast(ffi.ptr, b) == pa, b())
		ffi.freecallback(b)
		local c = ffi.callback(F0, function() return 3 end)
		print(ffi.cast(ffi.ptr, c) == pa, c())
		print(pcall(ffi.freecallback, ffi.cast(ffi.ptr, 1)))
	]]), "true\t2\ntrue\t3\nfalse\tffi: not a callback function pointer")
end)

test.it("the callback pool is per return class and exhausts loudly", function()
	test.equal(out([[
		local ffi = require('ffi')
		local F1 = ffi.fn({ ffi.i32 }, ffi.i32)
		local kept = {}
		for i = 1, 128 do kept[i] = ffi.callback(F1, function(x) return x end) end
		local ok, err = pcall(ffi.callback, F1, function(x) return x end)
		print(ok, err)
		-- The double-returning class has its own pool.
		local D = ffi.fn({}, ffi.f64)
		local dc = ffi.callback(D, function() return 0.5 end)
		print(dc())
		-- A freed slot is reusable.
		ffi.freecallback(kept[64])
		local again = ffi.callback(F1, function(x) return x + 1 end)
		print(again(41))
	]]), "false\tffi: callback pool exhausted (128 trampolines per return class)\n0.5\n42")
end)

test.it("rejects non-function values and float returns", function()
	test.equal(out([[
		local ffi = require('ffi')
		local F1 = ffi.fn({ ffi.i32 }, ffi.i32)
		print(pcall(ffi.callback, F1, 5))
		print(pcall(ffi.callback, ffi.i32, function() return 1 end))
		local FF = ffi.fn({}, ffi.f32)
		print(pcall(ffi.callback, FF, function() return 1.5 end))
		local F7 = ffi.fn({ ffi.i32, ffi.i32, ffi.i32, ffi.i32, ffi.i32, ffi.i32, ffi.i32 }, ffi.i32)
		print(pcall(ffi.callback, F7, function() return 0 end))
	]]), "false\tffi.callback expects a Lua function\n"
		.. "false\tffi.callback expects a function type (ffi.fn(ret, {args}))\n"
		.. "false\tffi: a callback cannot return float\n"
		.. "false\tffi: unsupported signature (max 6 integer + 8 float args, no varargs, no struct by value)")
end)

-- ============================================================================
-- LuaJIT compat spelling
-- ============================================================================

test.it("compat ffi.callback and ffi.cast accept a declared function-pointer type", function()
	test.equal(out([[
		local compat = require('ffi.luajit')
		local cb = compat.callback('int(*)(int)', function(x) return x * 3 end)
		print(cb(14))
		local cast = compat.cast('int(*)(int)', function(x) return x + 1 end)
		print(cast(41))
		print(compat.istype('int(*)(int)', cb), tostring(cb):match('^cdata<ptr>: 0x%x+$') ~= nil)
	]]), "42\n42\ntrue\ttrue")
end)

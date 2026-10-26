-- Interpreter + stdlib + FFI smoke for a non-x86 target (stage 0).
--
-- Run by `just smoke-aarch64` and `just smoke-android` inside the target
-- container, because a dynamically linked bionic/glibc binary needs the target
-- loader and libc.  The FFI cases cover each argument/return class a
-- trampoline marshals: integer, i64/u64, double, float, pointer, string, and
-- (on an eight-register ABI) the last integer register.
local ffi = require("ffi")

io.write("target-smoke arch=", tostring(ffi.arch), " os=", tostring(ffi.os), "\n")

local libc = ffi.lib("c", {
	strlen = ffi.fn({ ffi.str }, ffi.u64),
	strcmp = ffi.fn({ ffi.str, ffi.str }, ffi.i32),
	abs    = ffi.fn({ ffi.i32 }, ffi.i32),
	toupper = ffi.fn({ ffi.i32 }, ffi.i32),
	malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
	free   = ffi.fn({ ffi.ptr }, ffi.void),
	memcpy = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.ptr),
	cos    = ffi.fn({ ffi.f64 }, ffi.f64),
	pow    = ffi.fn({ ffi.f64, ffi.f64 }, ffi.f64),
})

assert(libc.strlen("hello") == 5, "strlen")
assert(libc.strcmp("abc", "abc") == 0, "strcmp")
assert(libc.abs(-42) == 42, "abs")
assert(libc.toupper(97) == 65, "toupper")
assert(libc.cos(0) == 1.0, "cos")
assert(libc.pow(2, 10) == 1024.0, "pow")

local p = libc.malloc(16)
assert(p ~= nil, "malloc")
libc.memcpy(p, "abcd", 5)
assert(libc.strlen(p) == 4, "memcpy/strlen through a cdata pointer")
libc.free(p)

local m = ffi.lib("c")
-- Fedora ships libm.so as a linker script, so `ffi.lib("m")` fails there even
-- though the symbols are loaded.  Prefer a real libm handle, fall back to the
-- process namespace (glibc 2.34+ has libm in libc; dlsym(NULL) sees either).
local ok, libm = pcall(ffi.lib, "m")
if ok then m = libm end
local fmod = m:bind("fmod", { ffi.f64, ffi.f64 }, ffi.f64)
assert(fmod(7.5, 2) == 1.5, "libm fmod")

local sqrt = m:bind("sqrt", { ffi.f64 }, ffi.f64)
assert(sqrt(9) == 3.0, "sqrt")

-- f32 arguments travel as raw bits in the low 32 of the FP register and a
-- single-precision return only defines s0/d0's low half.
local sqrtf = m:bind("sqrtf", { ffi.f32 }, ffi.f32)
assert(sqrtf(2.25) == 1.5, "sqrtf (f32 argument and return)")

assert(ffi.os == "linux" or ffi.os == "android", "ffi.os " .. tostring(ffi.os))

-- Eight integer-class arguments exercise x0..x7 on AAPCS64.  SysV stops at
-- six register arguments, so that model is not asked for more than it has.
if ffi.arch ~= "x86_64" then
	local syscall = libc:bind("syscall",
		{ ffi.i64, ffi.i64, ffi.i64, ffi.i64, ffi.i64, ffi.i64, ffi.i64, ffi.i64 },
		ffi.i64)
	-- SYS_getpid is 172 on the generic Linux and Android syscall tables.
	assert(syscall(172, 0, 0, 0, 0, 0, 0, 0) > 0, "8-arg syscall(SYS_getpid)")
end

print("target-smoke ok")

--- The native FFI surface is the VM's `ffi` table (vm/ffi.c): types, the
--- constructors ffi.ptr/array/struct/union/fn, ffi.lib/:bind, ffi.cast,
--- ffi.typeof, ffi.sizeof/alignof/offsetof, ffi.copy/fill/string/gc/addr.
--- This module only binds the one libc handle the standard library shares
--- (math, os, io, string, buffer); lj links libc and libm, so the process
--- namespace has every symbol.
local libc = ffi.lib("c", {
	-- math
	floor = ffi.fn({ ffi.f64 }, ffi.f64), ceil = ffi.fn({ ffi.f64 }, ffi.f64),
	sqrt  = ffi.fn({ ffi.f64 }, ffi.f64), sin  = ffi.fn({ ffi.f64 }, ffi.f64),
	cos   = ffi.fn({ ffi.f64 }, ffi.f64), tan  = ffi.fn({ ffi.f64 }, ffi.f64),
	exp   = ffi.fn({ ffi.f64 }, ffi.f64), log  = ffi.fn({ ffi.f64 }, ffi.f64),
	atan  = ffi.fn({ ffi.f64 }, ffi.f64), rand = ffi.fn({}, ffi.i32),
	-- double fmod(double, double); unsigned int srand(unsigned int)
	fmod  = ffi.fn({ ffi.f64, ffi.f64 }, ffi.f64),
	srand = ffi.fn({ ffi.u32 }, ffi.void),
	-- os
	clock = ffi.fn({}, ffi.i64), time = ffi.fn({ ffi.ptr }, ffi.i64),
	exit  = ffi.fn({ ffi.i32 }, ffi.void),
	getenv = ffi.fn({ ffi.str }, ffi.str),
	remove = ffi.fn({ ffi.str }, ffi.i32), rename = ffi.fn({ ffi.str, ffi.str }, ffi.i32),
	strlen = ffi.fn({ ffi.str }, ffi.u64),
	-- io
	fopen   = ffi.fn({ ffi.str, ffi.str }, ffi.ptr),
	fdopen  = ffi.fn({ ffi.i32, ffi.str }, ffi.ptr),
	fclose  = ffi.fn({ ffi.ptr }, ffi.i32),
	fread   = ffi.fn({ ffi.ptr, ffi.u64, ffi.u64, ffi.ptr }, ffi.u64),
	fwrite  = ffi.fn({ ffi.ptr, ffi.u64, ffi.u64, ffi.ptr }, ffi.u64),
	fseek   = ffi.fn({ ffi.ptr, ffi.i64, ffi.i32 }, ffi.i32),
	ftell   = ffi.fn({ ffi.ptr }, ffi.i64),
	fflush  = ffi.fn({ ffi.ptr }, ffi.i32),
	fgetc   = ffi.fn({ ffi.ptr }, ffi.i32),
	ungetc  = ffi.fn({ ffi.i32, ffi.ptr }, ffi.i32),
	-- ssize_t getline(char **lineptr, size_t *n, FILE *stream)
	getline = ffi.fn({ ffi.ptr, ffi.ptr, ffi.ptr }, ffi.i64),
	setvbuf = ffi.fn({ ffi.ptr, ffi.ptr, ffi.i32, ffi.u64 }, ffi.i32),
	malloc  = ffi.fn({ ffi.u64 }, ffi.ptr),
	realloc = ffi.fn({ ffi.ptr, ffi.u64 }, ffi.ptr),
	free    = ffi.fn({ ffi.ptr }, ffi.void),
	memcpy  = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.ptr),
	-- GNU libc's byte search; the explicit lengths are safe for NUL bytes.
	memmem  = ffi.fn({ ffi.ptr, ffi.u64, ffi.ptr, ffi.u64 }, ffi.ptr),
})

--- The native constructors live on the `ffi` table (vm/ffi.c); these two are
--- the pure-Lua shapes of the same operations.
function ffi.cast(ct, value)
	if tostring(ct) == "ctype<function>" then
		error("ffi.cast: a function type cannot be cast to; use a function pointer type", 2)
	end
	return ct(value)
end

function ffi.istype(ct, value)
	local ok, got = pcall(ffi.typeof, value)
	return ok and got == ct
end

return libc

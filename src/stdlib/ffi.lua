--- The one libc handle the whole standard library shares (math, os, io).
--- lj links libc and libm, so the process namespace has every symbol.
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

--- Casts `value` to the ctype `ctype`; the same as calling the type directly,
--- and here under LuaJIT's name for it.
function ffi.cast(ctype, value)
	return ctype(value)
end

--- An array type of `length` `ctype` elements, like a C `ctype[n]`.  Calling it
--- allocates zeroed memory, or views a pointer like ffi.cast; indexing is
--- 0-based and bounds-checked.
function ffi.array(ctype, length)
	if type(length) ~= "number" or length < 0 or length % 1 ~= 0 then
		error("ffi.array expects a length", 2)
	end
	local pointerType = ffi.ptr(ctype)
	local byteSize = ffi.sizeof(ctype) * length
	local arrayMeta
	arrayMeta = {
		__index = function(self, index)
			if type(index) ~= "number" or index % 1 ~= 0 or index < 0 or index >= length then
				error("ffi: array index out of bounds", 2)
			end
			return rawget(self, "_ptr")[index]
		end,
		__newindex = function(self, index, value)
			if type(index) ~= "number" or index % 1 ~= 0 or index < 0 or index >= length then
				error("ffi: array index out of bounds", 2)
			end
			rawget(self, "_ptr")[index] = value
		end,
		__len = function() return length end,
	}
	return setmetatable({ _type = ctype, _n = length }, {
		__call = function(_, values)
			local pointer
			if values == nil or type(values) == "table" then
				pointer = ffi.cast(pointerType, libc.malloc(byteSize > 0 and byteSize or 1))
				ffi.gc(pointer, libc.free)
				ffi.fill(pointer, byteSize, 0)
				if type(values) == "table" then
					local count = #values < length and #values or length
					for i = 1, count do pointer[i - 1] = values[i] end
				end
			else
				pointer = ffi.cast(pointerType, values)
			end
			return setmetatable({ _ptr = pointer }, arrayMeta)
		end,
	})
end

return libc

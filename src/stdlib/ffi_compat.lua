-- lj — the LuaJIT-shaped FFI front-end, installed both as `ffi.compat` and
-- under LuaJIT's names on the `ffi` table when the build enables it
-- (LJ_FFI_COMPAT, default on):
--
--   ffi.cdef(text)                 parse/merge declarations
--   ffi.typeof(ct)                 ctype/cdata/declaration/FFun -> ctype
--   ffi.new(ct[, init])            construct a value of ct
--   ffi.cast(ct, value)            C conversion/cast
--   ffi.sizeof(ct)                 native size, nil for void/function
--   ffi.alignof(ct)                parser/ABI alignment
--   ffi.offsetof(ct, field)        struct/union field offset
--   ffi.istype(ct, obj)            conservative C type compatibility
--   ffi.load(name)                 lazy library namespace
--   ffi.C                          lazy process namespace
--
-- `ffi.compat` keeps every method, and `ffi.<name> == ffi.compat.<name>` for
-- each alias.  The low-level `ffi.lib` / `ffi.fn` / `ffi.struct` API is
-- untouched.  Types and values are the same VM ctypes/cdata in both spellings:
-- the native introspection (`ffi._ctypeof` / `ffi._ctypeinfo` /
-- `ffi._fieldoffset`) is what recovers a low-level type exactly, so the
-- compat registry is not consulted for values it never created.
--
-- Still not supported: data symbols (a declared variable errors when reached),
-- varargs, bitfields, callbacks, metatype, packing, complex/vector types and
-- runtime-sized VLA/VLS beyond `ffi.new("T[?]", n)`.  Those declarations are
-- rejected by ffi_cdef.lua rather than mis-laid-out.

local ffi = ffi

-- CT_* numbers from vm/value.h.  Spelled here so the Lua front-end does not
-- compare magic numbers without a name.
local CT = {
	F32 = 0, F64 = 1, I8 = 2, U8 = 3, I16 = 4, U16 = 5, I32 = 6, U32 = 7,
	I64 = 8, U64 = 9, PTR = 10, STRUCT = 11, VOID = 12, FN = 13, STR = 14,
	BOOL = 15, ARRAY = 16, UNION = 17,
}

local function loadCompat(libc, cdef)
	local reg = cdef
	local compat = {}

	-- Captured before the aliases below replace the table's `sizeof`: the
	-- compat wrapper must not call itself.
	local nativeSizeof = ffi.sizeof
	local ctypeof, ctypeinfo, fieldoffset =
		ffi._ctypeof, ffi._ctypeinfo, ffi._fieldoffset

	-- The shared libc handle is accepted for the stdlib wiring; ffi.C uses
	-- the process namespace (ffi.lib()) so libm and other already-linked
	-- symbols resolve exactly as LuaJIT's ffi.C does.

	local function resolve(v, who)
		reg.ctx = who
		return reg:resolve(v, who)
	end

	-- Declaration strings are parsed once and the descriptor is reused.  The
	-- registry is additive (a redefinition that would change the meaning is
	-- rejected), so a cached descriptor cannot go stale; a failed declaration
	-- is never cached because assignment happens after the parse succeeds.
	local descCache = {}
	local function descriptor(text, who)
		reg.ctx = who
		local d = descCache[text]
		if d then return d end
		d = resolve(text, who)
		descCache[text] = d
		return d
	end

	-- Construction without an initializer is the hot path (a zeroed value), so
	-- it calls the ctype directly; only the initializer path needs pcall for
	-- the contextual error.
	local function construct(tc, init, hasInit)
		if not hasInit then return tc() end
		local ok, obj = pcall(tc, init)
		if not ok then error("ffi.compat.new: " .. tostring(obj), 0) end
		return obj
	end

	-- The VM ctype behind a declaration string or an existing ctype/cdata/
	-- bound function.  The registry is used only for strings; a value's type
	-- comes from the VM, so low-level ctypes (for example a refined
	-- ffi.ptr(ffi.u8)) keep their base instead of decaying to the generic
	-- pointer descriptor.
	local function nativeType(v, who)
		if type(v) == "string" then return reg:ctypeOf(descriptor(v, who)) end
		local ok, ct = pcall(ctypeof, v)
		if not ok then error(who .. ": " .. tostring(ct), 0) end
		return ct
	end

	local function info(ct, who)
		local ok, t = pcall(ctypeinfo, ct)
		if not ok then error(who .. ": " .. tostring(t), 0) end
		return t
	end

	-- The compat registry's canonical ctype when it knows this one; otherwise
	-- the VM ctype is already the canonical type value.
	local function canonical(ct)
		local d = reg.descByCtype[ct]
		if d then return reg:ctypeOf(d) end
		return ct
	end

	-- --- declarations ------------------------------------------------------

	function compat.cdef(text)
		reg:cdef(text)
	end

	-- --- type inspection ---------------------------------------------------

	function compat.typeof(v)
		reg.ctx = "ffi.compat.typeof"
		if type(v) == "string" then
			return reg:ctypeOf(descriptor(v, "ffi.compat.typeof"))
		end
		local ok, ct = pcall(ctypeof, v)
		if not ok then error("ffi.compat.typeof: " .. tostring(ct), 0) end
		return canonical(ct)
	end

	function compat.sizeof(v)
		if type(v) == "string" then
			local d = descriptor(v, "ffi.compat.sizeof")
			if reg:isVoid(d) or d.kind == "func" then return nil end
			return nativeSizeof(reg:ctypeOf(d))
		end
		local ct = nativeType(v, "ffi.compat.sizeof")
		local t = info(ct, "ffi.compat.sizeof")
		if t.kind == CT.VOID or t.kind == CT.FN then return nil end
		return t.size
	end

	function compat.alignof(v)
		local ct = nativeType(v, "ffi.compat.alignof")
		local t = info(ct, "ffi.compat.alignof")
		if t.kind == CT.FN then
			error("ffi.compat.alignof: function types have no alignment", 0)
		end
		return t.align
	end

	function compat.offsetof(v, field)
		reg.ctx = "ffi.compat.offsetof"
		local ct
		if type(v) == "string" then
			local d = descriptor(v, "ffi.compat.offsetof")
			if d.kind ~= "struct" and d.kind ~= "union" then
				error("ffi.compat.offsetof expects a struct or union type", 0)
			end
			if d.incomplete then
				error("ffi.compat.offsetof: incomplete type '" .. tostring(d.display or d.canon)
					.. "'", 0)
			end
			ct = reg:ctypeOf(d)
		else
			ct = nativeType(v, "ffi.compat.offsetof")
			local t = info(ct, "ffi.compat.offsetof")
			if t.kind ~= CT.STRUCT and t.kind ~= CT.UNION then
				error("ffi.compat.offsetof expects a struct or union type", 0)
			end
		end
		if type(field) ~= "string" then
			error("ffi.compat.offsetof expects a field name string", 0)
		end
		local offset = fieldoffset(ct, field)
		if offset == nil then
			error("ffi.compat.offsetof: " .. (type(v) == "string" and v or "type")
				.. " has no field '" .. field .. "'", 0)
		end
		return offset
	end

	-- Conservative C type compatibility: identity, then pointer/array base and
	-- count agreement.  Structs and unions compare by identity only; anything
	-- else must be the same ctype object.
	local function compatible(a, b)
		if a == b then return true end
		local ai, bi = info(a, "ffi.compat.istype"), info(b, "ffi.compat.istype")
		if ai.kind ~= bi.kind then return false end
		if ai.kind == CT.PTR then
			return ai.base ~= nil and bi.base ~= nil and compatible(ai.base, bi.base)
		end
		if ai.kind == CT.ARRAY then
			return ai.n == bi.n and ai.base ~= nil and bi.base ~= nil
				and compatible(ai.base, bi.base)
		end
		return false
	end

	function compat.istype(v, obj)
		reg.ctx = "ffi.compat.istype"
		-- A ctype is not a value of its own type.
		if type(obj) == "cdata" and reg:isCtype(obj) then return false end
		local ok, got = pcall(ctypeof, obj)
		if not ok then return false end
		local want = nativeType(v, "ffi.compat.istype")
		return compatible(want, got)
	end

	-- --- construction and conversion --------------------------------------

	local VLA_SUFFIX = "%[%s*%?%s*%]%s*$"

	function compat.new(v, ...)
		reg.ctx = "ffi.compat.new"
		local nargs = select("#", ...)

		if type(v) == "string" and v:find(VLA_SUFFIX) then
			-- ffi.new("T[?]", n [, init]): the length lives in the derived
			-- array ctype, so there is no runtime length on the cdata.
			if nargs < 1 or nargs > 2 then
				error("ffi.compat.new: a variable-length array needs a length"
					.. " and at most one initializer", 0)
			end
			local elemText = (v:gsub(VLA_SUFFIX, ""):gsub("%s+$", ""))
			if elemText == "" then
				error("ffi.compat.new: '" .. v .. "' has no element type", 0)
			end
			local ed = descriptor(elemText, "ffi.compat.new")
			if reg:isVoid(ed) or ed.kind == "func" then
				error("ffi.compat.new: an array element type must be a C object type", 0)
			end
			local n = ...
			if type(n) ~= "number" and type(n) ~= "cdata" then
				error("ffi.compat.new: a variable-length array needs an integer length", 0)
			end
			if type(n) == "number" and (n ~= n or n < 0 or n % 1 ~= 0) then
				error("ffi.compat.new: a variable-length array needs an integer length", 0)
			end
			local tc = ffi.arraytype(reg:ctypeOf(ed), n)
			local init = select(2, ...)
			return construct(tc, init, nargs == 2)
		end

		if nargs > 1 then
			error("ffi.compat.new: at most one initializer is supported", 0)
		end

		local tc, isPtr
		if type(v) == "string" then
			local d = descriptor(v, "ffi.compat.new")
			if d.kind == "func" then
				error("ffi.compat.new: a function type is not constructible;"
					.. " use a function pointer type", 0)
			end
			tc = reg:ctypeOf(d)
			isPtr = d.kind == "ptr"
		else
			-- A ctype, cdata or bound function acts as a type template; the
			-- VM type is exact even for ctypes the registry never saw.
			tc = nativeType(v, "ffi.compat.new")
			local t = info(tc, "ffi.compat.new")
			if t.kind == CT.FN then
				error("ffi.compat.new: a function type is not constructible;"
					.. " use a function pointer type", 0)
			end
			isPtr = t.kind == CT.PTR
		end

		local init = ...
		local hasInit = nargs == 1
		if isPtr and not hasInit then
			-- Every pointer type constructs a null pointer.  The low-level
			-- `ffi.ptr()` call with no argument is the generic pointer type
			-- itself, so pass an explicit nil to allocate the cdata.
			init, hasInit = nil, true
		end
		return construct(tc, init, hasInit)
	end

	function compat.cast(v, value)
		local tv = type(v)
		if tv == "cdata" then
			-- The hot path (internal callers pass a ctype, e.g. a refined
			-- pointer): recover the exact VM type without a registry lookup or
			-- an info table, then construct through the same ctype.
			local tc = ctypeof(v)
			local obj = tc(value)
			-- A function ctype would construct an FFun; a cast to a function
			-- type is not a C conversion (use a function pointer type).
			if type(obj) == "function" then
				error("ffi.compat.cast: a function type cannot be cast to;"
					.. " use a function pointer type", 0)
			end
			return obj
		end
		if tv ~= "string" then
			error("ffi.compat.cast expects a ctype/declaration and one value, got "
				.. tv, 0)
		end
		reg.ctx = "ffi.compat.cast"
		local d = descriptor(v, "ffi.compat.cast")
		if d.kind == "func" then
			error("ffi.compat.cast: a function type cannot be cast to;"
				.. " use a function pointer type", 0)
		end
		return reg:ctypeOf(d)(value)
	end

	-- --- library namespaces ------------------------------------------------

	local namespaces = {}

	local function makeNamespace(name, open)
		local lib
		local ns = {}
		local function getLib()
			if not lib then lib = open() end
			return lib
		end
		local label = name or "c"
		local mt = {
			__index = function(t, k)
				if type(k) ~= "string" then return nil end
				local constant = reg.constants[k]
				if constant ~= nil then
					rawset(t, k, constant)
					return constant
				end
				local fd = reg.functions[k]
				if fd then
					reg.ctx = "ffi.compat." .. label
					local args = {}
					for i = 1, #fd.params do
						args[i] = reg:ctypeOf(fd.params[i])
					end
					local ret = reg:ctypeOf(fd.ret)
					local ok, fn = pcall(function()
						return getLib():bind(k, args, ret)
					end)
					if not ok then
						error("ffi.compat." .. label .. ": " .. tostring(fn), 0)
					end
					rawset(t, k, fn)
					return fn
				end
				local vd = reg.variables[k]
				if vd then
					error("ffi.compat." .. label .. ": data symbol '" .. k
						.. "' is not supported yet (function symbols only)", 0)
				end
				error("ffi.compat." .. label .. ": '" .. k
					.. "' is not declared; call ffi.compat.cdef first", 0)
			end,
			__newindex = function(_, k)
				error("ffi.compat: cannot assign to '" .. tostring(k)
					.. "' in a library namespace", 0)
			end,
			__tostring = function()
				return "ffi.compat namespace <" .. label .. ">"
			end,
		}
		setmetatable(ns, mt)
		return ns
	end

	function compat.load(name)
		if type(name) ~= "string" then
			error("ffi.compat.load expects a library name", 0)
		end
		local ns = namespaces[name]
		if not ns then
			ns = makeNamespace(name, function() return ffi.lib(name) end)
			namespaces[name] = ns
		end
		return ns
	end

	compat.C = makeNamespace("c", function() return ffi.lib() end)

	-- LuaJIT spellings, backed by the same functions and objects.  The
	-- low-level table entries (`lib`, `fn`, `struct`, `arraytype`, ...) stay.
	ffi.compat = compat
	ffi.cdef = compat.cdef
	ffi.new = compat.new
	ffi.typeof = compat.typeof
	ffi.cast = compat.cast
	ffi.sizeof = compat.sizeof
	ffi.alignof = compat.alignof
	ffi.offsetof = compat.offsetof
	ffi.istype = compat.istype
	ffi.load = compat.load
	ffi.C = compat.C
	return compat
end

return loadCompat

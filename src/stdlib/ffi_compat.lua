-- lj — the LuaJIT-shaped FFI front-end, installed as `ffi.compat`.
--
-- The VM keeps the low-level `ffi.lib` / `ffi.fn` / `ffi.struct` API.  This
-- module puts a declaration-driven API on top of the same ctypes:
--
--   ffi.compat.cdef(text)          parse/merge declarations
--   ffi.compat.typeof(ct)          ctype/cdata/declaration -> canonical ctype
--   ffi.compat.new(ct[, init])     construct a value of ct
--   ffi.compat.cast(ct, value)     C conversion/cast
--   ffi.compat.sizeof(ct)          native size, nil for void/function
--   ffi.compat.alignof(ct)         parser/ABI alignment
--   ffi.compat.offsetof(ct, field) struct/union field offset
--   ffi.compat.istype(ct, obj)     identity/compatibility approximation
--   ffi.compat.load(name)          lazy library namespace
--   ffi.compat.C                   lazy process namespace
--
-- `ffi.cdef` is deliberately NOT installed: feature probes such as
-- src/compiler/serialize.lua test for it and must keep seeing the pure-Lua
-- fallback until the parser passes the full corpus.
--
-- Not supported yet: data symbols (a declared variable errors when reached),
-- varargs, bitfields, VLA, callbacks, metatype, packing and complex/vector
-- types.  Those declarations are rejected by ffi_cdef.lua rather than
-- mis-laid-out.

local ffi = ffi

local function loadCompat(libc, cdef)
	local reg = cdef
	local compat = {}

	-- The shared libc handle is accepted for the stdlib wiring; ffi.C uses
	-- the process namespace (ffi.lib()) so libm and other already-linked
	-- symbols resolve exactly as LuaJIT's ffi.C does.

	local function resolve(v, who)
		reg.ctx = who
		return reg:resolve(v, who)
	end

	local function callCtor(tc, init, hasInit)
		return pcall(function()
			if hasInit then return tc(init) end
			return tc()
		end)
	end

	-- --- declarations ------------------------------------------------------

	function compat.cdef(text)
		reg:cdef(text)
	end

	-- --- type inspection ---------------------------------------------------

	function compat.typeof(v)
		reg.ctx = "ffi.compat.typeof"
		if reg:isCtype(v) then
			local d = reg.descByCtype[v]
			-- An unknown ctype (for example one built directly with the
			-- low-level ffi.struct) is already its own canonical type.
			if not d then return v end
			return reg:ctypeOf(d)
		end
		local d = reg:resolve(v, "ffi.compat.typeof")
		return reg:ctypeOf(d)
	end

	function compat.sizeof(v)
		reg.ctx = "ffi.compat.sizeof"
		if type(v) == "cdata" then
			local ok, n = pcall(ffi.sizeof, v)
			if ok then
				if reg:isCtype(v) then
					local d = reg.descByCtype[v]
					local kind = d and d.kind or reg:ctypeKindOf(v)
					if kind == "void" or kind == "func" or kind == "function"
						or (d and reg:isVoid(d)) then
						return nil
					end
				end
				return n
			end
		end
		local d = reg:resolve(v, "ffi.compat.sizeof")
		if reg:isVoid(d) or d.kind == "func" then return nil end
		return ffi.sizeof(reg:ctypeOf(d))
	end

	function compat.alignof(v)
		reg.ctx = "ffi.compat.alignof"
		local d = reg:resolve(v, "ffi.compat.alignof")
		if d.kind == "func" then
			error("ffi.compat.alignof: function types have no alignment", 0)
		end
		return reg:descAlign(d)
	end

	function compat.offsetof(v, field)
		reg.ctx = "ffi.compat.offsetof"
		local d = reg:resolve(v, "ffi.compat.offsetof")
		if d.kind ~= "struct" and d.kind ~= "union" then
			error("ffi.compat.offsetof expects a struct or union type", 0)
		end
		if d.incomplete then
			error("ffi.compat.offsetof: incomplete type '" .. tostring(d.display or d.canon)
				.. "'", 0)
		end
		if type(field) ~= "string" then
			error("ffi.compat.offsetof expects a field name string", 0)
		end
		for i = 1, #d.fields do
			if d.fields[i].name == field then return d.fields[i].offset end
		end
		error("ffi.compat.offsetof: " .. d.kind .. " '" .. tostring(d.display or d.canon)
			.. "' has no field '" .. field .. "'", 0)
	end

	function compat.istype(v, obj)
		reg.ctx = "ffi.compat.istype"
		if type(obj) ~= "cdata" or reg:isCtype(obj) then return false end
		local want = reg:resolve(v, "ffi.compat.istype")
		local got = reg:cdataDesc(obj)
		return got ~= nil and got == want
	end

	-- --- construction and conversion --------------------------------------

	function compat.new(v, ...)
		reg.ctx = "ffi.compat.new"
		local d = reg:resolve(v, "ffi.compat.new")
		local nargs = select("#", ...)
		if nargs > 1 then
			error("ffi.compat.new: at most one initializer is supported"
				.. " (variable-length arrays are not supported)", 0)
		end
		if d.kind == "func" then
			error("ffi.compat.new: a function type is not constructible;"
				.. " use a function pointer type", 0)
		end
		local tc = reg:ctypeOf(d)
		local init = ...
		local ok, obj = callCtor(tc, init, nargs == 1)
		if not ok then
			error("ffi.compat.new: " .. tostring(obj), 0)
		end
		reg:trackCdata(obj, d)
		return obj
	end

	function compat.cast(v, ...)
		reg.ctx = "ffi.compat.cast"
		if select("#", ...) ~= 1 then
			error("ffi.compat.cast expects a ctype/declaration and one value", 0)
		end
		local value = ...
		local d = reg:resolve(v, "ffi.compat.cast")
		if d.kind == "func" then
			error("ffi.compat.cast: a function type cannot be cast to;"
				.. " use a function pointer type", 0)
		end
		local tc = reg:ctypeOf(d)
		local ok, obj = pcall(function() return tc(value) end)
		if not ok then
			error("ffi.compat.cast: " .. tostring(obj), 0)
		end
		reg:trackCdata(obj, d)
		return obj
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

	ffi.compat = compat
	return compat
end

return loadCompat

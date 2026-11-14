-- lj — the LuaJIT-shaped FFI front-end:
--
--   ffi.cdef(text)              parse/merge C declarations
--   ffi.new(ct[, init])         construct a value of ct
--   ffi.cast(ct, value)         C conversion/cast
--   ffi.typeof(v)               ctype/cdata/FFun/declaration -> canonical ctype
--   ffi.sizeof/alignof/offsetof layout queries
--   ffi.istype(ct, obj)         exact C type identity
--   ffi.load(name) / ffi.C      lazy library namespaces
--
-- It is always reachable as require("ffi.luajit"), and as require("ffi") when
-- the VM was started with LJ_COMPAT=luajit.  The native API (ffi.ptr, ffi.array,
-- ffi.struct, ffi.union, ffi.fn, ffi.lib, ffi.cast, ...) stays visible through
-- the returned table.  Types are the VM's canonical ctypes in both spellings.
--
-- Not supported: data symbols, varargs, bitfields, callbacks, packing and
-- runtime-sized arrays beyond ffi.new("T[?]", n).  cdef rejects those
-- declarations rather than mis-laying them out.
local M = {}

function M.new(ffi, reg)
	local api = setmetatable({}, { __index = ffi })
	local namespaces = {}

	local function ctypeOfValue(v, who)
		if type(v) == "string" then
			reg.ctx = who
			return reg:ctypeOf(reg:typeName(v))
		end
		local ok, ct = pcall(ffi.typeof, v)
		if not ok then error(who .. ": " .. tostring(ct), 0) end
		return ct
	end

	local function isFunc(ct) return tostring(ct) == "ctype<function>" end
	local function isVoid(ct) return tostring(ct) == "ctype<void>" end

	function api.cdef(text) reg:cdef(text) end

	function api.typeof(v)
		reg.ctx = "ffi.compat.typeof"
		return ctypeOfValue(v, "ffi.compat.typeof")
	end

	function api.sizeof(v)
		local ct = ctypeOfValue(v, "ffi.compat.sizeof")
		if isVoid(ct) or isFunc(ct) then return nil end
		return ffi.sizeof(ct)
	end

	function api.alignof(v)
		local ct = ctypeOfValue(v, "ffi.compat.alignof")
		if isFunc(ct) then error("ffi.compat.alignof: function types have no alignment", 0) end
		return ffi.alignof(ct)
	end

	function api.offsetof(v, field)
		local ct = ctypeOfValue(v, "ffi.compat.offsetof")
		if type(field) ~= "string" then
			error("ffi.compat.offsetof expects a field name string", 0)
		end
		local offset = ffi.offsetof(ct, field)
		if offset == nil then
			error("ffi.compat.offsetof: " .. (type(v) == "string" and v or "type")
				.. " has no field '" .. field .. "'", 0)
		end
		return offset
	end

	function api.istype(v, obj)
		return ffi.istype(ctypeOfValue(v, "ffi.compat.istype"), obj)
	end

	local VLA_SUFFIX = "%[%s*%?%s*%]%s*$"

	function api.new(v, ...)
		reg.ctx = "ffi.compat.new"
		local nargs = select("#", ...)
		if type(v) == "string" and v:find(VLA_SUFFIX) then
			-- ffi.new("T[?]", n[, init]): the count becomes part of the array
			-- ctype, so the cdata carries no runtime length.
			if nargs < 1 or nargs > 2 then
				error("ffi.compat.new: a variable-length array needs a length"
					.. " and at most one initializer", 0)
			end
			local elem = v:gsub(VLA_SUFFIX, ""):gsub("%s+$", "")
			if elem == "" then error("ffi.compat.new: '" .. v .. "' has no element type", 0) end
			local ed = reg:typeName(elem)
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
			local tc = ffi.array(reg:ctypeOf(ed), n)
			if nargs == 2 then return tc((select(2, ...))) end
			return tc()
		end
		if nargs > 1 then error("ffi.compat.new: at most one initializer is supported", 0) end
		local ct = ctypeOfValue(v, "ffi.compat.new")
		if isFunc(ct) then
			error("ffi.compat.new: a function type is not constructible;"
				.. " use a function pointer type", 0)
		end
		if nargs == 0 then
			-- The generic ffi.ptr type is also its own constructor argument:
			-- an explicit nil makes a null pointer value of it.
			if ct == ffi.ptr then return ct(nil) end
			return ct()
		end
		return ct((...))
	end

	function api.cast(v, value)
		local ct = ctypeOfValue(v, "ffi.compat.cast")
		if isFunc(ct) then
			error("ffi.compat.cast: a function type cannot be cast to;"
				.. " use a function pointer type", 0)
		end
		return ffi.cast(ct, value)
	end

	local function makeNamespace(name, open)
		local lib, label = nil, name or "c"
		local ns = {}
		local function getLib() if not lib then lib = open() end return lib end
		return setmetatable(ns, {
			__index = function(t, k)
				if type(k) ~= "string" then return nil end
				local constant = reg.constants[k]
				if constant ~= nil then rawset(t, k, constant) return constant end
				local fd = reg.functions[k]
				if fd then
					reg.ctx = "ffi.compat." .. label
					local args = {}
					for i = 1, #fd.params do args[i] = reg:ctypeOf(fd.params[i]) end
					local ret = reg:ctypeOf(fd.ret)
					local ok, fn = pcall(function() return getLib():bind(k, args, ret) end)
					if not ok then error("ffi.compat." .. label .. ": " .. tostring(fn), 0) end
					rawset(t, k, fn)
					return fn
				end
				if reg.variables[k] then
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
			__tostring = function() return "ffi.compat namespace <" .. label .. ">" end,
		})
	end

	function api.load(name)
		if type(name) ~= "string" then error("ffi.compat.load expects a library name", 0) end
		local ns = namespaces[name]
		if not ns then
			ns = makeNamespace(name, function() return ffi.lib(name) end)
			namespaces[name] = ns
		end
		return ns
	end

	api.C = makeNamespace("c", function() return ffi.lib() end)
	return api
end

return M

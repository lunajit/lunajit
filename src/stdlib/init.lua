-- The parts of the standard library that do not need to be in C.  src/init.lua's
-- stdlibBundle puts src/stdlib/*.lua into package.preload and appends this file
-- as the chunk the VM runs before the user's, with the C primitives as its
-- argument; the modules below publish the globals.

local raw = ...

--- Loads the bundled module `name`, passing `...` on to it.  The preload entry
--- is consumed, so a module is loaded once.
local function loadModule(name, ...)
	local key = "lj.stdlib." .. name
	local factory = package.preload[key]
	if not factory then error("lj: module '" .. name .. "' is not bundled") end
	package.preload[key] = nil
	return factory(...)
end

string = raw.string
type, next, unpack, error, pcall, load = raw.type, raw.next, raw.unpack, raw.error, raw.pcall, raw.load
select = raw.select
loadstring = raw.load   -- the C load accepts both ljbc images and source
loadbc = raw.loadbc     -- like load, but returns the ljbc image
setmetatable, getmetatable, tonumber = raw.setmetatable, raw.getmetatable, raw.tonumber
rawget, rawset, rawlen, rawequal = raw.rawget, raw.rawset, raw.rawlen, raw.rawequal
collectgarbage, gcinfo = raw.collectgarbage, raw.gcinfo
ffi = raw.ffi
-- The explicit "this is the lj VM" marker: unlike `ffi.cdef` it does not change
-- with the FFI compat gate, so runtime detection is `type(lj) == "table"`.
lj = { version = "0.1.0", ffi = true }

local libc = loadModule("ffi")
if ffi._compat_enabled then
	-- The compat natives and the Lua modules are gated together by the build;
	-- a VM without them also has no bundled modules to load.
	local cdef = loadModule("ffi_cdef", ffi).new(ffi)
	loadModule("ffi_compat")(libc, cdef)
end
loadModule("base", raw.rawtostring, raw)
-- src/stdlib/base.lua also publishes the `lj` marker table; keep the FFI
-- capability flag on the same table after that assignment.
lj.ffi = true
local bufferNew, bufferReserve = loadModule("buffer", libc)
loadModule("table", raw, libc, bufferNew, bufferReserve)
loadModule("math", libc)
loadModule("os", libc)
local pattern = loadModule("pattern")
local matcher = loadModule("matcher")
loadModule("string", libc, bufferNew)
loadModule("match", libc, bufferNew, pattern, matcher, raw._scan)
loadModule("format")
loadModule("bit")
local stream = loadModule("stream", libc)
loadModule("io", libc, stream)
loadModule("package")

-- The compiler bundle is loaded lazily, possibly after user code has shadowed
-- math.floor/math.ceil, so stash the unshadowed libc functions where those
-- modules can capture them.  This must come after loadModule("package"):
-- src/stdlib/package.lua replaces the global package and its loaded table.
package.loaded["lj.rawmath"] = { floor = libc.floor, ceil = libc.ceil }

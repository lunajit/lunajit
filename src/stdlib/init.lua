-- The parts of the standard library that do not need to be in C.  src/init.lua's
-- stdlibBundle puts src/stdlib/*.lua into package.preload and appends this file
-- as the chunk the VM runs before the user's, with the C primitives as its
-- first argument and the LJ_COMPAT switch (true for `luajit`) as its second.

local raw, compatSwitch = ...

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
collectgarbage = raw.collectgarbage
ffi = raw.ffi
-- The native API is the default.  The LuaJIT front-end is always loadable as
-- require("ffi.luajit"); LJ_COMPAT=luajit (read once in vm/vm.c) additionally
-- makes require("ffi") and the global resolve to it.
lj = { version = "0.1.0", ffi = true }

local libc = loadModule("ffi")
local luajitFfi = loadModule("luajit.ffi").new(raw.ffi, loadModule("luajit.cdef").new(raw.ffi))
if compatSwitch then ffi = luajitFfi end
loadModule("base", raw.rawtostring, raw)
-- src/stdlib/base.lua also publishes the `lj` marker table; keep the FFI
-- capability flag on the same table after that assignment.
lj.ffi = true
local bufferNew, bufferReserve = loadModule("buffer", libc)
loadModule("table", raw, libc, bufferNew, bufferReserve)
loadModule("math", libc)
loadModule("os", libc)
local pattern = loadModule("pattern")
local matcher = loadModule("matcher", raw._scan, pattern.packRanges)
loadModule("string", libc, bufferNew)
loadModule("match", libc, bufferNew, pattern, matcher, raw._scan)
loadModule("format")
loadModule("bit")
local stream = loadModule("stream", libc)
loadModule("io", libc, stream)
loadModule("package", ffi)
package.preload["ffi.luajit"] = function() return luajitFfi end

-- The compiler bundle is loaded lazily, possibly after user code has shadowed
-- math.floor/math.ceil, so stash the unshadowed libc functions where those
-- modules can capture them.  This must come after loadModule("package"):
-- src/stdlib/package.lua replaces the global package and its loaded table.
package.loaded["lj.rawmath"] = { floor = libc.floor, ceil = libc.ceil }

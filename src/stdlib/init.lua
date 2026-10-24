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
loadstring = raw.load   -- the C load accepts both ljbc images and source
loadbc = raw.loadbc     -- like load, but returns the ljbc image (the JIT's input)
setmetatable, getmetatable, tonumber = raw.setmetatable, raw.getmetatable, raw.tonumber
rawget, rawset, rawlen, rawequal = raw.rawget, raw.rawset, raw.rawlen, raw.rawequal
ffi = raw.ffi
jit = raw.jit   -- the natives; the jit bundle replaces this table with its own

local libc = loadModule("ffi")
loadModule("base", raw.rawtostring)
local bufferNew, bufferReserve = loadModule("buffer", libc)
loadModule("table", raw, libc, bufferNew, bufferReserve)
loadModule("math", libc)
loadModule("os", libc)
local pattern = loadModule("pattern")
local matcher = loadModule("matcher")
loadModule("string", libc, bufferNew, pattern, matcher)
loadModule("format")
loadModule("bit")
loadModule("io", libc)
loadModule("package")

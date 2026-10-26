-- jit.exec — executable memory and the callable struct (lj VM only).
-- Moved out of jit/init.lua by the P1 split (UNITS.md U18); the layout is a
-- contract with the VM (see callJit in vm/interp.c) and the field order must
-- not change.

local ffi = require("ffi")
local reflect = require("lj.jit.reflect")
local objectValueU64 = reflect.objectValueU64
local codegen = require("lj.jit.codegen")

-- Captured at load time from the table the standard library stashed before any
-- user code ran: user code can shadow math.ceil while executable-memory sizing
-- runs, and the layout must not change.
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local ceil = rawmath.ceil

local JitFn, C, MAP_FAILED

-- Every value jit.compile produced (directly or through jit._hot), for
-- jit.iscompiled.
local compiledFns = {}

local M = {}

function M.setup()
	if C then return end
	C = ffi.lib("c", {
		mmap = ffi.fn({ ffi.ptr, ffi.u64, ffi.i32, ffi.i32, ffi.i32, ffi.i64 }, ffi.ptr),
		mprotect = ffi.fn({ ffi.ptr, ffi.u64, ffi.i32 }, ffi.i32),
		munmap = ffi.fn({ ffi.ptr, ffi.u64 }, ffi.i32),
	})
	MAP_FAILED = ffi.cast(ffi.ptr, -1)
	-- The layout is a contract with the VM (see callJit in vm/interp.c);
	-- the field order must not change.
	JitFn = ffi.struct({
		{ "code", ffi.ptr },      -- machine code with the jit calling convention
		{ "fallback", ffi.ptr },  -- the interpreted closure (written by ffi.jitbind, traced by the GC)
		{ "consts", ffi.ptr },    -- the constant Values the code loads
		{ "calls", ffi.i64 },     -- how often the machine code ran (written by the VM)
		{ "bails", ffi.i64 },     -- how often it bailed out (written by the VM)
	})
end

--- Copies code and constants onto one executable page.
---@return cdata page, number size, number constsOffset
function M.exec(code, consts)
	local pad = #code % 8 == 0 and 0 or 8 - #code % 8
	local coff = #code + pad
	local size = ceil((coff + #consts) / 4096) * 4096
	local flags = ffi.os == "macos" and 0x1002 or 0x22   -- MAP_PRIVATE | MAP_ANONYMOUS
	local page = C.mmap(nil, size, 3, flags, -1, 0)      -- PROT_READ | PROT_WRITE
	if page == MAP_FAILED then error("jit: mmap failed", 0) end
	-- Fresh anonymous pages are zero-filled, so the alignment pad needs no
	-- explicit write; two copies instead of building one padded string.
	ffi.copy(page, code, #code)
	ffi.copy(page + coff, consts, #consts)
	if C.mprotect(page, size, 5) ~= 0 then error("jit: mprotect failed", 0) end   -- PROT_READ | PROT_EXEC
	return page, size, coff
end

--- Writes a jit struct cdata into a Proto slot (the VM reads jit@80,
--- region@88, region2@104; see vm/value.h).
function M.publish(protoAddr, offset, f)
	local boxed = objectValueU64(f)
	local slot = ffi.cast(ffi.ptr(ffi.u8), protoAddr) + offset
	local payload = ffi.cast(ffi.ptr(ffi.u8), ffi.addr(boxed) + 32)
	for i = 0, 7 do slot[i] = payload[i] end
end

--- Compiles `proto` to machine code, binds `closure` as its interpreted
--- fallback, and records the struct for jit.iscompiled. `region` selects a
--- loop region (see compileProto) or is nil for the whole function.  `live` is
--- the optional live frame the hot trigger fed, for the compiler's read-only
--- reflection.
---@param proto lj.jit.Proto
---@param closure function  the interpreted fallback
---@param region? table  { lo, hi }
---@param live? table  { regs, nregs, args }
---@return cdata
function M.newMachine(proto, closure, region, live)
	local code, consts = codegen.compileProto(proto, region, closure, live)
	local page, size, coff = M.exec(code, consts)
	local fn = JitFn()
	fn.code = page
	fn.consts = page + coff
	ffi.jitbind(fn, closure)
	-- The finalizer closure keeps the page alive as long as the function
	-- and hands it back to the OS when the function dies.
	ffi.gc(fn, function() C.munmap(page, size) end)
	compiledFns[fn] = true
	return fn
end

--- True when jit.compile produced this value.
function M.known(fn)
	return compiledFns[fn] ~= nil
end

return M

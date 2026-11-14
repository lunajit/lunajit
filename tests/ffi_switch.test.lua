-- require("ffi") resolution: the native table by default, the LuaJIT-shaped
-- front-end when LJ_COMPAT=luajit (read once in vm/main.c).  require("ffi.luajit")
-- always works, whatever the switch says.

local test = require("lde-test")
local vm   = require("tests.support.vm")

---@param src string
---@param env? table<string, string>
---@return string
local function run(src, env)
	local code, stdout, stderr = vm.run(src, env)
	if code ~= 0 then error(stderr or "vm failed") end
	return (stdout:gsub("\n$", ""))
end

test.it("LJ_COMPAT=luajit resolves require('ffi') to the LuaJIT front-end", function()
	test.equal(run([[
		local ffi = require("ffi")
		ffi.cdef"int abs(int);"
		print(ffi.C.abs(-3))
	]], { LJ_COMPAT = "luajit" }), "3")
	test.equal(run([[
		print(require("ffi") == require("ffi.luajit"), type(require("ffi").cdef))
	]], { LJ_COMPAT = "luajit" }), "true\tfunction")
end)

test.it("without LJ_COMPAT require('ffi') is native and ffi.luajit still works", function()
	test.equal(run([[
		local ffi = require("ffi")
		local luajit = require("ffi.luajit")
		print(ffi.cdef, type(ffi.lib), type(ffi.cast), type(luajit.cdef))
		luajit.cdef("int abs(int);")
		print(luajit.C.abs(-3))
	]]), "nil\tfunction\tfunction\tfunction\n3")
end)

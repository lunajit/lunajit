-- The RBO optimizer entry: vm.onhot(handler) plus the pipeline driver.
--
-- The opt image runs with `vm` as its chunk argument and never publishes a
-- global.  A proto shape this build does not handle is a clean failure: put
-- the reason through vm.log, return without installing, and the C tier sets
-- PF_NOOPT and logs `rbo fail <chunk>:<line> <reason>`.
---
---@module "lj.opt.init"

local decode = require("lj.opt.decode")
local types = require("lj.opt.types")
local hoist = require("lj.opt.hoist")
local lower = require("lj.opt.lower")
local fuse = require("lj.opt.fuse")
local emit = require("lj.opt.emit")

--- Runs the whole pipeline for one proto.
---@param vm table
---@param fn function
---@return boolean ok
---@return string? err
local function optimize(vm, fn)
	local d = decode.decode(vm, fn)
	if d.ncode == 0 then return false, "empty proto" end
	types.run(d)
	hoist.run(d)
	lower.run(d)
	fuse.run(d)
	return emit.run(d)
end

---@param vm table
return function(vm)
	if type(vm) ~= "table" or type(vm.onhot) ~= "function" then
		error("opt image: vm table missing")
	end
	vm.onhot(function(fn, pc)
		local ok, res, err = pcall(optimize, vm, fn)
		if not ok then
			vm.log(tostring(res))
			return false
		end
		if not res then
			vm.log(tostring(err or "unsupported proto"))
			return false
		end
		return true
	end)
end

-- The RBO optimizer entry: vm.onhot(handler) plus the pipeline driver.
--
-- The opt image runs with `vm` as its chunk argument and never publishes a
-- global.  A proto shape this build does not handle is a clean failure: put
-- the reason through vm.log, return without installing, and the C tier sets
-- PF_NOOPT and logs `rbo fail <chunk>:<line> <reason>`.  vm.log only records
-- the reason; the single log line is printed by the C tier and only when
-- LJ_JITLOG is set, so a declined proto is silent by default.
---
---@module "lj.opt.init"

local decode = require("lj.opt.decode")
local types = require("lj.opt.types")
local hoist = require("lj.opt.hoist")
local lower = require("lj.opt.lower")
local emit = require("lj.opt.emit")

--- Ops that replace a baseline op with a cheaper RBO form.  Guards alone only
--- add work, so a body containing none of these must stay at the baseline.
local GAIN = {}
for _, name in ipairs({
	"FADD", "FSUB", "FMUL", "FDIV", "FMOD", "FPOW", "FUNM",
	"FADDK", "FSUBK", "FMULK", "FDIVK", "FMODK", "FSUBKV", "FDIVKV",
	"FLT", "FGE", "FLE", "FGT", "FEQ", "FNE",
	"FLTK", "FGEK", "FLEK", "FGTK", "FEQK", "FNEK",
	"TGETA", "TSETA", "TGETH", "TSETH", "CALLL", "INTR",
	"GCALL", "TGETH2", "MOV2", "CDGET", "CDSET",
}) do GAIN[name] = true end

local function specializes(d)
	for i = 1, #d.ins do
		if GAIN[d.ins[i].name] then return true end
	end
	return false
end

--- Runs the whole pipeline for one proto.
---@param vm table
---@param fn function
---@return boolean ok
---@return string? err
local function optimize(vm, fn)
	local d = decode.decode(vm, fn)
	if d.ncode == 0 then return false, "empty proto" end
	d.jit = vm.jit == true
	types.run(d)
	hoist.run(d)
	types.analyze(d)
	lower.run(d)
	-- Instruction fusion (GCALL, TGETH2, MOV2) is not emitted: none of the
	-- three patterns cleared the contract's 5% gain / 2% regression bar in the
	-- phase-5 measurements.
	if not specializes(d) then return false, "no gain" end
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
		elseif not res then
			vm.log(tostring(err or "unsupported proto"))
		end
		return ok and res
	end)
	-- Tier 2: the JIT modules are bundled but only loaded when the VM has a
	-- machine-code backend.  vm.jit is false on non-x86-64 and at LJ_TIER < 2.
	if vm.jit then require("lj.jit")(vm) end
end

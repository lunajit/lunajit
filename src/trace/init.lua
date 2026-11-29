-- The trace pipeline driver: the TRACE table the runtime calls into
-- (vm/trace.c).  Recording lives in record.lua; this file owns the backend
-- hand-off (DCE, assembly, install) and the LJ_JITLOG=2 IR dump.
--
-- The bundle is loaded with one argument, the private `vm` native table built
-- by vm/trace.c.  Nothing here touches a global except through the bundled
-- require machinery.

local record = require("lj.trace.record")
local dce = require("lj.trace.opt.dce")

local hasBackend = require("lj.trace.backend")

return function(vm)
	local ctx = vm.ctx()
	ctx.layout = vm.layout()
	ctx.addr = function(obj)
		local hi, lo = vm.addr(obj)
		return { hi = hi, lo = lo }
	end

	local asm
	if hasBackend then asm = require("lj.trace.asm") end

	--- DCE, assemble and install a closed trace.  Returns true, or nil and a
	--- reason the runtime logs as an abort.
	local function finish(J, info)
		dce(J)
		if vm.jitlog >= 2 then
			io.stderr:write("---- TRACE IR\n" .. J:dump() .. "\n")
		end
		if not asm then return nil, "nyi:backend" end
		local out, why = asm.assemble(J, ctx)
		if not out then return nil, why or "asm" end
		if vm.jitlog >= 3 then -- DUMPCODE
			local f = io.open("/tmp/DUMP-" .. tostring(#out.code) .. "-" .. tostring(out.nexit) .. ".code", "wb")
			f:write(out.code); f:close()
			f = io.open("/tmp/DUMP-" .. tostring(#out.code) .. "-" .. tostring(out.nexit) .. ".snap", "w") -- DUMP-SNAP
			for i, w in ipairs(out.snap) do f:write(w, "\n") end
			f:close()
			f = io.open("/tmp/DUMP-" .. tostring(#out.code) .. "-" .. tostring(out.nexit) .. ".exits", "w")
			for i, o in ipairs(out.exits) do f:write(i-1, " ", o, "\n") end
			f:close()
		end
		-- A function-entry root trace is entered from the CALL handler, not
		-- by patching a loop op; the runtime keys it by closure and arity.
		out.root = info.root
		out.rootNargs = info.rootNargs
		local no = vm.install(info.fn, info.loopPc, out, info.side)
		if type(no) ~= "number" or no <= 0 then return nil, "install" end
		if vm.jitlog >= 2 then
			io.stderr:write(string.format(
				"---- TRACE %d %d ir, %d snap, %d exit, loop %s\n", no,
				info.nins, info.nsnap, out.nexit, tostring(out.loop)))
		end
		return true
	end

	record.init(vm, finish)
	return {
		start = record.start, ins = record.ins, reset = record.reset,
		side = record.startSide,
	}
end

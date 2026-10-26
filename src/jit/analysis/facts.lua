-- jit.analysis.facts — the one facts scan: exact write spans, max register,
-- jump targets, and the frame flags (needsTop/needsCls/hasClosure/
-- needsScratch/maxCallArgs/readsGlobals/usesFor).  It skips exactly the
-- call-chain pcs that the calls pass proved dead, so its maxReg is the
-- register file the emitted code uses.  Extracted verbatim from codegen.lua
-- (UNITS.md U18); the write spans replace the old DST-based opWrites sets
-- (UNITS.md U24).

local opcode = require("lj.jit.opcode")
local Op, NAMES = opcode.Op, opcode.NAMES
local support = require("lj.jit.analysis.support")
local SUPPORTED, RT_OPS = support.SUPPORTED, support.RT_OPS
local BINARY, BITALU, BITSH = support.BINARY, support.BITALU, support.BITSH
local reflect = require("lj.jit.reflect")
local F_DOUBLE, F_F32 = reflect.F_DOUBLE, reflect.F_F32

local M = {}

---@param plan table
function M.analyze(plan)
	local ops, strs, consts = plan.ops, plan.strs, plan.consts
	local nops, first, last = plan.nops, plan.first, plan.last
	local proto, region, rt = plan.proto, plan.region, plan.rt
	local typeEq, inlineInfo, chainSkip = plan.typeEq, plan.inlineInfo, plan.chainSkip
	local usesRt = plan.usesRt
	local maxReg = 0
	local function touch(r) if r > maxReg then maxReg = r end end
	if not region then for p = 1, proto.numParams do touch(p) end end
	local targets = {}
	local writeBase, writeCount = {}, {}
	local needsTop = false          -- a runtime slot holds the frame top
	local needsCls = proto.numUpvals > 0   -- upvalue ops need the closure (r8)
	local hasClosure = false        -- CLOSURE ops: an open-upvalue list lives in the frame
	local needsScratch = false      -- an inlined call marshals integer-class arguments
	local maxCallArgs = 0           -- widest inlinable JIT-to-JIT call in range
	local readsGlobals = false      -- slot 0 (the globals table) is read
	local usesFor = false           -- the compiled range runs a numeric for
	local setupvUnsafe = false      -- any CLOSURE in the proto (SETUPV in a region)
	local setupvPc                  -- first SETUPV in the compiled range
	-- One walk.  CLOSURE is a whole-proto fact (a closure made outside a
	-- compiled region can still observe a register the region stores), so it
	-- is noted even outside [first,last]; every per-op fact is scoped to the
	-- range, exactly as before.  This replaces the old separate closure and
	-- usesFor walks (UNITS.md U23).
	for i = 1, nops do
		local ins = ops[i]
		if not ins then goto continue end
		local k = ins[1]
		writeBase[i], writeCount[i] = support.writeSpan(ins)
		if k == Op.CLOSURE then setupvUnsafe = true end
		if i < first or i > last then goto continue end
		if k == Op.FPREP or k == Op.FLOOP or k == Op.FFLOOP then usesFor = true end
		if typeEq[i] then touch(typeEq[i].reg + 1) end
		if chainSkip[i] then goto continue end
		local op, a, b, c = k, ins[2], ins[3], ins[4]
		if (op == Op.GETTAB or op == Op.GETFIELD or op == Op.SELF) and b == 0 then
			readsGlobals = true
		end
		if (op == Op.SETTAB or op == Op.SETFIELD) and a == 0 then readsGlobals = true end
		if op == Op.CALL then
			if inlineInfo[i] then
				touch(a)
				for r = a + 1, a + inlineInfo[i].plan.nargs do touch(r) end
				for _, ty in ipairs(inlineInfo[i].plan.args) do
					if ty ~= F_DOUBLE and ty ~= F_F32 then needsScratch = true end
				end
			else
				if not rt then error("jit: unsupported op CALL", 0) end
				if region and (b == 0 or c == 0) then
					error("jit: dynamic CALL inside a hot loop is not supported", 0)
				end
				usesRt = true
				touch(a)
				if b > 0 then
					for r = a + 1, a + b - 1 do touch(r) end
					if c == 2 and not region and b - 1 > maxCallArgs then
						maxCallArgs = b - 1
					end
				else
					needsTop = true   -- arguments run up to the frame top
				end
				if c > 0 then
					for r = a, a + c - 2 do touch(r) end
				else
					needsTop = true   -- the results become the frame top
				end
			end
		elseif op == Op.SETLISTK then
			if not rt then error("jit: unsupported op SETLISTK", 0) end
			usesRt = true
			touch(a)
			for r = b, b + c - 1 do touch(r) end
		elseif op == Op.NEWREC then
			if not rt then error("jit: unsupported op NEWREC", 0) end
			usesRt = true
			touch(a)
			touch(a + 1)
			for r = a + 2, a + 1 + b do touch(r) end
		elseif RT_OPS[op] then
			if not rt then error("jit: unsupported op " .. NAMES[op], 0) end
			usesRt = true
			touch(a)
			if op == Op.SELF then touch(a + 1) end
			if op ~= Op.NEWTAB then touch(b) end          -- LEN reads only b
			if op ~= Op.NEWTAB and op ~= Op.LEN then touch(c) end
		elseif op == Op.CLOSURE then
			if not rt then error("jit: unsupported op CLOSURE", 0) end
			if region then error("jit: CLOSURE inside a hot loop is not supported", 0) end
			if not (b >= 1 and b <= #consts and consts[b] and not strs[b]) then
				error("jit: CLOSURE needs a live chunk (jit.compile of source with nested functions is not supported)", 0)
			end
			usesRt = true
			hasClosure = true
			needsCls = true
			touch(a)
		elseif op == Op.GETUPVSELF then
			if not rt then error("jit: unsupported op GETUPVSELF", 0) end
			usesRt = true
			needsCls = true
			touch(a) touch(a + 1)
		elseif op == Op.GETUPV2 then
			needsCls = true
			touch(a) touch(a + 1)
		elseif op == Op.MOVE2 then
			touch(a) touch(a + 1) touch(b) touch(c)
		elseif op == Op.JT then
			touch(a)
			targets[i + 1 + b] = true
		elseif op == Op.GETUPV then
			needsCls = true
			touch(a)
		elseif op == Op.SETUPV then
			if region then setupvPc = setupvPc or i end
			needsCls = true
			touch(b)
		elseif op == Op.CLOSE then
			if not rt then error("jit: unsupported op CLOSE", 0) end
			if region then error("jit: CLOSE inside a hot loop is not supported", 0) end
		elseif op == Op.SETLIST then
			if not rt then error("jit: unsupported op SETLIST", 0) end
			if region then error("jit: SETLIST inside a hot loop is not supported", 0) end
			usesRt = true
			needsTop = true
			touch(a) touch(b) touch(c)
		elseif not SUPPORTED[op] then
			error("jit: unsupported op " .. (NAMES[op] or tostring(op)), 0)
		elseif op == Op.VARARG then
			if region then error("jit: varargs inside a hot loop are not supported", 0) end
			if b < 2 then
				if not rt then error("jit: dynamic varargs are not supported", 0) end
				usesRt = true
				if b == 0 then needsTop = true end
				touch(a)
			else
				for r = a, a + b - 2 do touch(r) end
			end
		elseif op == Op.RET then
			if region then error("jit: returns inside a hot loop are not supported", 0) end
			if b == 0 then
				needsTop = true
			else
				for r = a, a + b - 2 do touch(r) end
			end
		elseif op == Op.LOADK then
			if b >= 1 and b <= #consts and not consts[b] and not (rt and strs[b]) then
				error("jit: only number, boolean, nil and string constants are supported", 0)
			end
			touch(a)
		elseif op == Op.JMP then
			targets[i + 1 + b] = true
		elseif op == Op.JF then
			touch(a)
			targets[i + 1 + b] = true
		elseif op == Op.FPREP or op == Op.FLOOP or op == Op.FFLOOP then
			touch(a) touch(a + 1) touch(a + 2)
			targets[i + 1 + b] = true
		elseif op == Op.NOT or op == Op.BNOT then
			touch(a) touch(b)
		elseif op == Op.POW then
			if not rt then error("jit: unsupported op POW", 0) end
			touch(a) touch(b) touch(c)
		elseif op == Op.IDIV or op == Op.MOD or BITALU[op] or BITSH[op] then
			touch(a) touch(b) touch(c)
		elseif op == Op.EQ or op == Op.LT or op == Op.LE then
			touch(a) touch(b) touch(c)
		elseif op == Op.EQK or op == Op.LTK or op == Op.LEK then
			touch(a) touch(b)
			-- A string constant is materialized through jitRtStr (interning),
			-- which needs the runtime table like any other rt op.
			if op == Op.EQK and strs[c] then
				if not rt then error("jit: unsupported op EQK (string constant)", 0) end
				usesRt = true
			end
		else
			touch(a) touch(b)
			if BINARY[op] then touch(c) end
		end
		::continue::
	end
	-- The closure scan is only complete now, so a region's SETUPV check is
	-- deferred to here (the message is unchanged).
	if region and setupvUnsafe and setupvPc then
		error("jit: SETUPV inside a hot loop is not supported", 0)
	end
	for t in pairs(targets) do
		if region then
			if t < first or t > last + 1 then error(string.format("jit: jump target out of range target=%d first=%d last=%d nops=%d", t, first, last, nops), 0) end
		elseif t < 1 or t > nops then
			error(string.format("jit: jump target out of range target=%d first=%d last=%d nops=%d", t, first, last, nops), 0)
		end
	end
	plan.maxReg = maxReg
	plan.targets = targets
	plan.writeBase, plan.writeCount = writeBase, writeCount
	plan.needsTop, plan.needsCls = needsTop, needsCls
	plan.hasClosure, plan.needsScratch = hasClosure, needsScratch
	plan.maxCallArgs, plan.readsGlobals = maxCallArgs, readsGlobals
	plan.usesFor, plan.setupvUnsafe = usesFor, setupvUnsafe
	plan.usesRt = usesRt
end

return M

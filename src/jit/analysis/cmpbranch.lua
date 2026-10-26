-- jit.analysis.cmpbranch — which comparison/JF pairs can compile to a
-- compare-and-branch.  Moved verbatim from jit/init.lua (UNITS.md U18); the
-- analyzer calls it directly and merges its skips, so nothing is cached on
-- the proto (UNITS.md U23).

local opcode = require("lj.jit.opcode")
local Op, DST = opcode.Op, opcode.DST
local reflect = require("lj.jit.reflect")
local peekStr = reflect.peekStr

-- Ops whose operands are exactly their reads and whose destination is
-- exactly their write.  A constant index counts as a false register, which
-- only loses the fusion.  Module scope: this ~35-entry table was rebuilt on
-- every compile (J3).
local SIMPLE = {
	[Op.MOVE] = true, [Op.LOADK] = true, [Op.GETTAB] = true,
	[Op.GETFIELD] = true, [Op.SELF] = true, [Op.SETTAB] = true,
	[Op.SETFIELD] = true, [Op.NEWTAB] = true, [Op.LEN] = true,
	[Op.NOT] = true, [Op.UNM] = true, [Op.BNOT] = true,
	[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
	[Op.IDIV] = true, [Op.MOD] = true, [Op.POW] = true,
	[Op.ADDK] = true, [Op.SUBK] = true, [Op.MULK] = true,
	[Op.MODK] = true, [Op.BAND] = true, [Op.BOR] = true,
	[Op.BXOR] = true, [Op.SHL] = true, [Op.SHR] = true,
	[Op.SAR] = true, [Op.CONCAT] = true, [Op.EQ] = true,
	[Op.LT] = true, [Op.LE] = true, [Op.JMP] = true, [Op.JF] = true,
	[Op.GETUPV] = true, [Op.SETUPV] = true, [Op.VARARG] = true,
	[Op.EQK] = true, [Op.LTK] = true, [Op.LEK] = true,
}

-- The five parallel arrays the proof keeps, in one object (J4).  They stay
-- flat arrays indexed by register: no per-register tables and no allocation
-- per op.
local uses = {
	wpc = {}, rpc = {},    -- register -> the pc that wrote / read it
	wcnt = {}, rcnt = {},  -- how many pcs did
	touched = {},          -- registers this call has used, to reset
}

local function usesReset()
	local wpc, rpc, wcnt, rcnt = uses.wpc, uses.rpc, uses.wcnt, uses.rcnt
	local touched = uses.touched
	for i = 1, #touched do
		local r = touched[i]
		wpc[r] = nil
		rpc[r] = nil
		wcnt[r] = nil
		rcnt[r] = nil
		touched[i] = nil
	end
end

local function note(r, pc, write)
	local wpc, rpc, wcnt, rcnt = uses.wpc, uses.rpc, uses.wcnt, uses.rcnt
	local touched = uses.touched
	if write then
		if wpc[r] == nil then
			wpc[r] = pc
			wcnt[r] = 1
			touched[#touched + 1] = r
		else
			wcnt[r] = wcnt[r] + 1
		end
	else
		if rpc[r] == nil then
			rpc[r] = pc
			rcnt[r] = 1
			touched[#touched + 1] = r
		else
			rcnt[r] = rcnt[r] + 1
		end
	end
end


--- Which comparisons can compile to a compare-and-branch (see codegen's LT/LE
--- case).  `if x < y then` is LT/LE followed by a JF on the value the
--- comparison just wrote, so the boolean exists only for that test; when
--- nothing can observe it afterwards the pair compiles to a compare and a
--- branch.
---
--- The proof is one pass: the comparison's destination must be written by that
--- comparison and by nothing else, and read by the JF and by nothing else.
--- Then the boolean cannot escape -- no other op can see it, no upvalue can
--- (registers a sub-proto captures are excluded), and nothing can jump straight
--- to the JF.  An earlier version used a liveness fixpoint; it was correct and
--- cost more than the fusion saved, so what is left is this.
---
--- Everything is done with arrays indexed by register, reused between calls, so
--- the analysis allocates nothing and never walks a table with `pairs` (a
--- traversal can cycle forever on a table whose key sits in both array and
--- hash -- docs/jit.md, "A pairs loop that never ends").  It lives in its own
--- module because compileProto was at Lua's 60-upvalue ceiling.
local function compareBranches(proto, first, last)
	if os.getenv("LJ_NOCMPBRANCH") then return nil end
	local ops, consts = proto.ops, proto.consts
	local nops = #ops
	usesReset()
	for j = 1, nops do
		local ins = ops[j]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		local dst = DST[op] and a or nil
		if op == Op.CALL then
			note(a, j, false)
			if b > 0 then for r = a + 1, a + b - 1 do note(r, j, false) end
			else return nil end
			if c > 0 then for r = a, a + c - 2 do note(r, j, true) end
			else return nil end
		elseif op == Op.RET then
			if b > 0 then for r = a, a + b - 2 do note(r, j, false) end
			else return nil end
		elseif op == Op.SETLIST then
			note(a, j, false) note(b, j, false)
			if c > 0 then for r = b, b + c - 2 do note(r, j, false) end
			else return nil end
		elseif op == Op.SETLISTK then
			note(a, j, false)
			for r = b, b + c - 1 do note(r, j, false) end
		elseif op == Op.VARARG then
			if b > 0 then for r = a, a + b - 2 do note(r, j, true) end
			else return nil end
		elseif op == Op.FPREP or op == Op.FLOOP or op == Op.FFLOOP then
			note(a, j, false) note(a + 1, j, false) note(a + 2, j, false)
			note(a, j, true) note(a + 1, j, true) note(a + 2, j, true)
		elseif op == Op.CLOSURE then
			-- A closure captures registers of this frame, and an upvalue reads
			-- one whenever the closure runs -- which is not bounded by program
			-- order, so a captured register must never be fused.  The sub-proto
			-- lists them, and vm/interp.c addresses them as `&slot0[-d]`, so an
			-- entry d > 0 *is* the enclosing register number.  A sub-proto that
			-- is not a live object (an ljbc image constant) turns the whole
			-- analysis off rather than guessing.
			local bytes = consts[ins[3]]
			if type(bytes) ~= "string" or #bytes < 8 then return nil end
			local addr = 0
			for i = 1, 6 do addr = addr + bytes:byte(i) * 2 ^ (8 * (i - 1)) end
			if addr == 0 then return nil end
			local head = peekStr(addr, 40)     -- numUpvals @20, upvals @32
			if #head < 40 then return nil end
			local n = head:byte(21) + head:byte(22) * 256
			if n > 0 then
				local ups = 0
				for i = 1, 6 do ups = ups + head:byte(32 + i) * 2 ^ (8 * (i - 1)) end
				if ups == 0 then return nil end
				local arr = peekStr(ups, 2 * n)
				if #arr < 2 * n then return nil end
				for k = 0, n - 1 do
					local d = arr:byte(2 * k + 1) + arr:byte(2 * k + 2) * 256
					-- Marked as "can be read at any time" by giving it a second
					-- reader, which no sole-reader proof can pass.
					if d > 0 and d < 32768 then note(d, 1, false) note(d, 1, false) end
				end
			end
			if dst then note(dst, j, true) end
		elseif op == Op.NEWREC then
			return nil            -- reads a register run the instruction does not size
		elseif op == Op.EQK or op == Op.LTK or op == Op.LEK then
			note(ins[3], j, false)       -- the constant index is not a register
			note(dst, j, true)
		elseif SIMPLE[op] then
			for pos = 2, #ins do
				if pos ~= 2 or not dst then note(ins[pos], j, false) end
			end
			if dst then note(dst, j, true) end
		else
			return nil            -- an op this pass does not know: assume the worst
		end
	end
	-- Jump targets inside the compiled range: a JF something else can jump to
	-- has to test the register, not the comparison behind it.
	local targets = {}
	for j = first, last do
		local ins = ops[j]
		local op = ins[1]
		if op == Op.JMP or op == Op.JF or op == Op.FPREP or op == Op.FLOOP
			or op == Op.FFLOOP then
			local t = j + 1 + ins[3]
			if t >= first and t <= last + 1 then targets[t] = true end
		end
	end
	-- Two sets, and the difference between them is what the codegen is allowed
	-- to do with the boolean the comparison would have built.
	--
	-- `fused` is the proven case: the destination is written and read exactly
	-- once in the whole proto, so the boolean cannot be observed by anything --
	-- not by a later op, not by the interpreter after a bail, not by whatever
	-- runs after the range -- and the codegen drops it entirely.
	--
	-- `lax` is everything else that still has the shape: an LE/LT with the JF
	-- on its destination immediately behind it.  There the codegen folds the
	-- *branch* into the comparison and keeps the store, so the register file is
	-- left exactly as the interpreter would have left it and nothing needs
	-- proving.  This is the set that fires: the strict proof wants the
	-- destination written once in the whole proto, and the compiler reuses
	-- temporaries hard -- a scan loop writes the same register from a GETUPV, an
	-- ADD and the comparison itself -- so the strict form is rare and this one
	-- covers the loops it was written for.
	local lax = not os.getenv("LJ_NOLAXBRANCH")
	local fused, kept = {}, {}
	for i = first, math.min(last, nops) - 1 do
		local op = ops[i][1]
		if op == Op.LT or op == Op.LE or op == Op.LTK or op == Op.LEK then
			local a = ops[i][2]
			local jf = ops[i + 1]
			if jf and jf[1] == Op.JF and jf[2] == a and not targets[i + 1] then
				if uses.wcnt[a] == 1 and uses.wpc[a] == i
				   and uses.rcnt[a] == 1 and uses.rpc[a] == i + 1 then
					fused[#fused + 1] = i + 1
				elseif lax then
					kept[#kept + 1] = i + 1
				end
			end
		end
	end
	if #fused == 0 and #kept == 0 then return nil, nil end
	return fused, kept
end

local M = {}
M.compareBranches = compareBranches

return M

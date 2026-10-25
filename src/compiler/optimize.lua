-- Post-codegen peephole pass: jump threading, dead-instruction removal, and
-- the two-instruction folds whose semantics are local enough to prove without
-- a liveness fixpoint.
--
-- Runs once per proto, after applyPatches has resolved every jump offset, so
-- the pass sees plain numbers and can rewrite them.  It never changes what an
-- instruction means: removal is limited to instructions whose effect nothing
-- can observe (an unreachable op, a jump to the next op, or a pure store that
-- the very next pure store overwrites), and every surviving jump is
-- re-encoded against the compacted layout.
--
-- LJ_NOOPT=1 disables the pass, so an A/B can attribute a change to it.
--
-- The pass is on by default.  It changes the bytecode layout that
-- tests/compiler_golden.test.lua, tests/serialize.test.lua and
-- tests/golden_codegen.test.lua pin, so those tables were re-blessed for B1
-- with a reviewed diff (each pin moves by whole dropped instructions); with
-- LJ_NOOPT=1 they still reproduce the pre-pass bytes.
--
-- It runs once per proto, not to a fixpoint: jump threading happens before the
-- dead set is chosen, so a chain collapsed by threading can leave a
-- `JMP +0` behind when the hop it replaced is removed.  A second pass would
-- drop it, but one pass is enough of a win and keeps compile time flat.
---
---@module "lj.compiler.optimize"

local Op = require("lj.compiler.opcodes").Op

--- Ops whose b field is a signed 16-bit pc-relative offset in instruction
--- units (see Proto:jmp and friends).  Only ins[3] carries it: serialization
--- writes b and ignores c for WIDE ops.
local JUMP = {
	[Op.JMP] = true,
	[Op.JF] = true,
	[Op.FPREP] = true,
	[Op.FLOOP] = true,
	[Op.FFLOOP] = true,
	[Op.JNIL] = true,
	[Op.JT] = true,
}

--- Ops that write no register and cannot call or raise: dropping one is
--- invisible however its destination is aliased.
local PURE_STORE = {
	[Op.MOVE] = true,
	[Op.LOADK] = true,
	[Op.GETUPV] = true,
}

---@param ins lj.Instruction
---@return integer target 1-based op index the jump lands on
local function targetOf(ins, path)
	return path + 1 + ins[3]
end

---@param ins lj.Instruction
---@param offset integer
local function setTarget(ins, path, target)
	ins[3] = target - path - 1
end

-- ============================================================================
-- Jump threading
-- ============================================================================

--- Point every jump whose target is another jump at what that jump targets,
--- so a chain costs one dispatch instead of N.  Chains are followed with a
--- visited set; a cycle is left alone (threading around it would be sound but
--- pointless, and the loop would never terminate).
local function threadJumps(ops, count)
	for _ = 1, 8 do
		local changed = false
		for path = 1, count do
			local ins = ops[path]
			if JUMP[ins[1]] then
				local target = targetOf(ins, path)
				if target >= 1 and target <= count then
					local seen = { [path] = true }
					local hops = 0
					while target >= 1 and target <= count
					      and not seen[target] and ops[target][1] == Op.JMP and hops < 4096 do
						seen[target] = true
						hops = hops + 1
						target = targetOf(ops[target], target)
					end
					if hops > 0 and target >= 1 and target <= count
					   and not seen[target] then
						local offset = target - path - 1
						if offset >= -32768 and offset <= 32767 and offset ~= ins[3] then
							ins[3] = offset
							changed = true
						end
					end
				end
			end
		end
		if not changed then break end
	end
end

-- ============================================================================
-- Dead instruction selection
-- ============================================================================

--- Which ops can only be reached by falling off the previous one, starting at
--- op 1 and following every jump edge.
---@return table<integer, boolean> reachable
local function reachableSet(ops, count)
	local reachable = {}
	local work = { 1 }
	reachable[1] = true
	while #work > 0 do
		local path = work[#work]
		work[#work] = nil
		local ins = ops[path]
		local op = ins[1]
		local function visit(next_)
			if next_ >= 1 and next_ <= count and not reachable[next_] then
				reachable[next_] = true
				work[#work + 1] = next_
			end
		end
		if op == Op.JMP then
			visit(targetOf(ins, path))
		elseif op == Op.RET then
			-- no successors
		elseif op == Op.JF or op == Op.FPREP or op == Op.FLOOP
		    or op == Op.FFLOOP or op == Op.JNIL then
			visit(path + 1)
			visit(targetOf(ins, path))
		else
			visit(path + 1)
		end
	end
	return reachable
end

--- Mark instructions whose effect nothing can observe.
---@param captured table<integer, boolean>|nil  registers an inner proto captured
---@return table<integer, boolean> removed, integer removedCount
local function deadSet(ops, count, captured, targets)
	local reachable = reachableSet(ops, count)
	local removed = {}
	local removedCount = 0
	local function drop(path)
		if not removed[path] then
			removed[path] = true
			removedCount = removedCount + 1
		end
	end
	for path = 1, count do
		if not reachable[path] then drop(path) end
	end
	for path = 1, count do
		if not removed[path] then
			local ins = ops[path]
			local op = ins[1]
			if op == Op.JMP and ins[3] == 0 then
				-- A jump to the next instruction: the fall-through is the same
				-- edge, so no jump can observe the difference.
				drop(path)
			elseif op == Op.MOVE and path < count then
				local next_ = ops[path + 1]
				local dst = ins[2]
				if next_[1] == Op.RET and next_[2] == dst and next_[3] == 2
				   and dst ~= 0 and captured ~= nil and not captured[dst]
				   and not (targets and targets[path + 1]) then
					-- `MOVE tmp, src; RET tmp, 1` returns src either way.  The
					-- captured table is the compiler's proof that no inner proto
					-- can observe the store through an upvalue cell; a proto
					-- without one (hand-built, not produced by compileChunk)
					-- stays conservative.
					next_[2] = ins[3]
					drop(path)
				end
			end
			if not removed[path] and PURE_STORE[op] and path < count then
				local next_ = ops[path + 1]
				if PURE_STORE[next_[1]] and next_[2] == ins[2] then
					-- A pure store overwritten by the next pure store before
					-- anything can read it.  Neither op can call or raise, so
					-- no observer (metamethod, upvalue) runs in between.
					drop(path)
				end
			end
		end
	end
	return removed, removedCount
end

-- ============================================================================
-- Compaction
-- ============================================================================

--- Remove the selected ops, remap every jump, and rewrite the debug runs.
local function compact(proto, ops, count, removed, removedCount)
	local mapping = {}
	local kept = {}
	local lines, cols = proto.lines or {}, proto.cols or {}
	local newLines, newCols = {}, {}
	for path = 1, count do
		if not removed[path] then
			kept[#kept + 1] = ops[path]
			newLines[#newLines + 1] = lines[path] or 0
			newCols[#newCols + 1] = cols[path] or 0
			mapping[path] = #kept
		end
	end
	local next_ = #kept + 1
	for path = count, 1, -1 do
		if removed[path] then mapping[path] = next_ else next_ = mapping[path] end
	end
	for path = 1, count do
		local ins = ops[path]
		if not removed[path] and JUMP[ins[1]] then
			local target = mapping[targetOf(ins, path)]
			if not target then error("optimize: jump target vanished") end
			setTarget(ins, mapping[path], target)
		end
	end
	for path = #kept + 1, count do
		proto.ops[path] = nil
		proto.lines[path] = nil
		proto.cols[path] = nil
	end
	for path = 1, #kept do
		proto.ops[path] = kept[path]
		proto.lines[path] = newLines[path]
		proto.cols[path] = newCols[path]
	end
	proto.opCount = #kept
	return #kept
end

-- ============================================================================
-- Semantic fusions
-- ============================================================================

--- Replace two adjacent instructions with one fused opcode.  Only exact
--- equivalences are used here, so this pass needs no liveness fixpoint:
---   GETUPV t,up; SELF d,t,k  (t == d+1) -> GETUPVSELF d,up,k
---   GETUPV a,up1; GETUPV a+1,up2       -> GETUPV2 a,up1,up2
---   MOVE a,b; MOVE a+1,c               -> MOVE2 a,b,c
---   NOT a,a; JF a,off                  -> JT a,off+1
--- The second op may not be a jump target: a jump entering it would skip the
--- first op, while the fused instruction executes both.  compact() remaps the
--- surviving jumps, including the new JT.
---
---@param ops table
---@param count integer
---@param targets table<integer, boolean>
---@return table<integer, boolean> removed
---@return integer removedCount
local function fuseSet(ops, count, targets)
	local removed, removedCount = {}, 0
	local function drop(path)
		removed[path] = true
		removedCount = removedCount + 1
	end

	local i = 1
	while i < count do
		if not removed[i] and not removed[i + 1] and not targets[i + 1] then
			local first, second = ops[i], ops[i + 1]
			local op1, a1, b1, c1 = first[1], first[2], first[3], first[4]
			local op2, a2, b2, c2 = second[1], second[2], second[3], second[4]
			if op1 == Op.GETUPV and op2 == Op.SELF
			   and b2 == a1 and a2 + 1 == a1 then
				ops[i] = { Op.GETUPVSELF, a2, b1, c2 }
				drop(i + 1)
			elseif op1 == Op.GETUPV and op2 == Op.GETUPV and a2 == a1 + 1 then
				ops[i] = { Op.GETUPV2, a1, b1, b2 }
				drop(i + 1)
			elseif op1 == Op.MOVE and op2 == Op.MOVE and a2 == a1 + 1 then
				ops[i] = { Op.MOVE2, a1, b1, b2 }
				drop(i + 1)
			elseif op1 == Op.NOT and op2 == Op.JF and b1 == a1 and a2 == a1 then
				local target = i + 2 + b2
				local offset = target - i - 1
				if offset >= -32768 and offset <= 32767 then
					ops[i] = { Op.JT, a1, offset, 0 }
					drop(i + 1)
				end
			end
		end
		i = i + 1
	end
	return removed, removedCount
end

-- ============================================================================
-- Driver
-- ============================================================================

local M = {}

-- Embedded bundles opt in from src/init.lua.  User bytecode keeps the
-- historical instruction stream, so the golden bytecode tests and the JIT's
-- existing op patterns are unchanged.
M.fuseEnabled = false

function M.enableFusion() M.fuseEnabled = true end

---@param proto lj.Proto
---@return integer removed  instructions dropped from this proto
local function optimizeProto(proto)
	local count = proto.opCount or 0
	if count == 0 then return 0 end
	local ops = proto.ops
	threadJumps(ops, count)
	local targets = {}
	for path = 1, count do
		local ins = ops[path]
		if JUMP[ins[1]] then targets[targetOf(ins, path)] = true end
	end
	local removed, removedCount = deadSet(ops, count, proto.captured, targets)
	if removedCount > 0 then compact(proto, ops, count, removed, removedCount) end

	if M.fuseEnabled then
		count = proto.opCount or 0
		local liveTargets = {}
		for path = 1, count do
			local ins = ops[path]
			if JUMP[ins[1]] then liveTargets[targetOf(ins, path)] = true end
		end
		local fused, fusedCount = fuseSet(ops, count, liveTargets)
		if fusedCount > 0 then
			compact(proto, ops, count, fused, fusedCount)
			removedCount = removedCount + fusedCount
		end
	end
	return removedCount
end

--- Optimize a proto and every proto nested in its constants.  This is the
--- pass itself; the LJ_NOOPT gate lives in optimizeChunk so tests and tools can
--- exercise the pass regardless of the environment.
---@param proto lj.Proto
---@return integer removed
function M.optimizeTree(proto)
	local total = optimizeProto(proto)
	for _, constant in ipairs(proto.constants or {}) do
		if type(constant) == "table" and constant.ops then
			total = total + M.optimizeTree(constant)
		end
	end
	return total
end

--- Compiler entry point: runs the pass unless LJ_NOOPT=1 asked for an A/B
--- build with the pre-pass bytecode.
---@param proto lj.Proto
---@return integer removed
function M.optimizeChunk(proto)
	if os.getenv and os.getenv("LJ_NOOPT") then return 0 end
	return M.optimizeTree(proto)
end

return M

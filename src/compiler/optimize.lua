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
--- The globals table's frame slot, for the CALLG pairing below.
local ENV_REG = require("lj.compiler.context").ENV_REG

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
	mapping[count + 1] = #kept + 1   -- a target one past the end stays there
	for path = 1, count do
		local ins = ops[path]
		if not removed[path] and JUMP[ins[1]] then
			local target = mapping[targetOf(ins, path)]
			if not target then error("optimize: jump target vanished") end
			setTarget(ins, mapping[path], target)
		elseif not removed[path] and (ins[1] == Op.EQKJF or ins[1] == Op.ADDLOOP
		    or ins[1] == Op.LTKJF or ins[1] == Op.LEKJF) then
			-- The byte-branch fusions carry their target in the c field as a
			-- signed byte (EQKJF a,k,off; ADDLOOP a,b,off; LTKJF/LEKJF a,k,off),
			-- so they need their own remap and range check.  byteBranchSet only
			-- keeps candidates whose compacted offset fits.
			local target = mapping[path + 1 + ins[4]]
			if not target then error("optimize: EQKJF target vanished") end
			local offset = target - mapping[path] - 1
			if offset < -128 or offset > 127 then
				error("optimize: EQKJF offset out of range")
			end
			ins[4] = offset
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
-- Superinstruction pairs and windows
-- ============================================================================

-- A call's prelude -- load the callee, copy or compute the one argument -- is
-- folded into the call itself.  These pairs are exact equivalences, so like
-- fuseSet this pass needs no liveness fixpoint:
--
--   GETFIELD a,ENV,k; CALL a,b,c        -> CALLG a,k,(c << 4) | b
--   GETUPV a,up;      CALL a,b,c        -> CALLU a,up,(c << 4) | b
--   MOVE a+1,s;       CALL a,2,c        -> CALL1 a,s,c
--   GETUPV a,up;      GETFIELD a,a,k    -> GETUPVFIELD a,up,k
--
-- and the three-instruction preludes, which must be matched first or a shorter
-- pair would take part of the window:
--
--   GETFIELD a,ENV,k; MOVE a+1,s; CALL a,2,2 -> CALLG1 a,k,s
--   GETUPV a,up; SUBK a+1,s,k;    CALL a,2,2 -> CALLU1SUB a,up,(k << 4) | s
--   SELF a,b,k; MOVE a+2,s;       CALL a,3,2 -> SELFCALL1 a,b,(s << 4) | k
--
-- Each half writes the same register, so the intermediate value cannot be
-- observed.  No op in the window after the first may be a jump target: a jump
-- entering it would skip an earlier half, while the fused op runs all of them.
-- The first op may be one -- the fused op still performs it.
--
-- The opcodes carry three operands, so the fused forms pack the two values
-- that must fit a byte into nibbles (the CALL counts in `shape`, or the
-- argument register and the constant index) and only fuse when both fit.  The
-- VM handlers implement a fused op by setting up the operand registers and
-- entering the CALL/SUBK/GETFIELD handler, so call and arithmetic semantics
-- are the pair's, not a copy of them.  SELFCALL1 additionally requires the
-- receiver not be the argument copy's destination, so the handler may copy the
-- argument after the lookup without the pair's ordering mattering.
--
-- Two packed arithmetic pairs ride the same knob:
--
--   MODK a,b,k1; ADDK a,a,k2 -> MODKADDK a,b,(k2 << 4) | k1
--   MULK a,b,k1; MODK a,a,k2 -> MULKMODK a,b,(k2 << 4) | k1
--
-- LJ_NOCALLFUSE=1 restores the verbose preludes for A/B measurement on one
-- build, like the other LJ_NO* switches.  LJ_NOPACK=1 leaves the arithmetic
-- and compare/branch pairs (MODKADDK, MULKMODK, EQKJF) verbose while the call
-- preludes stay fused, so the two waves can be measured apart.
local callFusion = not (os.getenv and os.getenv("LJ_NOCALLFUSE"))
local packFusion = not (os.getenv and os.getenv("LJ_NOPACK"))

-- SELFCALL1's handler is the one fused form that can cost more than the two
-- dispatches it saves: on a receiver with a metatable its lookup takes the same
-- helper path as SELF's, and the inlined handler code is large enough to move
-- the interpreter's hot blocks.  LJ_NOSELFCALL1=1 leaves that pair verbose for
-- an A/B on one build while the other fusions stay on.
local selfCall1Fusion = not (os.getenv and os.getenv("LJ_NOSELFCALL1"))

-- ADDLOOP folds an accumulator add into the numeric-for back edge.  It has its
-- own switch so its per-row effect can be measured apart from the call pairs.
local addLoopFusion = not (os.getenv and os.getenv("LJ_NOADDLOOP"))

-- TYPEEQ folds `type(x) == "name"` and its branch into one op.  Its own switch
-- keeps its per-row effect measurable on one build.
local typeEqFusion = not (os.getenv and os.getenv("LJ_NOTYPEEQ"))

-- TABADD and the compare+branch pair drop a scratch register's write, so they
-- run first, on the primitive stream their liveness analysis reads.  Each has
-- its own switch for per-row measurement.
local tabAddFusion = not (os.getenv and os.getenv("LJ_NOTABADD"))
local mulSetTabFusion = not (os.getenv and os.getenv("LJ_NOMULSETTAB"))
-- The closures/methods value fusions; LJ_NOUPVADD / LJ_NOFIELDARITH isolate them.
local upvAddFusion = not (os.getenv and os.getenv("LJ_NOUPVADD"))
-- FIELDADD/FIELDMUL fold the GETFIELD2 pair with its arithmetic; the JIT's
-- luainline pass accepts both shapes, so this is on by default.
-- LJ_NOFIELDARITH=1 restores the pair for an A/B on one build.
local fieldArithFusion = not (os.getenv and os.getenv("LJ_NOFIELDARITH"))
-- NEWTAB2 is off by default: it costs `methods` about 2% wall (two fewer
-- instructions, more handler work); LJ_NEWTAB2=1 selects it.
local newTab2Fusion = not not (os.getenv and os.getenv("LJ_NEWTAB2"))
-- CALL0 folds the zero-argument call pair; LJ_NOCALL0=1 isolates it.
local call0Fusion = not (os.getenv and os.getenv("LJ_NOCALL0"))
local fieldPairFusion = not (os.getenv and os.getenv("LJ_NOGETFIELD2"))

-- The compare-and-branch pairs are on by default; LJ_NOLTKF=1 restores the
-- LTK/LEK + JF pair for an A/B on one build.
local compareFusion = not (os.getenv and os.getenv("LJ_NOLTKF"))

-- The loop-body fusion runs last; LJ_NOLOOPFUSE=1 isolates its per-row cost.
local loopBodyFusion = not (os.getenv and os.getenv("LJ_NOLOOPFUSE"))
-- The two table loop-body shapes are on by default: with the direct
-- array-part fast path in the handlers they take `tables` from 133.2M to
-- 131.9M cycles and 408.1M to 392.3M instructions against the plain pairs.
-- LJ_NOLOOPBODY_STORE=1 restores the pairs for an A/B on one build.
local loopBodyStoreFusion = not (os.getenv and os.getenv("LJ_NOLOOPBODY_STORE"))

-- The interpreter's superinstructions are optimized before the JIT sees them;
-- a JIT-enabled process must keep the historical stream, which is the shape
-- every JIT analysis/emit path and region map was built around.  The no-JIT
-- build and LJ_NOJIT=1 keep all of them.  Host LuaJIT tests do not expose the
-- lj-only `_active` hook, so they continue to exercise the fused stream.
local function ljJitActive()
    local g = jit
    return type(g) == "table" and type(g.version) == "nil"
        and type(g._active) == "function" and g._active() ~= false
end
if ljJitActive() then
    callFusion = false
    packFusion = false
    selfCall1Fusion = false
    addLoopFusion = false
    typeEqFusion = false
    tabAddFusion = false
    mulSetTabFusion = false
    upvAddFusion = false
    fieldArithFusion = false
    newTab2Fusion = false
    call0Fusion = false
    fieldPairFusion = false
    compareFusion = false
    loopBodyFusion = false
    loopBodyStoreFusion = false
end

--- True when no op after the first in a window of `width` is a jump target.
---@param targets table<integer, boolean>
---@param i integer
---@param width integer
---@return boolean
local function windowFree(targets, i, width)
	for p = i + 1, i + width - 1 do
		if targets[p] then return false end
	end
	return true
end

---@param ops table
---@param count integer
---@param targets table<integer, boolean>
---@return table<integer, boolean> removed
---@return integer removedCount
local function superFuseSet(ops, count, targets)
	local removed, removedCount = {}, 0
	local function drop(path)
		removed[path] = true
		removedCount = removedCount + 1
	end

	local i = 1
	while i < count do
		local first = ops[i]
		local op1, a1, b1, c1 = first[1], first[2], first[3], first[4]
		local step = 1

		-- Three-instruction preludes first: the shorter pairs below would
		-- otherwise claim their second half.
		if i + 2 <= count and windowFree(targets, i, 3) then
			local second, third = ops[i + 1], ops[i + 2]
			local op2, a2, b2, c2 = second[1], second[2], second[3], second[4]
			local op3, a3, b3, c3 = third[1], third[2], third[3], third[4]
			if op3 == Op.CALL and b3 == 2 and c3 == 2 then
				if op1 == Op.GETFIELD and b1 == ENV_REG and op2 == Op.MOVE
				   and a1 == a3 and a2 == a3 + 1 and b2 ~= a2
				   and c1 >= 1 and c1 <= 255 then
					-- GETFIELD a,ENV,k; MOVE a+1,s; CALL a,2,2
					ops[i] = { Op.CALLG1, a3, c1, b2 }
					drop(i + 1) drop(i + 2)
					step = 3
				elseif op1 == Op.GETUPV and op2 == Op.SUBK
				   and a1 == a3 and a2 == a3 + 1 and b1 >= 1
				   and c2 >= 1 and c2 <= 15 and b2 >= 1 and b2 <= 15 then
					-- GETUPV a,up; SUBK a+1,s,k; CALL a,2,2.  The argument
					-- register and the constant index share one byte.
					ops[i] = { Op.CALLU1SUB, a3, b1, b2 + c2 * 16 }
					drop(i + 1) drop(i + 2)
					step = 3
				end
			elseif selfCall1Fusion and op3 == Op.CALL and b3 == 3 and c3 == 2
			   and op1 == Op.SELF and op2 == Op.MOVE
			   and a1 == a3 and a2 == a3 + 2
			   and b1 ~= a3 + 2 and b2 ~= a2
			   and c1 >= 1 and c1 <= 15 and b2 >= 1 and b2 <= 15 then
				-- SELF a,b,k; MOVE a+2,s; CALL a,3,2.  b1 ~= a+2: the
				-- receiver must not be the copy's destination, so the fused
				-- handler may copy after the lookup unconditionally.
				ops[i] = { Op.SELFCALL1, a3, b1, b2 * 16 + c1 }
				drop(i + 1) drop(i + 2)
				step = 3
			end
		end

		if step == 1 and i + 1 <= count and not targets[i + 1] then
			local second = ops[i + 1]
			local op2, a2, b2, c2 = second[1], second[2], second[3], second[4]
			if op2 == Op.CALL then
				if op1 == Op.GETFIELD and b1 == ENV_REG and a1 == a2
				   and c1 >= 1 and c1 <= 255
				   and b2 >= 1 and b2 <= 15 and c2 >= 0 and c2 <= 15 then
					ops[i] = { Op.CALLG, a2, c1, b2 + c2 * 16 }
					drop(i + 1)
					step = 2
				elseif op1 == Op.GETUPV and a1 == a2 and b1 >= 1
				   and b2 >= 1 and b2 <= 15 and c2 >= 0 and c2 <= 15 then
					-- GETUPV a,up; CALL a,b,c
					ops[i] = { Op.CALLU, a2, b1, b2 + c2 * 16 }
					drop(i + 1)
					step = 2
				elseif call0Fusion and op1 == Op.MOVE and a1 == a2
				   and b2 == 1 and c2 >= 1 and c2 <= 15 then
					-- MOVE a,b; CALL a,1,c: zero arguments, the callee in
					-- the call's own base register.
					ops[i] = { Op.CALL0, a2, b1, c2 }
					drop(i + 1)
					step = 2
				elseif op1 == Op.MOVE and a1 == a2 + 1 and b1 ~= a1
				   and b2 == 2 and c2 >= 1 and c2 <= 15 then
					-- b1 ~= a1: a self-move is never emitted, but a handler
					-- that read the destination before the source could not
					-- see the pair's copy.
					ops[i] = { Op.CALL1, a2, b1, c2 }
					drop(i + 1)
					step = 2
				end
			elseif op1 == Op.GETUPV and op2 == Op.GETFIELD and a1 == a2
			   and b2 == a2 and b1 >= 1 and b1 <= 255
			   and c2 >= 1 and c2 <= 255 then
				ops[i] = { Op.GETUPVFIELD, a2, b1, c2 }
				drop(i + 1)
				step = 2
			elseif packFusion and op1 == Op.MODK and op2 == Op.ADDK
			   and a1 == a2 and b2 == a1
			   and c1 >= 1 and c1 <= 15 and c2 >= 1 and c2 <= 15 then
				-- MODK a,b,k1; ADDK a,a,k2
				ops[i] = { Op.MODKADDK, a2, b1, c1 + c2 * 16 }
				drop(i + 1)
				step = 2
			elseif packFusion and op1 == Op.MULK and op2 == Op.MODK
			   and a1 == a2 and b2 == a1
			   and c1 >= 1 and c1 <= 15 and c2 >= 1 and c2 <= 15 then
				-- MULK a,b,k1; MODK a,a,k2
				ops[i] = { Op.MULKMODK, a2, b1, c1 + c2 * 16 }
				drop(i + 1)
				step = 2
			end
		end

		i = i + step
	end
	return removed, removedCount
end

-- ============================================================================
-- Byte-offset branch fusions
-- ============================================================================

-- Two pairs fold into one op whose branch offset is a single signed byte:
--
--   EQK a,a,k;  JF a,off     -> EQKJF a,k,off'
--   ADD a,a,b;  FFLOOP a+1,off -> ADDLOOP a,b,off'
--
-- The EQK writes its boolean into the register it compared, so the fused op is
-- exact even when R[a] is live.  ADDLOOP keeps the loop control at R[a+1],
-- which is why the pattern requires the FFLOOP's base to be exactly a+1.
--
-- The fused op sits where the first half was and the layout loses one
-- instruction, so a candidate is only kept when the compacted layout keeps its
-- one-byte offset in range.  Dropping a candidate restores its second half,
-- which can lengthen another candidate's forward branch, so the decision is a
-- small fixpoint: keep everything, build the mapping, drop the ones that do
-- not fit, and repeat until nothing is dropped.  compact() remaps the surviving
-- offsets from the pre-compaction targets.
--
--@param proto lj.Proto
---@param ops table
---@param count integer
---@param targets table<integer, boolean>
---@param scan fun(ops: table, i: integer, targets: table, out: table)
---@return integer removedCount
local function byteBranchSet(proto, ops, count, targets, scan)
	local candidates = {}
	for i = 1, count - 1 do
		scan(ops, i, targets, candidates)
	end
	if #candidates == 0 then return 0 end

	local keep = {}
	for _, c in ipairs(candidates) do keep[c] = true end
	while true do
		local removed, mapping, nextPath = {}, {}, 1
		for _, c in ipairs(candidates) do
			if keep[c] then removed[c.i + 1] = true end
		end
		for path = 1, count do
			if not removed[path] then
				mapping[path] = nextPath
				nextPath = nextPath + 1
			end
		end
		mapping[count + 1] = nextPath

		local dropped = false
		for _, c in ipairs(candidates) do
			if keep[c] then
				local target = mapping[c.target]
				local offset = target and (target - mapping[c.i] - 1)
				if not offset or offset < -128 or offset > 127 then
					keep[c] = false
					dropped = true
				end
			end
		end
		if not dropped then
			local removedCount = 0
			for _, c in ipairs(candidates) do
				if keep[c] then
					local fused = c.fused
					fused[4] = c.target - c.i - 1
					ops[c.i] = fused
					removedCount = removedCount + 1
				end
			end
			if removedCount > 0 then compact(proto, ops, count, removed, removedCount) end
			return removedCount
		end
	end
end

--- CALLG1 a,ktype,s; EQKJF a,kname,off with K[ktype] == "type": the whole
--- `type(x) == "name"` test in one op.  The branch is a 4-bit forward offset,
--- so the candidate is only kept when the compacted layout fits it in 1..15.
---@param proto lj.Proto
---@param ops table
---@param count integer
---@param targets table<integer, boolean>
---@return integer removedCount
local function typeEqSet(proto, ops, count, targets)
	local constants = proto.constants or {}
	local candidates = {}
	for i = 1, count - 1 do
		local first, second = ops[i], ops[i + 1]
		if first[1] == Op.CALLG1 and constants[first[3]] == "type"
		   and second[1] == Op.EQKJF and second[2] == first[2]
		   and second[3] >= 1 and second[3] <= 15
		   and not targets[i + 1] then
			local target = i + 2 + second[4]
			if target >= 1 and target <= count + 1 and target ~= i + 1 then
				candidates[#candidates + 1] = { i = i, target = target,
					a = first[2], s = first[4], kname = second[3] }
			end
		end
	end
	if #candidates == 0 then return 0 end

	local keep = {}
	for _, c in ipairs(candidates) do keep[c] = true end
	while true do
		local removed, mapping, nextPath = {}, {}, 1
		for _, c in ipairs(candidates) do
			if keep[c] then removed[c.i + 1] = true end
		end
		for path = 1, count do
			if not removed[path] then
				mapping[path] = nextPath
				nextPath = nextPath + 1
			end
		end
		mapping[count + 1] = nextPath

		local offsets, dropped = {}, false
		for _, c in ipairs(candidates) do
			if keep[c] then
				local target = mapping[c.target]
				local offset = target and (target - mapping[c.i] - 1)
				if offset and offset >= 1 and offset <= 15 then
					offsets[c] = offset
				else
					keep[c] = false
					dropped = true
				end
			end
		end
		if not dropped then
			local removedCount = 0
			for _, c in ipairs(candidates) do
				if keep[c] then
					ops[c.i] = { Op.TYPEEQ, c.a, c.s, c.kname + offsets[c] * 16 }
					removedCount = removedCount + 1
				end
			end
			if removedCount > 0 then compact(proto, ops, count, removed, removedCount) end
			return removedCount
		end
	end
end

--- EQK a,a,k; JF a,off
local function scanEqkBranch(ops, i, targets, out)
	local first, second = ops[i], ops[i + 1]
	if first[1] == Op.EQK and second[1] == Op.JF
	   and first[2] == first[3] and second[2] == first[2]
	   and not targets[i + 1] then
		local target = i + 2 + second[3]
		-- target == i + 1 (off == -1) is a JF jumping to itself; leave that
		-- shape alone rather than fuse an infinite loop.
		if target >= 1 and target <= #ops + 1 and target ~= i + 1 then
			out[#out + 1] = { i = i, target = target,
				fused = { Op.EQKJF, first[2], first[4], 0 } }
		end
	end
end

--- ADD a,a,b; FFLOOP a+1,off
local function scanAddLoop(ops, i, targets, out)
	local first, second = ops[i], ops[i + 1]
	if first[1] == Op.ADD and second[1] == Op.FFLOOP
	   and first[2] == first[3] and second[2] == first[2] + 1
	   and not targets[i + 1] then
		local target = i + 2 + second[3]
		if target >= 1 and target <= #ops and target ~= i + 1 then
			out[#out + 1] = { i = i, target = target,
				fused = { Op.ADDLOOP, first[2], first[4], 0 } }
		end
	end
end


-- ============================================================================
-- Liveness for the fusions that drop a write
-- ============================================================================

-- TABADD drops the GETTAB's write to its scratch register, and LTKJF/LEKJF drop
-- the comparison's boolean; both are only exact when that register cannot be
-- read before its next write on any path.  The check is one live-variable
-- analysis per candidate register (may-read-before-write), over the primitive
-- op set plus TABADD.  An op this file does not know is treated as reading the
-- register, so the candidate is rejected instead of risking a miscompile; a
-- register an inner closure captured is rejected outright, because a closure
-- can read its cell at any time.

---@param ins table
---@param reg integer
---@return boolean reads
---@return boolean writes
local function regReadWrite(ins, reg)
	local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
	-- Register operands in a..c positions: helper for the plain forms.
	local function inRange(lo, hi) return reg >= lo and reg <= hi end
	if op == Op.MOVE then return reg == b, reg == a
	elseif op == Op.LOADK then return false, reg == a
	elseif op == Op.GETTAB then return reg == b or reg == c, reg == a
	elseif op == Op.SETTAB then return reg == a or reg == b or reg == c, false
	elseif op == Op.GETFIELD then return reg == b, reg == a
	elseif op == Op.SETFIELD then return reg == a or reg == b, false
	elseif op == Op.NEWTAB then return false, reg == a
	elseif op == Op.LEN then return reg == b, reg == a
	elseif op == Op.NOT or op == Op.UNM or op == Op.BNOT then return reg == b, reg == a
	elseif op == Op.ADD or op == Op.SUB or op == Op.MUL or op == Op.DIV
	    or op == Op.IDIV or op == Op.MOD or op == Op.POW
	    or op == Op.BAND or op == Op.BOR or op == Op.BXOR
	    or op == Op.SHL or op == Op.SHR or op == Op.SAR
	    or op == Op.CONCAT or op == Op.EQ or op == Op.LT or op == Op.LE then
		return reg == b or reg == c, reg == a
	elseif op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK
	    or op == Op.EQK or op == Op.LTK or op == Op.LEK then
		return reg == b, reg == a
	elseif op == Op.SELF then return reg == b, reg == a or reg == a + 1
	elseif op == Op.SETLISTK then return reg == a or inRange(b, b + c - 1), false
	elseif op == Op.NEWREC then return reg == a or inRange(a + 2, a + 1 + b), reg == a + 1
	elseif op == Op.SETLIST then
		return reg == a or reg >= b, false
	elseif op == Op.JMP then return false, false
	elseif op == Op.JF or op == Op.JNIL then return reg == a, false
	elseif op == Op.JT then return reg == a, reg == a
	elseif op == Op.FPREP then return inRange(a, a + 2), inRange(a, a + 2)
	elseif op == Op.FLOOP or op == Op.FFLOOP then return inRange(a, a + 2), reg == a
	elseif op == Op.TFORCALL then
		return reg == a or inRange(a + 2, a + 2) or reg == b or reg == a + 1,
			inRange(a + 2, a + 1 + c)
	elseif op == Op.RET then
		-- b is biased: 1 returns nothing, 0 returns everything from a.
		if b > 1 then return inRange(a, a + b - 2), false end
		if b == 1 then return false, false end
		return reg >= a, false
	elseif op == Op.CALL then
		local reads
		if b > 1 then reads = reg == a or inRange(a + 1, a + b - 1)
		elseif b == 1 then reads = reg == a
		else reads = reg >= a end
		local writes
		if c > 1 then writes = inRange(a, a + c - 2)
		elseif c == 1 then writes = false
		else writes = reg >= a end
		return reads, writes
	elseif op == Op.VARARG then
		if b == 1 then return false, reg == a end
		if b >= 2 then return false, inRange(a, a + b - 2) end
		return false, reg >= a
	elseif op == Op.CLOSURE then return false, reg == a
	elseif op == Op.GETUPV then return false, reg == a
	elseif op == Op.SETUPV then return reg == b, false
	elseif op == Op.CLOSE then return false, false
	elseif op == Op.GETUPVSELF or op == Op.GETUPV2 then return false, reg == a or reg == a + 1
	elseif op == Op.MOVE2 then return reg == b or reg == c, reg == a or reg == a + 1
	elseif op == Op.GETFIELD2 then
		local packed = c
		return reg == b or reg == packed % 16, reg == a or reg == a + 1
	elseif op == Op.EQKJF or op == Op.LTKJF or op == Op.LEKJF then
		return reg == a, reg == a
	elseif op == Op.TYPEEQ then
		return reg == b, reg == a
	elseif op == Op.ADDLOOP then
		return reg == a or reg == b or inRange(a + 1, a + 3), reg == a
	elseif op == Op.MULSETTABLOOP then
		return reg == a or reg == b, reg == b
	elseif op == Op.TABADDLOOP then
		return reg == a or reg == b, reg == a or reg == a + 1
	elseif op == Op.MULKMODADDLOOP then
		local sum, src = a % 16, b % 16
		return reg == sum or reg == src, reg == sum or reg == sum + 1
	elseif op == Op.MODKADDK or op == Op.MULKMODK then
		return reg == b, reg == a
	elseif op == Op.GETUPVFIELD then
		return false, reg == a
	elseif op == Op.CALL1 or op == Op.CALLU1SUB then
		-- MOVE a+1,s; CALL a,2,c: the copy reads s, the call writes a and a+1.
		return reg == a or reg == b, reg == a or reg == a + 1
	elseif op == Op.CALL0 then
		-- MOVE a,b; CALL a,1,c: the copy reads b and writes a, and the call
		-- writes its c-1 results from a up.
		return reg == b, reg == a or (c > 1 and reg >= a and reg <= a + c - 2)
	elseif op == Op.CALLG1 then
		return reg == a, reg == a or reg == a + 1
	elseif op == Op.SELFCALL1 then
		local packed = c
		local src = (packed - packed % 16) / 16
		return reg == b or reg == src, reg == a or reg == a + 1 or reg == a + 2
	elseif op == Op.CALLG or op == Op.CALLU then
		local nb, nc = c % 16, (c - c % 16) / 16
		if nc == 0 then return true, true end   -- dynamic results: assume worst
		local reads = nb > 0 and reg >= a + 1 and reg <= a + nb - 1 or false
		local writes = reg == a or (nc > 1 and reg >= a and reg <= a + nc - 2)
		return reads, writes
	elseif op == Op.TABADD then return reg == a or reg == b or reg == c, reg == a
	elseif op == Op.MULSETTAB then return reg == a or reg == b, false
	end
	-- Unknown: assume it both reads and writes, which keeps the register live.
	return true, true
end

---@param ops table
---@param pc integer
---@param count integer
---@return integer[] successors  pcs, 1-based
local function successorsOf(ops, pc, count)
	local ins = ops[pc]
	local op = ins[1]
	local target = pc + 1 + ins[3]
	local list = {}
	if op == Op.JMP then
		list[1] = target
	elseif op == Op.JF or op == Op.FPREP or op == Op.FLOOP
	    or op == Op.FFLOOP or op == Op.JNIL or op == Op.JT then
		list[1] = pc + 1
		list[2] = target
	elseif op == Op.EQKJF or op == Op.LTKJF or op == Op.LEKJF or op == Op.ADDLOOP then
		list[1] = pc + 1
		list[2] = pc + 1 + ins[4]
	elseif op == Op.TYPEEQ then
		local packed = ins[4]
		list[1] = pc + 1
		list[2] = pc + 1 + (packed - packed % 16) / 16
	elseif op == Op.RET then
		-- no successors
	else
		list[1] = pc + 1
	end
	return list
end

--- Whether `reg` may be read before it is next written, starting at `from`.
---@param ops table
---@param count integer
---@param reg integer
---@return table<integer, boolean> liveIn
local function liveInFor(ops, count, reg)
	local live = {}
	local changed = true
	while changed do
		changed = false
		for pc = count, 1, -1 do
			local reads, writes = regReadWrite(ops[pc], reg)
			local out = false
			local succ = successorsOf(ops, pc, count)
			for k = 1, #succ do
				local s = succ[k]
				if s >= 1 and s <= count and live[s] then out = true break end
			end
			local value = reads or (not writes and out)
			if (live[pc] or false) ~= value then
				live[pc] = value
				changed = true
			end
		end
	end
	return live
end

--- The GETTAB/ADD pairs whose scratch register dies at the add.
---@param proto lj.Proto
---@param ops table
---@param count integer
---@param targets table<integer, boolean>
---@return integer removedCount
local function tabAddSet(proto, ops, count, targets)
	local cache = {}
	local function live(reg)
		local l = cache[reg]
		if not l then l = liveInFor(ops, count, reg) cache[reg] = l end
		return l
	end
	local fused = {}
	for i = 1, count - 1 do
		local first, second = ops[i], ops[i + 1]
		if first[1] == Op.GETTAB and second[1] == Op.ADD
		   and second[2] == second[3] and second[4] == first[2]
		   and first[2] ~= second[2] and not targets[i + 1] then
			local t = first[2]
			if not (proto.captured and proto.captured[t]) and not live(t)[i + 2] then
				fused[#fused + 1] = i
			end
		end
	end
	if #fused == 0 then return 0 end
	local removed = {}
	for _, i in ipairs(fused) do
		ops[i] = { Op.TABADD, ops[i + 1][2], ops[i][3], ops[i][4] }
		removed[i + 1] = true
	end
	compact(proto, ops, count, removed, #fused)
	return #fused
end

--- The GETFIELD/GETFIELD pairs that read the same key into a and a+1: the
--- method-call chain's `p.x` / `o.x` reads, one dispatch instead of two.
---@param proto lj.Proto
---@param ops table
---@param count integer
---@param targets table<integer, boolean>
---@return integer removedCount
local function fieldPairSet(proto, ops, count, targets)
	local fused = {}
	for i = 1, count - 1 do
		local first, second = ops[i], ops[i + 1]
		if first[1] == Op.GETFIELD and second[1] == Op.GETFIELD
		   and second[2] == first[2] + 1 and second[4] == first[4]
		   and second[3] >= 1 and second[3] <= 15
		   and first[4] >= 1 and first[4] <= 15
		   and not targets[i + 1] then
			fused[#fused + 1] = i
		end
	end
	if #fused == 0 then return 0 end
	local removed = {}
	for _, i in ipairs(fused) do
		ops[i] = { Op.GETFIELD2, ops[i][2], ops[i][3],
			ops[i + 1][3] + ops[i][4] * 16 }
		removed[i + 1] = true
	end
	compact(proto, ops, count, removed, #fused)
	return #fused
end

--- The MULK/SETTAB pairs whose scratch dies at the store: `t[i] = i * 2` is
--- one op.  Both halves read the key register, so the pair's order is exact
--- only when the scratch is neither the key nor the table.
---@param proto lj.Proto
---@param ops table
---@param count integer
---@param targets table<integer, boolean>
---@return integer removedCount
local function mulSetTabSet(proto, ops, count, targets)
	local cache = {}
	local function live(reg)
		local l = cache[reg]
		if not l then l = liveInFor(ops, count, reg) cache[reg] = l end
		return l
	end
	local fused = {}
	for i = 1, count - 1 do
		local first, second = ops[i], ops[i + 1]
		if first[1] == Op.MULK and second[1] == Op.SETTAB
		   and second[3] == first[3] and second[4] == first[2]
		   and first[2] ~= second[2] and first[2] ~= first[3]
		   and not targets[i + 1] then
			local t = first[2]
			if not (proto.captured and proto.captured[t]) and not live(t)[i + 2] then
				fused[#fused + 1] = i
			end
		end
	end
	if #fused == 0 then return 0 end
	local removed = {}
	for _, i in ipairs(fused) do
		ops[i] = { Op.MULSETTAB, ops[i + 1][2], ops[i][3], ops[i][4] }
		removed[i + 1] = true
	end
	compact(proto, ops, count, removed, #fused)
	return #fused
end


-- ============================================================================
-- Value fusions
-- ============================================================================

-- UPVADD replaces a fixed triple, and FIELDADD/FIELDMUL a fixed pair.  Neither
-- packs a branch offset, so each commits in one pass: mark the consumed ops,
-- rewrite the head, and compact (which remaps every jump and byte-branch
-- offset through the removal).  The loop-body pass below runs after these, so
-- its packed offsets still see the final layout.

-- The pair's second result register (a+1) loses its write once GETFIELD2 and
-- the arithmetic merge, so it must be dead after the pair and must not be an
-- open upvalue.

--- Reject a candidate when the GETFIELD2 scratch is still read later.
---@return boolean dead
local function scratchDead(proto, ops, count, reg, after)
	if proto.captured and proto.captured[reg] then return false end
	local live = liveInFor(ops, count, reg)
	return not live[after]
end

--- GETUPV a,up; ADDK a,a,k; SETUPV up,a -> UPVADD a,up,k.
---@return integer fusedCount
local function upvAddSet(proto, ops, count, targets)
	local candidates = {}
	for i = 1, count - 2 do
		local get, add, set = ops[i], ops[i + 1], ops[i + 2]
		if get[1] == Op.GETUPV and add[1] == Op.ADDK and set[1] == Op.SETUPV
		   and add[2] == get[2] and add[3] == get[2]
		   and set[2] == get[3] and set[3] == get[2]
		   and not targets[i + 1] and not targets[i + 2] then
			candidates[#candidates + 1] = { i = i, a = get[2], up = get[3], k = add[4] }
		end
	end
	if #candidates == 0 then return 0 end
	local removed = {}
	for _, c in ipairs(candidates) do
		removed[c.i + 1] = true
		removed[c.i + 2] = true
		ops[c.i] = { Op.UPVADD, c.a, c.up, c.k }
	end
	compact(proto, ops, count, removed, #candidates * 2)
	return #candidates
end

--- NEWTAB a,0,2; SETFIELD a,v1,k1; SETFIELD a,v2,k2
---   -> NEWTAB2 a,(v1|k1<<4),(v2|k2<<4).
--- The table is fresh and unshared, so the two raw field stores cannot meet a
--- metamethod; only the named fields are kept, so no array part may be asked
--- for and the hash part must be exactly the two keys.
---@return integer fusedCount
local function newTab2Set(proto, ops, count, targets)
	local fused = {}
	for i = 1, count - 2 do
		local new, s1, s2 = ops[i], ops[i + 1], ops[i + 2]
		if new[1] == Op.NEWTAB and new[3] == 0 and new[4] == 2
		   and s1[1] == Op.SETFIELD and s2[1] == Op.SETFIELD
		   and s1[2] == new[2] and s2[2] == new[2]
		   and s1[3] <= 15 and s2[3] <= 15
		   and s1[4] <= 15 and s2[4] <= 15
		   and not targets[i + 1] and not targets[i + 2] then
			fused[#fused + 1] = { i = i, a = new[2],
				c1 = s1[3] + s1[4] * 16, c2 = s2[3] + s2[4] * 16 }
		end
	end
	if #fused == 0 then return 0 end
	local removed = {}
	for _, f in ipairs(fused) do
		removed[f.i + 1] = true
		removed[f.i + 2] = true
		ops[f.i] = { Op.NEWTAB2, f.a, f.c1, f.c2 }
	end
	compact(proto, ops, count, removed, #fused * 2)
	return #fused
end

--- GETFIELD2 a,b,(d|k<<4); ADD|MUL a,a,a+1 -> FIELDADD|FIELDMUL a,b,(d|k<<4).
---@return integer fusedCount
local function fieldArithSet(proto, ops, count, targets)
	local candidates = {}
	for i = 1, count - 1 do
		local get, arith = ops[i], ops[i + 1]
		local kind
		if arith[1] == Op.ADD then kind = Op.FIELDADD
		elseif arith[1] == Op.MUL then kind = Op.FIELDMUL
		else kind = nil end
		if kind and get[1] == Op.GETFIELD2
		   and arith[2] == get[2] and arith[3] == get[2] and arith[4] == get[2] + 1
		   and not targets[i + 1]
		   and scratchDead(proto, ops, count, get[2] + 1, i + 2) then
			candidates[#candidates + 1] = { i = i, fused = { kind, get[2], get[3], get[4] } }
		end
	end
	if #candidates == 0 then return 0 end
	local removed = {}
	for _, c in ipairs(candidates) do
		removed[c.i + 1] = true
		ops[c.i] = c.fused
	end
	compact(proto, ops, count, removed, #candidates)
	return #candidates
end

-- ============================================================================
-- Loop-body fusions
-- ============================================================================

-- The last three fusions fold a loop body's store or accumulator step into the
-- numeric-for back edge:
--
--   MULSETTAB a,b,k; FFLOOP b,off      -> MULSETTABLOOP a,b,(k | ((off+8)<<4))
--   TABADD a,b,key;  FFLOOP a+1,off    -> TABADDLOOP a,b,(key | ((off+8)<<4))
--   MULKMODK t,b,(k1|k2<<4); ADDLOOP a,t,off
--                                      -> MULKMODADDLOOP (a | ((off+8)<<4)),
--                                         (b | (k1<<4)), k2
--
-- The branch is one nibble biased by 8, so only offsets in -8..7 fit, and a
-- candidate is kept only when the compacted layout keeps it there.  These
-- consume ops the passes above emit, so this pass runs last: nothing after it
-- compacts, which is what keeps the packed offsets valid.
--
-- MULKMODADDLOOP also drops the multiply's scratch register (the ADDLOOP read
-- it), so that register must be dead on both successors of the back edge.
--
--@param proto lj.Proto
---@param ops table
---@param count integer
---@param targets table<integer, boolean>
---@return integer removedCount
local function loopBodySet(proto, ops, count, targets)
	local candidates = {}
	local liveCache = {}
	local function live(reg)
		local l = liveCache[reg]
		if not l then l = liveInFor(ops, count, reg) liveCache[reg] = l end
		return l
	end
	local function offer(i, target, fused, deadReg, deadTarget)
		if targets[i + 1] then return end
		if target < 1 or target > count + 1 or target == i + 1 then return end
		if deadReg ~= nil then
			if (proto.captured and proto.captured[deadReg]) then return end
			local l = live(deadReg)
			if l[i + 2] or (deadTarget and l[deadTarget]) then return end
		end
		candidates[#candidates + 1] = { i = i, target = target, fused = fused }
	end
	for i = 1, count - 1 do
		local first, second = ops[i], ops[i + 1]
		if loopBodyStoreFusion and first[1] == Op.MULSETTAB and second[1] == Op.FFLOOP
		   and second[2] == first[3] and first[3] >= 1 and first[3] <= 15
		   and first[4] >= 1 and first[4] <= 15 then
			-- The counter doubles as the key, so the loop base is b.
			offer(i, i + 2 + second[3],
				{ kind = "settab", a = first[2], b = first[3], k = first[4] })
		elseif loopBodyStoreFusion and first[1] == Op.TABADD and second[1] == Op.FFLOOP
		   and second[2] == first[2] + 1 and first[4] >= 1 and first[4] <= 15 then
			offer(i, i + 2 + second[3],
				{ kind = "tabadd", a = first[2], b = first[3], k = first[4] })
		elseif first[1] == Op.MULKMODK and second[1] == Op.ADDLOOP
		   and second[3] == first[2] then
			local packed = first[4]
			local k1, k2 = packed % 16, (packed - packed % 16) / 16
			local sum, src = second[2], first[3]
			local target = i + 2 + second[4]
			if sum >= 1 and sum <= 15 and src >= 1 and src <= 15
			   and k1 >= 1 and k1 <= 15 and k2 >= 1 and k2 <= 15 then
				offer(i, target,
					{ kind = "mkmadd", a = sum, b = src, k1 = k1, k2 = k2 },
					first[2], target)
			end
		end
	end
	if #candidates == 0 then return 0 end

	local keep = {}
	for _, c in ipairs(candidates) do keep[c] = true end
	while true do
		local removed, mapping, nextPath = {}, {}, 1
		for _, c in ipairs(candidates) do
			if keep[c] then removed[c.i + 1] = true end
		end
		for path = 1, count do
			if not removed[path] then
				mapping[path] = nextPath
				nextPath = nextPath + 1
			end
		end
		mapping[count + 1] = nextPath

		local offsets, dropped = {}, false
		for _, c in ipairs(candidates) do
			if keep[c] then
				local target = mapping[c.target]
				local offset = target and (target - mapping[c.i] - 1)
				if offset and offset >= -8 and offset <= 7 then
					offsets[c] = offset
				else
					keep[c] = false
					dropped = true
				end
			end
		end
		if not dropped then
			local removedCount = 0
			for _, c in ipairs(candidates) do
				if keep[c] then
					local off = offsets[c] + 8
					local f = c.fused
					local fused
					if f.kind == "settab" then
						fused = { Op.MULSETTABLOOP, f.a, f.b, f.k + off * 16 }
					elseif f.kind == "tabadd" then
						fused = { Op.TABADDLOOP, f.a, f.b, f.k + off * 16 }
					else
						fused = { Op.MULKMODADDLOOP, f.a + off * 16,
							f.b + f.k1 * 16, f.k2 }
					end
					ops[c.i] = fused
					removedCount = removedCount + 1
				end
			end
			if removedCount > 0 then compact(proto, ops, count, removed, removedCount) end
			return removedCount
		end
	end
end

-- ============================================================================
-- Driver
-- ============================================================================

local M = {}

-- Embedded bundles opt in from src/init.lua.  User bytecode keeps the
-- historical instruction stream, so the golden bytecode tests and the JIT's
-- existing op patterns are unchanged.  The call superinstructions above are
-- not behind this flag: they are emitted for every chunk unless LJ_NOCALLFUSE
-- is set.
M.fuseEnabled = false

function M.enableFusion() M.fuseEnabled = true end


--- Recompute the set of jump targets after a compaction.
---@param ops table
---@param count integer
---@return table<integer, boolean>
local function jumpTargets(ops, count)
	local targets = {}
	for path = 1, count do
		local ins = ops[path]
		if JUMP[ins[1]] then targets[targetOf(ins, path)] = true end
	end
	return targets
end

---@param proto lj.Proto
---@return integer removed  instructions dropped from this proto
local function optimizeProto(proto)
	local count = proto.opCount or 0
	if count == 0 then return 0 end
	local ops = proto.ops
	threadJumps(ops, count)
	local removed, removedCount = deadSet(ops, count, proto.captured, jumpTargets(ops, count))
	if removedCount > 0 then compact(proto, ops, count, removed, removedCount) end

	-- These two drop a write and need real liveness, so they run on the
	-- primitive stream before any other fusion changes the op shapes.
	if callFusion and fieldPairFusion then
		count = proto.opCount or 0
		removedCount = removedCount + fieldPairSet(proto, ops, count, jumpTargets(ops, count))
	end
	if callFusion and tabAddFusion then
		count = proto.opCount or 0
		removedCount = removedCount + tabAddSet(proto, ops, count, jumpTargets(ops, count))
	end
	if callFusion and mulSetTabFusion then
		count = proto.opCount or 0
		removedCount = removedCount + mulSetTabSet(proto, ops, count, jumpTargets(ops, count))
	end
	if callFusion and upvAddFusion then
		count = proto.opCount or 0
		removedCount = removedCount + upvAddSet(proto, ops, count, jumpTargets(ops, count))
	end
	if callFusion and fieldArithFusion then
		count = proto.opCount or 0
		removedCount = removedCount + fieldArithSet(proto, ops, count, jumpTargets(ops, count))
	end
	if callFusion and newTab2Fusion then
		count = proto.opCount or 0
		removedCount = removedCount + newTab2Set(proto, ops, count, jumpTargets(ops, count))
	end
	if callFusion and compareFusion then
		count = proto.opCount or 0
		local cmpLive
		local function scanCmpBranch(scanOps, i, targets, out)
			local first, second = scanOps[i], scanOps[i + 1]
			local op = first[1]
			if (op == Op.LTK or op == Op.LEK) and second[1] == Op.JF
			   and second[2] == first[2] and not targets[i + 1] then
				-- first[2] is the destination whose write the fused op drops
				-- (that is the register liveness must clear), while the value
				-- the fused comparison reads is first[3].
				local dst, src = first[2], first[3]
				if not cmpLive then cmpLive = {} end
				local l = cmpLive[dst]
				if not l then l = liveInFor(scanOps, count, dst) cmpLive[dst] = l end
				-- The JF has two successors: the boolean must be dead down
				-- both, or dropping its write changes the taken path.
				local target = i + 2 + second[3]
				if not (proto.captured and proto.captured[dst])
				   and not l[i + 2] and not l[target] then
					if target >= 1 and target <= count + 1 and target ~= i + 1 then
						out[#out + 1] = { i = i, target = target,
							fused = { op == Op.LTK and Op.LTKJF or Op.LEKJF,
								src, first[4], 0 } }
					end
				end
			end
		end
		removedCount = removedCount + byteBranchSet(proto, ops, count,
			jumpTargets(ops, count), scanCmpBranch)
	end

	if callFusion then
		count = proto.opCount or 0
		local fused, fusedCount = superFuseSet(ops, count, jumpTargets(ops, count))
		if fusedCount > 0 then
			compact(proto, ops, count, fused, fusedCount)
			removedCount = removedCount + fusedCount
		end
	end

	if M.fuseEnabled then
		count = proto.opCount or 0
		local fused, fusedCount = fuseSet(ops, count, jumpTargets(ops, count))
		if fusedCount > 0 then
			compact(proto, ops, count, fused, fusedCount)
			removedCount = removedCount + fusedCount
		end
	end

	-- Last: these branch offsets are one byte, so every other removal that
	-- could shift them has already happened.
	if callFusion and packFusion then
		count = proto.opCount or 0
		removedCount = removedCount + byteBranchSet(proto, ops, count,
			jumpTargets(ops, count), scanEqkBranch)
	end
	if callFusion and addLoopFusion then
		count = proto.opCount or 0
		removedCount = removedCount + byteBranchSet(proto, ops, count,
			jumpTargets(ops, count), scanAddLoop)
	end
	if callFusion and packFusion and typeEqFusion then
		-- It consumes a CALLG1 and the EQKJF the passes above emit, and its
		-- 4-bit offset must survive every other removal.
		count = proto.opCount or 0
		removedCount = removedCount + typeEqSet(proto, ops, count, jumpTargets(ops, count))
	end
	if callFusion and loopBodyFusion then
		-- Very last: nothing after it compacts, so its packed nibble offsets
		-- stay valid, and its inputs (MULSETTAB/TABADD/MULKMODK/ADDLOOP) all
		-- exist by now.
		count = proto.opCount or 0
		removedCount = removedCount + loopBodySet(proto, ops, count, jumpTargets(ops, count))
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

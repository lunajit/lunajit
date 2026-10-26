-- jit.expand — lower the interpreter's call superinstructions back to the
-- ordinary opcode pairs before the x86 code generator analyses a chunk.
--
-- The compiler emits CALLG/CALL1/GETUPVFIELD for every chunk to make the
-- interpreter cheaper.  The JIT's analysis and emit tables deliberately know
-- the original pair for each shape, so the JIT sees the exact historical
-- instruction stream and needs no new guard/emit cases.  The original
-- serialized bytecode is untouched; this is a compile-time view.
--
-- Jump targets are recomputed in the expanded stream.  A fused op is never a
-- jump target's *second* half (the compiler's fusion pass rejects that), so
-- mapping the old first-half target to the new first-half instruction is
-- exact.

local opcode = require("lj.jit.opcode")
local Op = opcode.Op

local M = {}

--- The register one past the chunk's own, for a lowering that must materialize
--- a value the fused op kept implicit.  Analysis sizes the JIT frame from the
--- expanded ops, so the slot exists there; the bytecode never touches it.
---@param proto? table
---@return number
local function scratchRegister(proto)
	local scratch = proto and proto.numRegs or 0
	if scratch <= 0 or scratch > 250 then
		error("jit: fused superinstruction needs the chunk's numRegs", 0)
	end
	return scratch
end

local function isJump(op)
	return op == Op.JMP or op == Op.JF or op == Op.FPREP or op == Op.FLOOP
		or op == Op.FFLOOP or op == Op.JNIL or op == Op.JT or op == Op.EQKJF
		or op == Op.ADDLOOP or op == Op.TYPEEQ
		or op == Op.LTKJF or op == Op.LEKJF
		or op == Op.MULSETTABLOOP or op == Op.TABADDLOOP
		or op == Op.MULKMODADDLOOP
end

--- Expands the call superinstructions in `ops` and remaps jump offsets.
---@param ops table
---@return table expanded
---@return table<number, number> map  old path -> new path
---@return table<number, number> rev  new path -> the old op that owns it
function M.ops(ops, proto)
	local out, map = {}, {}
	local oldCount = #ops
	for i = 1, oldCount do
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		map[i] = #out + 1
		if op == Op.CALLG then
			-- CALLG a,constant,shape; the shape nibbles are nargs+1 and
			-- nres+1 (the compiler's encoding).
			local shape = c
			local nargs = shape % 16
			local nres = math.floor(shape / 16)
			out[#out + 1] = { Op.GETFIELD, a, 0, b }
			out[#out + 1] = { Op.CALL, a, nargs, nres }
		elseif op == Op.CALL1 then
			out[#out + 1] = { Op.MOVE, a + 1, b, 0 }
			out[#out + 1] = { Op.CALL, a, 2, c }
		elseif op == Op.GETUPVFIELD then
			out[#out + 1] = { Op.GETUPV, a, b, 0 }
			out[#out + 1] = { Op.GETFIELD, a, a, c }
		elseif op == Op.CALLG1 then
			out[#out + 1] = { Op.GETFIELD, a, 0, b }
			out[#out + 1] = { Op.MOVE, a + 1, c, 0 }
			out[#out + 1] = { Op.CALL, a, 2, 2 }
		elseif op == Op.CALLU then
			local shape = c
			out[#out + 1] = { Op.GETUPV, a, b, 0 }
			out[#out + 1] = { Op.CALL, a, shape % 16, math.floor(shape / 16) }
		elseif op == Op.CALLU1SUB then
			local src, kval = c % 16, math.floor(c / 16)
			out[#out + 1] = { Op.GETUPV, a, b, 0 }
			out[#out + 1] = { Op.SUBK, a + 1, src, kval }
			out[#out + 1] = { Op.CALL, a, 2, 2 }
		elseif op == Op.SELFCALL1 then
			local kval, src = c % 16, math.floor(c / 16)
			out[#out + 1] = { Op.SELF, a, b, kval }
			out[#out + 1] = { Op.MOVE, a + 2, src, 0 }
			out[#out + 1] = { Op.CALL, a, 3, 2 }
		elseif op == Op.MODKADDK then
			local k1, k2 = c % 16, math.floor(c / 16)
			out[#out + 1] = { Op.MODK, a, b, k1 }
			out[#out + 1] = { Op.ADDK, a, a, k2 }
		elseif op == Op.MULKMODK then
			local k1, k2 = c % 16, math.floor(c / 16)
			out[#out + 1] = { Op.MULK, a, b, k1 }
			out[#out + 1] = { Op.MODK, a, a, k2 }
		elseif op == Op.EQKJF then
			out[#out + 1] = { Op.EQK, a, a, b }
			out[#out + 1] = { Op.JF, a, 0, 0 }
		elseif op == Op.ADDLOOP then
			out[#out + 1] = { Op.ADD, a, a, b }
			out[#out + 1] = { Op.FFLOOP, a + 1, 0, 0 }
		elseif op == Op.TABADD then
			-- R[a] = R[a] + R[b][R[c]]: the lookup goes to scratch, then the
			-- add reads it.  Writing it to R[a] first would lose the lhs.
			local scratch = scratchRegister(proto)
			out[#out + 1] = { Op.GETTAB, scratch, b, c }
			out[#out + 1] = { Op.ADD, a, a, scratch }
		elseif op == Op.GETFIELD2 then
			local k, d = math.floor(c / 16), c % 16
			out[#out + 1] = { Op.GETFIELD, a, b, k }
			out[#out + 1] = { Op.GETFIELD, a + 1, d, k }
		elseif op == Op.MULSETTAB then
			local scratch = (proto and proto.numRegs and proto.numRegs > 0)
				and proto.numRegs + 1 or 255
			if scratch > 255 then error("jit: MULSETTAB needs a scratch register", 0) end
			out[#out + 1] = { Op.MULK, scratch, b, c }
			out[#out + 1] = { Op.SETTAB, a, b, scratch }
		elseif op == Op.MULSETTABLOOP then
			local k, off = c % 16, math.floor(c / 16) - 8
			local scratch = scratchRegister(proto)
			out[#out + 1] = { Op.MULK, scratch, b, k }
			out[#out + 1] = { Op.SETTAB, a, b, scratch }
			out[#out + 1] = { Op.FFLOOP, b, off, 0 }
		elseif op == Op.TABADDLOOP then
			local key, off = c % 16, math.floor(c / 16) - 8
			local scratch = scratchRegister(proto)
			out[#out + 1] = { Op.GETTAB, scratch, b, key }
			out[#out + 1] = { Op.ADD, a, a, scratch }
			out[#out + 1] = { Op.FFLOOP, a + 1, off, 0 }
		elseif op == Op.MULKMODADDLOOP then
			local sum, src = a % 16, b % 16
			local k1, k2 = math.floor(b / 16), c % 16
			local off = math.floor(a / 16) - 8
			local scratch = scratchRegister(proto)
			out[#out + 1] = { Op.MULK, scratch, src, k1 }
			out[#out + 1] = { Op.MODK, scratch, scratch, k2 }
			out[#out + 1] = { Op.ADD, sum, sum, scratch }
			out[#out + 1] = { Op.FFLOOP, sum + 1, off, 0 }
		elseif op == Op.CALL0 then
			out[#out + 1] = { Op.MOVE, a, b, 0 }
			out[#out + 1] = { Op.CALL, a, 1, c }
		elseif op == Op.NEWTAB2 then
			local v1, k1 = b % 16, math.floor(b / 16)
			local v2, k2 = c % 16, math.floor(c / 16)
			out[#out + 1] = { Op.NEWTAB, a, 0, 2 }
			out[#out + 1] = { Op.SETFIELD, a, v1, k1 }
			out[#out + 1] = { Op.SETFIELD, a, v2, k2 }
		elseif op == Op.UPVADD then
			out[#out + 1] = { Op.GETUPV, a, b, 0 }
			out[#out + 1] = { Op.ADDK, a, a, c }
			out[#out + 1] = { Op.SETUPV, b, a, 0 }
		elseif op == Op.FIELDADD or op == Op.FIELDMUL then
			local k, d = math.floor(c / 16), c % 16
			out[#out + 1] = { Op.GETFIELD, a, b, k }
			out[#out + 1] = { Op.GETFIELD, a + 1, d, k }
			out[#out + 1] = { op == Op.FIELDADD and Op.ADD or Op.MUL, a, a, a + 1 }
		elseif op == Op.LTKJF or op == Op.LEKJF then
			-- The fused op compares R[a] and writes nothing (the compiler
			-- proved its result register dead), so the expansion cannot reuse
			-- R[a] for the boolean: that is the compared value, which stays
			-- live here.  Use the register one past the frame's own as scratch;
			-- analysis sizes the frame from the expanded ops, so it covers it,
			-- and the bytecode never touches it.
			local scratch = scratchRegister(proto)
			local cmp = op == Op.LTKJF and Op.LTK or Op.LEK
			out[#out + 1] = { cmp, scratch, a, b }
			out[#out + 1] = { Op.JF, scratch, 0, 0 }
		elseif op == Op.TYPEEQ then
			local typeConst
			if proto and proto.strs then
				for idx = 1, #proto.strs do
					if proto.strs[idx] == "type" then typeConst = idx break end
				end
			end
			if not typeConst then error("jit: TYPEEQ chunk has no 'type' constant", 0) end
			local kname, off = c % 16, math.floor(c / 16)
			out[#out + 1] = { Op.GETFIELD, a, 0, typeConst }
			out[#out + 1] = { Op.MOVE, a + 1, b, 0 }
			out[#out + 1] = { Op.CALL, a, 2, 2 }
			out[#out + 1] = { Op.EQK, a, a, kname }
			out[#out + 1] = { Op.JF, a, 0, 0 }
		else
			out[#out + 1] = ins
		end
	end
	map[oldCount + 1] = #out + 1

	-- Jumps carry a pc-relative offset from their own path.  Translate the
	-- old target through the map, then re-encode from the new path.
	for i = 1, oldCount do
		local ins = ops[i]
		if isJump(ins[1]) then
			-- The fused branch ops keep their offset in one byte: EQKJF and
			-- ADDLOOP as a signed byte in c, TYPEEQ as an unsigned 4-bit field
			-- in c's high nibble.  A plain jump keeps it in b (or the wide word).
			local jumpOff
			if ins[1] == Op.TYPEEQ then
				local packed = ins[4]
				jumpOff = (packed - packed % 16) / 16
			elseif ins[1] == Op.MULSETTABLOOP or ins[1] == Op.TABADDLOOP then
				-- The loop-body fusions keep (offset + 8) in c's high nibble.
				local packed = ins[4]
				jumpOff = (packed - packed % 16) / 16 - 8
			elseif ins[1] == Op.MULKMODADDLOOP then
				-- ... and this one in a's high nibble, with the sum in a's low.
				local packed = ins[2]
				jumpOff = (packed - packed % 16) / 16 - 8
			elseif ins[1] == Op.EQKJF or ins[1] == Op.ADDLOOP
			    or ins[1] == Op.LTKJF or ins[1] == Op.LEKJF then
				jumpOff = ins[4]
			else
				jumpOff = ins[3]
			end
			local oldTarget = i + 1 + jumpOff
			local newTarget = map[oldTarget] or (#out + 1)
			local at = map[i]
			if ins[1] == Op.EQKJF or ins[1] == Op.ADDLOOP or ins[1] == Op.TYPEEQ
			   or ins[1] == Op.LTKJF or ins[1] == Op.LEKJF
			   or ins[1] == Op.MULSETTABLOOP or ins[1] == Op.TABADDLOOP
			   or ins[1] == Op.MULKMODADDLOOP then
				-- The expanded branch/loop is the last instruction; rewrite it.
				local jf = at + (ins[1] == Op.TYPEEQ and 4
					or ins[1] == Op.MULKMODADDLOOP and 3
					or (ins[1] == Op.MULSETTABLOOP or ins[1] == Op.TABADDLOOP) and 2
					or 1)
				local offset = newTarget - (jf + 1)
				if offset < -32768 or offset > 32767 then
					error("jit: expanded fused loop offset out of range", 0)
				end
				out[jf][3] = offset
			else
				local offset = newTarget - (at + 1)
				if offset < -32768 or offset > 32767 then
					error(string.format("jit: expanded jump out of range op=%d at=%d oldTarget=%d newTarget=%d out=%d", ins[1], at, oldTarget, newTarget, #out), 0)
				end
				out[at] = { ins[1], ins[2], offset, ins[4] }
			end
		end
	end

	-- Reverse map: every expanded pc names the original op that produced it.
	-- A region's bail returns a pc to the interpreter, which runs in the
	-- original space; resuming at the *start* of the fused op is what keeps a
	-- half-applied prelude from being observable.
	local rev = {}
	for i = 1, oldCount do
		local from, stop = map[i], (map[i + 1] or (#out + 1)) - 1
		for p = from, stop do rev[p] = i end
	end
	return out, map, rev
end

return M

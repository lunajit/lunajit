-- Recorder extension: arithmetic, bitwise (aborts today), comparisons and
-- branches, and the FOR/LOOP closing ops.
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.  Uses
-- only the documented core API (see the header comment there).

return function(R)
	local T, GUARD = R.T, R.GUARD

	local ARITH = {
		ADD = true, SUB = true, MUL = true, DIV = true, MOD = true, POW = true,
		IDIV = true,
	}
	local ARITH_OP = { ADD = "ADD", SUB = "SUB", MUL = "MUL", DIV = "DIV" }
	local HELPER = { MOD = "fmod", POW = "pow" }

	--- Arithmetic on the bytecode operand shapes.  INT+INT ADD/SUB go through
	--- narrow.arith (ADDOV/SUBOV with an overflow exit); everything else is a
	--- NUM operation after an exact INT -> NUM conversion.
	local function recordArith(J, ins, name, shape, a, b, c)
		local x, y
		if shape == "VV" then
			x, y = R.numRef(J, b), R.numRef(J, c)
		elseif shape == "VK" then
			x = R.numRef(J, b)
			local kv = R.vm.k(J.fn, c)
			if type(kv) ~= "number" then R.fail("arith") end
			y = R.narrow.numConst(J, kv, x)
		else -- KV
			local kv = R.vm.k(J.fn, b)
			if type(kv) ~= "number" then R.fail("arith") end
			y = R.numRef(J, c)
			x = R.narrow.numConst(J, kv, y)
		end
		local IR = J.J
		local r = R.narrow.arith(J, J.pci, name, x, y)
		if r == nil then
			x, y = R.toNum(J, x), R.toNum(J, y)
			if name == "IDIV" then
				r = R.emit(J, "FPMATH", T.NUM,
					R.emit(J, "DIV", T.NUM, x, y), R.IR.FPM.FLOOR)
			elseif HELPER[name] then
				if IR:isconst(x) and IR:isconst(y) then
					r = R.emit(J, name, T.NUM, x, y)
				else
					r = R.emit(J, "CALLN", T.NUM, x, y)
					IR.helper[r] = HELPER[name]
				end
			else
				r = R.emit(J, ARITH_OP[name], T.NUM, x, y)
			end
		end
		if not r then R.fail("arith") end
		R.setslot(J, a, r)
	end

	local function recordUnm(J, a, d)
		local r = R.emit(J, "NEG", T.NUM, R.numSlot(J, d))
		if not r then R.fail("arith") end
		R.setslot(J, a, r)
	end

	-- ---------------------------------------------------------- comparisons

	--- Emit the guard asserting the comparison's recorded direction.  `pos` is
	--- the IR op for the bytecode's own condition; its negation is used when the
	--- JMP was not taken.  Guards resume at the compare instruction itself, so
	--- the interpreter re-evaluates it and takes its own branch -- exact for
	--- NaN, since ISGE/ISGT are the NaN-correct negations.
	local function cmpGuard(J, pc, pos, neg, x, y, taken)
		local IR = J.J
		local tx, ty = R.basetype(IR.t[x]), R.basetype(IR.t[y])
		if tx == T.CDATA or ty == T.CDATA then R.fail("cdataeq") end
		local numeric = (tx == T.NUM or tx == T.INT)
			and (ty == T.NUM or ty == T.INT)
		if numeric then
			local op = taken and pos or neg
			if tx == T.INT and ty == T.INT then
				R.guard(J, pc, op, T.INT + GUARD, x, y)
			else
				R.guard(J, pc, op, T.NUM + GUARD, R.toNum(J, x), R.toNum(J, y))
			end
			return
		end
		-- Object identity: meaningful only as equality, with equal classes.
		if pos ~= "EQ" and pos ~= "NE" then R.fail("cmp") end
		local op = taken and pos or neg
		if R.isPriType(IR.t[x]) and R.isPriType(IR.t[y]) then
			local r = R.guard(J, pc, op, T.NIL + GUARD, x, y)
			if not r then R.fail("cmp") end
			return
		end
		if tx ~= ty then
			-- Different classes are never equal.
			if op == "EQ" then R.fail("cmp") end
			return
		end
		R.guard(J, pc, op, tx + GUARD, x, y)
	end

	local POS = {
		ISLT = "LT", ISGE = "GE", ISLE = "LE", ISGT = "GT",
		ISEQV = "EQ", ISNEV = "NE", ISEQK = "EQ", ISNEK = "NE",
		ISLTK = "LT", ISGEK = "GE", ISLEK = "LE", ISGTK = "GT",
	}
	local NEG = {
		LT = "GE", GE = "LT", LE = "GT", GT = "LE", EQ = "NE", NE = "EQ",
	}

	--- Record a compare + JMP pair.  The interpreter folds a plain JMP (a == 0)
	--- into the compare, so the JMP is never dispatched; when it closes upvalues
	--- the compare falls into it, which this rejects.
	local function recordCmp(J, ins, op)
		local pci = J.pci
		local jins = R.vm.ins(J.fn, pci + 1)
		if R.opOf(jins) ~= R.O.JMP then R.fail("cmp") end
		if R.aOf(jins) ~= 0 then R.fail("uclo") end

		local name = R.opName(op)
		-- A truthiness or primitive-equality test is decided by the value's
		-- class, which the trace's guards already fix: whichever way the
		-- interpreter branched is the only possible one, so no guard is needed
		-- and the two directions are equally consistent.
		if name == "IST" or name == "ISF" or name == "ISTC" or name == "ISFC" then
			local r = R.getslot(J, R.dOf(ins))
			if name == "ISTC" or name == "ISFC" then R.setslot(J, R.aOf(ins), r) end
			return
		end

		if name == "ISEQP" or name == "ISNEP" then
			R.getslot(J, R.aOf(ins))
			return
		end

		local x, y, xv, yv
		local ai = R.aOf(ins)
		if name == "ISEQK" or name == "ISNEK" or name == "ISLTK"
			or name == "ISGEK" or name == "ISLEK" or name == "ISGTK" then
			x = R.getslot(J, ai)
			y = R.constRef(J, R.dOf(ins))
			xv = R.vm.slot(ai)
			yv = R.vm.k(J.fn, R.dOf(ins))
		else
			x = R.getslot(J, ai)
			y = R.getslot(J, R.dOf(ins))
			xv = R.vm.slot(ai)
			yv = R.vm.slot(R.dOf(ins))
		end
		local taken
		if name == "ISLT" or name == "ISLTK" then taken = xv < yv
		elseif name == "ISGE" or name == "ISGEK" then taken = not (xv < yv)
		elseif name == "ISLE" or name == "ISLEK" then taken = xv <= yv
		elseif name == "ISGT" or name == "ISGTK" then taken = not (xv <= yv)
		elseif name == "ISEQV" or name == "ISEQK" then taken = xv == yv
		elseif name == "ISNEV" or name == "ISNEK" then taken = xv ~= yv
		else R.fail("cmp") end
		local pos = POS[name]
		cmpGuard(J, pci, pos, NEG[pos], x, y, taken)
	end

	-- -------------------------------------------------------- loop closing

	--- Record FORL's semantics: idx = idx + step, then guard the range check.
	--- With narrowed INT slots the add is ADDOV (overflow exits at the FORL
	--- with the pre-add index, so the interpreter redoes it in doubles) and the
	--- compare is an INT compare.  The snapshot for the loop guard is taken
	--- with R[a] already holding the new index and R[a+3] still the last
	--- visible one, matching the interpreter's fall-through state.
	local function closeForl(J, pci, ins)
		local a = R.aOf(ins)
		local idx, limit, step, isInt = R.narrow.forVals(J, a)
		local newIdx
		if isInt then
			newIdx = R.guard(J, pci, "ADDOV", T.INT + GUARD, idx, step)
			if not newIdx then R.fail("arith") end
			R.setslot(J, a, newIdx)
			if not R.guard(J, pci + 1, J.forStepPos and "LE" or "GE",
				T.INT + GUARD, newIdx, limit) then
				R.fail("forleave")
			end
		else
			local stepv = R.vm.slot(a + 2)
			if type(stepv) ~= "number" or stepv == 0 or stepv ~= stepv then
				R.fail("forstep")
			end
			newIdx = R.emit(J, "ADD", T.NUM, idx, step)
			if not newIdx then R.fail("arith") end
			R.setslot(J, a, newIdx)
			if not R.guard(J, pci + 1, stepv > 0 and "LE" or "GE",
				T.NUM + GUARD, newIdx, limit) then
				R.fail("forleave")
			end
		end
		R.setslot(J, a + 3, newIdx)
		return 1
	end

	local function closeIterl(J, pci, ins)
		local a = R.aOf(ins)
		local v = R.getslot(J, a)
		local t = R.basetype(J.J.t[v])
		if t == T.NIL then R.fail("iterleave") end
		if not R.isPriType(J.J.t[v]) then R.setslot(J, a - 1, v) end
		return 1
	end

	--- A while/repeat loop's back edge has no semantics of its own: the exit
	--- test is recorded as a guard at the top of the body.
	local function closeLoop(J, pci, ins)
		return 1
	end

	R.close.FORL = closeForl
	R.close.ITERL = closeIterl
	R.close.LOOP = closeLoop

	-- --------------------------------------------------------- registration

	-- Every arithmetic op shape (ADDVV/ADDVK/..., SUBKV/DIVKV): the ISA table
	-- is the single source of truth, as in the old suffix dispatch.
	for _, spec in ipairs(R.ops) do
		local name = spec.name
		local suffix = name:sub(-2)
		if (suffix == "VV" or suffix == "VK" or suffix == "KV") then
			local base = name:sub(1, -3)
			if ARITH[base] then
				local bse, shp = base, suffix
				R.op[name] = function(J, ins, a, b, c, d)
					return recordArith(J, ins, bse, shp, a, b, c)
				end
			end
		end
	end

	-- Bitwise ops are not recorded yet: keep the abort reason equal to the
	-- opcode name, as the old generic fallback did.
	for _, name in ipairs({
		"BNOT", "BANDVV", "BANDVK", "BORVV", "BORVK", "BXORVV", "BXORVK",
		"SHLVV", "SHLVK", "SHRVV", "SHRVK", "SARVV", "SARVK",
	}) do
		local nm = name
		R.op[nm] = function(J) R.fail(nm) end
	end

	R.op.UNM = function(J, ins, a, b, c, d) return recordUnm(J, a, d) end

	for name in pairs(POS) do
		local nm = name
		R.op[nm] = function(J, ins) return recordCmp(J, ins, R.O[nm]) end
	end
	for _, name in ipairs({ "IST", "ISF", "ISTC", "ISFC", "ISEQP", "ISNEP" }) do
		local nm = name
		R.op[nm] = function(J, ins) return recordCmp(J, ins, R.O[nm]) end
	end

	R.op.JMP = function(J, ins, a, b, c, d)
		if a ~= 0 then R.fail("uclo") end
		local target = J.pci + 1 + d - 0x8000
		if target ~= J.loopPc and (target < J.lo or target > J.hi) then
			R.fail("loop-left")
		end
	end
end

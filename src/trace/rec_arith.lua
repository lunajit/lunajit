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
	local INT_MAX = 2147483647

	--- A multiplication by an integral constant is representable in INT when
	--- the other operand stays inside +-floor((2^31-1)/|k|); one unsigned range
	--- guard proves it, and ADDOV-style wrap arithmetic makes the check exact.
	--- Both-operand MULs (i * i) stay in NUM: narrowing them would exit on
	--- every large index.
	local function mulConst(J, x, y)
		local IR = J.J
		local kref, vref
		if IR:isconst(y) and IR.op[y] == R.OP.KINT then
			kref, vref = y, x
		elseif IR:isconst(x) and IR.op[x] == R.OP.KINT then
			kref, vref = x, y
		else
			return nil
		end
		if R.basetype(IR.t[vref]) ~= T.INT then return nil end
		local k = IR.kvals[kref]
		if k == 0 then return IR:kint(0) end
		if k == 1 then return vref end
		local ak = k < 0 and -k or k
		if ak < 2 then return nil end -- k == -1 can overflow INT_MIN
		local limit = R.floor(INT_MAX / ak)
		if limit < 1 then return nil end
		local t = R.emit(J, "ADD", T.INT, vref, IR:kint(limit))
		if not t then return nil end
		if not R.guard(J, J.pci, "ULE", T.INT + GUARD, t,
			IR:kint(2 * limit)) then
			return nil
		end
		return R.emit(J, "MUL", T.INT, vref, kref)
	end

	--- MOD of two INT refs.  A positive divisor makes floor-mod exact in
	--- int32 (the interpreter's integer fast path and its floor fallback agree
	--- there): a power-of-two divisor is a mask, another *constant* divisor is
	--- the backend's inline multiply-high floor-mod, and a variable divisor
	--- uses the modint helper (after a positive guard).  A non-positive
	--- divisor exits to the interpreter.
	local function modInt(J, x, y)
		local IR = J.J
		if IR:isconst(y) then
			local b = IR.kvals[y]
			if b <= 0 then return nil end
			-- A power of two is a mask (b is a positive int32 here, so the
			-- native bit operator stays inside the portable range).
			if b & (b - 1) == 0 then
				return R.emit(J, "BAND", T.INT, x, IR:kint(b - 1))
			end
			return R.emit(J, "MOD", T.INT, x, y)
		end
		R.guard(J, J.pci, "GT", T.INT + GUARD, y, IR:kint(0))
		local r = R.emit(J, "CALLN", T.INT, x, y)
		if not r then return nil end
		IR.helper[r] = "modint"
		return r
	end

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
		local r
		if name == "MUL" then r = mulConst(J, x, y)
		elseif name == "MOD" and R.basetype(IR.t[x]) == T.INT
			and R.basetype(IR.t[y]) == T.INT then
			r = modInt(J, x, y)
		end
		if r == nil then r = R.narrow.arith(J, J.pci, name, x, y) end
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

	-- ------------------------------------------------------------- bitwise
	-- lj's bit operators are 64-bit integer operations on numbers (vm/rt.h:
	-- bitSlow/bitResult).  INT operands are 32-bit values sign-extended to 64
	-- bits, so AND/OR/XOR/BNOT/arithmetic-shift agree with the 32-bit IR ops;
	-- shifts additionally need their count and range conditions guarded.  Any
	-- other shape goes to a C helper that repeats the int64 conversion exactly
	-- (numbers truncate; results are doubles).
	local BIT_OP = { BAND = "BAND", BOR = "BOR", BXOR = "BXOR",
		SHL = "BSHL", SHR = "BSHR", SAR = "BSAR" }
	local BIT_ID = { BAND = 0, BOR = 1, BXOR = 2, SHL = 3, SHR = 4, SAR = 5 }

	--- Guard an INT shift count into [lo, hi]; constants are checked here.
	local function intCount(J, pci, y, lo, hi)
		local IR = J.J
		if IR:isconst(y) then
			local k = IR.kvals[y]
			return k >= lo and k <= hi, k
		end
		R.guard(J, pci, "GE", T.INT + GUARD, y, IR:kint(lo))
		R.guard(J, pci, "LE", T.INT + GUARD, y, IR:kint(hi))
		return true
	end

	--- INT -> INT for the shapes where the 64-bit result is exactly the 32-bit
	--- one; nil asks for the generic helper.
	local function bitInt(J, pci, name, x, y)
		local IR = J.J
		if name == "BAND" or name == "BOR" or name == "BXOR" then
			return R.emit(J, BIT_OP[name], T.INT, x, y)
		end
		if name == "SAR" then
			local ok = intCount(J, pci, y, 0, 31)
			if not ok then return nil end
			return R.emit(J, "BSAR", T.INT, x, y)
		end
		if name == "SHR" then
			-- The 64-bit logical shift sees the sign extension; a non-negative
			-- operand is the only case where it equals the 32-bit shift.
			local ok = intCount(J, pci, y, 0, 31)
			if not ok then return nil end
			R.guard(J, pci, "GE", T.INT + GUARD, x, IR:kint(0))
			return R.emit(J, "BSHR", T.INT, x, y)
		end
		-- SHL overflows int32 unless the multiplicand fits; only a constant
		-- count lets the recorder emit the two range guards.
		if not IR:isconst(y) then return nil end
		local k = IR.kvals[y]
		if k < 0 or k > 31 then return nil end
		if k == 0 then return x end
		local pow = 2 ^ (31 - k)
		R.guard(J, pci, "GE", T.INT + GUARD, x, IR:kint(-pow))
		R.guard(J, pci, "LE", T.INT + GUARD, x, IR:kint(pow - 1))
		return R.emit(J, "BSHL", T.INT, x, y)
	end

	--- The 64-bit helper call: op (INT literal), x and y as doubles.
	local function bitGeneric(J, name, x, y)
		local IR = J.J
		-- CARG chain rooted at 0: every argument (including fixed-width
		-- operand 1) is a CARG node; the root is not an argument.
		local chain = R.emit(J, "CARG", T.NIL, 0, x)
		chain = R.emit(J, "CARG", T.NIL, chain, y)
		chain = R.emit(J, "CARG", T.NIL, chain, IR:kint(BIT_ID[name]))
		local r = R.emit(J, "CALLN", T.NUM, chain, 0)
		if not r then R.fail("bit") end
		IR.helper[r] = "bitop"
		return r
	end

	local function recordBit(J, ins, name, shape, a, b, c)
		local x, y
		if shape == "VV" then
			x, y = R.numRef(J, b), R.numRef(J, c)
		else -- VK
			x = R.numRef(J, b)
			local kv = R.vm.k(J.fn, c)
			if type(kv) ~= "number" then R.fail("bit") end
			y = R.narrow.numConst(J, kv, x)
		end
		local IR = J.J
		local tx, ty = R.basetype(IR.t[x]), R.basetype(IR.t[y])
		if tx == T.CDATA or ty == T.CDATA then R.fail("bitcdata") end
		local r
		if tx == T.INT and ty == T.INT then r = bitInt(J, J.pci, name, x, y) end
		if r == nil then
			if (tx ~= T.NUM and tx ~= T.INT) or (ty ~= T.NUM and ty ~= T.INT) then
				R.fail("bit")
			end
			r = bitGeneric(J, name, R.toNum(J, x), R.toNum(J, y))
		end
		R.setslot(J, a, r)
	end

	local function recordBnot(J, a, d)
		local x = R.numRef(J, d)
		local IR = J.J
		local t = R.basetype(IR.t[x])
		local r
		if t == T.INT then
			r = R.emit(J, "BNOT", T.INT, x, 0)
		elseif t == T.NUM then
			r = R.emit(J, "CALLN", T.NUM, x, 0)
			if r then IR.helper[r] = "bitnot" end
		else
			R.fail("bitcdata")
		end
		if not r then R.fail("bit") end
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
	--- JMP was not taken.  The guard's exit resumes at the instruction the
	--- *other* direction executes: the JMP target when the compare was not
	--- taken, the instruction after the compare+JMP pair when it was.  Both
	--- skip the compare itself, so an exit (and a side trace recorded from it)
	--- never re-evaluates the condition.
	local function cmpGuard(J, pc, outPc, pos, neg, x, y, taken)
		local IR = J.J
		local tx, ty = R.basetype(IR.t[x]), R.basetype(IR.t[y])
		if tx == T.CDATA or ty == T.CDATA then R.fail("cdataeq") end
		local numeric = (tx == T.NUM or tx == T.INT)
			and (ty == T.NUM or ty == T.INT)
		if numeric then
			local op = taken and pos or neg
			if tx == T.INT and ty == T.INT then
				R.guard(J, outPc, op, T.INT + GUARD, x, y)
			else
				R.guard(J, outPc, op, T.NUM + GUARD, R.toNum(J, x), R.toNum(J, y))
			end
			return
		end
		-- Object identity: meaningful only as equality, with equal classes.
		if pos ~= "EQ" and pos ~= "NE" then R.fail("cmp") end
		local op = taken and pos or neg
		if R.isPriType(IR.t[x]) and R.isPriType(IR.t[y]) then
			local r = R.guard(J, outPc, op, T.NIL + GUARD, x, y)
			if not r then R.fail("cmp") end
			return
		end
		if tx ~= ty then
			-- Different classes are never equal.
			if op == "EQ" then R.fail("cmp") end
			return
		end
		R.guard(J, outPc, op, tx + GUARD, x, y)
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
		-- The direction not recorded: skipping the JMP resumes at pci + 2,
		-- taking it resumes at the JMP target (the JMP itself is at pci + 1).
		local outPc = taken and pci + 2 or pci + 2 + R.dOf(jins) - 0x8000
		cmpGuard(J, pci, outPc, pos, NEG[pos], x, y, taken)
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

	-- Every bitwise op shape: the ISA table drives registration, as for the
	-- arithmetic ops above.
	for _, spec in ipairs(R.ops) do
		local name = spec.name
		local suffix = name:sub(-2)
		if suffix == "VV" or suffix == "VK" then
			local bse = name:sub(1, -3)
			if BIT_OP[bse] then
				local bse2, shp = bse, suffix
				R.op[name] = function(J, ins, a, b, c)
					return recordBit(J, ins, bse2, shp, a, b, c)
				end
			end
		end
	end
	R.op.BNOT = function(J, ins, a, b, c, d) return recordBnot(J, a, d) end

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

-- Recorder extension: string operations.
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.  Uses
-- only the documented core API (see the header comment there).
--
-- CAT is one allocation in the interpreter (vm/rt.h: concatRange).  The
-- recorder coerces number operands with the interpreter's own formatting
-- (helper 'numstr') and then concatenates the resulting string pointers with
-- the fixed-arity helpers 'concat2'..'concat6', splitting longer ranges into
-- successive pairs.  Every operand is a plain string after the coercion, so
-- the metamethod path is never reached and the result bytes match.

return function(R)
	local T = R.T

	--- A string ref for operand `r`: strings pass through, numbers become
	--- their tostring form (the interpreter's toStr, not a Lua-level tostring).
	local function strPart(J, r)
		local IR = J.J
		local bt = R.basetype(IR.t[r])
		if bt == T.STR then return r end
		if bt == T.NUM or bt == T.INT then
			local s = R.emit(J, "CALLN", T.STR, R.toNum(J, r), 0)
			if not s then R.fail("cat") end
			IR.helper[s] = "numstr"
			return s
		end
		R.fail("cat")
	end

	--- Concatenate `parts` (all STR refs) left to right.
	local function joinParts(J, parts)
		local IR = J.J
		local n = #parts
		if n == 0 then return R.kgc(J, "", T.STR) end
		local acc = nil
		local at = 1
		while at <= n do
			local take = n - at + 1
			if take > 6 then take = 6 end
			local r
			if take == 1 then
				r = parts[at]
			else
				local chain = 0
				for i = at, at + take - 1 do
					chain = R.emit(J, "CARG", T.NIL, chain, parts[i])
				end
				r = R.emit(J, "CALLN", T.STR, chain, 0)
				if not r then R.fail("cat") end
				IR.helper[r] = "concat" .. take
			end
			if acc then
				local chain = R.emit(J, "CARG", T.NIL, 0, acc)
				chain = R.emit(J, "CARG", T.NIL, chain, r)
				r = R.emit(J, "CALLN", T.STR, chain, 0)
				if not r then R.fail("cat") end
				IR.helper[r] = "concat2"
			end
			acc = r
			at = at + take
		end
		return acc
	end

	local function cat(J, ins, a, b, c)
		local parts = {}
		for slot = b, c do
			parts[#parts + 1] = strPart(J, R.getslot(J, slot))
		end
		R.setslot(J, a, joinParts(J, parts))
	end

	R.op.CAT = function(J, ins, a, b, c) return cat(J, ins, a, b, c) end
end

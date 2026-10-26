-- An instruction lives in the table's array part -- [1] op [2] a [3] b [4] c --
-- so emitting one never touches a hash part.
--
-- It encodes to a fixed 4 bytes: op, a, b, c.  A WIDE op (LOADK, JMP, JF,
-- CLOSURE, FPREP, FLOOP, FFLOOP) instead puts b in a little-endian 16-bit
-- field over bytes 3-4, signed for the five jumps.
--
-- Constant indexes are 1-based, and index 0 always reads back as nil, so
-- `LOADK dst, 0` is the nil load and no LOADNIL op exists.
---
---@alias lj.Instruction { [1]: number, [2]: number, [3]: number, [4]: number }

-- ============================================================================
-- Opcodes
-- ============================================================================

local Op = {
	MOVE    = 0,  -- R[a] = R[b]
	LOADK   = 1,  -- R[a] = K[b]                        (WIDE)
	GETTAB  = 2,  -- R[a] = R[b][R[c]]
	SETTAB  = 3,  -- R[a][R[b]] = R[c]
	GETFIELD = 4, -- R[a] = R[b][K[c]]
	SETFIELD = 5, -- R[a][K[c]] = R[b]
	NEWTAB  = 6,  -- R[a] = {}
	LEN     = 7,  -- R[a] = #R[b]
	NOT     = 8,  -- R[a] = not R[b]
	UNM     = 9,  -- R[a] = -R[b]
	BNOT    = 10, -- R[a] = ~R[b]
	ADD     = 11, -- R[a] = R[b] + R[c]
	SUB     = 12,
	MUL     = 13,
	DIV     = 14,
	IDIV    = 15,
	MOD     = 16,
	POW     = 17,
	BAND    = 18,
	BOR     = 19,
	BXOR    = 20,
	SHL     = 21,
	SHR     = 22, -- logical right shift
	SAR     = 23, -- arithmetic right shift
	CONCAT  = 24, -- R[a] = R[b] .. R[c]
	EQ      = 25, -- R[a] = R[b] == R[c]
	LT      = 26, -- R[a] = R[b] < R[c]
	LE      = 27, -- R[a] = R[b] <= R[c]
	JMP     = 28, -- pc += b                             (WIDE, signed)
	JF      = 29, -- if not R[a] then pc += b            (WIDE, signed)
	CALL    = 30, -- R[a],... = R[a](R[a+1]..R[a+b-1]); b/c biased, see :call
	RET     = 31, -- return R[a]..R[a+b-2]; b biased, see :ret
	CLOSURE = 32, -- R[a] = closure(K[b])                (WIDE)
	GETUPV  = 33, -- R[a] = upvalue[b]
	SETUPV  = 34, -- upvalue[a] = R[b]
	CLOSE   = 35, -- close every open upvalue pointing at R[a] or above
	VARARG  = 36, -- R[a],... = ...; b biased, see :vararg
	SETLIST = 37, -- R[a][R[c] + i] = R[b + i] for every value up to the stack top
	FPREP   = 38, -- numeric-for entry: if R[a] crosses limit R[a+1] (step R[a+2]), pc += b  (WIDE, signed)
	FLOOP   = 39, -- R[a] += R[a+2]; while R[a] has not crossed R[a+1], pc += b  (WIDE, signed)
	ADDK    = 40, -- R[a] = R[b] + K[c]
	SUBK    = 41, -- R[a] = R[b] - K[c]
	MULK    = 42, -- R[a] = R[b] * K[c]
	FFLOOP  = 43, -- FLOOP for a body that cannot write R[a..a+2], so the
	              -- interpreter skips its per-iteration type checks  (WIDE, signed)
	MODK    = 44, -- R[a] = R[b] %% K[c]
	SELF    = 45, -- R[a] = R[b][K[c]]; R[a+1] = R[b]   (a method call's two halves)
	SETLISTK = 46, -- R[a][1..c] = R[b..b+c-1], a known count (table literal prefix)
	NEWREC  = 47, -- R[a+1] = record(R[a], R[a+2..a+1+b], K[c])  (see Proto:newRecord)
	EQK     = 48, -- R[a] = R[b] == K[c]   (K[0] is nil)
	LTK     = 49, -- R[a] = R[b] < K[c]
	LEK     = 50, -- R[a] = R[b] <= K[c]
	TFORCALL = 51, -- generic-for iteration: R[a+2] = R[b] (control), then
	               -- R[b..b+c-1] = R[a](R[a+1], R[a+2])
	JNIL    = 52, -- if R[a] is nil then pc += b; else fall through  (WIDE, signed)
	-- Fusion opcodes below are emitted by optimize.lua for embedded bundles.
	GETUPVSELF = 53, -- R[a] = upvalue[b][K[c]]; R[a+1] = upvalue[b]
	GETUPV2    = 54, -- R[a] = upvalue[b]; R[a+1] = upvalue[c]
	JT         = 55, -- R[a] = not R[a]; if the old R[a] was truthy then pc += b (WIDE, signed)
	MOVE2      = 56, -- R[a] = R[b]; R[a+1] = R[c]
	CALLG      = 57, -- R[a] = _G[K[k]]; CALL R[a], shape
	CALL1      = 58, -- R[a+1] = R[s]; CALL R[a], 2, c
	GETUPVFIELD= 59, -- R[a] = upvalue[up][K[k]]
	CALLG1     = 60, -- R[a]=_G[K[k]]; R[a+1]=R[s]; CALL 1/1
	CALLU      = 61, -- R[a]=upvalue[up]; CALL shape
	CALLU1SUB  = 62, -- R[a]=upvalue[up](R[b]-K[k]); 1/1
	SELFCALL1  = 63, -- SELF + one argument call, 1 result
	MODKADDK   = 64, -- R[a] = R[b] % K[c&15] + K[c>>4]
	MULKMODK   = 65, -- R[a] = (R[b] * K[c&15]) % K[c>>4]
	EQKJF      = 66, -- R[a] = R[a] == K[b]; if false jump (WIDE? no, signed8)
	ADDLOOP    = 67, -- R[a]+=R[b]; numeric-for control at a+1, branch c
	TYPEEQ     = 68, -- type(R[b]) == K[c&15], branch c>>4
	TABADD     = 69, -- R[a] += R[b][R[c]]
	LTKJF      = 70, -- if not (R[a] < K[b]) jump c; result dead
	LEKJF      = 71, -- if not (R[a] <= K[b]) jump c; result dead
	MULSETTAB  = 72, -- R[a][R[b]] = R[b] * K[c]
	GETFIELD2  = 73, -- R[a],R[a+1] = two tables' field c>>4
	MULSETTABLOOP = 74,
	TABADDLOOP = 75,
	MULKMODADDLOOP = 76,
	UPVADD = 77,
	FIELDADD = 78,
	FIELDMUL = 79,
	NEWTAB2 = 80,
	CALL0 = 81,
}

--- Ops whose b operand is a 16-bit field spanning encoded bytes 3-4.
local WIDE = {
	[Op.LOADK] = true,
	[Op.JMP] = true,
	[Op.JF] = true,
	[Op.FPREP] = true,
	[Op.FLOOP] = true,
	[Op.FFLOOP] = true,
	[Op.CLOSURE] = true,
	[Op.JNIL] = true,
	[Op.JT] = true,
}

---@class lj.Proto  compiled bytecode for a function or top-level chunk
---@field constants any[]
---@field ops lj.Instruction[]
---@field opCount number
---@field numParams number
---@field hasVararg boolean
---@field numRegs? number  registers the chunk can touch (0 = unknown, VM clears all)
---@field upvalues number[]  positive = enclosing register, negative = enclosing upvalue index
local Proto = {}
Proto.__index = Proto

Proto.Op = Op
Proto.WIDE = WIDE

---@param constants? any[]
function Proto.new(constants)
	return setmetatable({ ops = {}, constants = constants or {}, opCount = 0, lines = {}, cols = {} }, Proto)
end

-- ============================================================================
-- Emitters
-- ============================================================================

---@private
function Proto:emit(op, a, b, c)
	local path = self.opCount + 1
	self.opCount = path
	self.ops[path] = { op, a or 0, b or 0, c or 0 }
	-- The source position most recently set with :mark applies to every op
	-- emitted until the next mark; 0,0 means no information.
	self.lines[path] = self.markLine or 0
	self.cols[path] = self.markCol or 0
	return self
end

--- Records the source position subsequently emitted ops belong to.
---@param line integer
---@param col integer
function Proto:mark(line, col)
	self.markLine, self.markCol = line, col
	return self
end

--- R[dst] = R[src]
---
--- A move onto itself is dropped rather than emitted: callers copy a value into
--- the register they were asked to fill without always knowing it is already
--- there, and applyPatches records absolute op indexes, so an emitted-then-
--- dropped instruction would never get one.
function Proto:move(dst, src)
	if dst == src then return self end
	return self:emit(Op.MOVE, dst, src)
end

--- R[dst] = K[idx]  (idx 0 loads nil)
function Proto:loadConstant(dst, idx) return self:emit(Op.LOADK, dst, idx) end

--- R[dst] = nil
function Proto:loadNil(dst) return self:emit(Op.LOADK, dst, 0) end

--- R[dst] = R[tbl][R[key]]
function Proto:getTable(dst, tbl, key) return self:emit(Op.GETTAB, dst, tbl, key) end

--- R[tbl][R[key]] = R[val]
function Proto:setTable(tbl, key, val) return self:emit(Op.SETTAB, tbl, key, val) end

--- R[dst] = R[tbl][K[k]]  (k must be 1..255)
function Proto:getFieldConst(dst, tbl, k) return self:emit(Op.GETFIELD, dst, tbl, k) end

--- R[tbl][K[k]] = R[val]  (k must be 1..255)
function Proto:setFieldConst(tbl, val, k) return self:emit(Op.SETFIELD, tbl, val, k) end

--- R[dst] = R[tbl][K[k]] and R[dst+1] = R[tbl]  (k must be 1..255)
---
--- Both halves of a method call in one instruction: the method in the call's
--- base register and the receiver in the slot after it.  The receiver is the
--- table itself, not the result of the lookup, so a method reached through
--- __index still receives the original object as self.
function Proto:selfGet(dst, tbl, k) return self:emit(Op.SELF, dst, tbl, k) end

--- R[dst] = {}, with room for `asize` array entries and `hsize` hash entries.
--- Both fields are one byte; a larger table is hinted at 255 and grows.
function Proto:newTableSized(dst, asize, hsize)
	return self:emit(Op.NEWTAB, dst, math.min(asize, 255), math.min(hsize, 255))
end

--- R[dst] = {} with no size hint.
function Proto:newTable(dst) return self:emit(Op.NEWTAB, dst, 0, 0) end

--- R[dst] = #R[src]
function Proto:length(dst, src) return self:emit(Op.LEN, dst, src) end

--- R[dst] = not R[src]
function Proto:logicalNot(dst, src) return self:emit(Op.NOT, dst, src) end

--- R[dst] = -R[src]
function Proto:unm(dst, src) return self:emit(Op.UNM, dst, src) end

--- R[dst] = ~R[src]
function Proto:bnot(dst, src) return self:emit(Op.BNOT, dst, src) end

--- Defines one emit method per name -> opcode pair.  `constantOperand` selects
--- the R[a] <op> K[k] form, whose last operand is a constant index rather than
--- a register.
local function defineOps(methodOps, constantOperand)
	for methodName, op in pairs(methodOps) do
		if constantOperand then
			--- R[dst] = R[src] <op> K[k]  (k must be 0..255; 0 is nil)
			Proto[methodName] = function(self, dst, src, k) return self:emit(op, dst, src, k) end
		else
			--- R[dst] = R[a] <op> R[b]
			Proto[methodName] = function(self, dst, a, b) return self:emit(op, dst, a, b) end
		end
	end
end

defineOps({
	add = Op.ADD, sub = Op.SUB, mul = Op.MUL, div = Op.DIV, idiv = Op.IDIV,
	mod = Op.MOD, pow = Op.POW, band = Op.BAND, bor = Op.BOR, bxor = Op.BXOR,
	shl = Op.SHL, shr = Op.SHR, sar = Op.SAR, concat = Op.CONCAT,
	equals = Op.EQ, lessThan = Op.LT, lessEqual = Op.LE,
})

-- Constant-operand arithmetic, so a hot loop never re-loads the constant.
defineOps({ addK = Op.ADDK, subK = Op.SUBK, mulK = Op.MULK, modK = Op.MODK }, true)

-- Constant-operand comparisons, for the same reason.  The right operand only:
-- a constant on the left is far rarer and the compiler can flip `>`/`>=` into
-- `<`/`<=` only by swapping, which would need a second family of opcodes.
defineOps({ equalsK = Op.EQK, lessThanK = Op.LTK, lessEqualK = Op.LEK }, true)

--- pc += offset
function Proto:jmp(offset) return self:emit(Op.JMP, 0, offset) end

--- Numeric-for entry: R[a] is the counter, R[a+1] the limit, R[a+2] the step;
--- skip the body (pc += offset) when the range is empty.
function Proto:fprep(a, offset) return self:emit(Op.FPREP, a, offset) end

--- Numeric-for step: R[a] += R[a+2] and loop back (pc += offset) while the
--- limit R[a+1] has not been crossed.
function Proto:floop(a, offset) return self:emit(Op.FLOOP, a, offset) end

--- FLOOP for a body that cannot write the loop state (see vm/interp.c).
function Proto:ffloop(a, offset) return self:emit(Op.FFLOOP, a, offset) end

--- if not R[cond] then pc += offset end
function Proto:jmpIfFalse(cond, offset) return self:emit(Op.JF, cond, offset) end

--- R[base], ... = R[base](R[base+1], ..., R[base+nargs])
---@param base number   function register, also the first result register
---@param nargs number  argument count, or -1 for "everything up to the stack top"
---@param nres number   result count, or -1 for "all results" (sets the stack top)
function Proto:call(base, nargs, nres) return self:emit(Op.CALL, base, nargs + 1, nres + 1) end

--- return R[base], ..., R[base+n-1]
---@param base number
---@param n number  value count, or -1 for "everything up to the stack top"
function Proto:ret(base, n) return self:emit(Op.RET, base, n + 1) end

--- R[dst] = closure(K[idx])
function Proto:closure(dst, idx) return self:emit(Op.CLOSURE, dst, idx) end

--- R[dst] = upvalue[idx]
function Proto:getUpval(dst, idx) return self:emit(Op.GETUPV, dst, idx) end

--- upvalue[idx] = R[src]
function Proto:setUpval(idx, src) return self:emit(Op.SETUPV, idx, src) end

--- Close every open upvalue pointing at R[reg] or a higher register.
function Proto:closeUpval(reg) return self:emit(Op.CLOSE, reg) end

--- R[dst], ... = ...
---@param dst number
---@param n number  wanted count, -1 for "all" (sets the stack top), 0 to pack them into a table
function Proto:vararg(dst, n) return self:emit(Op.VARARG, dst, n + 1) end

--- R[tbl][1..n] = R[src..src+n-1]: the positional prefix of a table literal,
--- whose count the compiler knows and whose array slots NEWTAB reserved.
function Proto:setListK(tbl, src, n) return self:emit(Op.SETLISTK, tbl, src, n) end

--- The record `R[dst] { name = v, ... }` into R[dst + 1]: field values in
--- R[dst+2..dst+1+n], their names in K[k..k+n-1].  The record lands one slot
--- above the callee, where a call's single argument belongs, so an ordinary
--- CALL follows unchanged (see newRecord in vm/cdata.c).
function Proto:newRecord(dst, n, k) return self:emit(Op.NEWREC, dst, n, k) end

--- Append every value from R[src] up to the stack top to the table in R[tbl],
--- starting at the integer index held in R[idx].
---@param tbl number
---@param src number
---@param idx number
function Proto:setList(tbl, src, idx) return self:emit(Op.SETLIST, tbl, src, idx) end

--- One generic-for iteration: R[base+2] = R[vars] (the control value, which the
--- caller seeded before the loop), then call the iterator
--- `R[base](R[base+1], R[base+2])` and write the first `n` results to
--- R[vars..vars+n-1].  The results are padded with nil, so JNIL sees nil when
--- the iterator is exhausted.
---@param base number  iterator, state, control, contiguous
---@param vars number  first loop variable; the caller allocates it at base+3
---@param n number     loop variable count (1..255)
function Proto:tforCall(base, vars, n) return self:emit(Op.TFORCALL, base, vars, n) end

--- if R[src] is nil then pc += offset end: the generic-for loop's exit test.
function Proto:jnil(src, offset) return self:emit(Op.JNIL, src, offset, 0) end

--- R[dst] = upvalue[up][K[k]]; R[dst+1] = upvalue[up].  The upvalue table is
--- loaded straight into the SELF receiver slot, so the separate GETUPV
--- dispatch disappears.
function Proto:getUpvalSelf(dst, up, k) return self:emit(Op.GETUPVSELF, dst, up, k) end

--- R[dst] = upvalue[up1]; R[dst+1] = upvalue[up2].
function Proto:getUpval2(dst, up1, up2) return self:emit(Op.GETUPV2, dst, up1, up2) end

--- R[a] = not R[a]; branch when the old R[a] was truthy.
function Proto:jmpIfTrue(a, offset) return self:emit(Op.JT, a, offset, 0) end

--- R[dst] = R[src1]; R[dst+1] = R[src2].
function Proto:move2(dst, src1, src2) return self:emit(Op.MOVE2, dst, src1, src2) end

--- R[dst] = globals[K[k]], then a call at dst.  `shape` packs both CALL counts:
--- `nargs + 1 | ((nres + 1) << 4)`.
function Proto:callGlobal(dst, k, nargs, nres)
	return self:emit(Op.CALLG, dst, k, (nargs + 1) + (nres + 1) * 16)
end

--- R[dst + 1] = R[src], then the one-argument call based at dst; the result
--- count is `nres` (0 would mean "all results", which the encoding excludes).
function Proto:callOne(dst, src, nres)
	return self:emit(Op.CALL1, dst, src, nres + 1)
end

--- R[dst] = upvalue[up][K[k]].
function Proto:getUpvalField(dst, up, k) return self:emit(Op.GETUPVFIELD, dst, up, k) end

--- R[dst] = globals[K[k]], R[dst + 1] = R[src], then a one-argument call with
--- one wanted result at dst.
function Proto:callGlobal1(dst, k, src) return self:emit(Op.CALLG1, dst, k, src) end

--- R[dst] = upvalue[up], then a call at dst.  `shape` packs both CALL counts:
--- `nargs + 1 | ((nres + 1) << 4)`.
function Proto:callUpval(dst, up, nargs, nres)
	return self:emit(Op.CALLU, dst, up, (nargs + 1) + (nres + 1) * 16)
end

--- R[dst] = upvalue[up], R[dst + 1] = R[src] - K[k], then a one-argument call
--- with one wanted result.  The register and the constant index share a byte.
function Proto:callUpvalSub(dst, up, src, k)
	return self:emit(Op.CALLU1SUB, dst, up, src + k * 16)
end

--- R[dst] = R[tbl][K[k]], R[dst + 1] = R[tbl], R[dst + 2] = R[src], then a
--- one-argument call with one wanted result.  The method index and the argument
--- register share a byte.
function Proto:selfCall1(dst, tbl, k, src)
	return self:emit(Op.SELFCALL1, dst, tbl, src * 16 + k)
end

--- R[dst] = R[src] % K[k1] + K[k2]; both constant indexes share a byte.
function Proto:modKAddK(dst, src, k1, k2)
	return self:emit(Op.MODKADDK, dst, src, k1 + k2 * 16)
end

--- R[dst] = (R[src] * K[k1]) % K[k2].
function Proto:mulKModK(dst, src, k1, k2)
	return self:emit(Op.MULKMODK, dst, src, k1 + k2 * 16)
end

--- R[dst] = R[dst] == K[k]; if false, pc += offset.  The branch offset is one
--- signed byte.
function Proto:eqkBranch(dst, k, offset)
	return self:emit(Op.EQKJF, dst, k, offset)
end

--- R[dst] += R[src], then the numeric-for control at R[dst + 1] (counter),
--- R[dst + 2] (limit) and R[dst + 3] (step); branch if it loops.  The branch
--- offset is one signed byte.
function Proto:addLoop(dst, src, offset)
	return self:emit(Op.ADDLOOP, dst, src, offset)
end

--- type(R[src]) == K[kname], then branch if false.  The constant index and the
--- forward branch offset (1..15) share one byte, and the boolean is written to
--- R[dst].
function Proto:typeEq(dst, src, kname, offset)
	return self:emit(Op.TYPEEQ, dst, src, kname + offset * 16)
end

--- R[dst] = R[dst] + R[tbl][R[key]], with GETTAB-then-ADD semantics.
function Proto:tabAdd(dst, tbl, key) return self:emit(Op.TABADD, dst, tbl, key) end

--- if not R[dst] < K[k] then pc += offset.  The boolean is not written, so the
--- source's comparison result must be dead; the offset is one signed byte.
function Proto:ltkBranch(dst, k, offset) return self:emit(Op.LTKJF, dst, k, offset) end

--- if not R[dst] <= K[k] then pc += offset.
function Proto:lekBranch(dst, k, offset) return self:emit(Op.LEKJF, dst, k, offset) end

--- R[tbl][R[key]] = R[key] * K[k], with MUL-then-SETTAB semantics.
function Proto:mulSetTab(tbl, key, k) return self:emit(Op.MULSETTAB, tbl, key, k) end

--- R[dst] = R[tbl][K[k]] and R[dst + 1] = R[other][K[k]]: two reads of one
--- constant key, with `other` and `k` sharing a byte (both up to 15).
function Proto:getFieldPair(dst, tbl, other, k)
	return self:emit(Op.GETFIELD2, dst, tbl, other + k * 16)
end

--- R[dst] = upvalue[up] + K[k], and upvalue[up] = R[dst] (ADDK semantics).
function Proto:upvAdd(dst, up, k) return self:emit(Op.UPVADD, dst, up, k) end

--- R[dst] = R[tbl][K[k]] + R[other][K[k]] (two tables, one key).
function Proto:fieldAdd(dst, tbl, other, k)
	return self:emit(Op.FIELDADD, dst, tbl, other + k * 16)
end

--- R[dst] = R[tbl][K[k]] * R[other][K[k]].
function Proto:fieldMul(dst, tbl, other, k)
	return self:emit(Op.FIELDMUL, dst, tbl, other + k * 16)
end

--- R[dst] = { K[k1] = R[v1], K[k2] = R[v2] }: a fresh table with two named
--- fields, built without the two stores.
function Proto:newTable2(dst, v1, k1, v2, k2)
	return self:emit(Op.NEWTAB2, dst, v1 + k1 * 16, v2 + k2 * 16)
end

--- R[dst] = R[src]; CALL dst,1,nres+1: a call with no arguments whose callee
--- is loaded straight into the call's base register.
function Proto:call0(dst, src, nres) return self:emit(Op.CALL0, dst, src, nres + 1) end

return Proto

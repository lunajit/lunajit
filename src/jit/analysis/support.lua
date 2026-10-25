-- jit.analysis.support — the supported-op sets, codegen layout constants and
-- the small pure helpers shared by the analyzer and the emitters.  Moved out
-- of codegen.lua by the P1 split (UNITS.md U18); U24 replaced the DST-based
-- opWrites sets with the exact contiguous write span below.

local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local reflect = require("lj.jit.reflect")
local F_INT, F_I64, F_U64, F_F32, F_DOUBLE =
	reflect.F_INT, reflect.F_I64, reflect.F_U64, reflect.F_F32, reflect.F_DOUBLE

local M = {}

M.SAVED = 40               -- rbx, r12, r13, r14, r15
M.QNAN = 0x7FFC * 2 ^ 48   -- the NaN-box tag: (v & QNAN) == QNAN means "not a number"
M.SIGN = 2 ^ 63            -- the sign bit, flipped by UNM
M.PAYL = 2 ^ 48 - 1        -- the object-pointer mask

M.SUPPORTED = {
	[Op.MOVE] = true, [Op.LOADK] = true,
	[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
	[Op.IDIV] = true, [Op.MOD] = true, [Op.POW] = true,
	[Op.ADDK] = true, [Op.SUBK] = true, [Op.MULK] = true, [Op.MODK] = true,
	[Op.BAND] = true, [Op.BOR] = true, [Op.BXOR] = true, [Op.BNOT] = true,
	[Op.SHL] = true, [Op.SHR] = true, [Op.SAR] = true,
	[Op.UNM] = true, [Op.NOT] = true, [Op.EQ] = true, [Op.LT] = true, [Op.LE] = true,
	[Op.EQK] = true, [Op.LTK] = true, [Op.LEK] = true,
	[Op.JMP] = true, [Op.JF] = true, [Op.FPREP] = true, [Op.FLOOP] = true,
	[Op.FFLOOP] = true,
	[Op.VARARG] = true, [Op.RET] = true,
	[Op.GETUPV2] = true, [Op.JT] = true, [Op.MOVE2] = true,
}

M.RT_OPS = {
	[Op.GETTAB] = true, [Op.SETTAB] = true,
	[Op.GETFIELD] = true, [Op.SETFIELD] = true, [Op.SELF] = true,
	[Op.NEWTAB] = true, [Op.CONCAT] = true, [Op.LEN] = true,
}

M.BINARY = { [Op.ADD] = "addsd", [Op.SUB] = "subsd", [Op.MUL] = "mulsd", [Op.DIV] = "divsd" }

M.BITALU = { [Op.BAND] = "band", [Op.BOR] = "bor", [Op.BXOR] = "bxor" }
M.BITSH = { [Op.SHL] = "shl", [Op.SHR] = "shr", [Op.SAR] = "sar" }

M.NUMERIC_RESULT = {}
do
	for _, t in ipairs({ M.BINARY, M.BITALU, M.BITSH }) do
		for op in pairs(t) do M.NUMERIC_RESULT[op] = true end
	end
	for _, op in ipairs({ Op.IDIV, Op.MOD, Op.POW, Op.ADDK, Op.SUBK, Op.MULK, Op.MODK,
	                      Op.UNM, Op.BNOT }) do
		M.NUMERIC_RESULT[op] = true
	end
end

M.NUMERIC_RET = { [F_DOUBLE] = true, [F_F32] = true, [F_INT] = true,
                  [F_I64] = true, [F_U64] = true }

M.OPAQUE = {}
for _, op in ipairs({ Op.GETTAB, Op.SETTAB, Op.GETFIELD, Op.SETFIELD,
                      Op.GETUPVSELF, Op.LEN, Op.CONCAT, Op.SETLIST, Op.VARARG,
                      Op.CLOSURE, Op.SETUPV, Op.CLOSE }) do
	M.OPAQUE[op] = true
end

function M.slot(r) return -(M.SAVED + 8 * (r + 1)) end

--- `constIsNum(k)` for one proto's constant pool.
local constIsNumCache = setmetatable({}, { __mode = "k" })

--- The predicate is built once per constant pool and reused by every pass
--- (region analysis and the op emitter), so its per-constant classification
--- is computed once instead of on each lookup (J3).
---@param consts table
---@return fun(k: number): boolean
function M.constIsNumFor(consts)
	local cached = constIsNumCache[consts]
	if cached then return cached end
	local n = #consts
	local isNum = {}
	for k = 1, n do
		local raw = consts[k]
		if raw then
			local b7, b8 = raw:byte(7), raw:byte(8)
			isNum[k] = not (b7 == 0xFC and (b8 == 0x7F or b8 == 0xFF))
		end
	end
	local function constIsNum(k) return isNum[k] == true end
	constIsNumCache[consts] = constIsNum
	return constIsNum
end

--- The exact register write span of one instruction: `base` is the first
--- register written and `count` the number of consecutive registers.  A count
--- of 0 means the op writes no register; a negative count means the span is
--- dynamic (CALL c==0, VARARG b==0) and callers must assume the worst.
---
--- The writes are contiguous for every op, so the analyzer stores just these
--- two numbers per pc instead of building a set: no table allocation per op.
---@param ins table
---@return number base
---@return number count
function M.writeSpan(ins)
	local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
	if op == Op.CALL then
		if c == 0 then return a, -1 end      -- results run to the frame top
		if c == 1 then return 0, 0 end       -- no results wanted
		return a, c - 1
	elseif op == Op.VARARG then
		if b == 0 then return a, -1 end      -- results run to the frame top
		if b == 1 then return a, 1 end       -- packed into one table at a
		return a, b - 1
	elseif op == Op.SELF then
		return a, 2                          -- method at a, receiver at a+1
	elseif op == Op.NEWREC then
		return a + 1, 1                      -- record built at a+1
	elseif op == Op.FPREP then
		return a, 3                          -- it, limit and step coerced in place
	elseif op == Op.FLOOP or op == Op.FFLOOP then
		return a, 1                          -- the counter, not limit/step
	elseif op == Op.TFORCALL then
		return a + 2, c + 1                  -- control slot then the loop vars
	elseif op == Op.JNIL then
		return 0, 0                          -- only reads a; the loop exits
	elseif op == Op.GETUPVSELF then
		return a, 2                          -- method at a, receiver at a+1
	elseif op == Op.GETUPV2 or op == Op.MOVE2 then
		return a, 2
	elseif op == Op.JT then
		return a, 1                          -- stores the NOT result, then branches
	elseif op == Op.SETLISTK or op == Op.SETLIST or op == Op.SETTAB
	    or op == Op.SETFIELD or op == Op.SETUPV or op == Op.CLOSE
	    or op == Op.RET or op == Op.JMP or op == Op.JF then
		return 0, 0
	end
	return a, 1
end

return M

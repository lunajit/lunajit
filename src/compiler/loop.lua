-- Numeric and generic for loops.  A loop body is an ordinary statement, so
-- compileStmt is injected by init.lua to avoid a require cycle with stmt.lua.
---
---@module "lj.compiler.loop"

local Op = require("lj.compiler.opcodes").Op
local context = require("lj.compiler.context")
local constants = require("lj.compiler.constants")
local expr = require("lj.compiler.expr")

local allocReg = context.allocReg
local allocRegs = context.allocRegs
local markReg = context.markReg
local bindLocals = context.bindLocals
local checkNoConstShadow = context.checkNoConstShadow
local newLabel = context.newLabel
local patchTo = context.patchTo
local defineLabel = context.defineLabel
local jumpIfFalseTo = context.jumpIfFalseTo
local jumpTo = context.jumpTo
local enterScope = context.enterScope
local exitScope = context.exitScope
local enterLoop = context.enterLoop
local leaveLoop = context.leaveLoop
local closeFrom = context.closeFrom

local constIdx = constants.constIdx
local compileExprList = expr.compileExprList

-- B3 generic-for fusion (TFORCALL + JNIL) is on by default; LJ_NOTFORCALL=1
-- compiles the pre-B3 ten-op iteration back, which is the bisection knob for
-- the same kind of A/B the other LJ_NO* switches provide.  Read once at load
-- time, like B2's LJ_NOCMPK (expr.lua).
local tforFusion = not (os.getenv and os.getenv("LJ_NOTFORCALL"))

-- A body that contains a call can still take the FFLOOP back edge: a call
-- writes results at and above its base register and never below it, and the
-- body's call bases are allocated above the loop state.  LJ_NOFFCALL=1 keeps
-- the pre-change conservative `any call writes everything` rule so the two
-- streams can be A/B measured on one build, like the other LJ_NO* switches.
local ffloopCalls = not (os.getenv and os.getenv("LJ_NOFFCALL"))

local compileStmt

--- Ops that write their destination register R[ins[2]]; everything else writes
--- no register.  Used to prove a numeric-for body leaves the loop state alone,
--- so the loop can use FFLOOP.
local WRITES_A = {}
for _, op in ipairs({
	Op.MOVE, Op.LOADK, Op.GETTAB, Op.GETFIELD, Op.SELF, Op.NEWTAB, Op.LEN,
	Op.NOT, Op.UNM, Op.BNOT,
	Op.ADD, Op.SUB, Op.MUL, Op.DIV, Op.IDIV, Op.MOD, Op.POW,
	Op.ADDK, Op.SUBK, Op.MULK, Op.MODK,
	Op.BAND, Op.BOR, Op.BXOR, Op.SHL, Op.SHR, Op.SAR,
	Op.CONCAT, Op.EQ, Op.LT, Op.LE, Op.EQK, Op.LTK, Op.LEK,
	Op.CLOSURE, Op.GETUPV, Op.FLOOP, Op.FFLOOP,
}) do WRITES_A[op] = true end

--- True when executing `ins` can write register `reg`.  Register writes are
--- exact; a call is the one dynamic op, and it only ever writes at or above
--- its frame base.
local function opWritesReg(ins, reg)
	local op, a = ins[1], ins[2]
	-- A call writes results at and above its base register (the VM passes
	-- &R[a] as the result area for every callee kind and never writes below
	-- it), so a register below the base survives.  The body allocates its call
	-- bases above the loop state, which is why this is enough to make a
	-- body containing calls FFLOOP-eligible.
	if op == Op.CALL or op == Op.VARARG then
		if not ffloopCalls then return true end
		return reg >= a
	end
	-- TFORCALL writes the control slot and the loop variables; its span is
	-- a+2 .. a+1+c (see compileGenericFor).
	if op == Op.TFORCALL then
		return reg >= a + 2 and reg <= a + 1 + ins[4]
	end
	if op == Op.FPREP then return reg >= a and reg <= a + 2 end
	-- NEWREC leaves the callee in R[a] and writes the record to R[a + 1].
	if op == Op.NEWREC then return reg == a + 1 end
	-- SELF also writes the slot after its destination, so it is not `a` alone.
	if op == Op.SELF then return reg == a or reg == a + 1 end
	return WRITES_A[op] and a == reg
end

local function compileNumericFor(ctx, stmt)
	local labelStart = newLabel(ctx, "for_start")
	local labelEnd = newLabel(ctx, "for_end")
	-- `continue` must still run the increment, so it targets its own label.
	local labelCont = newLabel(ctx, "for_cont")

	checkNoConstShadow(ctx, stmt.idents)

	enterScope(ctx)
	enterLoop(ctx, labelCont, labelEnd)

	local counterReg = allocReg(ctx)
	local limitReg = allocReg(ctx)
	local stepReg = allocReg(ctx)
	expr.compileExpr(ctx, stmt.start, counterReg)
	expr.compileExpr(ctx, stmt.finish, limitReg)
	if stmt.step then
		expr.compileExpr(ctx, stmt.step, stepReg)
	else
		ctx.chunk:loadConstant(stepReg, constIdx(ctx, 1))
	end
	local loopVar = stmt.idents[1]
	bindLocals(ctx, { loopVar }, counterReg)
	-- Only the FPREP/FLOOP pair writes the loop variable, so an assignment to
	-- it in the body is a compile error.
	ctx.loopConsts[loopVar] = true
	-- The loop state lives for the whole loop, so keep the body from reusing it.
	ctx.liveTop = ctx.regCount

	-- FPREP skips an empty range; FLOOP steps the counter and re-tests it.
	ctx.chunk:fprep(counterReg, 0)
	local fprepIndex = ctx.chunk.opCount
	patchTo(ctx, labelEnd)

	defineLabel(ctx, labelStart)
	compileStmt(ctx, stmt.body)

	defineLabel(ctx, labelCont)
	-- Each iteration rebinds the control variable, so any closure that captured
	-- it keeps this iteration's value.
	if ctx.capturedRegs and ctx.capturedRegs[counterReg] then
		ctx.chunk:closeUpval(counterReg)
	end
	-- The body ran from just after the FPREP to here; the loop state survives
	-- it exactly when no emitted op can write the counter, limit, or step.
	-- FFLOOP then skips FLOOP's per-iteration type checks in the interpreter.
	local canSkipChecks = true
	for i = fprepIndex + 1, ctx.chunk.opCount do
		local ins = ctx.chunk.ops[i]
		if opWritesReg(ins, counterReg)
		   or opWritesReg(ins, limitReg)
		   or opWritesReg(ins, stepReg) then
			canSkipChecks = false
			break
		end
	end
	if canSkipChecks then ctx.chunk:ffloop(counterReg, 0) else ctx.chunk:floop(counterReg, 0) end
	patchTo(ctx, labelStart)
	defineLabel(ctx, labelEnd)

	leaveLoop(ctx)
	exitScope(ctx)
end

local function compileGenericFor(ctx, stmt)
	local labelStart = newLabel(ctx, "tfor_start")
	local labelCont = newLabel(ctx, "tfor_cont")
	local labelEnd = newLabel(ctx, "tfor_end")

	checkNoConstShadow(ctx, stmt.idents)

	enterScope(ctx)
	enterLoop(ctx, labelCont, labelEnd)

	-- Iterator function, state, control variable.
	local base = allocRegs(ctx, 3)
	compileExprList(ctx, stmt.exprs, base, 3)
	ctx.regCount = base + 3
	markReg(ctx)

	local varCount = #stmt.idents
	local varBase = allocRegs(ctx, varCount)
	bindLocals(ctx, stmt.idents, varBase)
	-- The iterator machinery owns the loop variables' writes, so an assignment
	-- to one in the body is a compile error.
	for _, name in ipairs(stmt.idents) do
		ctx.loopConsts[name] = true
	end

	-- B3: TFORCALL + JNIL replace the per-iteration 3 MOVE + CALL + nil test +
	-- MOVE + one MOVE per variable.  varBase is base+3, so TFORCALL's writes
	-- (the control slot at base+2 and the results from varBase) are one
	-- contiguous span.  `c` is one byte wide, so an absurd variable count keeps
	-- the unfused form.
	local fused = tforFusion and varCount >= 1 and varCount <= 255
	-- Scratch area for the iterator call; results are copied down to the loop
	-- variables so that closures capturing them see per-iteration values.
	local callBase, nilReg
	if not fused then
		callBase = allocRegs(ctx, math.max(varCount, 3))
		nilReg = allocReg(ctx)
	end
	ctx.liveTop = ctx.regCount

	if fused then
		-- The control value of the first call is the expression's third value;
		-- after that it is the previous call's first result, which TFORCALL
		-- copies into base+2 before calling.
		ctx.chunk:move(varBase, base + 2)
		defineLabel(ctx, labelStart)
		ctx.chunk:tforCall(base, varBase, varCount)
		ctx.chunk:jnil(varBase, 0)
		patchTo(ctx, labelEnd)
	else
		defineLabel(ctx, labelStart)
		for i = 0, 2 do
			ctx.chunk:move(callBase + i, base + i)
		end
		ctx.chunk:call(callBase, 2, varCount)
		ctx.chunk:loadNil(nilReg)
		ctx.chunk:equals(nilReg, callBase, nilReg)
		ctx.chunk:logicalNot(nilReg, nilReg)
		jumpIfFalseTo(ctx, nilReg, labelEnd)
		ctx.chunk:move(base + 2, callBase)
		for i = 1, varCount do
			ctx.chunk:move(varBase + i - 1, callBase + i - 1)
		end
	end

	compileStmt(ctx, stmt.body)

	defineLabel(ctx, labelCont)
	closeFrom(ctx, varBase)
	jumpTo(ctx, labelStart)
	defineLabel(ctx, labelEnd)

	leaveLoop(ctx)
	exitScope(ctx)
end

return {
	compileNumericFor = compileNumericFor,
	compileGenericFor = compileGenericFor,
	setup = function(deps)
		compileStmt = deps.compileStmt
	end,
}

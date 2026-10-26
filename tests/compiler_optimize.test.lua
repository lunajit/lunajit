-- The compiler peephole pass (B1): structural guarantees on hand-built protos,
-- plus a layout check on real compiler output.  The pass is on by default;
-- LJ_NOOPT=1 disables it for A/B runs (verified by the benchmark harness, not
-- here, because the knob is read with os.getenv at compile time).

local test = require("lde-test")
local Proto = require("lj.compiler.opcode")
local Op = Proto.Op
local optimize = require("lj.compiler.optimize")
-- The pass itself; LJ_NOOPT gates the compiler entry point, not this.
local optimizeTree = optimize.optimizeTree
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")

local JUMP = {
	[Op.JMP] = true,
	[Op.JF] = true,
	[Op.FPREP] = true,
	[Op.FLOOP] = true,
	[Op.FFLOOP] = true,
}

---@param captured? table<number, boolean>
---@return lj.Proto
local function newProto(captured)
	local proto = Proto.new()
	-- A proto built by compileChunk always carries this table; a hand-built
	-- one only gets the folds that are safe without it.
	proto.captured = captured or {}
	return proto
end

--- The debug tables must stay one entry per instruction, and every jump must
--- land on an instruction.  Called after the pass compacted a proto.
---@param proto lj.Proto
local function checkLayout(proto)
	test.equal(#proto.lines, proto.opCount)
	test.equal(#proto.cols, proto.opCount)
	for i = 1, proto.opCount do
		local ins = proto.ops[i]
		test.equal(type(proto.lines[i]), "number", "line at op " .. i)
		test.equal(type(proto.cols[i]), "number", "col at op " .. i)
		if JUMP[ins[1]] then
			local target = i + 1 + ins[3]
			test.equal(target >= 1 and target <= proto.opCount, true,
				"jump at op " .. i .. " targets " .. target)
		end
	end
end

test.it("drops unreachable instructions and keeps the debug tables aligned", function()
	local proto = newProto()
	proto:mark(1, 5)
	proto:ret(1, 1)          -- op 1
	proto:mark(2, 2)
	proto:loadConstant(1, 0) -- op 2: nothing can reach it
	proto:move(2, 1)         -- op 3
	proto:ret(0, 0)          -- op 4
	local removed = optimizeTree(proto)
	test.equal(removed, 3)
	test.equal(proto.opCount, 1)
	test.equal(proto.ops[1][1], Op.RET)
	test.equal(proto.lines[1], 1)
	test.equal(proto.cols[1], 5)
	test.equal(proto.lines[2], nil)
	checkLayout(proto)
end)

test.it("threads a jump chain and remaps the surviving offset", function()
	local proto = newProto()
	proto:jmp(1)             -- op 1 -> op 3
	proto:loadConstant(1, 1) -- op 2: unreachable
	proto:jmp(1)             -- op 3 -> op 5
	proto:loadConstant(1, 1) -- op 4: unreachable
	proto:ret(0, 0)          -- op 5
	optimizeTree(proto)
	-- The chain collapses onto the RET; the dead hops are gone.
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.JMP)
	test.equal(1 + 1 + proto.ops[1][3], 2)
	test.equal(proto.ops[2][1], Op.RET)
	checkLayout(proto)
end)

test.it("drops a jump to the next instruction", function()
	local proto = newProto()
	proto:jmpIfFalse(1, 1)   -- op 1: conditionally over the RET to op 3
	proto:ret(0, 0)          -- op 2
	proto:jmp(0)             -- op 3: falls through to op 4 either way
	proto:ret(0, 0)          -- op 4
	local removed = optimizeTree(proto)
	test.equal(removed, 1)
	test.equal(proto.opCount, 3)
	test.equal(proto.ops[1][1], Op.JF)
	test.equal(1 + 1 + proto.ops[1][3], 3) -- still lands on the second RET
	test.equal(proto.ops[3][1], Op.RET)
	checkLayout(proto)
end)

test.it("drops a pure store the very next pure store overwrites", function()
	local proto = newProto()
	proto:loadConstant(1, 1) -- op 1
	proto:move(2, 3)         -- op 2: overwritten by op 3 before any read
	proto:loadConstant(2, 3) -- op 3
	proto:ret(2, 1)          -- op 4
	local removed = optimizeTree(proto)
	test.equal(removed, 1)
	test.equal(proto.opCount, 3)
	test.equal(proto.ops[1][2], 1)
	test.equal(proto.ops[2][1], Op.LOADK)
	test.equal(proto.ops[2][3], 3)
	checkLayout(proto)
end)

test.it("folds MOVE;RET only when no upvalue and no jump observes it", function()
	-- `MOVE tmp, src; RET tmp, 1` returns src either way.
	local folded = newProto({})
	folded:loadConstant(1, 1)
	folded:move(2, 1)
	folded:ret(2, 1)
	optimizeTree(folded)
	test.equal(folded.opCount, 2)
	test.equal(folded.ops[2][1], Op.RET)
	test.equal(folded.ops[2][2], 1)

	-- A captured destination is observable through its upvalue cell.
	local captured = newProto({ [2] = true })
	captured:loadConstant(1, 1)
	captured:move(2, 1)
	captured:ret(2, 1)
	optimizeTree(captured)
	test.equal(captured.opCount, 3)
	test.equal(captured.ops[2][1], Op.MOVE)

	-- A proto without the compiler's capture proof stays conservative.
	local unknown = Proto.new()
	unknown:loadConstant(1, 1)
	unknown:move(2, 1)
	unknown:ret(2, 1)
	optimizeTree(unknown)
	test.equal(unknown.opCount, 3)
	test.equal(unknown.ops[2][1], Op.MOVE)

	-- A jump that lands straight on the RET must still see tmp's old value.
	local targeted = newProto({})
	targeted:jmpIfFalse(3, 1) -- op 1 -> op 3, so op 3 is a jump target
	targeted:move(2, 1)       -- op 2
	targeted:ret(2, 1)        -- op 3
	targeted:ret(0, 0)        -- op 4: unreachable
	optimizeTree(targeted)
	test.equal(targeted.opCount, 3)
	test.equal(targeted.ops[2][1], Op.MOVE)
	test.equal(targeted.ops[3][2], 2)
	checkLayout(targeted)
end)

test.it("optimizes the protos nested in a chunk's constants", function()
	local inner = newProto({})
	inner:ret(0, 0)
	inner:loadConstant(1, 1) -- unreachable after the return
	local outer = Proto.new({ inner })
	outer.captured = {}
	outer:ret(0, 0)
	optimizeTree(outer)
	test.equal(inner.opCount, 1)
	checkLayout(inner)
end)

test.it("compiler output keeps jumps and debug runs consistent", function()
	local src = [=[
local function f(a, b)
	local s = 0
	for i = 1, a do
		if i % 2 == 0 then s = s + i else s = s - b end
	end
	while s > 100 do s = s - 1 end
	do goto done end
	::done::
	return s
end
repeat local x = f(10, 2) until x
return f(2, 3)]=]
	local proto = compile(parse(lex(src, src), src))
	test.truthy(proto)
	local function walk(p)
		checkLayout(p)
		for _, constant in ipairs(p.constants) do
			if type(constant) == "table" and constant.ops then walk(constant) end
		end
	end
	walk(proto)
end)

test.it("folded returns still run with the interpreter's semantics", function()
	local function run(src)
		local fn = assert(loadstring(src))
		return fn()
	end
	test.equal(run("local x = 1 local function f() return x end x = 2 return f()"), 2)
	test.equal(run([[local t = {}
for i = 1, 3 do t[i] = function() return i end end
return t[1]() + t[2]() + t[3]()]]), 6)
	test.equal(run("local function f() return 1, 2 end local a, b = f() return a + b"), 3)
	test.equal(run([[local s = 0
for i = 1, 10 do if i % 2 == 0 then s = s + i end end
return s]]), 30)
end)

-- ============================================================================
-- Call superinstructions (not behind the bundle-only fusion flag)
-- ============================================================================

-- The three pairs fold for every chunk, not just the embedded bundles, so the
-- golden pins above cover the streams these tests drive by hand.  A fused op
-- replaces the first half and drops the second; the second half may not be a
-- jump target, because a jump entering it would skip the first half.

test.it("folds a global callee load into the call", function()
	local proto = Proto.new({ "f" })
	proto.captured = {}
	proto:getFieldConst(3, 0, 1) -- op 1: R3 = globals["f"]
	proto:call(3, 0, 1)          -- op 2: R3 = R3()   (nargs+1=1, nres+1=2)
	proto:ret(3, 1)              -- op 3
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.CALLG)
	test.equal(proto.ops[1][2], 3)
	test.equal(proto.ops[1][3], 1)       -- constant index
	test.equal(proto.ops[1][4], 1 + 2 * 16)  -- shape = (nres+1)<<4 | (nargs+1)
	test.equal(proto.ops[2][1], Op.RET)
	checkLayout(proto)
end)

test.it("keeps a call whose packed shape does not fit CALLG", function()
	local proto = Proto.new({ "f" })
	proto.captured = {}
	proto:getFieldConst(3, 0, 1)
	proto:call(3, 15, 1) -- nargs+1 = 16: does not fit the shape nibble
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 3)
	test.equal(proto.ops[1][1], Op.GETFIELD)
	test.equal(proto.ops[2][1], Op.CALL)
end)

test.it("keeps a prelude whose second half is a jump target", function()
	local proto = Proto.new({ "f" })
	proto.captured = {}
	proto:jmpIfFalse(1, 1)       -- op 1 -> op 3
	proto:getFieldConst(3, 0, 1) -- op 2
	proto:call(3, 0, 1)          -- op 3: entered directly, so no fusion
	proto:ret(3, 1)              -- op 4
	optimizeTree(proto)
	test.equal(proto.ops[3][1], Op.CALL)
end)

test.it("folds the single argument copy into the call", function()
	local proto = Proto.new({ "f" })
	proto.captured = {}
	proto:getUpval(1, 1) -- op 1: R1 = upvalue 1 (the callee)
	proto:move(2, 5)     -- op 2: the one argument
	proto:call(1, 1, 1)  -- op 3
	proto:ret(1, 1)      -- op 4
	optimizeTree(proto)
	-- GETUPV is not a global load, so only the argument copy folds.
	test.equal(proto.opCount, 3)
	test.equal(proto.ops[2][1], Op.CALL1)
	test.equal(proto.ops[2][2], 1)
	test.equal(proto.ops[2][3], 5) -- source register of the copy
	test.equal(proto.ops[2][4], 2) -- nres+1
	checkLayout(proto)
end)

test.it("keeps a dynamic-result one-argument call verbose", function()
	local proto = Proto.new({ "f" })
	proto.captured = {}
	proto:getUpval(1, 1)
	proto:move(2, 5)
	proto:call(1, 1, -1) -- nres+1 = 0: CALL1 has no dynamic form
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.MOVE)
	test.equal(proto.ops[3][1], Op.CALL)
end)

test.it("folds an upvalue load and its field read", function()
	local proto = Proto.new({ "x" })
	proto.captured = {}
	proto:getUpval(3, 2)         -- op 1: R3 = upvalue 2
	proto:getFieldConst(3, 3, 1) -- op 2: R3 = R3["x"]
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.GETUPVFIELD)
	test.equal(proto.ops[1][2], 3)
	test.equal(proto.ops[1][3], 2) -- upvalue index
	test.equal(proto.ops[1][4], 1) -- constant key
	checkLayout(proto)
end)

test.it("keeps an upvalue field read in another register verbose", function()
	local proto = Proto.new({ "x" })
	proto.captured = {}
	proto:getUpval(4, 2)         -- op 1: the table lands in R4
	proto:getFieldConst(3, 4, 1) -- op 2: the field read writes R3
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.GETUPV)
	test.equal(proto.ops[2][1], Op.GETFIELD)
end)

-- The three-instruction preludes must be matched before the pairs, or a pair
-- would take their tail and strand the callee load.

test.it("folds a global callee load and its argument copy", function()
	local proto = Proto.new({ "f" })
	proto.captured = {}
	proto:getFieldConst(3, 0, 1) -- op 1: R3 = globals["f"]
	proto:move(4, 7)             -- op 2: the one argument
	proto:call(3, 1, 1)          -- op 3
	proto:ret(3, 1)              -- op 4
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.CALLG1)
	test.equal(proto.ops[1][2], 3) -- call base
	test.equal(proto.ops[1][3], 1) -- constant index
	test.equal(proto.ops[1][4], 7) -- argument register
	test.equal(proto.ops[2][1], Op.RET)
	checkLayout(proto)
end)

test.it("folds an upvalue callee and its computed argument", function()
	local proto = Proto.new({ "n", 1 })
	proto.captured = {}
	proto:getUpval(3, 2)     -- op 1: the callee
	proto:subK(4, 1, 2)      -- op 2: R4 = R1 - K2
	proto:call(3, 1, 1)      -- op 3
	proto:ret(3, 1)          -- op 4
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.CALLU1SUB)
	test.equal(proto.ops[1][2], 3)  -- call base
	test.equal(proto.ops[1][3], 2)  -- upvalue index
	test.equal(proto.ops[1][4], 1 + 2 * 16) -- source register | constant << 4
	checkLayout(proto)
end)

test.it("keeps the computed-argument form when a nibble does not fit", function()
	-- The constant index is 16, so the packed form cannot encode it; nothing
	-- else applies to this window either.
	local proto = Proto.new({ "n", 1 })
	proto.captured = {}
	proto:getUpval(3, 2)
	proto:subK(4, 1, 16)
	proto:call(3, 1, 1)
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.GETUPV)
	test.equal(proto.ops[2][1], Op.SUBK)
	test.equal(proto.ops[3][1], Op.CALL)
end)

test.it("folds an upvalue callee into the call", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:getUpval(3, 2) -- op 1: the callee
	proto:call(3, 1, 1)  -- op 2
	proto:ret(3, 1)      -- op 3
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.CALLU)
	test.equal(proto.ops[1][2], 3)
	test.equal(proto.ops[1][3], 2)          -- upvalue index
	test.equal(proto.ops[1][4], 2 + 2 * 16) -- nargs+1 | (nres+1) << 4
	checkLayout(proto)
end)

test.it("keeps a CALLU call whose shape does not fit", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:getUpval(3, 2)
	proto:call(3, 15, 1) -- nargs+1 = 16
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.GETUPV)
	test.equal(proto.ops[2][1], Op.CALL)
end)

test.it("folds a method lookup and its one-argument call", function()
	local proto = Proto.new({ "m" })
	proto.captured = {}
	proto:selfGet(3, 1, 1) -- op 1: method in R3, receiver in R4
	proto:move(5, 6)       -- op 2: the one argument, at base+2
	proto:call(3, 2, 1)    -- op 3: b = 3 (receiver + argument)
	proto:ret(3, 1)        -- op 4
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.SELFCALL1)
	test.equal(proto.ops[1][2], 3) -- call base
	test.equal(proto.ops[1][3], 1) -- receiver register
	test.equal(proto.ops[1][4], 6 * 16 + 1) -- argument << 4 | method constant
	checkLayout(proto)
end)

test.it("keeps a method call whose receiver is the argument slot", function()
	-- The copy would overwrite the register the SELF read its receiver from,
	-- so the fused form is refused; nothing shorter applies either.
	local proto = Proto.new({ "m" })
	proto.captured = {}
	proto:selfGet(3, 5, 1) -- receiver register == a + 2
	proto:move(5, 6)
	proto:call(3, 2, 1)
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.SELF)
	test.equal(proto.ops[2][1], Op.MOVE)
	test.equal(proto.ops[3][1], Op.CALL)
end)

test.it("a jump into the middle of a three-op prelude leaves a pair", function()
	local proto = Proto.new({ "f" })
	proto.captured = {}
	proto:jmpIfFalse(1, 1)       -- op 1 -> op 3 (the MOVE)
	proto:getFieldConst(3, 0, 1) -- op 2
	proto:move(4, 7)             -- op 3: a jump target, so CALLG1 is out
	proto:call(3, 1, 1)          -- op 4
	proto:ret(3, 1)              -- op 5
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.GETFIELD)
	test.equal(proto.ops[3][1], Op.CALL1) -- the pair still folds
	test.equal(proto.ops[3][2], 3)
	test.equal(proto.ops[3][3], 7)
end)

-- Packed arithmetic pairs: MODK;ADDK and MULK;MODK stay exact because each
-- step keeps its own constant and the register round-trip is unobservable.

test.it("folds a modulo and an add into one step", function()
	local proto = Proto.new({ 7, 1 })
	proto.captured = {}
	proto:modK(3, 1, 1)  -- op 1: R3 = R1 % K1
	proto:addK(3, 3, 2)  -- op 2: R3 = R3 + K2
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.MODKADDK)
	test.equal(proto.ops[1][2], 3)
	test.equal(proto.ops[1][3], 1)          -- source register
	test.equal(proto.ops[1][4], 1 + 2 * 16) -- k1 | k2 << 4
	checkLayout(proto)
end)

test.it("folds a multiply and a modulo into one step", function()
	local proto = Proto.new({ 3, 7 })
	proto.captured = {}
	proto:mulK(3, 1, 1) -- op 1
	proto:modK(3, 3, 2) -- op 2
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.MULKMODK)
	test.equal(proto.ops[1][2], 3)
	test.equal(proto.ops[1][3], 1)
	test.equal(proto.ops[1][4], 1 + 2 * 16)
end)

test.it("keeps the arithmetic pair when the register does not round-trip", function()
	local proto = Proto.new({ 7, 1 })
	proto.captured = {}
	proto:modK(3, 1, 1)
	proto:addK(4, 3, 2) -- the add writes another register
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.MODK)
	test.equal(proto.ops[2][1], Op.ADDK)
end)

test.it("folds a compare-and-branch", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:equalsK(3, 3, 1)  -- op 1: R3 = R3 == K1
	proto:jmpIfFalse(3, 2)  -- op 2: -> op 5
	proto:loadConstant(1, 2) -- op 3
	proto:ret(0, 0)          -- op 4
	proto:ret(1, 1)          -- op 5
	optimizeTree(proto)
	test.equal(proto.opCount, 4)
	test.equal(proto.ops[1][1], Op.EQKJF)
	test.equal(proto.ops[1][2], 3) -- register, also the boolean destination
	test.equal(proto.ops[1][3], 1) -- constant
	-- The old op 5 is now op 4: offset 2 from the fused op.
	test.equal(proto.ops[1][4], 2)
	test.equal(1 + 1 + proto.ops[1][4], 4)
	checkLayout(proto)
end)

test.it("keeps EQK;JF when the pair needs more than a signed byte", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:equalsK(2, 2, 1)    -- op 1
	proto:jmpIfFalse(2, 130)  -- op 2 -> op 133, too far for the fused byte
	local dst = 1
	for _ = 1, 130 do
		dst = dst == 1 and 3 or 1
		proto:loadConstant(dst, 1)
	end
	proto:ret(0, 0)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.EQK)
	test.equal(proto.ops[2][1], Op.JF)
end)

test.it("keeps EQK;JF when the branch is a jump target", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:jmpIfFalse(1, 1)   -- op 1 -> op 3 (the JF)
	proto:equalsK(2, 2, 1)   -- op 2
	proto:jmpIfFalse(2, 1)   -- op 3: entered directly, so no fusion
	proto:ret(0, 0)          -- op 4
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.EQK)
	test.equal(proto.ops[3][1], Op.JF)
end)

-- ADDLOOP: an accumulator add folded into the numeric-for back edge.  The
-- fused op uses R[a] for the add and R[a+1..a+3] for the loop control, so the
-- pattern only applies when the FFLOOP's base is exactly a+1.

test.it("folds an accumulator add into the loop back edge", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:loadConstant(4, 1)     -- op 1: the counter
	proto:add(3, 3, 4)           -- op 2: R3 += R4
	proto:ffloop(4, -2)          -- op 3 -> op 2 (the body)
	proto:ret(3, 1)              -- op 4
	optimizeTree(proto)
	test.equal(proto.opCount, 3)
	test.equal(proto.ops[2][1], Op.ADDLOOP)
	test.equal(proto.ops[2][2], 3)  -- accumulator
	test.equal(proto.ops[2][3], 4)  -- addend
	test.equal(proto.ops[2][4], -1) -- the back edge is now a self-loop
	test.equal(2 + 1 + proto.ops[2][4], 2)
	checkLayout(proto)
end)

test.it("keeps the add when it does not target its left operand", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:loadConstant(4, 1)
	proto:add(3, 5, 4)  -- dst != left: not a straight accumulator update
	proto:ffloop(4, -2)
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.ADD)
	test.equal(proto.ops[3][1], Op.FFLOOP)
end)

test.it("keeps the add when the loop base is not a+1", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:loadConstant(4, 1)
	proto:add(3, 3, 4)
	proto:ffloop(5, -2) -- control at R5, not R4
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.ADD)
	test.equal(proto.ops[3][1], Op.FFLOOP)
end)

-- TYPEEQ: `type(x) == "name"` straight into a branch.  It consumes the CALLG1
-- and the EQKJF the earlier passes emit, and its branch is a 4-bit forward
-- offset, so it is matched last and only when the compacted offset fits.

test.it("folds a type comparison and its branch", function()
	local proto = Proto.new({ "type", "number" })
	proto.captured = {}
	proto:callGlobal1(3, 1, 2) -- op 1: R3 = type(R2)
	proto:eqkBranch(3, 2, 1)   -- op 2: R3 = R3 == "number", JMP -> op 4
	proto:loadConstant(1, 2)   -- op 3: the true path
	proto:ret(3, 1)            -- op 4
	optimizeTree(proto)
	test.equal(proto.opCount, 3)
	test.equal(proto.ops[1][1], Op.TYPEEQ)
	test.equal(proto.ops[1][2], 3)   -- the comparison's destination
	test.equal(proto.ops[1][3], 2)   -- the value register
	test.equal(proto.ops[1][4], 2 + 1 * 16) -- name index | offset << 4
	test.equal(1 + 1 + 1, 3)         -- the branch lands on the RET
	checkLayout(proto)
end)

test.it("keeps a type comparison of another global verbose", function()
	local proto = Proto.new({ "print", "number" })
	proto.captured = {}
	proto:callGlobal1(3, 1, 2)
	proto:eqkBranch(3, 2, 1)
	proto:loadConstant(1, 2)
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.CALLG1)
	test.equal(proto.ops[2][1], Op.EQKJF)
end)

test.it("keeps a type comparison whose name index does not fit", function()
	local proto = Proto.new({ "type" })
	proto.captured = {}
	proto:callGlobal1(3, 1, 2)
	proto:eqkBranch(3, 16, 1) -- kname is a nibble
	proto:loadConstant(1, 2)
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.CALLG1)
	test.equal(proto.ops[2][1], Op.EQKJF)
end)

test.it("keeps a type comparison whose branch does not fit four bits", function()
	local proto = Proto.new({ "type", "number" })
	proto.captured = {}
	proto:callGlobal1(3, 1, 2)  -- op 1
	proto:eqkBranch(3, 2, 17)   -- op 2 -> op 20, 17 ops after fusion
	local dst = 1
	for _ = 1, 17 do
		dst = dst == 1 and 2 or 1
		proto:loadConstant(dst, 1)
	end
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.CALLG1)
	test.equal(proto.ops[2][1], Op.EQKJF)
end)

test.it("keeps a type comparison when its branch is a jump target", function()
	local proto = Proto.new({ "type", "number" })
	proto.captured = {}
	proto:jmpIfFalse(1, 1)      -- op 1 -> op 3 (the EQKJF)
	proto:callGlobal1(3, 1, 2)  -- op 2
	proto:eqkBranch(3, 2, 1)    -- op 3: entered directly
	proto:loadConstant(1, 2)    -- op 4
	proto:ret(3, 1)             -- op 5
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.CALLG1)
	test.equal(proto.ops[3][1], Op.EQKJF)
end)

-- TABADD: the table read and the add it feeds, when the scratch register the
-- GETTAB wrote is dead at the add.  This is the only fusion whose decision
-- needs liveness, so the negatives matter as much as the fold.

test.it("folds a table read into the add that consumes it", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:getTable(3, 1, 2) -- op 1: t = R1[R2]
	proto:add(4, 4, 3)      -- op 2: R4 += t
	proto:ret(4, 1)         -- op 3
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.TABADD)
	test.equal(proto.ops[1][2], 4)
	test.equal(proto.ops[1][3], 1)
	test.equal(proto.ops[1][4], 2)
	checkLayout(proto)
end)

test.it("keeps the table read when its result is read afterwards", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:getTable(3, 1, 2)
	proto:add(4, 4, 3)
	proto:ret(3, 1) -- returning the scratch register reads it
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.GETTAB)
	test.equal(proto.ops[2][1], Op.ADD)
end)

test.it("folds the table read when the scratch is rewritten first", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:getTable(3, 1, 2)
	proto:add(4, 4, 3)
	proto:loadConstant(3, 1) -- the next access is a write
	proto:ret(4, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.TABADD)
end)

test.it("keeps the table read when the scratch is captured", function()
	local proto = Proto.new({ 1 })
	proto.captured = { [3] = true } -- an inner proto can read the cell anytime
	proto:getTable(3, 1, 2)
	proto:add(4, 4, 3)
	proto:ret(4, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.GETTAB)
end)

test.it("keeps the table read when the add is a jump target", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:jmpIfFalse(1, 1) -- op 1 -> op 3 (the ADD)
	proto:getTable(3, 1, 2)
	proto:add(4, 4, 3)
	proto:ret(4, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.GETTAB)
	test.equal(proto.ops[3][1], Op.ADD)
end)

test.it("keeps the table read when its scratch aliases the accumulator", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:getTable(3, 1, 2)
	proto:add(3, 3, 3) -- t == a: the fused form would lose the read
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.GETTAB)
end)

-- Loop-body fusions: a store or accumulate plus its numeric-for back edge in
-- one op.  The branch is a nibble biased by 8, so only -8..7 offsets fit.

test.it("folds the table loop bodies", function()
	local fill = Proto.new({ 2 })
	fill.captured = {}
	fill:mulSetTab(4, 5, 1) -- op 1: R4[R5] = R5 * K1
	fill:ffloop(5, -2)      -- op 2 -> op 1
	fill:ret(0, 1)
	optimizeTree(fill)
	test.equal(fill.opCount, 2)
	test.equal(fill.ops[1][1], Op.MULSETTABLOOP)
	test.equal(fill.ops[1][2], 4)   -- the table
	test.equal(fill.ops[1][3], 5)   -- the key/counter
	test.equal(fill.ops[1][4], 1 + 7 * 16) -- k | (off+8) << 4
	checkLayout(fill)

	local read = Proto.new({ 1 })
	read.captured = {}
	read:tabAdd(5, 4, 6) -- op 1: R5 += R4[R6]
	read:ffloop(6, -2)   -- op 2 -> op 1
	read:ret(5, 1)
	optimizeTree(read)
	test.equal(read.opCount, 2)
	test.equal(read.ops[1][1], Op.TABADDLOOP)
	test.equal(read.ops[1][2], 5)
	test.equal(read.ops[1][3], 4)
	test.equal(read.ops[1][4], 6 + 7 * 16) -- key register | (off+8) << 4
end)

test.it("folds a packed arithmetic accumulate and its back edge", function()
	local proto = Proto.new({ 3, 7 })
	proto.captured = {}
	proto:mulKModK(3, 2, 1, 2) -- op 1: R3 = (R2 * K1) % K2
	proto:addLoop(1, 3, -2)    -- op 2: R1 += R3 then the back edge
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.MULKMODADDLOOP)
	test.equal(proto.ops[1][2], 1 + 7 * 16)  -- sum | (off+8) << 4
	test.equal(proto.ops[1][3], 2 + 1 * 16)  -- src | k1 << 4
	test.equal(proto.ops[1][4], 2)           -- k2
	checkLayout(proto)
end)

test.it("keeps the loop-body pair when the offset does not fit a nibble", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:tabAdd(5, 4, 6) -- op 1
	proto:ffloop(6, 9)    -- op 2 -> op 12, far outside -8..7 after fusion
	local dst = 1
	for _ = 1, 9 do
		dst = dst == 1 and 2 or 1
		proto:loadConstant(dst, 1)
	end
	proto:ret(5, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.TABADD)
	test.equal(proto.ops[2][1], Op.FFLOOP)
end)

test.it("keeps the fill pair when the key register does not fit a nibble", function()
	local proto = Proto.new({ 2 })
	proto.captured = {}
	proto:mulSetTab(4, 16, 1) -- op 1: the key is a full-width register
	proto:ffloop(16, -2)
	proto:ret(0, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.MULSETTAB)
end)

test.it("keeps the pair when the back edge is a jump target", function()
	local proto = Proto.new({ 2 })
	proto.captured = {}
	proto:jmpIfFalse(1, 1) -- op 1 -> op 3 (the FFLOOP)
	proto:mulSetTab(4, 5, 1)
	proto:ffloop(5, -2)
	proto:ret(0, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.MULSETTAB)
	test.equal(proto.ops[3][1], Op.FFLOOP)
end)

-- Value fusions: the closure-counter triple, the two field reads with their
-- arithmetic, and the two-field table constructor.

test.it("folds an upvalue add and its store", function()
	local proto = Proto.new({ 0, 1 })
	proto.captured = {}
	proto:getUpval(1, 2)              -- op 1: R1 = up[2]
	proto:emit(Proto.Op.ADDK, 1, 1, 1)-- op 2: R1 = R1 + K1
	proto:setUpval(2, 1)              -- op 3: up[2] = R1
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Proto.Op.UPVADD)
	test.equal(proto.ops[1][2], 1) -- the result register
	test.equal(proto.ops[1][3], 2) -- the upvalue
	test.equal(proto.ops[1][4], 1) -- the constant
	checkLayout(proto)
end)

test.it("keeps the upvalue triple when a store is a jump target", function()
	local proto = Proto.new({ 0, 1 })
	proto.captured = {}
	proto:getUpval(1, 2)
	proto:emit(Proto.Op.ADDK, 1, 1, 1)
	proto:jmpIfFalse(1, 0)
	proto:setUpval(2, 1)
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Proto.Op.GETUPV)
	test.equal(proto.ops[2][1], Proto.Op.ADDK)
end)

test.it("folds the field pair and its add", function()
	local proto = Proto.new({ 1, 2, 3, 4 })
	proto.captured = {}
	proto:getFieldPair(1, 1, 2, 3)     -- op 1: R1 = R1["x"] R2 = R2["x"]
	proto:emit(Proto.Op.ADD, 1, 1, 2)  -- op 2: R1 = R1 + R2
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Proto.Op.FIELDADD)
	test.equal(proto.ops[1][2], 1)
	test.equal(proto.ops[1][3], 1)
	test.equal(proto.ops[1][4], 2 + 3 * 16)
	checkLayout(proto)
end)

test.it("folds the field pair and its multiply", function()
	local proto = Proto.new({ 1, 2, 3 })
	proto.captured = {}
	proto:getFieldPair(1, 1, 2, 3)
	proto:emit(Proto.Op.MUL, 1, 1, 2)
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Proto.Op.FIELDMUL)
	test.equal(proto.ops[1][4], 2 + 3 * 16)
end)

test.it("keeps the field pair when the scratch is still read", function()
	local proto = Proto.new({ 1, 2, 3 })
	proto.captured = {}
	proto:getFieldPair(1, 1, 2, 3)
	proto:emit(Proto.Op.ADD, 1, 1, 2)
	proto:ret(1, 2) -- returns R1 and R2: the second field read is live
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Proto.Op.GETFIELD2)
	test.equal(proto.ops[2][1], Proto.Op.ADD)
end)

test.it("keeps the field pair when the arithmetic is a jump target", function()
	local proto = Proto.new({ 1, 2, 3 })
	proto.captured = {}
	proto:jmpIfFalse(1, 1)
	proto:getFieldPair(1, 1, 2, 3)
	proto:emit(Proto.Op.ADD, 1, 1, 2)
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Proto.Op.GETFIELD2)
	test.equal(proto.ops[3][1], Proto.Op.ADD)
end)

test.it("keeps the two-field constructor unless LJ_NEWTAB2 asks for the fold", function()
	local proto = Proto.new({ 0, 1, 2, 3 })
	proto.captured = {}
	proto:newTableSized(1, 0, 2)     -- op 1: R1 = {}
	proto:setFieldConst(1, 2, 3)     -- op 2: R1["x"] = R2
	proto:setFieldConst(1, 4, 5)     -- op 3: R1["y"] = R4
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 4)
	test.equal(proto.ops[1][1], Proto.Op.NEWTAB)
	test.equal(proto.ops[2][1], Proto.Op.SETFIELD)
	test.equal(proto.ops[3][1], Proto.Op.SETFIELD)
end)

test.it("folds a zero-argument call pair", function()
	local proto = Proto.new({ 0 })
	proto.captured = {}
	proto:move(4, 1)       -- op 1: R4 = R1
	proto:call(4, 0, 1)    -- op 2: CALL 4,1,2
	proto:ret(0, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Proto.Op.CALL0)
	test.equal(proto.ops[1][2], 4)
	test.equal(proto.ops[1][3], 1)
	test.equal(proto.ops[1][4], 2)
	checkLayout(proto)
end)

test.it("keeps the zero-argument pair when the call takes arguments", function()
	local proto = Proto.new({ 0, 1 })
	proto.captured = {}
	proto:move(4, 1)
	proto:call(4, 1, 1) -- one argument: not the CALL0 shape
	proto:ret(0, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Proto.Op.MOVE)
	test.equal(proto.ops[2][1], Proto.Op.CALL)
end)

test.it("keeps the zero-argument pair when the call is a jump target", function()
	local proto = Proto.new({ 0, 1 })
	proto.captured = {}
	proto:jmpIfFalse(1, 1)
	proto:move(4, 1)
	proto:call(4, 0, 1)
	proto:ret(0, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Proto.Op.MOVE)
	test.equal(proto.ops[3][1], Proto.Op.CALL)
end)

test.it("keeps the table and stores when the hash part is not exactly two", function()
	local proto = Proto.new({ 0, 1, 2, 3 })
	proto.captured = {}
	proto:newTableSized(1, 0, 3)
	proto:setFieldConst(1, 2, 3)
	proto:setFieldConst(1, 4, 5)
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Proto.Op.NEWTAB)
	test.equal(proto.ops[2][1], Proto.Op.SETFIELD)
end)

test.it("keeps the table and stores when a store is a jump target", function()
	for offset = 1, 2 do
		local proto = Proto.new({ 0, 1, 2, 3 })
		proto.captured = {}
		proto:jmpIfFalse(1, offset) -- op 1 -> op 2 or 3: a SETFIELD
		proto:newTableSized(1, 0, 2)
		proto:setFieldConst(1, 2, 3)
		proto:setFieldConst(1, 4, 5)
		proto:ret(1, 1)
		optimizeTree(proto)
		test.equal(proto.ops[2][1], Proto.Op.NEWTAB)
		test.equal(proto.ops[3][1], Proto.Op.SETFIELD)
		test.equal(proto.ops[4][1], Proto.Op.SETFIELD)
	end
end)

-- GETFIELD2: two reads of the same key into consecutive registers, which is
-- the `p.x * o.x` / `p.y * o.y` shape of a method body.

test.it("folds two reads of the same key", function()
	local proto = Proto.new({ "x" })
	proto.captured = {}
	proto:getFieldConst(3, 1, 1) -- op 1: R3 = R1.x
	proto:getFieldConst(4, 2, 1) -- op 2: R4 = R2.x
	proto:ret(3, 2)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.GETFIELD2)
	test.equal(proto.ops[1][2], 3)  -- first destination
	test.equal(proto.ops[1][3], 1)  -- first table
	test.equal(proto.ops[1][4], 2 + 1 * 16) -- second table | key << 4
	checkLayout(proto)
end)

test.it("keeps the reads when the keys differ", function()
	local proto = Proto.new({ "x", "y" })
	proto.captured = {}
	proto:getFieldConst(3, 1, 1)
	proto:getFieldConst(4, 2, 2)
	proto:ret(3, 2)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.GETFIELD)
	test.equal(proto.ops[2][1], Op.GETFIELD)
end)

test.it("keeps the reads when the destinations are not consecutive", function()
	local proto = Proto.new({ "x" })
	proto.captured = {}
	proto:getFieldConst(3, 1, 1)
	proto:getFieldConst(5, 2, 1)
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.GETFIELD)
end)

test.it("keeps the reads when a packed operand does not fit", function()
	local far = Proto.new({ "x" })
	far.captured = {}
	far:getFieldConst(3, 1, 1)
	far:getFieldConst(4, 16, 1) -- second table does not fit the nibble
	far:ret(3, 1)
	optimizeTree(far)
	test.equal(far.ops[1][1], Op.GETFIELD)
end)

test.it("keeps the reads when the second is a jump target", function()
	local proto = Proto.new({ "x" })
	proto.captured = {}
	proto:jmpIfFalse(1, 1) -- op 1 -> op 3
	proto:getFieldConst(3, 1, 1)
	proto:getFieldConst(4, 2, 1)
	proto:ret(3, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.GETFIELD)
	test.equal(proto.ops[3][1], Op.GETFIELD)
end)

-- MULSETTAB: a table fill's multiplies value, when its scratch dies at the
-- store.  The key register doubles as the multiplier, so the pair's order is
-- only exact when the scratch is neither the key nor the table.

test.it("folds a multiply into the table store it feeds", function()
	local proto = Proto.new({ 2 })
	proto.captured = {}
	proto:mulK(3, 2, 1) -- op 1: R3 = R2 * K1
	proto:setTable(1, 2, 3) -- op 2: R1[R2] = R3
	proto:ret(0, 1)
	optimizeTree(proto)
	test.equal(proto.opCount, 2)
	test.equal(proto.ops[1][1], Op.MULSETTAB)
	test.equal(proto.ops[1][2], 1) -- the table
	test.equal(proto.ops[1][3], 2) -- the key (and multiplier)
	test.equal(proto.ops[1][4], 1) -- the constant
	checkLayout(proto)
end)

test.it("keeps the multiply when its scratch is read later", function()
	local proto = Proto.new({ 2 })
	proto.captured = {}
	proto:mulK(3, 2, 1)
	proto:setTable(1, 2, 3)
	proto:ret(3, 1) -- returning the scratch reads it
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.MULK)
	test.equal(proto.ops[2][1], Op.SETTAB)
end)

test.it("keeps the multiply when the scratch is the table or the key", function()
	local aliasTable = Proto.new({ 2 })
	aliasTable.captured = {}
	aliasTable:mulK(1, 2, 1) -- writes the table register
	aliasTable:setTable(1, 2, 1)
	aliasTable:ret(0, 1)
	optimizeTree(aliasTable)
	test.equal(aliasTable.ops[1][1], Op.MULK)

	local aliasKey = Proto.new({ 2 })
	aliasKey.captured = {}
	aliasKey:mulK(2, 2, 1) -- writes the key register
	aliasKey:setTable(1, 2, 2)
	aliasKey:ret(0, 1)
	optimizeTree(aliasKey)
	test.equal(aliasKey.ops[1][1], Op.MULK)
end)

test.it("keeps the multiply when the store is a jump target", function()
	local proto = Proto.new({ 2 })
	proto.captured = {}
	proto:jmpIfFalse(1, 1) -- op 1 -> op 3 (the SETTAB)
	proto:mulK(3, 2, 1)
	proto:setTable(1, 2, 3)
	proto:ret(0, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.MULK)
	test.equal(proto.ops[3][1], Op.SETTAB)
end)

-- LTKJF/LEKJF: the compare-and-branch pair, for a comparison result that is
-- dead at the branch (fib's `n < 2` is the motivating shape).

test.it("folds a compare and branch when the boolean is dead", function()
	local proto = Proto.new({ 2 })
	proto.captured = {}
	proto:lessThanK(3, 1, 1) -- op 1: R3 = R1 < K1
	proto:jmpIfFalse(3, 1)   -- op 2 -> op 4
	proto:loadConstant(1, 2) -- op 3
	proto:ret(1, 1)          -- op 4
	optimizeTree(proto)
	test.equal(proto.opCount, 3)
	test.equal(proto.ops[1][1], Op.LTKJF)
	test.equal(proto.ops[1][2], 1) -- the compared register (the LTK's source)
	test.equal(proto.ops[1][3], 1) -- the constant
	test.equal(proto.ops[1][4], 1) -- the branch to op 3 after compaction
	checkLayout(proto)
end)

test.it("folds a less-equal compare the same way", function()
	local proto = Proto.new({ 2 })
	proto.captured = {}
	proto:lessEqualK(3, 1, 1)
	proto:jmpIfFalse(3, 1)
	proto:loadConstant(1, 2)
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.LEKJF)
end)

test.it("keeps a compare and branch when the boolean is read later", function()
	local proto = Proto.new({ 2 })
	proto.captured = {}
	proto:lessThanK(3, 1, 1)
	proto:jmpIfFalse(3, 1)
	proto:loadConstant(1, 2)
	proto:ret(3, 1) -- returns the boolean
	optimizeTree(proto)
	test.equal(proto.ops[1][1], Op.LTK)
	test.equal(proto.ops[2][1], Op.JF)
end)

test.it("keeps a compare and branch when the branch is a jump target", function()
	local proto = Proto.new({ 2 })
	proto.captured = {}
	proto:jmpIfFalse(1, 1)   -- op 1 -> op 3 (the JF)
	proto:lessThanK(3, 1, 1) -- op 2
	proto:jmpIfFalse(3, 1)   -- op 3: entered directly
	proto:loadConstant(1, 2)
	proto:ret(1, 1)
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.LTK)
	test.equal(proto.ops[3][1], Op.JF)
end)

test.it("keeps the add when the back edge is a jump target", function()
	local proto = Proto.new({ 1 })
	proto.captured = {}
	proto:jmpIfFalse(1, 1)  -- op 1 -> op 3 (the FFLOOP)
	proto:add(3, 3, 4)      -- op 2
	proto:ffloop(4, -2)     -- op 3: entered directly, so no fusion
	proto:ret(3, 1)         -- op 4
	optimizeTree(proto)
	test.equal(proto.ops[2][1], Op.ADD)
	test.equal(proto.ops[3][1], Op.FFLOOP)
end)

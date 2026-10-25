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

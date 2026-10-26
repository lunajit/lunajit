-- JIT exact write spans (UNITS.md U24, REPORT §3 J1).
--
-- The analyzer used to describe an op's writes with a DST-driven set, which
-- was wrong for SELF (also writes a+1), NEWREC (writes a+1), SETLISTK (writes
-- no register) and FPREP (writes a..a+2), and returned whole-register tables
-- per op.  `support.writeSpan` now returns one contiguous base/count pair and
-- the facts pass stores it per pc.  These tests pin the span table, check the
-- analyzer records it, and run the same programs interpreted, compiled with
-- the pending-store peephole, and compiled without it.

local test    = require("lde-test")
local opcode  = require("lj.jit.opcode")
local Op      = opcode.Op
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")

local hasFfi = pcall(require, "ffi")
local hasBit = pcall(require, "bit")
local support, jitm, analysis
if hasFfi and hasBit then
	support  = require("lj.jit.analysis.support")
	jitm     = require("lj.jit")
	analysis = require("lj.jit.analysis")
end

local hostIt = test.skipIf(not (hasFfi and hasBit))

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

-- ============================================================================
-- The span table
-- ============================================================================

---@param op number
---@param a number
---@param b? number
---@param c? number
---@return number base
---@return number count
local function span(op, a, b, c)
	return support.writeSpan({ op, a, b, c or 0 })
end

hostIt("write spans are exact for every special op", function()
	local function eq(wantBase, wantCount, op, a, b, c)
		local base, count = span(op, a, b, c)
		test.equal(base, wantBase)
		test.equal(count, wantCount)
	end

	-- Plain single destination.
	eq(3, 1, Op.MOVE, 3)
	eq(3, 1, Op.LOADK, 3)
	eq(3, 1, Op.ADD, 3)
	eq(3, 1, Op.EQ, 3)
	eq(3, 1, Op.CLOSURE, 3)
	eq(3, 1, Op.GETUPV, 3)

	-- Two destinations: the method at a and the receiver at a+1.
	eq(3, 2, Op.SELF, 3)
	-- The record is built at a+1, not at a.
	eq(4, 1, Op.NEWREC, 3)
	-- Table stores write no register.
	eq(0, 0, Op.SETLISTK, 3)
	eq(0, 0, Op.SETLIST, 3)
	eq(0, 0, Op.SETTAB, 3)
	eq(0, 0, Op.SETFIELD, 3)
	eq(0, 0, Op.SETUPV, 3)
	eq(0, 0, Op.CLOSE, 3)
	eq(0, 0, Op.RET, 3)
	eq(0, 0, Op.JMP, 3)
	eq(0, 0, Op.JF, 3)

	-- FPREP coerces the whole loop state in place; the back edges write only
	-- the counter.
	eq(3, 3, Op.FPREP, 3)
	eq(3, 1, Op.FLOOP, 3)
	eq(3, 1, Op.FFLOOP, 3)

	-- CALL: results a..a+c-2 (c biased), none for c==1, dynamic for c==0.
	eq(3, -1, Op.CALL, 3, 1, 0)
	eq(0, 0, Op.CALL, 3, 1, 1)
	eq(3, 1, Op.CALL, 3, 1, 2)
	eq(3, 3, Op.CALL, 3, 1, 4)

	-- VARARG: b==1 packs one table at a; b>=2 writes a..a+b-2; b==0 is
	-- dynamic.
	eq(3, -1, Op.VARARG, 3, 0, 0)
	eq(3, 1, Op.VARARG, 3, 1, 0)
	eq(3, 1, Op.VARARG, 3, 2, 0)
	eq(3, 4, Op.VARARG, 3, 5, 0)
end)

hostIt("every opcode has a well-formed span", function()
	for name, code in pairs(Op) do
		local base, count = support.writeSpan({ code, 2, 2, 3 })
		test.equal(type(base), "number", name .. " base")
		test.equal(type(count), "number", name .. " count")
		if count > 0 then
			test.truthy(base >= 0, name .. " base is not negative")
		end
	end
end)

-- ============================================================================
-- The analyzer's per-pc spans
-- ============================================================================

hostIt("the facts pass records one span per pc", function()
	local proto = jitm._decode(bytecode([[
		local f, t, n = ...
		local q = f { a = 1, b = 2 }
		local tab = { 1, 2, 3 }
		local z = t:m(q)
		local s = 0
		for i = 1, n do s = s + i end
		return s, tab, z, f()
	]]))
	-- The analyzer consumes the expanded stream: jit.compile/_hot/_hotloop
	-- lower the call superinstructions first (expand.ops), and the write spans
	-- are recorded for that view.  `t:m(q)` is a SELFCALL1 in the serialized
	-- bytecode, so expand it exactly as the JIT entry points do.
	local expand = require("lj.jit.expand")
	proto.ops = expand.ops(proto.ops)
	proto.opCount = #proto.ops
	-- rt is only consulted for support checks by the analysis; emission is
	-- not part of this test.
	local plan = analysis.analyze(proto, nil, nil, {})
	test.equal(#plan.writeBase, #proto.ops)
	test.equal(#plan.writeCount, #proto.ops)
	for i = 1, #proto.ops do
		local base, count = support.writeSpan(proto.ops[i])
		test.equal(plan.writeBase[i], base)
		test.equal(plan.writeCount[i], count)
	end

	-- Spot-check the ops whose old metadata was wrong.
	local seen = {}
	for i = 1, #proto.ops do
		seen[proto.ops[i][1]] = seen[proto.ops[i][1]] or i
	end
	local selfPc = seen[Op.SELF]
	test.truthy(selfPc, "the source must emit SELF")
	test.equal(plan.writeCount[selfPc], 2)

	local recPc = seen[Op.NEWREC]
	test.truthy(recPc, "the source must emit NEWREC")
	test.equal(plan.writeBase[recPc], proto.ops[recPc][2] + 1)
	test.equal(plan.writeCount[recPc], 1)

	local setlistkPc = seen[Op.SETLISTK]
	test.truthy(setlistkPc, "the source must emit SETLISTK")
	test.equal(plan.writeCount[setlistkPc], 0)

	local fprepPc = seen[Op.FPREP]
	test.truthy(fprepPc, "the source must emit FPREP")
	test.equal(plan.writeCount[fprepPc], 3)
end)

--- The last backward branch of a chunk, with the `lo`/`hi` pair the hot-loop
--- trigger uses for a region compile.
---@param proto table
---@return number hi
---@return number lo
local function backEdge(proto)
	local ops = proto.ops
	for i = #ops, 1, -1 do
		local op, b = ops[i][1], ops[i][3]
		if (op == Op.JMP or op == Op.JF or op == Op.FLOOP or op == Op.FFLOOP)
		   and b < 0 then
			local lo = (op == Op.FLOOP or op == Op.FFLOOP) and i + b or i + 1 + b
			if lo >= 1 and lo < i then return i, lo end
		end
	end
end

hostIt("a write in the loop body drops the forState proof", function()
	-- The body overwrites the counter with a string.  The old update
	-- `w[a] and nil or forState[a]` always kept the entry (a Lua ternary
	-- cannot yield nil when both operands are truthy), so a later label
	-- reset re-marked the counter numeric and skipped its guard.
	local proto = jitm._decode(bytecode([[
		local s = 0
		for i = 1, 3 do
			i = "x"
			if i then end
			s = s + i
		end
		return s
	]]))
	local hi, lo = backEdge(proto)
	test.truthy(hi and lo, "the program must have a numeric-for region")
	local plan = analysis.analyze(proto, { lo = lo, hi = hi }, nil, {})
	local a = proto.ops[lo][2]
	test.falsy(plan.forState[a], "the written counter must not keep its proof")
	test.truthy(plan.forState[a + 1], "the limit is not written by the body")
	test.truthy(plan.forState[a + 2], "the step is not written by the body")
end)

-- ============================================================================
-- Differential: interpreted vs compiled, with and without LJ_NOPEND
-- ============================================================================

local process = require("process")
local VM = os.getenv("LJ_VM") or "vm/target/lj"

--- Runs a chunk.  `jitOn` unset pins the interpreter with LJ_NOJIT=1; with it
--- set the key is omitted entirely (an empty value still means "off").
---@param src string
---@param env? table<string, string>
---@param jitOn? boolean
---@return string stdout, string stderr
local function run(src, env, jitOn)
	local e = {}
	if not jitOn then e.LJ_NOJIT = "1" end
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src), env = e })
	if code ~= 0 then error("vm failed: " .. tostring(stderr)) end
	return ((stdout or ""):gsub("\n$", "")), stderr or ""
end

--- Checks the interpreter, the compiled path, and the compiled path with the
--- pending-store peephole disabled.  The compiled runs must show real machine
--- code in the profile, so an LJ_NOJIT leak cannot make them vacuous.
---@param src string
local function both(src)
	local interpreted = run(src)
	test.truthy(interpreted ~= "", "the chunk printed nothing")
	local compiled, stderr = run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" }, true)
	test.truthy(
		stderr:match("machine%-code calls: [1-9]")
			or stderr:match("regions compiled: [1-9]"),
		"the JIT did not compile or run machine code; stderr:\n" .. stderr)
	test.equal(compiled, interpreted)
	local nopend = run(src, { LJ_JIT_HOT = "1", LJ_NOPEND = "1" }, true)
	test.equal(nopend, interpreted)
end

test.it("method calls beside numeric temporaries agree", function()
	both([[
		local t = {}
		function t:m(x) return x * 2 + 1 end
		local function f(n)
			local s = 0
			local k = 3
			for i = 1, n do
				local q = i * 2          -- a numeric temporary
				local z = t:m(q)         -- SELF overwrites base and base+1
				s = s + z + q + k
			end
			return s
		end
		print(f(300))
	]])
end)

test.it("records built at a+1 agree", function()
	both([[
		local function add(r) return r.a + r.b end
		local function f(n)
			local s = 0
			local k = 7
			for i = 1, n do
				local r = add { a = i, b = k }
				s = s + r
			end
			return s
		end
		print(f(300))
	]])
end)

test.it("table literals with a known prefix agree", function()
	both([[
		local function f(n)
			local s = 0
			for i = 1, n do
				local t = { i, i + 1, 2 * i }
				s = s + t[1] + t[2] + t[3]
			end
			return s
		end
		print(f(300))
	]])
end)

test.it("nested numeric fors agree", function()
	both([[
		local function f(n)
			local s = 0
			for i = 1, n do
				for j = 1, n do s = s + i * j end
			end
			return s
		end
		print(f(40))
	]])
end)

test.it("packed varargs agree", function()
	both([[
		local function f(... xs)
			local s = 0
			for i = 1, #xs do s = s + xs[i] end
			return s
		end
		local total = 0
		for i = 1, 300 do total = total + f(i, i + 1, i + 2) end
		print(total)
	]])
end)

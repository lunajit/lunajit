-- Golden codegen lock (UNITS.md U06): the method JIT's generated machine code
-- must not change under pure refactors.  The host toolchain compiles a corpus
-- with the same lj.compiler -> jit._decode -> jit._compileProto path the VM's
-- hot trigger uses, and hashes `code` and `consts` with FNV-1a.
--
-- Scope: the runtime-free host subset only.  On the host `_compileProto` has
-- no `jit.rt` table, so ops that call a VM helper (GETTAB/SETTAB/GETFIELD/
-- SETFIELD/SELF/NEWTAB/CONCAT/LEN/SETLIST/SETLISTK/NEWREC/CALL/CLOSE/POW and
-- dynamic VARARG) either fail or would bake an absolute helper address into
-- the code.  Those are exercised by tests/jit.test.lua on the real VM; hashing
-- them here would make the golden depend on the build and ASLR.  CLOSURE is
-- excluded for the same reason (its creation goes through jit.rt); GETUPV and
-- SETUPV are runtime-free and are covered through nested protos.
--
-- Deliberately excluded, because U08 intentionally changes their bytes:
--   * C3: NaN and -0.0 constants (the constant-sentinel collision).
--   * C2: the sibling-label program (label scoping).
--
-- A golden mismatch is a failed refactor, not a diff to bless.  Only U24 (J1
-- write-span correction) may re-bless this table, with a reviewed diff.
--
-- The comparison patterns in the corpus avoid a lax compare fusion
-- (`LT`/`LE` immediately followed by `JF` on the same register): U23 moves
-- compareBranches into the analyzer, which would change those bytes even
-- though the refactor is pure.  `lt_branch`/`le_branch` observe the compare
-- through an EQ first, and the fusion-invariant test below enforces the rule.

local test = require("lde-test")

-- The host half needs the ffi: lj.jit.codegen requires it.  Skips cleanly on
-- a non-LuaJIT host, following tests/jit.test.lua.  `bit` is needed by the
-- FNV-1a hash and arrives with the same toolchain.
local hasBit, bit = pcall(require, "bit")
local hasFfi = hasBit and pcall(require, "ffi")

local lex, parse, compile, jitm
if hasFfi then
	lex     = require("lj.compiler.lexer")
	parse   = require("lj.compiler.parser")
	compile = require("lj.compiler.codegen")
	jitm    = require("lj.jit")
end

local it = test.skipIf(not hasFfi)

local floor = math.floor
local U32 = 4294967296
local FNV_OFFSET = 2166136261
local FNV_PRIME  = 16777619

--- FNV-1a over `s`, continuing from the 32-bit state `h`.  The multiply is
--- done in 16-bit limbs so every intermediate stays exact in a double (the
--- module's Lua 5.1 subset has no integer type and no `~`).
---@param s string
---@param h? number
---@return number
local function fnv1a(s, h)
	h = h or FNV_OFFSET
	for i = 1, #s do
		h = bit.bxor(h, s:byte(i)) % U32
		local hi, lo = floor(h / 65536), h % 65536
		h = ((hi * FNV_PRIME % 65536) * 65536 + lo * FNV_PRIME) % U32
	end
	return h
end

--- Hash `code` then `consts` with an explicit length separator, so a byte
--- moving from one to the other cannot leave the hash unchanged.
---@param code string
---@param consts string
---@return number
local function hashBytes(code, consts)
	local h = fnv1a(code)
	return fnv1a(consts, fnv1a("\0" .. #consts .. "\0", h))
end

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<golden>"), "<golden>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- The only nested proto of `src`, serialized on its own so jit._decode can
--- read it.  Nested protos have no image header of their own.
---@param src string
---@return string
local function nestedBytecode(src)
	local proto = compile(parse(lex(src, "<golden>"), "<golden>"))
	for _, constant in ipairs(proto.constants) do
		if type(constant) == "table" and constant.ops then
			return "ljb2" .. constant:serialize()
		end
	end
	error("golden corpus: no nested proto in " .. src)
end

--- Expand the call/arith superinstructions exactly as the JIT entry points do,
--- and (for a region entry) return the `lo`/`hi` pair `_hotloop` would use.
--- The backward branch is found in the serialized stream first, because
--- expansion changes every pc after the first fused op; an ADDLOOP's back edge
--- becomes the FFLOOP that follows its expanded ADD.
---@param proto lj.jit.Proto
---@return number? hi
---@return number? lo
local function expandProto(proto)
	local ops = proto.ops
	local branch
	for i = #ops, 1, -1 do
		local op, b = ops[i][1], ops[i][3]
		if op == jitm._op.ADDLOOP then
			if ops[i][4] < 0 then branch = i end
		elseif op == jitm._op.JMP or op == jitm._op.JF
		    or op == jitm._op.FLOOP or op == jitm._op.FFLOOP then
			if b < 0 then branch = i end
		end
		if branch then break end
	end
	local expand = require("lj.jit.expand")
	local newOps, pcMap = expand.ops(ops)
	proto.ops, proto.opCount = newOps, #newOps
	if not branch then return nil end
	local hi = pcMap[branch] or branch
	if newOps[hi] and newOps[hi][1] == jitm._op.ADD then hi = hi + 1 end
	local ins = newOps[hi]
	if not ins then return nil end
	local lo
	if ins[1] == jitm._op.FLOOP or ins[1] == jitm._op.FFLOOP then
		lo = hi + ins[3]
	elseif ins[1] == jitm._op.JMP or ins[1] == jitm._op.JF then
		lo = hi + 1 + ins[3]
	else
		return nil
	end
	return hi, lo
end

-- The corpus.  Every runtime-free supported opcode appears at least once:
-- MOVE, LOADK, NOT, UNM, BNOT, ADD, SUB, MUL, DIV, IDIV, MOD, BAND, BOR,
-- BXOR, SHL, SHR, SAR, EQ, LT, LE, JMP, JF, RET, VARARG (fixed), FPREP,
-- FLOOP, FFLOOP, ADDK, SUBK, MULK, MODK, GETUPV, SETUPV.
local CORPUS = {
	{ name = "arith", src = [[
		local a, b = ...
		return a + b, a - b, a * b, a / b, a // b, a % b
	]] },
	{ name = "arith_k", src = [[
		local a = ...
		return a + 1, a - 1, a * 2, a % 3
	]] },
	{ name = "bitwise", src = [[
		local a, b = ...
		return a & b, a | b, a ~ b, a << b, a >> b, a ~>> b
	]] },
	{ name = "unary", src = [[
		local a, b = ...
		return -a, ~b, not a
	]] },
	{ name = "compare_values", src = [[
		local a, b = ...
		local lt = a < b
		local le = a <= b
		local eq = a == b
		return lt, le, eq
	]] },
	-- EQ/JF and both branch bodies.  EQ is not compare-fused.
	{ name = "eq_branch", src = [[
		local a, b = ...
		local x = 0
		if a == b then x = 1 else x = 2 end
		return x
	]] },
	-- LT followed by EQ, then JF: the boolean is observed, so this is not the
	-- lax `LT; JF` shape and U23 leaves the bytes alone.
	{ name = "lt_branch", src = [[
		local a, b = ...
		local lt = a < b
		local f = lt == true
		local x = 0
		if f then x = 1 else x = 2 end
		return x
	]] },
	{ name = "le_branch", src = [[
		local a, b = ...
		local le = a <= b
		local f = le == true
		local x = 0
		if f then x = 1 else x = 2 end
		return x
	]] },
	-- JF without a comparison (truthiness) and a JMP over the else body.
	{ name = "truthy_branch", src = [[
		local a = ...
		local x = 0
		if a then x = 1 else x = 2 end
		return x
	]] },
	{ name = "and_or", src = [[
		local a, b = ...
		local x = a and b or 1
		return x
	]] },
	{ name = "constants", src = [[
		local a = ...
		local x = a
		local t = true
		local f = false
		local n = nil
		return x, t, f, n, 42
	]] },
	{ name = "vararg_fixed", src = [[
		local a, b, c = ...
		return a, b, c
	]] },
	-- Numeric for: the body does not touch the loop state, so the back edge
	-- is FFLOOP.
	{ name = "numeric_for_ffloop", src = [[
		local s = 0
		for i = 1, 10 do s = s + i end
		return s
	]] },
	-- Numeric for: the body writes the counter, so the back edge is FLOOP.
	{ name = "numeric_for_floop", src = [[
		local s = 0
		for i = 1, 10 do i = i + 1 s = s + i end
		return s
	]] },
	{ name = "numeric_for_vararg_limit", src = [[
		local n = ...
		local s = 0
		for i = 1, n, 2 do s = s + i end
		return s
	]] },
	-- Numeric for whose last body op is not an accumulator add: the back edge
	-- stays a plain FFLOOP (the ADDLOOP entries above fuse the add into it).
	{ name = "numeric_for_ffloop_sub", src = [[
		local s = 0
		for i = 1, 10 do s = s - i end
		return s
	]] },
	-- The packed arithmetic pairs the optimizer emits.
	{ name = "arith_packed", src = [[
		local a = ...
		local x = a % 3 + 1
		local y = a * 2 % 7
		return x, y
	]] },
	-- A computed value compared against a literal and branched on: the EQK
	-- writes the register it read, so the pair fuses to EQKJF.
	{ name = "compare_branch_k", src = [[
		local a = ...
		local x = 0
		if a + 1 == 2 then x = 1 else x = 2 end
		return x
	]] },
	-- While: condition is truthiness, the LT in the body feeds the next
	-- condition without an intervening JF.
	{ name = "while_loop", src = [[
		local a = ...
		local x = 0
		while a do
			x = x + 1
			a = x < 10
		end
		return x
	]] },
	-- Repeat: the backward edge is a JF on a numeric result.
	{ name = "repeat_loop", src = [[
		local a = ...
		local x = 0
		repeat
			x = x + 1
			a = x * 2
		until a
		return x
	]] },
	-- Upvalues are compiled through the nested proto, which is the only place
	-- GETUPV/SETUPV can appear and remain runtime-free.
	{ name = "upvalue_read", upvalue = true, src = [[
		local x = 1
		local function f(y) return x + y end
		return f
	]] },
	{ name = "upvalue_write", upvalue = true, src = [[
		local x = 1
		local function f(y) x = x + y return x end
		return f
	]] },
	-- Region compiles: the shared helper finds the backward edge.
	{ name = "region_for_floop", region = true, src = [[
		local s = 0
		for i = 1, 10 do i = i + 1 s = s + i end
		return s
	]] },
	{ name = "region_for_ffloop", region = true, src = [[
		local s = 0
		for i = 1, 10 do s = s + i end
		return s
	]] },
	{ name = "region_while", region = true, src = [[
		local a = ...
		local x = 0
		while a do
			x = x + 1
			a = x < 10
		end
		return x
	]] },
	{ name = "region_repeat", region = true, src = [[
		local a = ...
		local x = 0
		repeat
			x = x + 1
			a = x * 2
		until a
		return x
	]] },
}

-- ============================================================================
-- Golden data.  Generated from the post-U01 tree.  Re-bless only with a
-- reviewed diff: a mismatch means codegen changed.  B1 and B2 (see below) are
-- the intentional re-blesses.
--
-- U24 (J1 exact write spans) re-blessed `region_for_floop` because its body
-- writes the counter; `region_for_ffloop` keeps the pre-U24 bytes because the
-- loop op's own counter write is numeric.
--
-- The IEEE numeric-equality fix (F2) changed the four comparison entries:
-- `compare_values`, `eq_branch`, `lt_branch` and `le_branch`.  Their EQ paths
-- now tag-check numbers and use an SSE compare, so the generated code is
-- longer.  Every other corpus entry is unchanged.
--
-- The loop slot cache (jit.analysis.region's chooseSlotCache, jit.emit.guards)
-- re-blessed the four `region_*` entries and nothing else: a region now loads
-- its hottest numeric slots into XMM9-15 once, computes in place, and stores
-- them back at rexit/bail, so its code is longer while its loop body is
-- shorter.  Whole-function compiles (every other entry) are byte-identical,
-- which is the point of a region-only optimization: the cache needs the
-- region's no-call proof.
--
-- B1 (compiler peephole) re-blessed the 19 whole-function entries because the
-- peephole hands the JIT fewer ops: every corpus function ends in a return and
-- the pass drops the unreachable chunk-end RET (and folds MOVE;RET), so each
-- compiled function loses exactly the code emitted for that one instruction
-- (codeLen -28 or -36, never more).  The four
-- `region_*` entries are byte-identical: the removed instructions are outside
-- every region, which confirms the region codegen path itself is untouched.
-- The hashes lock the default path; with LJ_NOOPT=1 the pre-B1 values come
-- back, so a run with that knob set fails here by design.
--
-- B2 (compare-constant EQK/LTK/LEK) re-blessed exactly the four entries whose
-- source compares against a literal: `lt_branch`/`le_branch` (`== true`) and
-- `while_loop`/`region_while` (`x < 10`).  The EQK/LTK op replaces a LOADK +
-- compare, so the code is shorter (lt/le lose the EQK's tag-load path too;
-- their whole-function B1 shrink still applies).  The other 19 entries are
-- byte-identical.  LJ_NOCMPK=1 compiles the comparisons back to LOADK + EQ/LT
-- and reproduces the B1-only pins; LJ_NOOPT=1 subtracts B1's drops.
-- ============================================================================

local GOLDEN = {
	["arith"] = { hash = 0x370d6741, codeLen = 335, constsLen = 0 },
	["arith_k"] = { hash = 0x4ad54dec, codeLen = 331, constsLen = 24 },
	["bitwise"] = { hash = 0x14a12459, codeLen = 419, constsLen = 0 },
	["unary"] = { hash = 0x07b781c2, codeLen = 291, constsLen = 0 },
	["compare_values"] = { hash = 0x8cb04675, codeLen = 610, constsLen = 0 },
	["eq_branch"] = { hash = 0x9139a3f3, codeLen = 483, constsLen = 24 },
	["lt_branch"] = { hash = 0x0a6652fc, codeLen = 390, constsLen = 32 },
	["le_branch"] = { hash = 0x016d7078, codeLen = 390, constsLen = 32 },
	["truthy_branch"] = { hash = 0x4fbe2110, codeLen = 187, constsLen = 24 },
	["and_or"] = { hash = 0x688ab9a1, codeLen = 223, constsLen = 8 },
	["constants"] = { hash = 0x6b6acac6, codeLen = 238, constsLen = 24 },
	["vararg_fixed"] = { hash = 0xa1631731, codeLen = 182, constsLen = 0 },
	["numeric_for_ffloop"] = { hash = 0xf5fbdcee, codeLen = 337, constsLen = 24 },
	["numeric_for_floop"] = { hash = 0x026c8a95, codeLen = 424, constsLen = 24 },
	["numeric_for_vararg_limit"] = { hash = 0xeff1e2c6, codeLen = 376, constsLen = 24 },
	["numeric_for_ffloop_sub"] = { hash = 0xa86dba62, codeLen = 337, constsLen = 24 },
	["arith_packed"] = { hash = 0x712edee2, codeLen = 355, constsLen = 32 },
	["compare_branch_k"] = { hash = 0x3b34454f, codeLen = 379, constsLen = 24 },
	["while_loop"] = { hash = 0x5331f4d8, codeLen = 277, constsLen = 24 },
	["repeat_loop"] = { hash = 0x631350d0, codeLen = 253, constsLen = 24 },
	["upvalue_read"] = { hash = 0x35734815, codeLen = 216, constsLen = 0 },
	["upvalue_write"] = { hash = 0x55f444a9, codeLen = 260, constsLen = 0 },
	["region_for_floop"] = { hash = 0xcb724885, codeLen = 648, constsLen = 24 },
	["region_for_ffloop"] = { hash = 0x465da6de, codeLen = 566, constsLen = 24 },
	["region_while"] = { hash = 0x8c8c1d57, codeLen = 334, constsLen = 24 },
	["region_repeat"] = { hash = 0x13997a5c, codeLen = 309, constsLen = 24 },
}

-- ============================================================================

---@param entry table
---@return string code
---@return string consts
local function generated(entry)
	local proto
	if entry.upvalue then
		proto = jitm._decode(nestedBytecode(entry.src))
	else
		proto = jitm._decode(bytecode(entry.src))
	end
	local hi, lo = expandProto(proto)
	if entry.region then
		if not hi then error("golden corpus: no backward branch in " .. entry.name) end
		return jitm._compileProto(proto, { lo = lo, hi = hi })
	end
	return jitm._compileProto(proto)
end

--- Formats a hash so the failure text is directly usable in GOLDEN.
local function hex(h) return string.format("0x%08x", h) end

it("the golden hash is FNV-1a with a length separator", function()
	-- Reference vectors for 32-bit FNV-1a.
	test.equal(fnv1a(""), 2166136261)
	test.equal(fnv1a("a"), 0xe40c292c)
	test.equal(fnv1a("foobar"), 0xbf9cf968)
	-- The separator makes the split observable: the same bytes hashed as
	-- (code, consts) differ from the concatenation.
	test.notEqual(hashBytes("ab", "c"), hashBytes("a", "bc"))
	local separator = "\0" .. 0 .. "\0"
	test.equal(hashBytes("", ""), fnv1a(separator, fnv1a("")))
end)

it("no corpus entry uses the lax LT/LE; JF fusion U23 changes", function()
	for _, entry in ipairs(CORPUS) do
		local src = entry.upvalue and nestedBytecode(entry.src) or bytecode(entry.src)
		local ops = jitm._decode(src).ops
		for i = 1, #ops - 1 do
			local op, a = ops[i][1], ops[i][2]
			if (op == jitm._op.LT or op == jitm._op.LE)
			   and ops[i + 1][1] == jitm._op.JF and ops[i + 1][2] == a then
				error("golden corpus entry '" .. entry.name
					.. "' has a lax compare fusion at op " .. i
					.. "; observe the comparison through EQ first", 0)
			end
		end
	end
end)

it("the corpus covers every runtime-free supported opcode", function()
	local required = {
		MOVE = true, LOADK = true, NOT = true, UNM = true, BNOT = true,
		ADD = true, SUB = true, MUL = true, DIV = true, IDIV = true, MOD = true,
		BAND = true, BOR = true, BXOR = true, SHL = true, SHR = true, SAR = true,
		EQ = true, LT = true, LE = true, JMP = true, JF = true, RET = true,
		VARARG = true, FPREP = true, FLOOP = true, FFLOOP = true,
		ADDK = true, SUBK = true, MULK = true, MODK = true,
		GETUPV = true, SETUPV = true,
		-- Superinstructions the optimizer emits from ordinary sources.
		ADDLOOP = true, MODKADDK = true, MULKMODK = true, EQKJF = true,
	}
	local names = {}
	for name, code in pairs(jitm._op) do names[code] = name end
	local seen = {}
	for _, entry in ipairs(CORPUS) do
		local src = entry.upvalue and nestedBytecode(entry.src) or bytecode(entry.src)
		for _, ins in ipairs(jitm._decode(src).ops) do
			local name = names[ins[1]]
			if not name then error("golden corpus: unknown opcode " .. tostring(ins[1])) end
			seen[name] = true
		end
	end
	local missing = {}
	for name in pairs(required) do
		if not seen[name] then missing[#missing + 1] = name end
	end
	table.sort(missing)
	test.equal(#missing, 0, "missing opcodes: " .. table.concat(missing, ", "))
end)

it("generated code and constants match the golden hashes", function()
	local actual = {}
	local mismatches = {}
	for _, entry in ipairs(CORPUS) do
		local code, consts = generated(entry)
		local h = hashBytes(code, consts)
		local want = GOLDEN[entry.name]
		if not want then
			mismatches[#mismatches + 1] = {
				entry = entry, code = code, consts = consts, hash = h,
				reason = "no golden entry",
			}
		elseif want.hash ~= h or want.codeLen ~= #code or want.constsLen ~= #consts then
			mismatches[#mismatches + 1] = {
				entry = entry, code = code, consts = consts, hash = h,
				reason = want.hash ~= h and "hash differs" or "length differs",
				want = want,
			}
		end
		actual[entry.name] = { hash = h, codeLen = #code, constsLen = #consts }
	end

	if #mismatches == 0 then return end

	-- Print every actual value as a Lua table so a reviewer can compare and,
	-- only if authorized (U24), replace the table.  The test still fails.
	local lines = {}
	for _, entry in ipairs(CORPUS) do
		local a = actual[entry.name]
		if a then
			lines[#lines + 1] = string.format(
				'\t["%s"] = { hash = %s, codeLen = %d, constsLen = %d },',
				entry.name, hex(a.hash), a.codeLen, a.constsLen)
		end
	end
	local first = mismatches[1]
	local want = first.want
	local detail = string.format(
		"golden codegen mismatch (%d of %d entries); first mismatch: %s\n"
		.. "  source: %s\n"
		.. "  expected hash: %s   actual hash: %s\n"
		.. "  expected code/consts lengths: %s/%s   actual: %d/%d\n"
		.. "  reason: %s\n"
		.. "actual values for review (only U24 may re-bless):\n%s",
		#mismatches, #CORPUS, first.entry.name,
		(first.entry.src:gsub("^\n", ""):gsub("%s+$", "")),
		want and hex(want.hash) or "<none>", hex(first.hash),
		want and tostring(want.codeLen) or "-", want and tostring(want.constsLen) or "-",
		#first.code, #first.consts,
		first.reason,
		table.concat(lines, "\n"))
	error(detail, 0)
end)

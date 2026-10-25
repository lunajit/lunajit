-- Bytecode serialization: the ljbc binary image the C VM loads, and the
-- Lua-source dump/load pair used for debugging.

local test    = require("lde-test")
local Proto   = require("lj.compiler.opcode")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local comp    = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return lj.Proto
local function compile(src)
	return comp(parse(lex(src, src), src))
end

--- Run a raw ljbc image, returning its exit code and trimmed stdout.
---@param image string
---@return number code, string stdout
local function exec(image)
	local code, stdout = process.exec(VM, { "-" }, { stdin = image })
	return code, ((stdout or ""):gsub("\n$", ""))
end

--- Run a proto through the VM and return what it printed.
---@param proto lj.Proto
---@return string
local function runProto(proto)
	local code, stdout = exec(proto:bytecode())
	if code ~= 0 then error("VM exited with " .. tostring(code)) end
	return stdout
end

--- Lowercase hex of a byte string, for byte-for-byte expectations.
---@param s string
---@return string
local function hex(s)
	return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

-- ============================================================================
-- ljbc images
-- ============================================================================

-- An independent decoder for the debug table, written against the format
-- documentation in Proto:serialize rather than against its encoder.  The
-- debug table is run-length encoded and every consumer (vm/bytecode.c,
-- src/jit/bytecode.lua) decodes it separately, so a round-trip through a
-- second implementation is the only check that all three agree.
---
--- Decodes every proto's (line, col) table from a serialized proto body,
--- returning them in read order.
---@param body string  a proto without the 4-byte magic
---@return { lines: integer[], cols: integer[] }[]
local function decodeDebug(body)
	local p = 1
	local out = {}
	local function u8()
		local v = body:byte(p)
		p = p + 1
		return v
	end
	local function u16()
		local lo, hi = body:byte(p, p + 1)
		p = p + 2
		return lo + hi * 256
	end
	--- Unsigned LEB128.
	local function varint()
		local v, shift = 0, 1
		while true do
			local b = u8()
			v = v + (b % 0x80) * shift
			if b < 0x80 then return v end
			shift = shift * 128
		end
	end
	local function unzig(v) return v % 2 == 0 and v / 2 or -(v + 1) / 2 end
	local function readProto()
		u8() u8() u8()                       -- numParams, hasVararg, numRegs
		local nupv, nconsts, nops = u16(), u16(), u16()
		-- Recorded before the nested protos are read, so `out` is in the same
		-- order as allProtos below; serialize writes them the other way round.
		local entry = { lines = {}, cols = {}, nops = nops }
		out[#out + 1] = entry
		p = p + nupv * 2
		for _ = 1, nconsts do
			local tag = u8()
			if tag == 3 then p = p + 8
			elseif tag == 4 then
				local len = u16()
				p = p + len
			elseif tag == 5 then readProto() end
		end
		p = p + nops * 4
		local line, col, at = 0, 0, 0
		while at < nops do
			local count = varint()
			line = line + unzig(varint())
			col = col + unzig(varint())
			for _ = 1, count do
				at = at + 1
				entry.lines[at], entry.cols[at] = line, col
			end
		end
	end
	readProto()
	return out
end

--- Every proto in a chunk, depth first in the order serialize writes them.
---@param proto lj.Proto
---@return lj.Proto[]
local function allProtos(proto)
	local out = { proto }
	for _, k in ipairs(proto.constants or {}) do
		if type(k) == "table" and k.ops then
			for _, sub in ipairs(allProtos(k)) do out[#out + 1] = sub end
		end
	end
	return out
end

test.it("the debug table round-trips through an independent decoder", function()
	local proto = compile([[
local a = 1
local b = 2

local function f(x)
	local t = {}
	for i = 1, x do
		t[i] = i * a + b
	end
	return t
end

if a then
	return f(b)
end
return a
]])
	local decoded = decodeDebug(proto:serialize())
	local expected = allProtos(proto)
	test.equal(#decoded, #expected, "one debug table per proto")
	for i, want in ipairs(expected) do
		local got = decoded[i]
		test.equal(got.nops, want.opCount, "op count of proto " .. i)
		for op = 1, want.opCount do
			test.equal(got.lines[op], want.lines[op], "line of proto " .. i .. " op " .. op)
			test.equal(got.cols[op], want.cols[op], "col of proto " .. i .. " op " .. op)
		end
	end
end)

test.it("the debug table handles single ops, long runs and jumps", function()
	-- One op: the run is length 1 and both deltas are from zero.
	local one = decodeDebug(compile("return 1"):serialize())
	test.equal(#one[1].lines, one[1].nops)

	-- A loop body: many ops sharing one position, then a backward jump to a
	-- position further up, so the line delta goes negative.
	local loop = compile("for i = 1, 10 do\n\tlocal x = i\n\tprint(x)\nend\n")
	local p = loop
	local got = decodeDebug(p:serialize())[1]
	for op = 1, p.opCount do
		test.equal(got.lines[op], p.lines[op], "loop line at op " .. op)
		test.equal(got.cols[op], p.cols[op], "loop col at op " .. op)
	end
end)

test.it("bytecode starts with the ljbc magic", function()
	test.equal(compile("return 1"):bytecode():sub(1, 4), "ljb2")
end)

test.it("serialize omits the magic so nested protos can embed", function()
	local proto = compile("return 1")
	test.equal(proto:bytecode(), "ljb2" .. proto:serialize())
end)

test.it("writes one four-byte field per instruction, WIDE and wrapped", function()
	local proto = setmetatable({
		numParams = 0, hasVararg = false, numRegs = 3,
		upvalues = {}, constants = {},
		ops = {
			{ 0, -1, -2, -3 },  -- normal: every operand wraps two's-complement
			{ 1, 2, 300, 0 },   -- LOADK (WIDE): index split little-endian
			{ 28, 0, -3, 0 },   -- JMP (WIDE): negative offset as u16
		},
		opCount = 3,
		lines = { 1, 1, 2 },
		cols = { 1, 1, 5 },
	}, Proto)
	-- header: 00 00 03 | 00 00 | 00 00 | 03 00
	-- ops:    00 ff fe fd | 01 02 2c 01 | 1c 00 fd ff
	-- debug:  02 02 02 | 01 02 08
	test.equal(hex(proto:serialize()),
		"00000300000000030000fffefd01022c011c00fdff020202010208")
end)

test.it("serializes a fixed corpus to identical bytes", function()
	-- Captured from the pre-batching encoder.  Each case exercises a
	-- different part of the wire format: plain ops, constants, nested protos,
	-- WIDE operands (positive index and signed jump), and debug runs.
	-- B1 re-blessed every case: the peephole drops unreachable instructions
	-- (the chunk-end RET after an explicit return) and folds MOVE;RET, which
	-- lowers each header's op count and the debug runs, with every other
	-- field unchanged.  These pins lock the default output; LJ_NOOPT=1 brings
	-- the pre-B1 hex back, so a run with that knob set fails here by design.
	--
	-- B2 (compare-constant EQK/LTK/LEK) re-blessed case 3 only: `n < 500`
	-- becomes one LTK instead of LOADK + LT, so the image shrinks by one
	-- instruction.  LJ_NOCMPK=1 reproduces the pre-B2 case-3 hex.
	local corpus = {
		{ "return 42",
			"6c6a6232000002000001000200030000000000004540010101001f010200020202" },
		{ "local t = {a = 1} return t.a",
			"6c6a623200000300000200050003000000000000f03f04010061060100010102010005010202040201021f020200030202020024" },
		{ "local n = 0 while n < 500 do n = n + 1 end return n",
			"6c6a6232000003000003000600030000000000000000030000000000407f4003000000000000f03f01010100310201021d020200280101031c00fcff1f01020001020202001802002201001c" },
		{ "local function f(a, b, ...) return a + b, ... end return f(1, 2, 3)",
			"6c6a6232000006000004000700050201050000000003000b030102240400001f03000003023a03000000000000f03f03000000000000004003000000000000084020010100000201000103020001040300010504001e0204001f020000010202060064" },
		{ [[return -3.14, "hello\nworld", true, false, nil]],
			"6c6a6232000006000004000600031f85eb51b81e09c0040b0068656c6c6f0a776f726c64020101010100010202000103030001040400010500001f010600060202" },
		{ "local x = 1 local function f() return x + 2 end return f()",
			"6c6a623200000400000200050003000000000000f03f05000002010001000300010003000000000000004021010100280101011f0102000302400101010020020200000302001e0301001f030000010202010018030048" },
	}
	for i, case in ipairs(corpus) do
		test.equal(hex(compile(case[1]):bytecode()), case[2], "corpus case " .. i)
	end
end)

test.it("the header records the parameter count and vararg flag", function()
	local proto = compile("local function f(a, b, ...) return a end return f(1)")
	local bytes = proto:serialize()
	-- Top-level chunk: 0 parameters, not vararg.
	test.equal(bytes:byte(1), 0)
	test.equal(bytes:byte(2), 0)
end)

test.it("runs a serialized integer", function()
	test.equal(runProto(compile("return 42")), "42")
end)

test.it("round-trips a float with full precision", function()
	test.equal(runProto(compile("return 0.1 + 0.2")), tostring(0.1 + 0.2))
end)

test.it("round-trips negative numbers", function()
	test.equal(runProto(compile("return -3.14")), "-3.14")
end)

test.it("round-trips string constants with escapes", function()
	test.equal(runProto(compile([[return "hello\nworld"]])), "hello\nworld")
end)

test.it("round-trips an empty string constant", function()
	test.equal(runProto(compile([[return "" .. "x"]])), "x")
end)

test.it("round-trips boolean constants", function()
	test.equal(runProto(compile("return true")), "true")
	test.equal(runProto(compile("return false")), "false")
end)

test.it("round-trips nil", function()
	test.equal(runProto(compile("return nil")), "nil")
end)

test.it("round-trips nested protos", function()
	test.equal(runProto(compile("local function f() return 3 end return f()")), "3")
end)

test.it("round-trips protos nested two levels deep", function()
	local src = "local function a() local function b() return 7 end return b() end return a()"
	test.equal(runProto(compile(src)), "7")
end)

test.it("round-trips upvalue descriptors", function()
	local src = [[
		local x = 1
		local function f()
			local function g() return x + 2 end
			return g()
		end
		return f()
	]]
	test.equal(runProto(compile(src)), "3")
end)

test.it("encodes constant indexes wider than a byte", function()
	-- More than 256 distinct constants forces the 16-bit LOADK operand.
	local parts = { "local s = 0" }
	for i = 1, 300 do parts[#parts + 1] = ("s = s + %d.5"):format(i) end
	parts[#parts + 1] = "return s"
	test.equal(runProto(compile(table.concat(parts, "\n"))), "45300")
end)

test.it("encodes backward jumps as signed offsets", function()
	test.equal(runProto(compile("local n = 0 while n < 500 do n = n + 1 end return n")), "500")
end)

-- ============================================================================
-- Rejecting bad input
-- ============================================================================

test.it("rejects an image without the magic", function()
	local code = exec("not bytecode at all")
	test.notEqual(code, 0)
end)

test.it("rejects an empty image", function()
	local code = exec("")
	test.notEqual(code, 0)
end)

test.it("rejects a truncated image", function()
	local image = compile("local x = 1 + 2 return x"):bytecode()
	local code = exec(image:sub(1, #image - 4))
	test.notEqual(code, 0)
end)

-- ============================================================================
-- dump / load  (Lua source form, for debugging)
-- ============================================================================

test.it("dumps a chunk as loadable Lua source", function()
	local dump = compile("return 42"):dump()
	test.includes(dump, "return {")
	test.includes(dump, "opCount=")
	test.includes(dump, "42")
end)

test.it("round-trips a chunk through dump/load", function()
	local proto = compile("return 1 + 2 * 3")
	local loaded = Proto.load(proto:dump())
	test.truthy(loaded)
	test.equal(loaded.opCount, proto.opCount)
	test.equal(loaded.numParams, proto.numParams)
	test.equal(loaded.hasVararg, proto.hasVararg)
	test.equal(runProto(loaded), "7")
end)

test.it("a reloaded chunk serializes identically", function()
	local proto = compile("local t = {a = 1} return t.a")
	local loaded = Proto.load(proto:dump())
	test.equal(loaded:serialize(), proto:serialize())
end)

test.it("dump/load keeps nested protos", function()
	local proto = compile("local x = 1 local function f() return x + 2 end return f()")
	local loaded = Proto.load(proto:dump())
	test.truthy(loaded)

	local hasChild = false
	for _, c in ipairs(loaded.constants) do
		if type(c) == "table" and c.ops then hasChild = true break end
	end
	test.truthy(hasChild)
	test.equal(runProto(loaded), "3")
end)

test.it("load returns nil plus an error on invalid input", function()
	local proto, err = Proto.load("this is not valid lua code !!!")
	test.falsy(proto)
	test.truthy(err)
end)

-- ============================================================================
-- disasm
-- ============================================================================

test.it("disassembles a chunk", function()
	local text = compile("return 1 + 2"):disasm()
	test.includes(text, "LOADK")
	-- Constant folding turns `1 + 2` into LOADK 3, so no ADD remains.
	test.falsy(text:find("ADD"))
	test.includes(text, "RET")
end)

test.it("constant folding: arithmetic, comparisons, concat, const locals", function()
	-- Folded expressions produce a single LOADK each; `x` is a const local
	-- propagated through `x * 3 + 1`.
	local ops = compile("const x = 2 return x * 3 + 1, 1 < 2, 'a' .. 'b', 0 / 0"):disasm()
	test.falsy(ops:find("MUL"))
	test.falsy(ops:find("ADD"))
	test.falsy(ops:find("LT"))
	test.falsy(ops:find("CONCAT"))
end)

test.it("disassembles nested protos", function()
	local text = compile("local function f() return 9 end return f()"):disasm()
	test.includes(text, "CLOSURE")
	test.includes(text, "main/")
end)

test.it("ljb3 deduplicates string constants across nested protos", function()
	local proto = compile([[
local function f() return "fusion-marker" end
local function g() return "fusion-marker" end
return f() .. g()]])
	local image = proto:bytecode({ debug = false })
	test.equal(image:sub(1, 4), "ljb3")
	test.equal(image:byte(5), 0, "debug flag is clear")
	local _, count = image:gsub("fusion%-marker", "")
	test.equal(count, 1, "the repeated string is stored once")
end)

test.it("ljb3 stripped images still run and keep debug runs optional", function()
	local proto = compile("local function f() return 'x' end return f()")
	local stripped = proto:bytecode({ debug = false })
	local kept = proto:bytecode({ debug = true })
	test.equal(stripped:byte(5), 0)
	test.equal(kept:byte(5), 1)
	test.truthy(#stripped < #kept, "stripping removes debug data")
	local code = exec(stripped)
	test.equal(code, 0)
end)

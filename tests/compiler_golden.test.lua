-- Golden bytecode lock for the compiler split (UNITS.md U27): Proto:bytecode()
-- must stay byte-identical while codegen.lua is split across compiler modules.
-- The hashes below were captured before the split; a mismatch is a failed
-- refactor, not a diff to bless, unless an intentional bytecode-layout change
-- says otherwise.  B1 (the compiler peephole in src/compiler/optimize.lua)
-- re-blessed all five entries: the pass drops instructions no execution can
-- reach (the chunk-end RET after an explicit return) and folds MOVE;RET, so
-- each image shrinks by whole instructions while its constants, upvalues and
-- header fields are unchanged.  The pins lock the default bytecode; with
-- LJ_NOOPT=1 the pre-B1 lengths and hashes come back, so a run with that knob
-- set fails here by design.
--
-- B2 (compare-constant EQK/LTK/LEK) re-blessed entry 1 only: its `x < 100`
-- and `x < 50` now emit LTK instead of LOADK + LT, four bytes shorter per
-- comparison.  LJ_NOCMPK=1 reproduces the B1-only entry-1 pin.
--
-- B3 (TFORCALL + JNIL) re-blessed entry 1 again: its `for k, v in pairs(...)`
-- now iterates with TFORCALL + JNIL (two ops, plus the control-value MOVE
-- before the loop) instead of three MOVEs, CALL, LOADK, EQ, NOT, JF, and two
-- more MOVEs.  Eight instructions (32 bytes) shorter.  LJ_NOTFORCALL=1
-- reproduces the pre-B3 pin.
--
-- The interpreter superinstructions re-blessed entry 1 once more (285 -> 277
-- bytes): its `for i = 1, 10, 2 do x = x + i end` now takes ADDLOOP, and its
-- `while x < 100` and `repeat ... until x < 50` take the compare-and-branch
-- pairs, each dropping whole instructions.  The other four entries are
-- byte-identical; LJ_NOCALLFUSE=1 reproduces the pre-superinstruction pins.
--
-- The corpus covers labelled jumps, numeric/generic for, while/repeat,
-- compound assignment, ternaries, coalescing, varargs, nested functions,
-- closures and constant folding.  It deliberately avoids NaN and -0.0, whose
-- host float encoding is checked separately in tests/compiler_constants.test.lua.

local test = require("lde-test")
local bit = require("bit")
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")

local floor = math.floor
local U32 = 4294967296
local FNV_OFFSET = 2166136261
local FNV_PRIME = 16777619

--- FNV-1a over `s`, 32 bits, multiplied in 16-bit limbs so every intermediate
--- stays exact in a double (Lua 5.1 has no integer type and no `~`).
---@param s string
---@return number
local function fnv1a(s)
	local h = FNV_OFFSET
	for i = 1, #s do
		h = bit.bxor(h, s:byte(i)) % U32
		local hi, lo = floor(h / 65536), h % 65536
		h = ((hi * FNV_PRIME % 65536) * 65536 + lo * FNV_PRIME) % U32
	end
	return h
end

-- The chunk name doubles as parser source text for span resolution (as the
-- rest of the suite does).  A fixed six-byte, single-line name keeps the debug
-- line/column runs deterministic.
local CHUNK = "golden"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, CHUNK), CHUNK))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- source, image length, FNV-1a of the image.
local CORPUS = {
	{
		[=[local function f(a, b, ...) return a + b, ... end
local x, y = f(1, 2, 3, 4)
for i = 1, 10, 2 do x = x + i end
for k, v in pairs({a=1}) do x = x + v end
while x < 100 do x = x + 1 end
repeat x = x - 1 until x < 50
do local a = 1; do goto done ::done:: a = a + 1 end end
return x, y]=],
		277, 0x7e4a03dc,
	},
	{
		[=[local a = 1
a += 2
a -= 1
local s = "x" .. 1
return a, s, a ? 1 : 2, nil ?? 3, s:upper(), ({}).x]=],
		168, 161569945,
	},
	{
		[=[return function(...) local t = {...}; return t[1] end, 1 < 2, "a" < "b", "s" == "s"]=],
		86, 3392612613,
	},
	{
		[=[local a = 0
do goto x ::x:: a = a + 1 end
do goto x ::x:: a = a + 10 end
return a]=],
		68, 320848531,
	},
	{
		[=[local x = 1
do local y = x x = 2 return function() return x + y end end]=],
		96, 2619478475,
	},
}

for i, entry in ipairs(CORPUS) do
	test.it("compiler bytecode golden " .. i, function()
		local image = bytecode(entry[1])
		test.equal(#image, entry[2])
		test.equal(fnv1a(image), entry[3])
	end)
end

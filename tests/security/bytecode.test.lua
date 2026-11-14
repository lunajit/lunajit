-- The ljb4 reader is the verifier for everything the interpreter trusts.
--
-- `load`, `loadstring` and the command-line reader all hand untrusted bytes to
-- vm/load.c, and the interpreter indexes registers, constants, upvalue cells and
-- branch targets without repeating a bounds check.  So every image here is
-- built by hand from `require("lj.ops")` (not by the compiler): the valid ones
-- pin the encoding, and each malformed one must be rejected with an ordinary
-- loader error before it can be called -- exit status 1 and an `lj: ...`
-- message, never a crash or a hang.  Every VM run goes through `timeout`.
--
-- The positive corpus also proves the verifier is not stricter than the encoder:
-- these images are minimal versions of what the compiler emits.

local test    = require("lde-test")
local ops     = require("lj.ops")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

-- ============================================================================
-- Minimal ljb4 encoder (the format is normative in src/ops.lua)
-- ============================================================================

local OPMAP = {}
for i, op in ipairs(ops) do OPMAP[op.name] = { idx = i - 1, ad = op.d ~= nil } end

local function u8(v) return string.char(v % 256) end
local function u16(v) return u8(v) .. u8(math.floor(v / 256)) end
local function u32(v)
	return u8(v) .. u8(math.floor(v / 256)) .. u8(math.floor(v / 65536))
		.. u8(math.floor(v / 16777216))
end

--- Little-endian IEEE-754, exact for the integral constants the fixtures use.
--- (LuaJIT, the host the tests run on, has no string.pack.)
local function f64(v)
	if v == 0 then return string.rep("\0", 8) end
	local sign = v < 0 and 0x80 or 0
	local m, e = math.frexp(math.abs(v))   -- |v| = m * 2^e, 0.5 <= m < 1
	local frac = m * 2 - 1
	local hi = math.floor(frac * 2 ^ 20)
	local lo = math.floor((frac * 2 ^ 20 - hi) * 2 ^ 32 + 0.5)
	if lo == 2 ^ 32 then lo = 0; hi = hi + 1 end
	local be = e - 1 + 1023
	return u8(lo % 256) .. u8(math.floor(lo / 256) % 256)
		.. u8(math.floor(lo / 65536) % 256) .. u8(math.floor(lo / 16777216) % 256)
		.. u8(hi % 256) .. u8(math.floor(hi / 256) % 256)
		.. u8(math.floor(hi / 65536) % 16 + (be % 16) * 16)
		.. u8(math.floor(be / 16) + sign)
end

--- Replaces the 16-bit field that starts at `pos` (1-based).
local function patchU16(s, pos, v)
	return s:sub(1, pos - 1) .. u16(v) .. s:sub(pos + 2)
end

--- One instruction word.  For ABC ops (a, b, c); for AD ops (a, d) in the
--- third argument, exactly like Proto:emit.
local function I(name, a, b, c)
	local spec = assert(OPMAP[name], "unknown opcode " .. name)
	if spec.ad then
		return spec.idx + (a or 0) * 256 + (c or 0) * 65536
	end
	return spec.idx + (a or 0) * 256 + (b or 0) * 65536 + (c or 0) * 16777216
end

--- A proto spec:
---   { numparams, isvararg, framesize, nupvals, uvdesc = {..},
---     k = { {tag=0..5, val=...}, ... }, code = { words }, debug }
local function collectStrings(k, pool, list)
	for i = 1, #k do
		local c = k[i]
		if c.tag == 4 then
			if not pool[c.val] then pool[c.val] = #list + 1; list[#list + 1] = c.val end
		elseif c.tag == 5 then
			collectStrings(c.val.k, pool, list)
		end
	end
end

local function encodeProto(p, pool)
	local out = { u8(p.numparams or 0), u8(p.isvararg or 0), u8(p.framesize or 0) }
	out[#out + 1] = u16(p.nupvals or 0)
	out[#out + 1] = u16(#(p.k or {}))
	out[#out + 1] = u32(#p.code)
	for i = 1, #(p.uvdesc or {}) do
		local d = p.uvdesc[i]
		out[#out + 1] = u16(d >= 0 and d or d + 65536)
	end
	for i = 1, #(p.k or {}) do
		local c = p.k[i]
		out[#out + 1] = u8(c.tag)
		if c.tag == 3 then
			out[#out + 1] = f64(c.val)
		elseif c.tag == 4 then
			out[#out + 1] = u16(assert(pool[c.val], "string missing from pool"))
		elseif c.tag == 5 then
			out[#out + 1] = encodeProto(c.val, pool)
		end
	end
	for i = 1, #p.code do out[#out + 1] = u32(p.code[i]) end
	if p.debug then
		out[#out + 1] = p.debug
	end
	return table.concat(out)
end

local function image(root, flags)
	local pool, list = {}, {}
	collectStrings(root.k or {}, pool, list)
	local out = { "ljb4", u8(flags or 0), u16(#list) }
	for _, s in ipairs(list) do out[#out + 1] = u16(#s) .. s end
	out[#out + 1] = encodeProto(root, pool)
	return table.concat(out)
end

-- ============================================================================
-- Running images
-- ============================================================================

local function runBytes(bytes)
	local code, stdout, stderr = process.exec("timeout", { "30", VM, "-" }, { stdin = bytes })
	return code or -1, (stdout or ""):gsub("\n$", ""), stderr or ""
end

local function expectOk(name, bytes, expected)
	local code, out, err = runBytes(bytes)
	test.equal(code, 0, name .. ": " .. err)
	test.equal(out, expected, name .. " stdout")
end

--- A malformed image must raise a loader error: exit 1 with the lj: prefix --
--- not a signal, not a timeout, not a silent success.
local function expectReject(name, bytes)
	local code, _, err = runBytes(bytes)
	test.equal(code, 1, name .. ": expected a loader error, got exit " .. code)
	test.truthy(err:find("lj: ", 1, true), name .. ": " .. err)
end

local function valid()
	return {
		framesize = 3,
		k = {},
		code = { I("KSHORT", 0, nil, 42), I("RET1", 0) },
	}
end

-- ============================================================================
-- Valid minimal images
-- ============================================================================

test.it("hand-built images load and run", function()
	expectOk("constant return", image(valid()), "42")

	local add = {
		framesize = 3,
		k = {},
		code = {
			I("KSHORT", 0, nil, 40), I("KSHORT", 1, nil, 2),
			I("ADDVV", 2, 0, 1), I("RET1", 2),
		},
	}
	expectOk("add", image(add), "42")

	local str = {
		framesize = 3,
		k = { { tag = 4, val = "x" } },
		code = {
			I("TNEW", 0, 0, 0), I("KSHORT", 1, nil, 7),
			I("TSETS", 1, 0, 1), I("TGETS", 2, 0, 1), I("RET1", 2),
		},
	}
	expectOk("table constant key", image(str), "7")

	local jump = {
		framesize = 3,
		k = {},
		code = {
			I("KSHORT", 0, nil, 1),
			I("JMP", 0, nil, 0x8000 + 1),   -- target: RET1
			I("KSHORT", 0, nil, 9),
			I("RET1", 0),
		},
	}
	expectOk("jump", image(jump), "1")

	-- ISLT; JMP pair: true enters the JMP, false skips it.
	local cmp = {
		framesize = 3,
		k = {},
		code = {
			I("KSHORT", 0, nil, 1), I("KSHORT", 1, nil, 2),
			I("ISLT", 0, nil, 1), I("JMP", 0, nil, 0x8000 + 1),
			I("KSHORT", 0, nil, 9), I("RET1", 0),
		},
	}
	expectOk("compare pair", image(cmp), "1")

	-- A numeric for: FORI exit after FORL, FORL back to the body.
	local nfor = {
		framesize = 6,
		k = {},
		code = {
			I("KSHORT", 4, nil, 0),
			I("KSHORT", 0, nil, 1), I("KSHORT", 1, nil, 3), I("KSHORT", 2, nil, 1),
			I("FORI", 0, nil, 0x8000 + 2),         -- exit: AFTER FORL (index 7)
			I("ADDVV", 4, 4, 3),
			I("FORL", 0, nil, 0x8000 - 2),         -- body start (FORI+1 = index 5)
			I("RET1", 4),
		},
	}
	-- FORI at index 4 targets 8; code[7] must be FORL.
	expectOk("numeric for", image(nfor), "6")
end)

-- ============================================================================
-- Malformed images
-- ============================================================================

local function mutate(fn)
	local p = valid()
	fn(p)
	return image(p)
end

test.it("container faults are rejected", function()
	expectReject("bad magic", "ljb3" .. image(valid()):sub(5))
	expectReject("truncated", image(valid()):sub(1, -2))
	expectReject("trailing bytes", image(valid()) .. "x")
	expectReject("bad flags", image(valid(), 2))
	expectReject("bad constant tag", mutate(function(p) p.k = { { tag = 6 } } end))
	expectReject("bad string index", (function()
		local p = valid()
		p.k = { { tag = 4, val = "x" } }
		local img = image(p)
		-- Skip magic/flags/nstrings, the pool, then 12 bytes of proto header;
		-- the first constant is tag 4 followed by its u16 pool index.
		local count = img:byte(6) + img:byte(7) * 256
		local at = 8
		for _ = 1, count do
			local len = img:byte(at) + img:byte(at + 1) * 256
			at = at + 2 + len
		end
		return patchU16(img, at + 12 + 1, 0)
	end)())
end)

test.it("header and register faults are rejected", function()
	expectReject("frame too large", mutate(function(p) p.framesize = 251 end))
	expectReject("numparams above frame", mutate(function(p) p.numparams = 4 end))
	expectReject("bad vararg flag", mutate(function(p) p.isvararg = 2 end))
	expectReject("root upvalues", mutate(function(p)
		p.nupvals = 1
		p.uvdesc = { 0 }
	end))
	expectReject("register out of range", mutate(function(p)
		p.code = { I("KSHORT", 3, nil, 1), I("RET1", 3) }
	end))
	expectReject("bad A operand", mutate(function(p)
		-- IST has no A operand; a nonzero one is not a valid word.
		p.code = { I("IST", 1, nil, 0), I("RET1", 0) }
	end))
	expectReject("bad upvalue index", mutate(function(p)
		p.code = { I("UGET", 0, nil, 0), I("RET1", 0) }
	end))
end)

test.it("constant faults are rejected", function()
	expectReject("constant index out of range", mutate(function(p)
		p.code = { I("KGET", 0, nil, 1), I("RET1", 0) }
	end))
	expectReject("number constant expected", mutate(function(p)
		p.k = { { tag = 4, val = "x" } }
		p.code = {
			I("KSHORT", 0, nil, 1), I("ISLTK", 0, nil, 1),
			I("JMP", 0, nil, 0x8000 + 1), I("RET0", 0), I("RET0", 0),
		}
	end))
	expectReject("string constant expected", mutate(function(p)
		p.k = { { tag = 3, val = 1 } }
		p.code = { I("TNEW", 0, 0, 0), I("TGETS", 1, 0, 1), I("RET1", 1) }
	end))
	expectReject("KGET of a proto", (function()
		local child = { framesize = 1, k = {}, code = { I("RET0", 0) } }
		local p = valid()
		p.k = { { tag = 5, val = child } }
		p.code = { I("KGET", 0, nil, 1), I("RET1", 0) }
		return image(p)
	end)())
	expectReject("primitive out of range", mutate(function(p)
		p.code = { I("KPRI", 0, nil, 3), I("RET1", 0) }
	end))
	expectReject("TNEW hash hint", mutate(function(p)
		p.code = { I("TNEW", 0, 0, 21), I("RET0", 0) }
	end))
end)

test.it("branch and pairing faults are rejected", function()
	expectReject("jump target out of range", mutate(function(p)
		p.code = { I("JMP", 0, nil, 0x8000 + 10) }
	end))
	expectReject("fallthrough off the end", mutate(function(p)
		p.code = { I("KSHORT", 0, nil, 1) }
	end))
	expectReject("pairjmp without JMP", mutate(function(p)
		p.code = {
			I("KSHORT", 0, nil, 1), I("KSHORT", 1, nil, 2),
			I("ISLT", 0, nil, 1), I("RET0", 0),
		}
	end))
	expectReject("pairjmp at the end", mutate(function(p)
		p.code = {
			I("KSHORT", 0, nil, 1), I("KSHORT", 1, nil, 2),
			I("ISLT", 0, nil, 1), I("JMP", 0, nil, 0x8000),
		}
	end))
	expectReject("FORI without FORL", mutate(function(p)
		p.framesize = 5
		p.code = {
			I("KSHORT", 0, nil, 1), I("KSHORT", 1, nil, 2), I("KSHORT", 2, nil, 1),
			I("FORI", 0, nil, 0x8000 + 2), I("RET0", 0), I("RET0", 0),
		}
	end))
	expectReject("ITERL base below three", mutate(function(p)
		p.framesize = 8
		p.code = {
			I("KPRI", 0, nil, 0), I("KPRI", 1, nil, 0), I("KPRI", 2, nil, 0),
			I("ITERL", 2, nil, 0x8000 - 1), I("RET0", 0),
		}
	end))
	expectReject("ISNEXT target is not ITERC", mutate(function(p)
		p.framesize = 8
		p.code = {
			I("KPRI", 2, nil, 0), I("KPRI", 3, nil, 0), I("KPRI", 4, nil, 0),
			I("ISNEXT", 5, nil, 0x8000),
			I("RET0", 0),
		}
	end))
	expectReject("ITERC args must be three", mutate(function(p)
		p.framesize = 8
		p.code = {
			I("KPRI", 2, nil, 0), I("KPRI", 3, nil, 0), I("KPRI", 4, nil, 0),
			I("ITERC", 4, 2, 2), I("ITERL", 4, nil, 0x8000 - 1), I("RET0", 0),
		}
	end))
end)

test.it("runtime-only opcodes are rejected", function()
	expectReject("ITERN", mutate(function(p)
		p.framesize = 8
		p.code = {
			I("KPRI", 2, nil, 0), I("KPRI", 3, nil, 0), I("KPRI", 4, nil, 0),
			I("ITERN", 4, 2, 3), I("RET0", 0),
		}
	end))
	expectReject("ITERI", mutate(function(p)
		p.framesize = 8
		p.code = {
			I("KPRI", 2, nil, 0), I("KPRI", 3, nil, 0), I("KPRI", 4, nil, 0),
			I("ITERI", 4, 2, 3), I("RET0", 0),
		}
	end))
end)

test.it("proto nesting is bounded", function()
	local child = { framesize = 1, k = {}, code = { I("RET0", 0) } }
	for _ = 1, 140 do
		child = { framesize = 1, k = { { tag = 5, val = child } }, code = { I("RET0", 0) } }
	end
	expectReject("deep nesting", image(child))
end)

test.it("the loader reports errors, not crashes, for every prefix", function()
	-- Every proper prefix must be rejected (and the full image accepted).  This
	-- is the truncated-image fuzz case: no prefix may run or crash.
	local bytes = image(valid())
	for n = 4, #bytes - 1 do
		local code = runBytes(bytes:sub(1, n))
		test.equal(code, 1, "prefix " .. n .. " must be a loader error")
	end
	expectOk("full image", bytes, "42")
end)

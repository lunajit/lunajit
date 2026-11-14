-- ljb4 image writer: magic, one pooled string table, per-proto headers,
-- constants and code, and the optional debug runs.
--
-- The decoder below is written against the format documented in src/ops.lua,
-- independently of the encoder, so the two cannot share a mistake.  The
-- behavioral cases then run the image on the VM.

local test = require("lde-test")
local vm   = require("tests.support.vm")

---@param image string
---@return { flags: integer, pool: string[], protos: table[] }
local function decode(image)
	test.equal(image:sub(1, 4), "ljb4", "magic")
	local p = 5
	local function u8()
		local v = image:byte(p)
		p = p + 1
		return v
	end
	local function u16()
		local a, b = image:byte(p, p + 1)
		p = p + 2
		return a + b * 256
	end
	local function u32()
		local a, b, c, d = image:byte(p, p + 3)
		p = p + 4
		return a + b * 256 + c * 65536 + d * 16777216
	end
	local function varint()
		local v, shift = 0, 1
		while true do
			local byte = u8()
			v = v + (byte % 128) * shift
			if byte < 128 then return v end
			shift = shift * 128
		end
	end
	local function unzig(v) return v % 2 == 0 and v / 2 or -(v + 1) / 2 end

	local flags = u8()
	test.equal(flags, flags % 2, "only bit 0 is defined")
	local pool = {}
	for i = 1, u16() do
		local length = u16()
		pool[i] = image:sub(p, p + length - 1)
		p = p + length
	end

	local protos = {}
	local function readProto()
		local entry = { lines = {}, cols = {} }
		protos[#protos + 1] = entry
		entry.numparams, entry.isvararg, entry.framesize = u8(), u8(), u8()
		local nupvals, nk, ncode = u16(), u16(), u32()
		entry.nops = ncode
		p = p + nupvals * 2
		entry.constants = {}
		for i = 1, nk do
			local tag = u8()
			entry.constants[i] = tag
			if tag == 3 then
				p = p + 8
			elseif tag == 4 then
				local index = u16()
				test.truthy(index >= 1 and index <= #pool, "string pool index")
			elseif tag == 5 then
				readProto()
			end
		end
		p = p + ncode * 4
		if flags % 2 == 1 then
			local at, line, col = 0, 0, 0
			while at < ncode do
				local count = varint()
				line = line + unzig(varint())
				col = col + unzig(varint())
				for _ = 1, count do
					at = at + 1
					entry.lines[at], entry.cols[at] = line, col
				end
			end
			test.equal(at, ncode, "debug runs cover every instruction")
		end
		return entry
	end
	readProto()
	test.equal(p, #image + 1, "image consumed exactly")
	return { flags = flags, pool = pool, protos = protos }
end

--- Every proto of `proto` in the order the writer serializes them.
---@return lj.Proto[]
local function walk(proto, out)
	out = out or {}
	out[#out + 1] = proto
	for i = 1, proto.nk do
		if proto.kt[i] == 5 then walk(proto.k[i], out) end
	end
	return out
end

test.it("bytecode is a complete ljb4 image with the debug flag set", function()
	local image = vm.bytecode("return 1", "chunk")
	local decoded = decode(image)
	test.equal(decoded.flags, 1)
end)

test.it("stripped images clear the flag and omit the runs", function()
	local proto = vm.compile("local function f() return 'x' end return f()")
	local stripped = proto:bytecode({ debug = false })
	local kept = proto:bytecode({ debug = true })
	test.equal(decode(stripped).flags, 0)
	test.equal(decode(kept).flags, 1)
	test.truthy(#stripped < #kept, "stripping removes debug data")
end)

test.it("debug runs round-trip through an independent decoder", function()
	local proto = vm.compile([[
local a = 1
local b = 2

local function f(x)
	local t = {}
	for i = 1, x do
		t[i] = i * a + b
	end
	return t
end

if a < b then
	return f(b)
end
return a
]], "debug")
	local decoded = decode(proto:bytecode())
	local expected = walk(proto)
	test.equal(#decoded.protos, #expected, "one header per proto")
	for i, want in ipairs(expected) do
		local got = decoded.protos[i]
		test.equal(got.nops, want.ncode, "op count of proto " .. i)
		test.equal(got.framesize, want.framesize, "framesize of proto " .. i)
		for pc = 1, want.ncode do
			test.equal(got.lines[pc], want.lines[pc] or 0, "line " .. i .. ":" .. pc)
			test.equal(got.cols[pc], want.cols[pc] or 0, "col " .. i .. ":" .. pc)
		end
	end
end)

test.it("one string pool deduplicates across nested protos", function()
	local proto = vm.compile([[
local function f() return "pooled-marker" end
local function g() return "pooled-marker" end
return f() .. g()]], "pool")
	local image = proto:bytecode()
	local decoded = decode(image)
	local _, count = image:gsub("pooled%-marker", "")
	test.equal(count, 1, "the repeated string is stored once")
	local seen = 0
	for _, s in ipairs(decoded.pool) do
		if s == "pooled-marker" then seen = seen + 1 end
	end
	test.equal(seen, 1)
end)

test.it("round-trips values through the VM", function()
	test.equal(vm.out("print(42, -3.14, 'hello\\nworld', true, false, nil)"),
		"42\t-3.14\thello\nworld\ttrue\tfalse\tnil")
	test.equal(vm.out("print(0.1 + 0.2, 1/0, -1/0)"), "0.3\tinf\t-inf")
	test.equal(vm.eval("return (-0.0)"), -0.0)
	test.equal(vm.out("local function f() return 3 end print(f())"), "3")
	test.equal(vm.out("local function a() local function b() return 7 end return b() end print(a())"), "7")
	test.equal(vm.out([[
local x = 1
local function f()
	local function g() return x + 2 end
	return g()
end
print(f())]]), "3")
end)

test.it("encodes constants past a byte index", function()
	local parts = { "local s = 0" }
	for i = 1, 300 do parts[#parts + 1] = ("s = s + %d.5"):format(i) end
	parts[#parts + 1] = "return s"
	test.equal(vm.eval(table.concat(parts, "\n")), 45300)
end)

test.it("rejects images without the magic and truncated images", function()
	local code = vm.exec("not bytecode at all")
	test.notEqual(code, 0)
	local image = vm.bytecode("local x = 1 + 2 return x")
	local truncated = vm.exec(image:sub(1, #image - 4))
	test.notEqual(truncated, 0)
end)

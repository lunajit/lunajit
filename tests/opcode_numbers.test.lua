-- Opcode numbering is hand-mirrored in four places: the enum in vm/bytecode.h,
-- src/compiler/opcodes.lua, src/jit/opcode.lua and vm/prof.c's OP_NAMES.  A
-- renumbering that misses a copy would silently change the bytecode format (the
-- compiler and the JIT would encode different ops) or label the wrong profiler
-- entry.  vm/bytecode.h is the canonical list here; the C compiler pins the
-- values that matter with _Static_assert.  This test parses that enum and
-- compares all three copies against it.

local test     = require("lde-test")
local compiler = require("lj.compiler.opcode")
local jit      = require("lj.jit.opcode")

--- The test runner's cwd is the project root, like the rest of the suite
--- (`VM = "vm/target/lj"`).
---@param path string
---@return string
local function read(path)
	local file = assert(io.open(path, "rb"), "cannot open " .. path)
	local src = file:read("*a")
	file:close()
	return src
end

--- Opcode names in enum order, from the canonical vm/bytecode.h.  Comments are
--- stripped before tokenizing so the descriptive text cannot add names.
---@return string[]
local function headerNames()
	local src = read("vm/bytecode.h")
	local body = assert(src:match("enum%s*(%b{})"), "vm/bytecode.h has no enum")
	body = body:gsub("//[^\n]*", "")
	local names = {}
	for name in body:gmatch("[%a_][%w_]*") do
		if name ~= "OP_COUNT" then names[#names + 1] = name end
	end
	return names
end

--- The OP_NAME_LIST entries in vm/prof.c, in source order.  Each is a
--- designated initializer (`[MOVE] = "MOVE"`), so this also checks that the
--- profiler names every opcode exactly once.
---@return string[]
local function profileNames()
	local src = read("vm/prof.c")
	local start = assert(src:find("#define OP_NAME_LIST", 1, true),
		"vm/prof.c has no OP_NAME_LIST")
	local stop = assert(src:find("static const char *OP_NAMES", start, true),
		"vm/prof.c has no OP_NAMES")
	local names = {}
	for name in src:sub(start, stop - 1):gmatch("X%(%s*([%u%d_]+)%s*%)") do
		names[#names + 1] = name
	end
	return names
end

local names = headerNames()
local byName = {}
for i, name in ipairs(names) do byName[name] = i - 1 end

test.it("vm/bytecode.h is the non-empty canonical opcode list", function()
	test.truthy(#names > 0, "no opcodes parsed from vm/bytecode.h")
	test.equal(names[1], "MOVE", "first opcode")
	test.equal(names[#names], "CALL0", "last opcode")
end)

--- Every key of `op` must name an opcode in the canonical list with the same
--- number, and there must be no extra or missing keys.
---@param label string
---@param op table<string, number>
local function checkLuaTable(label, op)
	local count = 0
	for name, number in pairs(op) do
		count = count + 1
		local expected = byName[name]
		if expected == nil then
			error(label .. " has an opcode absent from vm/bytecode.h: " .. tostring(name))
		end
		test.equal(number, expected, label .. "." .. name)
	end
	test.equal(count, #names, label .. " opcode count")
end

test.it("the compiler's Op numbers match vm/bytecode.h", function()
	checkLuaTable("lj.compiler.opcode.Op", compiler.Op)
end)

test.it("the JIT's Op numbers match vm/bytecode.h", function()
	checkLuaTable("lj.jit.opcode.Op", jit.Op)
end)

test.it("the JIT's reverse name table matches vm/bytecode.h", function()
	local count = 0
	for number, name in pairs(jit.NAMES) do
		count = count + 1
		test.equal(byName[name], number, "lj.jit.opcode.NAMES[" .. tostring(number) .. "]")
	end
	test.equal(count, #names, "lj.jit.opcode.NAMES entry count")
end)

test.it("vm/prof.c names every opcode in enum order", function()
	local prof = profileNames()
	test.equal(#prof, #names, "vm/prof.c OP_NAME_LIST entry count")
	for i = 1, math.min(#prof, #names) do
		test.equal(prof[i], names[i], "vm/prof.c OP_NAMES[" .. (i - 1) .. "]")
	end
end)

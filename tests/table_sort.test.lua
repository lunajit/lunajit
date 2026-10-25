-- table.sort is an in-place heapsort (src/stdlib/table.lua).  These tests go
-- through the compiled VM, like tests/stdlib.test.lua, so they exercise the
-- bundled implementation rather than the host language's table.sort.  At
-- 100,000 elements an insertion sort would need minutes, so the timing check is
-- what distinguishes O(n log n) from O(n^2); the rest compare against copies
-- sorted by the host.

local test = require("lde-test")
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

--- Compiles `source` and runs it on the VM, returning stdout without the
--- trailing newline.
---@param source string
---@return string
local function out(source)
	local proto = compile(parse(lex(source, "<test>"), "<test>"))
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Deterministic pseudo-random values, generated identically here and inside
--- the VM program below.  Park-Miller keeps every intermediate below 2^53, so
--- the VM's doubles and the host's numbers agree exactly.
local MODULUS = 2147483647

---@param seed integer
---@param count integer
---@return number[]
local function sequence(seed, count)
	local value = seed
	local values = {}
	for index = 1, count do
		value = (value * 16807) % MODULUS
		values[index] = value % 1000000 + 1
	end
	return values
end

--- O(1)-memory rolling hash, small enough that no product leaves 2^53.
---@param values number[]
---@return integer
local function checksum(values)
	local hash = 0
	for index = 1, #values do
		hash = (hash * 131 + values[index] * 7 + 1) % 1000000007
	end
	return hash
end

-- Shared by every VM program that needs generated input or a verdict.
local PRELUDE = [[
	local function sequence(seed, count)
		local value = seed
		local values = {}
		for index = 1, count do
			value = (value * 16807) % 2147483647
			values[index] = value % 1000000 + 1
		end
		return values
	end

	local function ordered(values)
		for index = 2, #values do
			if values[index] < values[index - 1] then return false end
		end
		return true
	end

	local function checksum(values)
		local hash = 0
		for index = 1, #values do
			hash = (hash * 131 + values[index] * 7 + 1) % 1000000007
		end
		return hash
	end
]]

--- A VM program that starts with the prelude and a generated `values` array,
--- then runs `body`.  Plain concatenation: the prelude contains `%`, so it
--- cannot go through string.format.
---@param seed integer
---@param count integer
---@param body string
---@return string
local function generated(seed, count, body)
	return PRELUDE
		.. "local values = sequence(" .. seed .. ", " .. count .. ")\n"
		.. body
end

-- ============================================================================
-- Small inputs
-- ============================================================================

test.it("an empty table stays empty", function()
	test.equal(out("local values = {} table.sort(values) print(#values)"), "0")
end)

test.it("a one-element table is untouched", function()
	test.equal(out("local values = {42} table.sort(values) print(#values, values[1])"), "1\t42")
end)

test.it("two elements are ordered from either order", function()
	local source = [[
		local up = {1, 2}
		local down = {2, 1}
		table.sort(up)
		table.sort(down)
		print(up[1], up[2], down[1], down[2])
	]]
	test.equal(out(source), "1\t2\t1\t2")
end)

test.it("three elements sort from every permutation", function()
	local source = [[
		local orders = {
			{1, 2, 3}, {1, 3, 2}, {2, 1, 3},
			{2, 3, 1}, {3, 1, 2}, {3, 2, 1},
		}
		local results = {}
		for _, values in ipairs(orders) do
			table.sort(values)
			results[#results + 1] = table.concat(values, '')
		end
		print(table.concat(results, ' '))
	]]
	test.equal(out(source), "123 123 123 123 123 123")
end)

test.it("an already sorted table is unchanged", function()
	test.equal(out("local values = {1, 2, 3, 4, 5} table.sort(values) print(table.concat(values, ','))"),
		"1,2,3,4,5")
end)

test.it("a reverse sorted table is reversed", function()
	test.equal(out("local values = {5, 4, 3, 2, 1} table.sort(values) print(table.concat(values, ','))"),
		"1,2,3,4,5")
end)

test.it("duplicate values are all preserved", function()
	test.equal(out("local values = {3, 1, 2, 1, 3, 2, 3, 1} table.sort(values) print(table.concat(values, ','))"),
		"1,1,1,2,2,3,3,3")
end)

test.it("strings sort lexicographically", function()
	test.equal(out("local values = {'pear', 'apple', 'fig', 'apple'} table.sort(values) print(table.concat(values, ','))"),
		"apple,apple,fig,pear")
end)

test.it("sorts in place and returns nothing", function()
	local source = [[
		local values = {3, 1, 2}
		local same = values
		local result = table.sort(values)
		print(same == values, result == nil, same[1], same[2], same[3])
	]]
	test.equal(out(source), "true\ttrue\t1\t2\t3")
end)

-- ============================================================================
-- Comparators
-- ============================================================================

test.it("a descending comparator reverses the order", function()
	local source = [[
		local values = {1, 3, 2}
		table.sort(values, function(left, right) return left > right end)
		print(table.concat(values, ','))
	]]
	test.equal(out(source), "3,2,1")
end)

test.it("a comparator can order by a field", function()
	local source = [[
		local items = {
			{name = 'c', weight = 3},
			{name = 'a', weight = 1},
			{name = 'b', weight = 2},
		}
		table.sort(items, function(left, right) return left.weight < right.weight end)
		local names = {}
		for index = 1, #items do names[index] = items[index].name end
		print(table.concat(names, ''))
	]]
	test.equal(out(source), "abc")
end)

test.it("a comparator can compare a derived key", function()
	local source = [[
		local values = {10, 2, 33}
		table.sort(values, function(left, right) return left % 10 < right % 10 end)
		print(table.concat(values, ','))
	]]
	test.equal(out(source), "10,2,33")
end)

-- ============================================================================
-- Large and randomized inputs
-- ============================================================================

test.it("sorts 1,000 pseudo-random numbers like the host reference", function()
	local seed, count = 20261024, 1000
	local expected = sequence(seed, count)
	table.sort(expected)
	local source = generated(seed, count, [[
		table.sort(values)
		print(#values, table.concat(values, ','))
	]])
	test.equal(out(source), count .. "\t" .. table.concat(expected, ","))
end)

test.it("sorts 100,000 pseudo-random numbers in O(n log n)", function()
	local seed, count = 20261024, 100000
	local expected = sequence(seed, count)
	table.sort(expected)
	local source = generated(seed, count, [[
		local started = os.clock()
		table.sort(values)
		local elapsed = os.clock() - started
		print(#values, ordered(values), checksum(values), elapsed)
	]])
	local printed = out(source)
	local length, ordered, hash, elapsed =
		printed:match("^(%d+)\t(%a+)\t(%d+)\t([%d%.e%+%-]+)$")
	test.equal(tonumber(length), count)
	test.equal(ordered, "true")
	test.equal(tonumber(hash), checksum(expected))
	-- An insertion sort would take minutes; this only has to separate
	-- n log n from n^2, not measure the machine.
	local seconds = tonumber(elapsed)
	test.truthy(seconds and seconds < 5, "100k sort took " .. tostring(elapsed) .. "s")
end)

test.it("randomized arrays match the host reference", function()
	local sizes = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 15, 16, 17, 31, 32, 33, 64, 100, 257 }
	for _, count in ipairs(sizes) do
		local seed = 12345 + count
		local expected = sequence(seed, count)
		table.sort(expected)
		local source = generated(seed, count, [[
			table.sort(values)
			print(table.concat(values, ','))
		]])
		test.equal(out(source), table.concat(expected, ","), "size " .. count)
	end
end)

test.it("randomized arrays match the host reference under a descending comparator", function()
	local sizes = { 0, 1, 2, 3, 8, 17, 64, 257 }
	for _, count in ipairs(sizes) do
		local seed = 54321 + count
		local expected = sequence(seed, count)
		table.sort(expected, function(left, right) return left > right end)
		local source = generated(seed, count, [[
			table.sort(values, function(left, right) return left > right end)
			print(table.concat(values, ','))
		]])
		test.equal(out(source), table.concat(expected, ","), "size " .. count)
	end
end)

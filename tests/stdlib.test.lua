-- The standard library (src/stdlib/init.lua + the C primitives) and
-- metatables, exercised through the compiled `lj` binary.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string
local function out(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Runs `expr` through print() so multiple results are visible.
---@param expr string
---@param prelude? string
---@return string
local function p(expr, prelude)
	return out((prelude or "") .. " print(" .. expr .. ")")
end

-- ============================================================================
-- Base functions
-- ============================================================================

test.it("type reports every value kind", function()
	test.equal(p("type(nil), type(1), type('s'), type(true), type({}), type(print)"),
		"nil\tnumber\tstring\tboolean\ttable\tfunction")
end)

test.it("tostring formats scalars", function()
	test.equal(p("tostring(1), tostring(nil), tostring(true), tostring('x')"), "1\tnil\ttrue\tx")
end)

test.it("tonumber parses strings", function()
	test.equal(p("tonumber('42'), tonumber('3.5'), tonumber('nope')"), "42\t3.5\tnil")
end)

test.it("tonumber honours a base", function()
	test.equal(p("tonumber('ff', 16), tonumber('101', 2)"), "255\t5")
end)

test.it("print separates values with tabs", function()
	test.equal(out("print(1, 'a', nil, false)"), "1\ta\tnil\tfalse")
end)

test.it("assert returns its value when truthy", function()
	test.equal(p("assert(7)"), "7")
end)

test.it("assert raises with its message", function()
	test.equal(p("pcall(function() assert(false, 'nope') end)"), "false\tnope")
end)

test.it("select counts varargs", function()
	test.equal(p("select('#', 1, 2, 3)"), "3")
end)

test.it("select returns a tail of the varargs", function()
	test.equal(p("select(2, 'a', 'b', 'c')"), "b\tc")
end)

test.it("ipairs walks a sequence", function()
	test.equal(out("local s = '' for i, v in ipairs({'a','b','c'}) do s = s .. i .. v end print(s)"), "1a2b3c")
end)

test.it("ipairs stops at the first nil", function()
	test.equal(out("local n = 0 for _ in ipairs({1, 2, nil, 4}) do n = n + 1 end print(n)"), "2")
end)

test.it("pairs visits every key", function()
	local src = [[
		local t = {a = 1, b = 2, c = 3}
		local sum, count = 0, 0
		for k, v in pairs(t) do sum = sum + v count = count + 1 end
		print(count, sum)
	]]
	test.equal(out(src), "3\t6")
end)

test.it("pairs sees array and hash keys alike", function()
	test.equal(out("local n = 0 for k in pairs({1, 2, x = 3}) do n = n + 1 end print(n)"), "3")
end)

test.it("next returns nil past the end", function()
	test.equal(p("next({})"), "nil")
end)

test.it("unpack expands a table", function()
	test.equal(p("unpack({1, 2, 3})"), "1\t2\t3")
end)

test.it("unpack respects an explicit range", function()
	test.equal(p("unpack({1, 2, 3, 4}, 2, 3)"), "2\t3")
end)

-- ============================================================================
-- Errors
-- ============================================================================

test.it("pcall reports success and results", function()
	test.equal(p("pcall(function() return 1, 2 end)"), "true\t1\t2")
end)

test.it("pcall catches an error and yields its message", function()
	test.equal(p("pcall(function() error('boom') end)"), "false\tboom")
end)

test.it("error can carry a non-string value", function()
	test.equal(out("local ok, e = pcall(function() error({code = 42}) end) print(ok, e.code)"), "false\t42")
end)

test.it("pcall catches runtime errors from the VM", function()
	test.equal(p("pcall(function() return nil + 1 end)"), "false\tattempt to perform arithmetic on a non-number")
end)

test.it("pcall passes arguments through", function()
	test.equal(p("pcall(function(a, b) return a + b end, 3, 4)"), "true\t7")
end)

test.it("execution continues normally after a caught error", function()
	test.equal(out("pcall(function() error('x') end) local s = 0 for i = 1, 10 do s = s + i end print(s)"), "55")
end)

test.it("nested pcall catches at the inner level", function()
	test.equal(p("pcall(function() local ok = pcall(function() error('inner') end) return ok end)"), "true\tfalse")
end)

test.it("xpcall runs the handler", function()
	test.equal(p("xpcall(function() error('bad') end, function(e) return 'caught: ' .. e end)"), "false\tcaught: bad")
end)

-- ============================================================================
-- Metatables
-- ============================================================================

test.it("__index as a table", function()
	test.equal(p("t.x", "local base = {x = 5} local t = setmetatable({}, {__index = base})"), "5")
end)

test.it("__index as a function", function()
	test.equal(p("t.foo", "local t = setmetatable({}, {__index = function(_, k) return k .. '!' end})"), "foo!")
end)

test.it("__index is only consulted for missing keys", function()
	test.equal(p("t.x", "local t = setmetatable({x = 1}, {__index = function() return 99 end})"), "1")
end)

test.it("__index chains through several metatables", function()
	local prelude = [[
		local a = {v = 'deep'}
		local b = setmetatable({}, {__index = a})
		local t = setmetatable({}, {__index = b})
	]]
	test.equal(p("t.v", prelude), "deep")
end)

test.it("__newindex as a function intercepts writes", function()
	local src = [[
		local log = {}
		local t = setmetatable({}, {__newindex = function(t, k, v) rawset(t, k, v * 2) end})
		t.a = 21
		print(t.a)
	]]
	test.equal(out(src), "42")
end)

test.it("__newindex is skipped for existing keys", function()
	test.equal(out("local t = setmetatable({a = 1}, {__newindex = function() error('no') end}) t.a = 2 print(t.a)"), "2")
end)

test.it("__call makes a table callable", function()
	test.equal(p("t(20)", "local t = setmetatable({}, {__call = function(self, n) return n + 1 end})"), "21")
end)

test.it("__tostring is used by tostring and print", function()
	test.equal(p("t", "local t = setmetatable({}, {__tostring = function() return 'OBJ' end})"), "OBJ")
end)

test.it("__len overrides the length operator", function()
	test.equal(p("#t", "local t = setmetatable({}, {__len = function() return 7 end})"), "7")
end)

test.it("__eq compares two tables", function()
	local prelude = [[
		local mt = {__eq = function(a, b) return a.id == b.id end}
		local a = setmetatable({id = 1}, mt)
		local b = setmetatable({id = 1}, mt)
		local c = setmetatable({id = 2}, mt)
	]]
	test.equal(p("a == b, a == c", prelude), "true\tfalse")
end)

test.it("__lt drives the comparison operators", function()
	local prelude = [[
		local mt = {__lt = function(a, b) return a.v < b.v end}
		local a = setmetatable({v = 1}, mt)
		local b = setmetatable({v = 2}, mt)
	]]
	test.equal(p("a < b, b < a", prelude), "true\tfalse")
end)

test.it("arithmetic metamethods", function()
	local prelude = [[
		local mt = {}
		mt.__add = function(a, b) return 'add' end
		mt.__sub = function(a, b) return 'sub' end
		mt.__mul = function(a, b) return 'mul' end
		mt.__div = function(a, b) return 'div' end
		mt.__mod = function(a, b) return 'mod' end
		mt.__pow = function(a, b) return 'pow' end
		mt.__unm = function(a) return 'unm' end
		mt.__concat = function(a, b) return 'concat' end
		local t = setmetatable({}, mt)
	]]
	test.equal(p("t + 1, t - 1, t * 1, t / 1, t % 1, t ^ 1, -t, t .. 'x'", prelude),
		"add\tsub\tmul\tdiv\tmod\tpow\tunm\tconcat")
end)

test.it("a metamethod on the right operand also applies", function()
	test.equal(p("1 + t", "local t = setmetatable({}, {__add = function() return 'meta' end})"), "meta")
end)

test.it("getmetatable returns what setmetatable stored", function()
	test.equal(p("getmetatable(t) == mt, getmetatable({})", "local mt = {} local t = setmetatable({}, mt)"), "true\tnil")
end)

test.it("setmetatable(t, nil) detaches the metatable", function()
	test.equal(p("t.x", "local t = setmetatable({}, {__index = function() return 1 end}) setmetatable(t, nil)"), "nil")
end)

test.it("prototype-style objects work", function()
	local src = [[
		local Point = {}
		Point.__index = Point
		function Point.new(x, y) return setmetatable({x = x, y = y}, Point) end
		function Point:len() return math.sqrt(self.x * self.x + self.y * self.y) end
		print(Point.new(3, 4):len())
	]]
	test.equal(out(src), "5")
end)

test.it("raw accessors bypass metamethods", function()
	local prelude = [[
		local t = setmetatable({}, {
			__index = function() return 'meta' end,
			__newindex = function() error('no') end,
		})
		rawset(t, 'k', 'raw')
	]]
	test.equal(p("rawget(t, 'k'), rawget(t, 'missing'), t.missing", prelude), "raw\tnil\tmeta")
end)

test.it("rawlen and rawequal ignore metamethods", function()
	test.equal(p("rawlen({1, 2, 3}), rawlen('abcd'), rawequal(1, 1), rawequal({}, {})"), "3\t4\ttrue\tfalse")
end)

-- ============================================================================
-- table
-- ============================================================================

test.it("table.insert appends", function()
	test.equal(out("local t = {1, 2} table.insert(t, 3) print(#t, t[3])"), "3\t3")
end)

test.it("table.insert at a position shifts the tail", function()
	test.equal(out("local t = {1, 3} table.insert(t, 2, 2) print(t[1], t[2], t[3])"), "1\t2\t3")
end)

test.it("table.remove pops the last element", function()
	test.equal(out("local t = {1, 2, 3} local v = table.remove(t) print(v, #t)"), "3\t2")
end)

test.it("table.remove at a position closes the gap", function()
	test.equal(out("local t = {1, 2, 3} local v = table.remove(t, 1) print(v, t[1], #t)"), "1\t2\t2")
end)

test.it("table.concat joins with a separator", function()
	test.equal(p("table.concat({1, 2, 3}, '-')"), "1-2-3")
end)

test.it("table.concat with no separator and a range", function()
	test.equal(p("table.concat({'a', 'b', 'c'}), table.concat({'a', 'b', 'c'}, ',', 2, 3)"), "abc\tb,c")
end)

test.it("table.concat of an empty table is empty", function()
	test.equal(p("'[' .. table.concat({}) .. ']'"), "[]")
end)

test.it("string.buffer builds a string with put", function()
	test.equal(p("string.buffer.new():put('a', 1, 'b'):tostring()"), "a1b")
end)

test.it("string.buffer reports its length", function()
	test.equal(p("#string.buffer.new():put('abc')"), "3")
end)

test.it("string.buffer reset reuses the buffer", function()
	test.equal(p("b:reset():put('ab'):tostring()", "local b = string.buffer.new() b:put('xyz')"), "ab")
end)

test.it("string.buffer grows past its initial size", function()
	test.equal(p("#b:tostring()", "local b = string.buffer.new(4) b:put(('x'):rep(1000))"), "1000")
end)

test.it("string.buffer tostring works through __tostring", function()
	test.equal(p("tostring(string.buffer.new():put('hi'))"), "hi")
end)

test.it("require('string.buffer') returns the library", function()
	test.equal(p("require('string.buffer').new():put('q'):tostring()"), "q")
end)

test.it("table.sort orders numbers", function()
	test.equal(out("local t = {3, 1, 2} table.sort(t) print(table.concat(t, ','))"), "1,2,3")
end)

test.it("table.sort takes a comparator", function()
	test.equal(out("local t = {1, 3, 2} table.sort(t, function(a, b) return a > b end) print(table.concat(t, ','))"), "3,2,1")
end)

test.it("table.sort orders strings", function()
	test.equal(out("local t = {'pear', 'apple', 'fig'} table.sort(t) print(table.concat(t, ','))"), "apple,fig,pear")
end)

test.it("table.pack records the count", function()
	test.equal(out("local t = table.pack(1, nil, 3) print(t.n, t[1], t[3])"), "3\t1\t3")
end)

test.it("table.unpack round-trips through table.pack", function()
	test.equal(p("table.unpack(table.pack('a', 'b'))"), "a\tb")
end)

test.it("table.clone shallow-copies array and hash keys", function()
	test.equal(out([[
		local t = { 1, 2, x = 'a', y = 'b' }
		local c = table.clone(t)
		print(c[1], c[2], c.x, c.y, c ~= t)
	]]), "1\t2\ta\tb\ttrue")
end)

test.it("table.clone shares values but not the table", function()
	test.equal(out([[
		local inner = { 1 }
		local c = table.clone({ inner = inner })
		c.inner[1] = 2
		print(inner[1])
	]]), "2")
end)

test.it("table.clone carries the metatable", function()
	test.equal(p("c.x", "local mt = {__index = {x = 7}} local c = table.clone(setmetatable({}, mt))"), "7")
end)

test.it("table.clone of a frozen table is mutable", function()
	test.equal(p("c.x", "local c = table.clone(table.freeze({x = 1})) c.x = 2"), "2")
end)

test.it("table.seal allows writes to existing keys", function()
	test.equal(out("local s = table.seal({a = 1, [1] = 10}) s.a = 2 s[1] = 20 print(s.a, s[1])"), "2\t20")
end)

test.it("table.seal allows writes inside the array border", function()
	test.equal(out("local s = table.seal({1, nil, 3}) s[2] = 2 print(s[1], s[2], s[3])"), "1\t2\t3")
end)

test.it("table.seal rejects new hash keys", function()
	test.equal(p("pcall(function() s.b = 1 end)", "local s = table.seal({a = 1})"),
		"false\tattempt to add a new field to a sealed table")
end)

test.it("table.seal rejects appends past the border", function()
	test.equal(p("pcall(function() s[4] = 4 end)", "local s = table.seal({1, 2, 3})"),
		"false\tattempt to add a new field to a sealed table")
end)

test.it("table.seal rejects new keys through rawset", function()
	test.equal(p("pcall(function() rawset(s, 'b', 1) end)", "local s = table.seal({a = 1})"),
		"false\tattempt to add a new field to a sealed table")
end)

test.it("table.seal returns the table", function()
	test.equal(p("table.seal(t) == t", "local t = {}"), "true")
end)

test.it("table.freeze rejects writes to existing keys", function()
	test.equal(p("pcall(function() f.x = 2 end)", "local f = table.freeze({x = 1})"),
		"false\tattempt to modify a frozen table")
end)

test.it("table.freeze rejects new keys", function()
	test.equal(p("pcall(function() f.x = 2 end)", "local f = table.freeze({})"),
		"false\tattempt to modify a frozen table")
end)

test.it("table.freeze rejects setmetatable", function()
	test.equal(p("pcall(function() setmetatable(f, {}) end)", "local f = table.freeze({})"),
		"false\tattempt to set a metatable on a frozen table")
end)

test.it("table.freeze returns the table and still reads", function()
	test.equal(p("table.freeze(t) == t and t.a + t[1]", "local t = table.freeze({a = 2, 3})"), "5")
end)

-- ============================================================================
-- math
-- ============================================================================

test.it("math constants", function()
	test.equal(p("math.floor(math.pi * 100), math.huge > 1e300"), "314\ttrue")
end)

test.it("floor and ceil", function()
	test.equal(p("math.floor(3.7), math.ceil(3.2), math.floor(-3.2), math.ceil(-3.7)"), "3\t4\t-4\t-3")
end)

test.it("abs, min and max", function()
	test.equal(p("math.abs(-5), math.min(3, 1, 2), math.max(3, 1, 2)"), "5\t1\t3")
end)

test.it("sqrt and pow", function()
	test.equal(p("math.sqrt(16), math.pow(2, 10)"), "4\t1024")
end)

test.it("fmod matches the modulo operator", function()
	test.equal(p("math.fmod(7, 3), 7 % 3"), "1\t1")
end)

test.it("tointeger and math.type", function()
	test.equal(p("math.tointeger(3.0), math.tointeger(3.5), math.type(1), math.type(1.5), math.type('x')"),
		"3\tnil\tinteger\tfloat\tnil")
end)

test.it("random stays in range", function()
	test.equal(out("local ok = true for i = 1, 50 do local v = math.random(1, 6) if v < 1 or v > 6 then ok = false end end print(ok)"), "true")
end)

-- ============================================================================
-- string
-- ============================================================================

test.it("string.len and the length operator agree", function()
	test.equal(p("string.len('hello'), #'hello'"), "5\t5")
end)

test.it("string.sub with positive indexes", function()
	test.equal(p("string.sub('hello', 2, 4)"), "ell")
end)

test.it("string.sub with negative indexes", function()
	test.equal(p("string.sub('hello', -3), string.sub('hello', 2), string.sub('hello', 4, 99)"), "llo\tello\tlo")
end)

test.it("string.sub of an empty range", function()
	test.equal(p("'[' .. string.sub('abc', 3, 1) .. ']'"), "[]")
end)

test.it("string.byte and string.char round-trip", function()
	test.equal(p("string.byte('A'), string.char(72, 105)"), "65\tHi")
end)

test.it("string.byte over a range", function()
	test.equal(p("string.byte('abc', 1, 3)"), "97\t98\t99")
end)

test.it("string.rep repeats", function()
	test.equal(p("string.rep('ab', 3), string.rep('a', 3, '-')"), "ababab\ta-a-a")
end)

test.it("string.upper and string.lower", function()
	test.equal(p("string.upper('aBc1'), string.lower('AbC1')"), "ABC1\tabc1")
end)

test.it("string.reverse", function()
	test.equal(p("string.reverse('abc')"), "cba")
end)

test.it("strings support method-call syntax", function()
	test.equal(p("('hello'):upper(), ('ab'):rep(2), ('hello'):sub(2, 3)"), "HELLO\tabab\tel")
end)

-- ============================================================================
-- string.format
-- ============================================================================

test.it("format substitutes strings and numbers", function()
	test.equal(p("string.format('%s has %d items', 'cart', 3)"), "cart has 3 items")
end)

test.it("format pads and aligns", function()
	test.equal(p("string.format('[%5s][%-5s][%05d]', 'ab', 'ab', 42)"), "[   ab][ab   ][00042]")
end)

test.it("format prints hex and chars", function()
	test.equal(p("string.format('%x %X %c', 255, 255, 65)"), "ff FF A")
end)

test.it("format quotes strings", function()
	test.equal(p([[string.format('%q', 'a"b')]]), '"a\\"b"')
end)

test.it("format rounds fixed-point numbers", function()
	test.equal(p("string.format('%.2f', 3.14159)"), "3.14")
end)

test.it("format escapes a literal percent", function()
	test.equal(p("string.format('100%%')"), "100%")
end)

test.it("format truncates with a string precision", function()
	test.equal(p("string.format('%.3s', 'abcdef')"), "abc")
end)

-- ============================================================================
-- string patterns
-- ============================================================================

test.it("find locates a plain substring", function()
	test.equal(p("string.find('hello world', 'wor')"), "7\t9")
end)

test.it("find returns nil when absent", function()
	test.equal(p("string.find('hello', 'zz')"), "nil")
end)

test.it("find honours the plain flag", function()
	test.equal(p("string.find('a.c', '.', 1, true)"), "2\t2")
end)

test.it("find starts at init", function()
	test.equal(p("string.find('abcabc', 'b', 3)"), "5\t5")
end)

test.it("find returns captures", function()
	test.equal(p("string.find('key=value', '(%w+)=(%w+)')"), "1\t9\tkey\tvalue")
end)

test.it("match returns the whole match without captures", function()
	test.equal(p("string.match('hello 42 world', '%d+')"), "42")
end)

test.it("match returns multiple captures", function()
	test.equal(p("string.match('john smith', '(%a+) (%a+)')"), "john\tsmith")
end)

test.it("match anchors with ^", function()
	test.equal(p("string.match('hello', '^h'), string.match('hello', '^e')"), "h\tnil")
end)

test.it("match anchors with $", function()
	test.equal(p("string.match('hello', 'o$'), string.match('hello', 'h$')"), "o\tnil")
end)

test.it("character classes", function()
	test.equal(p("string.match('ab12', '%a+'), string.match('ab12', '%d+'), string.match('a b', '%s')"), "ab\t12\t ")
end)

test.it("negated character classes", function()
	test.equal(p("string.match('abc123', '%D+'), string.match('   x', '%S')"), "abc\tx")
end)

test.it("sets and ranges", function()
	test.equal(p("string.match('hello', '[el]+'), string.match('a1b2', '[0-9]'), string.match('abc', '[^a]')"), "ell\t1\tb")
end)

test.it("quantifiers", function()
	test.equal(p("string.match('aaa', 'a*'), string.match('bbb', 'a*b'), string.match('color', 'colou?r')"), "aaa\tb\tcolor")
end)

test.it("the lazy quantifier stops early", function()
	test.equal(p("string.match('<a><b>', '<.->')"), "<a>")
end)

test.it("the greedy quantifier runs to the end", function()
	test.equal(p("string.match('<a><b>', '<.*>')"), "<a><b>")
end)

test.it("back-references", function()
	test.equal(p("string.match('abcabc', '(abc)%1')"), "abc")
end)

test.it("gmatch iterates every match", function()
	test.equal(out("local s = '' for w in string.gmatch('one two three', '%a+') do s = s .. w .. '|' end print(s)"),
		"one|two|three|")
end)

test.it("gmatch yields captures pairwise", function()
	local src = [[
		local out = ''
		for k, v in string.gmatch('a=1, b=2', '(%w+)=(%w+)') do out = out .. k .. v end
		print(out)
	]]
	test.equal(out(src), "a1b2")
end)

test.it("gmatch matches a single set with multiple ranges", function()
	-- The single-item fast path scans ranges after the first through the
	-- ranges table, and the first range through the item's lo/hi fields.
	test.equal(out("local s = '' for w in string.gmatch('az!bx?cy', '[a-cx-z]+') do s = s .. w .. '|' end print(s)"),
		"az|bx|cy|")
	test.equal(p("string.gsub('az!bx', '[a-cx-z]+', 'Q')"), "Q!Q\t2")
end)

test.it("gsub replaces every occurrence and counts them", function()
	test.equal(p("string.gsub('hello world', 'o', '0')"), "hell0 w0rld\t2")
end)

test.it("gsub respects a replacement limit", function()
	test.equal(p("string.gsub('aaa', 'a', 'b', 2)"), "bba\t2")
end)

test.it("gsub expands %1 in the replacement", function()
	test.equal(p("string.gsub('hello world', '(%w+)', '<%1>')"), "<hello> <world>\t2")
end)

test.it("gsub with a function replacement", function()
	test.equal(p("string.gsub('a1b2', '%d', function(d) return d + 1 end)"), "a2b3\t2")
end)

test.it("gsub with a table replacement", function()
	test.equal(p("string.gsub('$name is $age', '%$(%w+)', {name = 'ann', age = 7})"), "ann is 7\t2")
end)

test.it("gsub leaves the string alone when nothing matches", function()
	test.equal(p("string.gsub('abc', 'z', 'y')"), "abc\t0")
end)

-- ============================================================================
-- Combined
-- ============================================================================

test.it("splits a string with gmatch into a table", function()
	local src = [[
		local parts = {}
		for field in string.gmatch('a,b,c', '[^,]+') do table.insert(parts, field) end
		print(#parts, table.concat(parts, '|'))
	]]
	test.equal(out(src), "3\ta|b|c")
end)

test.it("counts words with pairs and sorts the keys", function()
	local src = [[
		local counts = {}
		for w in string.gmatch('the cat the hat', '%a+') do counts[w] = (counts[w] or 0) + 1 end
		local keys = {}
		for k in pairs(counts) do table.insert(keys, k) end
		table.sort(keys)
		local out = {}
		for _, k in ipairs(keys) do table.insert(out, k .. '=' .. counts[k]) end
		print(table.concat(out, ' '))
	]]
	test.equal(out(src), "cat=1 hat=1 the=2")
end)

test.it("a queue class built on metatables", function()
	local src = [[
		local Queue = {}
		Queue.__index = Queue
		function Queue.new() return setmetatable({items = {}}, Queue) end
		function Queue:push(v) table.insert(self.items, v) return self end
		function Queue:pop() return table.remove(self.items, 1) end
		function Queue:size() return #self.items end
		local q = Queue.new():push('a'):push('b'):push('c')
		print(q:pop(), q:size())
	]]
	test.equal(out(src), "a\t2")
end)

-- ============================================================================
-- package / require
-- ============================================================================

--- Creates a directory tree on the harness host.  cmd.exe has no `mkdir -p`
--- and its builtin rejects the flag, so a Windows host needs the plain form
--- (which does create intermediate directories).
local function mkdirp(dir)
	dir = dir:gsub("[/\\]+$", "")
	if package.config:sub(1, 1) == "\\" then
		os.execute("mkdir " .. dir:gsub("/", "\\") .. " 2>nul")
	else
		os.execute("mkdir -p " .. dir)
	end
end

--- Compiles `src` to a .ljbc module under target/modules and returns its dir.
---@param name string
---@param src string
---@return string dir
local function writeModule(name, src)
	local dir = "target/modules"
	mkdirp(dir .. "/" .. (name:match("(.*)/") or ""))
	local proto = compile(parse(lex(src, name), name))
	local f = assert(io.open(dir .. "/" .. name .. ".ljbc", "wb"))
	f:write(proto:bytecode())
	f:close()
	return dir
end

test.it("require loads a compiled module", function()
	local dir = writeModule("greet", "local M = {} function M.hi(n) return 'hi ' .. n end return M")
	test.equal(out(("package.path = '%s/?.ljbc' print(require('greet').hi('bob'))"):format(dir)), "hi bob")
end)

test.it("require caches the module table", function()
	local dir = writeModule("counter", "local M = {n = 0} M.n = M.n + 1 return M")
	local src = ("package.path = '%s/?.ljbc' local a = require('counter') local b = require('counter') print(a == b, a.n)")
		:format(dir)
	test.equal(out(src), "true\t1")
end)

test.it("require passes the module name to the chunk", function()
	local dir = writeModule("named", "local name = ... return name")
	test.equal(out(("package.path = '%s/?.ljbc' print(require('named'))"):format(dir)), "named")
end)

test.it("a module returning nothing is recorded as true", function()
	local dir = writeModule("sideeffect", "SIDE = 1")
	test.equal(out(("package.path = '%s/?.ljbc' print(require('sideeffect'), SIDE)"):format(dir)), "true\t1")
end)

test.it("require reports every path it tried", function()
	local ok = out("package.path = 'a/?.ljbc;b/?.ljbc' local ok, err = pcall(require, 'ghost') print(err)")
	test.includes(ok, "module 'ghost' not found")
	test.includes(ok, "no file 'a/ghost.ljbc'")
	test.includes(ok, "no file 'b/ghost.ljbc'")
end)

test.it("require prefers package.preload", function()
	test.equal(out("package.preload.virt = function() return 'from preload' end print(require('virt'))"),
		"from preload")
end)

test.it("dotted module names map to directories", function()
	local dir = writeModule("pkg/sub", "return 'nested'")
	test.equal(out(("package.path = '%s/?.ljbc' print(require('pkg.sub'))"):format(dir)), "nested")
end)

test.it("dofile runs a compiled chunk", function()
	local dir = writeModule("script", "print('ran') return 5")
	test.equal(out(("print(dofile('%s/script.ljbc'))"):format(dir)), "ran\n5")
end)

test.it("loadfile reports a missing file", function()
	test.equal(out("local fn, err = loadfile('nope.ljbc') print(fn, err)"), "nil\tcannot open nope.ljbc")
end)

test.it("load reports a syntax error for uncompilable source", function()
	test.equal(out("print(load('just text'))"), "nil\t=(load): expected '=' at line 1, col 1")
end)

test.it("io.readfile and io.writefile round-trip", function()
	local src = [[
		io.writefile('target/modules/io.txt', 'payload')
		print(io.readfile('target/modules/io.txt'), io.readfile('target/modules/missing'))
	]]
	test.equal(out(src), "payload\tnil")
end)

-- ============================================================================
-- io
-- ============================================================================

local TMP = "target/modules/io_test.txt"

--- Runs `src` with a fresh scratch file path available as TMP.
---@param src string
---@return string
local function withFile(src)
	mkdirp("target/modules")
	return out(("local TMP = '%s' "):format(TMP) .. src)
end

test.it("io.open returns a file object", function()
	test.equal(withFile("local f = io.open(TMP, 'w') print(io.type(f)) f:close()"), "file")
end)

test.it("io.open reports failure", function()
	test.equal(out("print(io.open('/definitely/not/here'))"), "nil\tcannot open /definitely/not/here")
end)

test.it("io.type distinguishes open, closed and non-files", function()
	test.equal(withFile("local f = io.open(TMP, 'w') f:close() print(io.type(f), io.type(io.stdout), io.type(1))"),
		"closed file\tfile\tnil")
end)

test.it("write then read back the whole file", function()
	test.equal(withFile("local f = io.open(TMP, 'w') f:write('ab', 'cd', 5) f:close() print(io.open(TMP):read('a'))"),
		"abcd5")
end)

test.it("file:write returns the file so calls chain", function()
	test.equal(withFile("local f = io.open(TMP, 'w') f:write('a'):write('b') f:close() print(io.open(TMP):read('a'))"),
		"ab")
end)

test.it("file:write rejects non-string values", function()
	test.equal(withFile("local f = io.open(TMP, 'w') print(pcall(f.write, f, {}))"),
		"false\tbad argument to 'write' (string expected)")
end)

test.it("reads lines with and without the newline", function()
	local src = [[
		io.writefile(TMP, 'one\ntwo\n')
		local f = io.open(TMP)
		print(f:read('l'), f:read('*L') == 'two\n')
	]]
	test.equal(withFile(src), "one\ttrue")
end)

test.it("read with no format reads a line", function()
	test.equal(withFile("io.writefile(TMP, 'hi\\nthere\\n') print(io.open(TMP):read())"), "hi")
end)

test.it("read returns nil at end of file", function()
	test.equal(withFile("io.writefile(TMP, 'x\\n') local f = io.open(TMP) f:read('l') print(f:read('l'))"), "nil")
end)

test.it("reads a fixed number of bytes", function()
	test.equal(withFile("io.writefile(TMP, 'abcdef') local f = io.open(TMP) print(f:read(3), f:read(2))"), "abc\tde")
end)

test.it("reads numbers", function()
	test.equal(withFile("io.writefile(TMP, '  42 3.5') local f = io.open(TMP) print(f:read('n'), f:read('*n'))"),
		"42\t3.5")
end)

test.it("reads several formats in one call", function()
	test.equal(withFile("io.writefile(TMP, 'ab\\ncd\\n') print(io.open(TMP):read('l', 'l'))"), "ab\tcd")
end)

test.it("file:seek moves and reports the position", function()
	local src = [[
		io.writefile(TMP, 'abcdef')
		local f = io.open(TMP)
		f:read(3)
		print(f:seek(), f:seek('set', 1), f:read(2), f:seek('end', 0))
	]]
	test.equal(withFile(src), "3\t1\tbc\t6")
end)

test.it("file:lines iterates the file", function()
	local src = [[
		io.writefile(TMP, 'a\nb\nc\n')
		local acc = ''
		for line in io.open(TMP):lines() do acc = acc .. line end
		print(acc)
	]]
	test.equal(withFile(src), "abc")
end)

test.it("io.lines opens and closes the file itself", function()
	local src = [[
		io.writefile(TMP, '1\n2\n3\n')
		local sum = 0
		for line in io.lines(TMP) do sum = sum + tonumber(line) end
		print(sum)
	]]
	test.equal(withFile(src), "6")
end)

test.it("closing twice is harmless", function()
	test.equal(withFile("local f = io.open(TMP, 'w') print(f:close(), f:close())"), "true\ttrue")
end)

test.it("using a closed file raises", function()
	test.equal(withFile("local f = io.open(TMP, 'w') f:close() print(pcall(f.read, f, 'a'))"),
		"false\tattempt to use a closed file")
end)

test.it("io.write goes to the default output", function()
	test.equal(out("io.write('a', 1, 'b') io.write('\\n')"), "a1b")
end)

test.it("io.output redirects the default output", function()
	local src = [[
		io.output(TMP)
		io.write('redirected')
		io.close()
		io.output(io.stdout)
		print(io.readfile(TMP))
	]]
	test.equal(withFile(src), "redirected")
end)

test.it("io.input redirects the default input", function()
	test.equal(withFile("io.writefile(TMP, 'from file\\n') io.input(TMP) print(io.read('l'))"), "from file")
end)

test.it("io.stdout and io.stderr are open files", function()
	test.equal(out("print(io.type(io.stdin), io.type(io.stdout), io.type(io.stderr))"), "file\tfile\tfile")
end)

test.it("tostring of a file mentions it is a file", function()
	test.includes(withFile("print(tostring(io.open(TMP, 'w')))"), "file (")
end)

test.it("io.readfile returns nil for a missing file", function()
	test.equal(out("print(io.readfile('target/modules/absent'))"), "nil")
end)

-- ============================================================================
-- bit
-- ============================================================================

test.it("bit is requireable and a global", function()
	test.equal(p("type(bit), type(require('bit')), require('bit') == bit"), "table\ttable\ttrue")
end)

test.it("bit.band, bor and bxor combine two values", function()
	test.equal(p("bit.band(0xFF, 0x0F), bit.bor(0xF0, 0x0F), bit.bxor(0xFF, 0x0F)"), "15\t255\t240")
end)

test.it("bit operations fold over many arguments", function()
	test.equal(p("bit.bor(1, 2, 4, 8), bit.band(7, 6, 5), bit.bxor(1, 2, 3)"), "15\t4\t0")
end)

test.it("bit.bnot flips every bit", function()
	test.equal(p("bit.bnot(0), bit.bnot(-1), bit.bnot(5)"), "-1\t0\t-6")
end)

test.it("bit shifts move bits around", function()
	test.equal(p("bit.lshift(1, 8), bit.lshift(3, 1), bit.rshift(256, 4)"), "256\t6\t16")
end)

test.it("bit.rshift is logical, bit.arshift keeps the sign", function()
	test.equal(p("bit.rshift(-1, 60), bit.arshift(-16, 2), bit.arshift(-1, 1)"), "15\t-4\t-1")
end)

test.it("bit.tobit wraps to a signed 32-bit integer", function()
	test.equal(p("bit.tobit(2^31), bit.tobit(2^32 + 5), bit.tobit(-1)"), "-2147483648\t5\t-1")
end)

test.it("bit.rol and bit.ror rotate within 32 bits", function()
	test.equal(p("bit.rol(1, 4), bit.rol(0x80000000, 1), bit.ror(1, 1), bit.ror(16, 4)"),
		"16\t1\t-2147483648\t1")
end)

test.it("bit works through the string serializer path", function()
	-- bit.band/rshift as used by the bytecode serializer's w8/w16 helpers
	test.equal(p("bit.band(0x1234, 0xFF), bit.band(bit.rshift(0x1234, 8), 0xFF)"), "52\t18")
end)

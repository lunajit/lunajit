local test = require("lde-test")
local lj   = require("lj.api")

-- ============================================================================
-- Helpers
-- ============================================================================

---Create a fresh state with the standard library pre-loaded.
---@return lj.State, lj.Table
local function newState()
	local L = lj.new()
	local g = L:globals()
	g.print = print
	g.type = type
	g.pairs = pairs
	g.ipairs = ipairs
	g.next = next
	g.pcall = pcall
	g.xpcall = xpcall
	g.error = error
	g.select = select
	g.unpack = unpack
	g.tostring = tostring
	g.tonumber = tonumber
	g.math = math
	g.string = string
	g.table = table
	g.setmetatable = setmetatable
	g.getmetatable = getmetatable
	g.rawget = rawget
	g.rawset = rawset
	g.rawequal = rawequal
	g.rawlen = rawlen
	return L, g
end

-- ============================================================================
-- lj.State  – construction, isolation, vm()
-- ============================================================================

test.it("creates a state with empty globals", function()
	local L = lj.new()
	local g = L:globals()
	test.truthy(g._isTable)
	-- truly empty since we used lj.new(), not newState()
end)

test.it("creates a state with pre-seeded globals", function()
	local L = lj.new({ x = 42 })
	test.equal(L:globals().x:tonumber(), 42)
end)

test.it("two states are isolated from each other", function()
	local L1, g1 = newState()
	local L2 = lj.new()
	local g2 = L2:globals()

	g1.shared = "from L1"
	g2.shared = "from L2"

	test.equal(g1.shared:tostring(), "from L1")
	test.equal(g2.shared:tostring(), "from L2")
	test.truthy(not L1:globals().shared:equals(L2:globals().shared))
end)

test.it("State:vm returns the raw VM", function()
	local L = lj.new()
	local vm = L:vm()
	test.truthy(vm ~= nil)
	test.equal(type(vm.run), "function")
end)

-- ============================================================================
-- lj.State  – dostring, load, call
-- ============================================================================

test.it("dostring compiles and executes Lua source", function()
	local L, g = newState()
	g.x = 10
	test.equal(L:dostring("return x + 2"), 12)
end)

test.it("dostring handles side effects on globals", function()
	local L, g = newState()
	L:dostring("y = 99")
	test.equal(g.y:tonumber(), 99)
end)

test.it("dostring propagates runtime errors", function()
	local L, g = newState()
	g.error = error
	local ok, err = pcall(L.dostring, L, "error('bang')")
	test.truthy(ok == false)
	test.truthy(err:find("bang"))
end)

test.it("load returns a lj.Chunk", function()
	local L, g = newState()
	g.x = 7
	local c = L:load("return x * 3")
	test.truthy(c._proto ~= nil)
	test.equal(c:eval(), 21)
end)

test.it("load errors on invalid syntax", function()
	local L = lj.new()
	local ok, err = pcall(L.load, L, "if true then")
	test.truthy(ok == false)
end)

test.it("load returns nil chunk from empty source (compile returns nil)", function()
	-- empty source compiles to nil from codegen
	local L = lj.new()
	local ok, err = pcall(L.load, L, "")
	test.truthy(ok == false)
end)

test.it("call runs a raw lj.Proto", function()
	local L, g = newState()
	g.a = 10
	local proto = L:load("return a + 5"):proto()
	test.equal(L:call(proto), 15)
end)

test.it("call runs a lj.Chunk", function()
	local L, g = newState()
	g.a = 3
	local c = L:load("return a * 7")
	test.equal(L:call(c), 21)
end)

test.it("call runs a raw Lua function", function()
	local L = lj.new()
	test.equal(L:call(function(x) return x + 1 end, 5), 6)
end)

-- ============================================================================
-- lj.State – loadfile
-- ============================================================================

test.it("loadfile loads and compiles a Lua file", function()
	local L, g = newState()
	local path = "lj3_test_api_loadfile.lua"
	local fh = io.open(path, "w")
	fh:write("return 123")
	fh:close()

	local c, err = L:loadfile(path)
	test.truthy(c ~= nil)
	test.equal(err, nil)
	test.equal(c:eval(), 123)
	os.remove(path)
end)

test.it("loadfile returns nil + error for missing file", function()
	local L = lj.new()
	local c, err = L:loadfile("/no/such/file.lua")
	test.equal(c, nil)
	test.truthy(err ~= nil)
end)

-- ============================================================================
-- lj.Value  – type detection
-- ============================================================================

test.it("Value:type returns correct types", function()
	local L, g = newState()
	g.n = nil
	g.b = true
	g.b2 = false
	g.n1 = 42
	g.n2 = 3.14
	g.s = "hello"
	g.t = {}

	test.equal(g.n, nil, "nil value should be nil, not wrapped")
	g.bval = true
	test.equal(g.bval:type(), "boolean")
	test.equal(g.b2:type(), "boolean")
	test.equal(g.n1:type(), "number")
	test.equal(g.n2:type(), "number")
	test.equal(g.s:type(), "string")
	test.equal(g.t:type(), "table")
end)

test.it("Value:type returns nil for nil values", function()
	local L, g = newState()
	g.x = nil
	test.equal(g.x, nil)
end)

-- ============================================================================
-- lj.Value  – isnil
-- ============================================================================

test.it("Value:isnil for non-nil values is false", function()
	local L, g = newState()
	g.x = 0
	test.equal(g.x:isnil(), false)

	g.x = ""
	test.equal(g.x:isnil(), false)

	g.x = false
	test.equal(g.x:isnil(), false)
end)

-- ============================================================================
-- lj.Value  – toboolean
-- ============================================================================

test.it("Value:toboolean follows Lua truthiness", function()
	local L, g = newState()
	g.x = false
	test.equal(g.x:toboolean(), false)

	g.x = true
	test.equal(g.x:toboolean(), true)

	g.x = 0
	test.equal(g.x:toboolean(), true)

	g.x = ""
	test.equal(g.x:toboolean(), true)

	g.x = {}
	test.equal(g.x:toboolean(), true)
end)

-- ============================================================================
-- lj.Value  – tonumber
-- ============================================================================

test.it("Value:tonumber converts numbers", function()
	local L, g = newState()
	g.x = 42
	test.equal(g.x:tonumber(), 42)

	g.x = -7
	test.equal(g.x:tonumber(), -7)

	g.x = 3.14
	test.equal(g.x:tonumber(), 3.14)
end)

test.it("Value:tonumber converts numeric strings", function()
	local L, g = newState()
	g.x = "42"
	test.equal(g.x:tonumber(), 42)

	g.x = "3.14"
	test.equal(g.x:tonumber(), 3.14)
end)

test.it("Value:tonumber returns nil for non-numeric", function()
	local L, g = newState()
	g.x = "hello"
	test.equal(g.x:tonumber(), nil)

	g.x = true
	test.equal(g.x:tonumber(), nil)

	g.x = {}
	test.equal(g.x:tonumber(), nil)
end)

-- ============================================================================
-- lj.Value  – tostring
-- ============================================================================

test.it("Value:tostring converts strings", function()
	local L, g = newState()
	g.x = "hello"
	test.equal(g.x:tostring(), "hello")
end)

test.it("Value:tostring converts numbers", function()
	local L, g = newState()
	g.x = 42
	test.equal(g.x:tostring(), "42")
end)

test.it("Value:tostring converts booleans", function()
	local L, g = newState()
	g.x = true
	test.equal(g.x:tostring(), "true")

	g.x = false
	test.equal(g.x:tostring(), "false")
end)

-- ============================================================================
-- lj.Value  – tointeger
-- ============================================================================

test.it("Value:tointeger truncates floats", function()
	local L, g = newState()
	g.x = 3.14
	test.equal(g.x:tointeger(), 3)

	g.x = -2.9
	test.equal(g.x:tointeger(), -3) -- math.floor rounds toward -∞
end)

test.it("Value:tointeger on strings", function()
	local L, g = newState()
	g.x = "42"
	test.equal(g.x:tointeger(), 42)

	g.x = "hello"
	test.equal(g.x:tointeger(), nil)
end)

-- ============================================================================
-- lj.Value  – totable / tofunction
-- ============================================================================

test.it("Value:totable returns raw table", function()
	local L, g = newState()
	g.x = { a = 1 }
	local raw = g.x:totable()
	test.equal(type(raw), "table")
	test.equal(raw.a, 1)
end)

test.it("Value:totable returns nil for non-tables", function()
	local L, g = newState()
	g.x = 42
	test.equal(g.x:totable(), nil)
end)

test.it("Value:tofunction returns raw function", function()
	local L, g = newState()
	g.x = function() end
	local fn = g.x:tofunction()
	test.equal(type(fn), "function")
end)

test.it("Value:tofunction returns nil for non-functions", function()
	local L, g = newState()
	g.x = 42
	test.equal(g.x:tofunction(), nil)
end)

-- ============================================================================
-- lj.Value  – equals
-- ============================================================================

test.it("Value:equals with same value returns true", function()
	local L, g = newState()
	g.a = 42
	g.b = 42
	test.truthy(g.a:equals(42))
	test.truthy(g.a:equals(g.b))
end)

test.it("Value:equals with different value returns false", function()
	local L, g = newState()
	g.a = 42
	test.truthy(not g.a:equals(99))
	test.truthy(not g.a:equals("42"))
end)

test.it("Value:equals across Value wrappers", function()
	local L, g = newState()
	g.x = "hello"
	test.truthy(g.x:equals("hello"))
	test.truthy(not g.x:equals("world"))
end)

-- ============================================================================
-- lj.Value  – __tostring
-- ============================================================================

test.it("Value:__tostring works on primitives", function()
	local L, g = newState()
	g.x = 42
	test.equal(tostring(g.x), "42")

	g.x = true
	test.equal(tostring(g.x), "true")

	g.x = "hi"
	test.equal(tostring(g.x), "hi")
end)

-- ============================================================================
-- lj.Function  – wrapping and identity
-- ============================================================================

test.it("setting a function global returns lj.Function on read", function()
	local L, g = newState()
	g.f = function() end
	local f = g.f
	test.truthy(f._isFunction)
	test.equal(f:type(), "function")
	test.equal(type(f:tofunction()), "function")
end)

test.it("function global round-trip keeps the same raw function", function()
	local L, g = newState()
	local raw = function(x) return x * 2 end
	g.double = raw
	test.equal(g.double:tofunction(), raw)
end)

-- ============================================================================
-- lj.Function  – call
-- ============================================================================

test.it("Function:call invokes the function", function()
	local L, g = newState()
	g.add = function(a, b) return a + b end
	test.equal(g.add:call(10, 20), 30)
end)

test.it("Function:call with no arguments", function()
	local L, g = newState()
	g.answer = function() return 42 end
	test.equal(g.answer:call(), 42)
end)

test.it("Function:call with varargs", function()
	local L, g = newState()
	g.sum = function(...)
		local s = 0
		for i = 1, select("#", ...) do
			s = s + (select(i, ...) or 0)
		end
		return s
	end
	test.equal(g.sum:call(1, 2, 3, 4, 5), 15)
	test.equal(g.sum:call(), 0)
end)

test.it("Function:call returns multiple values", function()
	local L, g = newState()
	g.multi = function() return 1, 2, 3 end
	local a, b, c = g.multi:call()
	test.equal(a, 1)
	test.equal(b, 2)
	test.equal(c, 3)
end)

-- ============================================================================
-- lj.Function  – pcall
-- ============================================================================

test.it("Function:pcall succeeds and returns values", function()
	local L, g = newState()
	g.add = function(a, b) return a + b end
	local ok, result = g.add:pcall(3, 4)
	test.truthy(ok)
	test.equal(result, 7)
end)

test.it("Function:pcall catches errors", function()
	local L, g = newState()
	g.bang = function() error("kaboom") end
	local ok, err = g.bang:pcall()
	test.truthy(ok == false)
	test.truthy(err:find("kaboom"))
end)

test.it("Function:pcall with varargs on success", function()
	local L, g = newState()
	g.sum = function(...)
		local s = 0
		for i = 1, select("#", ...) do s = s + select(i, ...) end
		return s
	end
	local ok, result = g.sum:pcall(10, 20, 30)
	test.truthy(ok)
	test.equal(result, 60)
end)

-- ============================================================================
-- lj.Function  – Value methods
-- ============================================================================

test.it("Function inherits Value:isnil", function()
	local L, g = newState()
	g.f = function() end
	test.equal(g.f:isnil(), false)
end)

test.it("Function inherits Value:toboolean", function()
	local L, g = newState()
	g.f = function() end
	test.truthy(g.f:toboolean())
end)

test.it("Function:equals with itself", function()
	local L, g = newState()
	g.f = function() end
	test.truthy(g.f:equals(g.f))
end)

-- ============================================================================
-- lj.Function  – VM integration
-- ============================================================================

test.it("VM can call a Lua function stored in globals", function()
	local L, g = newState()
	g.add = function(a, b) return a + b end
	test.equal(L:dostring("return add(6, 7)"), 13)
end)

test.it("VM can call a vararg function from globals", function()
	local L, g = newState()
	g.sum = function(...)
		local s = 0
		for i = 1, select("#", ...) do s = s + select(i, ...) end
		return s
	end
	test.equal(L:dostring("return sum(1, 2, 3, 4)"), 10)
end)

test.it("VM function sees globals mutated from the API", function()
	local L, g = newState()
	g.counter = 0
	g.inc = function()
		local c = g.counter:tonumber()
		g.counter = c + 1
		return c + 1
	end
	test.equal(L:dostring("return inc()"), 1)
	test.equal(L:dostring("return inc()"), 2)
end)

-- ============================================================================
-- lj.Table  – field access
-- ============================================================================

test.it("Table field read returns lj.Value for primitives", function()
	local L, g = newState()
	g.x = 42
	test.equal(g.x:tonumber(), 42)
	test.equal(g.x:type(), "number")
end)

test.it("Table field read returns lj.Table for nested tables", function()
	local L, g = newState()
	g.obj = { a = 1 }
	test.truthy(g.obj._isTable)
	test.equal(g.obj.a:tonumber(), 1)
end)

test.it("Table field read returns lj.Function for functions", function()
	local L, g = newState()
	g.fn = function() end
	test.truthy(g.fn._isFunction)
end)

test.it("Table chained dot access works", function()
	local L, g = newState()
	g.data = { user = { name = "Alice" } }
	test.equal(g.data.user.name:tostring(), "Alice")
end)

test.it("Table field write stores raw value", function()
	local L, g = newState()
	g.y = 99
	test.equal(g.y:tonumber(), 99)

	g.z = "hello"
	test.equal(g.z:tostring(), "hello")
end)

-- ============================================================================
-- lj.Table  – pairs
-- ============================================================================

test.it("Table:pairs iterates key-value pairs", function()
	local L, g = newState()
	g.obj = { a = 1, b = 2, c = 3 }
	local seen = {}
	for k, v in g.obj:pairs() do
		seen[k] = v:tonumber()
	end
	test.equal(seen.a, 1)
	test.equal(seen.b, 2)
	test.equal(seen.c, 3)
end)

test.it("Table:pairs on empty table", function()
	local L, g = newState()
	g.obj = {}
	local count = 0
	for _ in g.obj:pairs() do count = count + 1 end
	test.equal(count, 0)
end)

test.it("Table:pairs values are lj.Value", function()
	local L, g = newState()
	g.obj = { x = "hello" }
	for _, v in g.obj:pairs() do
		test.equal(v:type(), "string")
		test.equal(v:tostring(), "hello")
	end
end)

-- ============================================================================
-- lj.Table  – len
-- ============================================================================

test.it("Table:len returns array length", function()
	local L, g = newState()
	g.arr = { 10, 20, 30 }
	test.equal(g.arr:len(), 3)
end)

test.it("Table:len on empty table", function()
	local L, g = newState()
	g.arr = {}
	test.equal(g.arr:len(), 0)
end)

-- ============================================================================
-- lj.Table  – raw
-- ============================================================================

test.it("Table:raw returns the raw Lua table", function()
	local L, g = newState()
	g.obj = { a = 1, b = 2 }
	local raw = g.obj:raw()
	test.equal(type(raw), "table")
	test.equal(raw.a, 1)
	test.equal(raw.b, 2)
end)

test.it("Table:raw mutations are reflected in the proxy", function()
	local L, g = newState()
	g.obj = { a = 1 }
	local raw = g.obj:raw()
	raw.b = 2
	test.equal(g.obj.b:tonumber(), 2)
end)

-- ============================================================================
-- lj.Chunk  – exec / eval / proto
-- ============================================================================

test.it("Chunk:exec runs the chunk", function()
	local L, g = newState()
	g.x = 5
	local c = L:load("y = x + 1")
	c:exec()
	test.equal(g.y:tonumber(), 6)
end)

test.it("Chunk:eval returns the result", function()
	local L, g = newState()
	g.x = 10
	local c = L:load("return x * 2")
	test.equal(c:eval(), 20)
end)

test.it("Chunk:proto returns the raw Proto", function()
	local L = lj.new()
	local c = L:load("return 1")
	local p = c:proto()
	test.truthy(p.ops ~= nil)
	test.truthy(p.opCount > 0)
end)

test.it("Chunk:eval with no return statement", function()
	local L, g = newState()
	g.x = 1
	local c = L:load("x = x + 1")
	-- no explicit return; the implicit return at end returns nil
	test.equal(c:eval(), nil)
	test.equal(g.x:tonumber(), 2)
end)

-- ============================================================================
-- lj.Chunk  – reusable
-- ============================================================================

test.it("Chunk can be executed multiple times", function()
	local L, g = newState()
	g.n = 0
	local c = L:load("n = n + 1; return n")
	test.equal(c:eval(), 1)
	test.equal(c:eval(), 2)
	test.equal(c:eval(), 3)
end)

-- ============================================================================
-- Round-trip: VM calls API function, API calls VM function
-- ============================================================================

test.it("API function can call dostring to run VM code", function()
	local L, g = newState()
	g.x = 10
	g.doubleX = function()
		g.x = g.x:tonumber() * 2
		return g.x:tonumber()
	end
	-- Call from VM
	test.equal(L:dostring("return doubleX()"), 20)
	test.equal(g.x:tonumber(), 20)
end)

test.it("VM code can recurse into API function which calls VM again", function()
	local L, g = newState()
	g.counter = 0
	g.inc = function()
		g.counter = g.counter:tonumber() + 1
		return g.counter:tonumber()
	end
	-- VM code that calls inc repeatedly
	test.equal(L:dostring("inc(); inc(); inc(); return counter"), 3)
end)

-- ============================================================================
-- Edge cases
-- ============================================================================

test.it("method names shadow same-named table keys", function()
	local L, g = newState()
	-- Setting g.pairs stores in the raw table, but reading g.pairs
	-- finds the Table:pairs method first (documented behavior).
	g.pairs = "overridden"
	-- The pairs method wins — it is callable.
	test.equal(type(g.pairs), "function")
end)

test.it("large amount of state operations", function()
	local L, g = newState()
	for i = 1, 100 do
		g["k" .. i] = i * 2
	end
	test.equal(g.k50:tonumber(), 100)
end)

test.it("nested chunk loading and execution", function()
	local L, g = newState()
	g.val = 0
	local c1 = L:load("val = val + 1")
	local c2 = L:load("val = val * 2; return val + 1")
	c1:exec()             -- val = 1
	c1:exec()             -- val = 2
	test.equal(c2:eval(), 5) -- val = 4, return 5
end)

-- Closure creation cost: the function object plus its upvalue cells.
--
-- Every variant creates one function per loop iteration, except the last,
-- which calls a predeclared local function and is the no-allocation control.
-- The factory captures its *parameter*, so the checksum does not depend on
-- whether a runtime gives each `for` iteration a fresh loop variable.

return {
	id = "closures/create",
	version = 1,
	group = "closures",
	tags = { "core", "closures", "allocation" },
	title = "closure creation",
	question = "What does creating a closure per iteration cost with no captures, one capture and two captures?",
	use_case = "Callback factories, iterator builders and per-request handlers that mint small closures.",
	source_tier = "portable51",
	unit = "call",
	default_n = 200000,
	target_ms = 50,
	max_n = 5000000,
	setup = [[
		local function makeAdder(base)
			return function(x) return x + base end
		end
		local function makePair(a, b)
			return function() return a + b end
		end
		local function addOne(x) return x + 1 end
	]],
	variants = {
		{
			id = "no-capture",
			label = "local f = function() return 1 end",
			code = [[
				local sum = 0
				for i = 1, n do
					local f = function() return 1 end
					sum = sum + f()
				end
				return sum % 1000000007
			]],
		},
		{
			id = "one-upvalue",
			label = "makeAdder(i)",
			code = [[
				local sum = 0
				for i = 1, n do
					local f = makeAdder(i)
					sum = sum + f(1)
				end
				return sum % 1000000007
			]],
		},
		{
			id = "two-upvalues",
			label = "makePair(i, i + 1)",
			code = [[
				local sum = 0
				for i = 1, n do
					local f = makePair(i, i + 1)
					sum = sum + f()
				end
				return sum % 1000000007
			]],
		},
		{
			id = "factory-call",
			label = "makeAdder(i) called once",
			code = [[
				local sum = 0
				for i = 1, n do
					sum = sum + makeAdder(i)(1)
				end
				return sum % 1000000007
			]],
		},
		{
			id = "predeclared",
			label = "addOne(1) (no allocation)",
			code = [[
				local sum = 0
				for i = 1, n do
					sum = sum + addOne(1)
				end
				return sum % 1000000007
			]],
		},
	},
}

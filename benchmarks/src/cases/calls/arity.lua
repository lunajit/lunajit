return {
	id = "calls/arity",
	version = 1,
	group = "calls",
	tags = { "core", "interpreter", "jit", "quick" },
	title = "Lua-to-Lua call arity",
	question = "How much does each extra argument cost at a Lua call site?",
	use_case = "Callbacks, geometry helpers and API wrappers with fixed argument lists.",
	source_tier = "portable51",
	unit = "call",
	units_per_n = 1,
	default_n = 100000,
	target_ms = 50,
	max_n = 10000000,
	variants = {
		{
			id = "zero-args",
			label = "f()",
			code = [[
				local function f0() return 1 end
				local s = 0
				for i = 1, n do
					s = s + f0()
				end
				return s
			]],
		},
		{
			id = "one-arg",
			label = "f(1)",
			code = [[
				local function f1(a) return a end
				local s = 0
				for i = 1, n do
					s = s + f1(1)
				end
				return s
			]],
		},
		{
			id = "two-args",
			label = "f(1, 2)",
			code = [[
				local function f2(a, b) return a + b end
				local s = 0
				for i = 1, n do
					s = s + f2(1, 2)
				end
				return s
			]],
		},
		{
			id = "four-args",
			label = "f(1, 2, 3, 4)",
			code = [[
				local function f4(a, b, c, d) return a + b + c + d end
				local s = 0
				for i = 1, n do
					s = s + f4(1, 2, 3, 4)
				end
				return s
			]],
		},
		{
			id = "six-args",
			label = "f(1, 2, 3, 4, 5, 6)",
			code = [[
				local function f6(a, b, c, d, e, f) return a + b + c + d + e + f end
				local s = 0
				for i = 1, n do
					s = s + f6(1, 2, 3, 4, 5, 6)
				end
				return s
			]],
		},
	},
}

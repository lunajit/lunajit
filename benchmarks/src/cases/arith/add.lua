return {
	id = "arith/add",
	version = 1,
	group = "arith",
	tags = { "core", "interpreter", "jit", "quick" },
	title = "double addition forms",
	question = "Do the order of operands, hoisting a sum, and literal operands change the cost of an add?",
	use_case = "Numeric kernels and accumulators.",
	source_tier = "portable51",
	unit = "op",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 60,
	max_n = 100000000,
	setup = [[
		local a, b = 3, 5
	]],
	variants = {
		{
			id = "a-plus-b",
			label = "a + b",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + a + b
				end
				return s
			]],
		},
		{
			id = "a-plus-one",
			label = "a + 1",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + a + 1
				end
				return s
			]],
		},
		{
			id = "one-plus-a",
			label = "1 + a",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + 1 + a
				end
				return s
			]],
		},
		{
			id = "precomputed",
			label = "sum hoisted out of the loop",
			code = [[
				local c = a + b
				local s = 0
				for i = 1, n do
					s = s + c
				end
				return s
			]],
		},
		{
			id = "literal-operand",
			label = "literal operand",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + 8
				end
				return s
			]],
		},
	},
}

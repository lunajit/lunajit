return {
	id = "vars/constants",
	version = 1,
	group = "vars",
	tags = { "core", "interpreter", "jit" },
	title = "literal, local constant, upvalue constant",
	question = "Are literal and constant operands loaded cheaper than variable operands, and is a folded expression free?",
	use_case = "Numeric kernels with fixed factors or masks.",
	source_tier = "portable51",
	unit = "op",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 60,
	max_n = 100000000,
	setup = [[
		local K = 7
	]],
	variants = {
		{
			id = "literal",
			label = "literal operand",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + 1
				end
				return s
			]],
		},
		{
			id = "local-const",
			label = "local constant",
			code = [[
				local k = 7
				local s = 0
				for i = 1, n do
					s = s + k
				end
				return s
			]],
		},
		{
			id = "upvalue-const",
			label = "upvalue constant",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + K
				end
				return s
			]],
		},
		{
			id = "folded-expr",
			label = "folded literal expression",
			code = [[
				local k = 3 + 4
				local s = 0
				for i = 1, n do
					s = s + k
				end
				return s
			]],
		},
	},
}

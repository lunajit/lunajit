return {
	id = "arith/compare",
	version = 1,
	group = "arith",
	tags = { "core", "interpreter", "jit" },
	title = "numeric comparisons",
	question = "Is any comparison operator cheaper than the others in a branch-heavy loop?",
	use_case = "Loop bounds, partition checks, guards.",
	source_tier = "portable51",
	unit = "op",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 60,
	max_n = 100000000,
	variants = {
		{
			id = "lt",
			label = "i < n",
			code = [[
				local c = 0
				for i = 1, n do
					if i < n then
						c = c + 1
					end
				end
				return c
			]],
		},
		{
			id = "le",
			label = "i <= n - 1",
			code = [[
				local m = n - 1
				local c = 0
				for i = 1, n do
					if i <= m then
						c = c + 1
					end
				end
				return c
			]],
		},
		{
			id = "eq",
			label = "i == n - 1",
			code = [[
				local m = n - 1
				local c = 0
				for i = 1, n do
					if i == m then
						c = c + i
					end
				end
				return c
			]],
		},
		{
			id = "ne",
			label = "i ~= n - 1",
			code = [[
				local m = n - 1
				local c = 0
				for i = 1, n do
					if i ~= m then
						c = c + 1
					end
				end
				return c
			]],
		},
	},
}

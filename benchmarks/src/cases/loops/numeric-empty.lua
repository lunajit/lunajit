return {
	id = "loops/numeric-empty",
	version = 1,
	group = "loops",
	tags = { "core", "interpreter", "jit", "quick" },
	title = "numeric for loop control only",
	question = "What does loop dispatch alone cost, and how much does one accumulation add?",
	use_case = "Upper bounds for loop overhead; tuning iteration counts.",
	source_tier = "portable51",
	unit = "iteration",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 50,
	max_n = 50000000,
	variants = {
		{
			id = "for-empty",
			label = "for i = 1, n do end",
			code = [[
				for i = 1, n do
				end
				return math.floor(n)
			]],
		},
		{
			id = "for-empty-step",
			label = "for i = 1, n, 1 do end",
			code = [[
				for i = 1, n, 1 do
				end
				return math.floor(n)
			]],
		},
		{
			id = "for-empty-desc",
			label = "for i = n, 1, -1 do end",
			code = [[
				for i = n, 1, -1 do
				end
				return math.floor(n)
			]],
		},
		{
			id = "accumulate",
			label = "s = s + i",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + i
				end
				return s % 1000000007
			]],
		},
	},
}

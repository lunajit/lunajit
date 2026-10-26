return {
	id = "loops/numeric-body",
	version = 1,
	group = "loops",
	tags = { "core", "interpreter", "jit" },
	title = "numeric for with arithmetic bodies",
	question = "Which loop bodies still get compiled, and what does each extra arithmetic operation cost?",
	use_case = "Accumulation kernels, grid updates, filtering.",
	source_tier = "portable51",
	unit = "iteration",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 50,
	max_n = 50000000,
	variants = {
		{
			id = "sum",
			label = "s = s + i",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + i
				end
				return s % 1000000007
			]],
		},
		{
			id = "weighted",
			label = "s = s + (i * 3) % 7",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + (i * 3) % 7
				end
				return s
			]],
		},
		{
			id = "square-mod",
			label = "s = s + (i * i) % 1000",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + (i * i) % 1000
				end
				return s
			]],
		},
		{
			id = "even-branch",
			label = "if i % 2 == 0 then s = s + i",
			code = [[
				local s = 0
				for i = 1, n do
					if i % 2 == 0 then
						s = s + i
					end
				end
				return s % 1000000007
			]],
		},
	},
}

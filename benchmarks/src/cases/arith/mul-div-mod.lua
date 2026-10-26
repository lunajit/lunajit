return {
	id = "arith/mul-div-mod",
	version = 1,
	group = "arith",
	tags = { "core", "interpreter", "jit" },
	title = "multiply, divide, modulo",
	question = "What do multiplication, true division, and modulo cost per loop iteration?",
	use_case = "Scaling, interpolation, wrapping and hashing.",
	source_tier = "portable51",
	unit = "op",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 50,
	max_n = 50000000,
	setup = [[
		local d = 8
	]],
	variants = {
		{
			id = "mul-var",
			label = "i * 3",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + i * 3
				end
				return s % 1000000007
			]],
		},
		{
			id = "div-var",
			label = "i / 8",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + i / d
				end
				return string.format("%.0f", (s * 8) % 1000000007)
			]],
		},
		{
			id = "mod-var",
			label = "i % 7",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + i % 7
				end
				return s
			]],
		},
		{
			id = "mul-mod",
			label = "(i * 3) % 7",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + (i * 3) % 7
				end
				return s
			]],
		},
	},
}

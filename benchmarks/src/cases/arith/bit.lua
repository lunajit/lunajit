return {
	id = "arith/bit",
	version = 1,
	group = "arith",
	tags = { "core", "interpreter", "jit" },
	title = "bitwise operators",
	question = "What do and, or, xor, and shifts cost on small signed values?",
	use_case = "Flags, masks, hashing and checksums.",
	source_tier = "lj_native",
	unit = "op",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 50,
	max_n = 30000000,
	requires = { "syntax.bit" },
	variants = {
		{
			id = "and-mask",
			label = "i & 15",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + (i & 15)
				end
				return s % 1000000007
			]],
		},
		{
			id = "or-one",
			label = "i | 1",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + (i | 1)
				end
				return s % 1000000007
			]],
		},
		{
			id = "xor-shift",
			label = "(i << 2) ~ i",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + ((i << 2) ~ i)
				end
				return s % 1000000007
			]],
		},
		{
			id = "shift-right",
			label = "i >> 1",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + (i >> 1)
				end
				return s % 1000000007
			]],
		},
	},
}

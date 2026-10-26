return {
	id = "loops/continue",
	version = 1,
	group = "loops",
	tags = { "core", "interpreter", "jit", "syntax" },
	title = "continue versus inverted if and goto",
	question = "Does the native continue lowering cost anything compared with an inverted if or a goto?",
	use_case = "Filtering loops; early skip without an extra nesting level.",
	source_tier = "lj_native",
	unit = "iteration",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 50,
	max_n = 50000000,
	variants = {
		{
			id = "continue",
			label = "continue",
			requires = { "syntax.continue" },
			code = [[
				local s = 0
				for i = 1, n do
					if i % 3 == 0 then continue end
					s = s + i
				end
				return s % 1000000007
			]],
		},
		{
			id = "inverted-if",
			label = "inverted if",
			code = [[
				local s = 0
				for i = 1, n do
					if i % 3 ~= 0 then
						s = s + i
					end
				end
				return s % 1000000007
			]],
		},
		{
			id = "goto",
			label = "goto label",
			code = [[
				local s = 0
				for i = 1, n do
					if i % 3 == 0 then goto skip end
					s = s + i
					::skip::
				end
				return s % 1000000007
			]],
		},
	},
}

return {
	id = "vars/local-global",
	version = 1,
	group = "vars",
	tags = { "core", "interpreter", "jit" },
	title = "local versus global variable access",
	question = "How much does reaching a global cost compared with a local in a tight loop?",
	use_case = "Hot loops that accidentally read configuration or state from globals.",
	source_tier = "portable51",
	unit = "op",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 60,
	max_n = 100000000,
	setup = [[
		g_value = 1
	]],
	variants = {
		{
			id = "local-read",
			label = "read a local",
			code = [[
				local x = 1
				local s = 0
				for i = 1, n do
					s = s + x
				end
				return s
			]],
		},
		{
			id = "global-read",
			label = "read a global",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + g_value
				end
				return s
			]],
		},
		{
			id = "local-write",
			label = "write a local",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + 1
				end
				return s
			]],
		},
		{
			id = "global-write",
			label = "write a global",
			code = [[
				g_count = 0
				for i = 1, n do
					g_count = g_count + 1
				end
				return g_count
			]],
		},
	},
}

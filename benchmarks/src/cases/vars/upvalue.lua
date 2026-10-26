return {
	id = "vars/upvalue",
	version = 1,
	group = "vars",
	tags = { "core", "interpreter", "jit" },
	title = "upvalue read and write",
	question = "What does an upvalue access cost versus a local, and does caching it in a local help?",
	use_case = "Closures in hot loops, callbacks that close over state, module locals.",
	source_tier = "portable51",
	unit = "op",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 60,
	max_n = 100000000,
	setup = [[
		local up = 1
	]],
	variants = {
		{
			id = "upvalue-read",
			label = "read an upvalue",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + up
				end
				return s
			]],
		},
		{
			id = "upvalue-write",
			label = "write an upvalue",
			code = [[
				up = 1
				for i = 1, n do
					up = up + 1
				end
				return up
			]],
		},
		{
			id = "cached-local",
			label = "upvalue cached in a local",
			code = [[
				local x = up
				local s = 0
				for i = 1, n do
					s = s + x
				end
				return s
			]],
		},
		{
			id = "local-control",
			label = "local control",
			code = [[
				local x = 1
				local s = 0
				for i = 1, n do
					s = s + x
				end
				return s
			]],
		},
	},
}

return {
	id = "loops/generic",
	version = 1,
	group = "loops",
	tags = { "core", "interpreter", "jit" },
	title = "generic for iterator dispatch",
	question = "What does a generic-for iteration cost compared with a numeric-for iteration?",
	use_case = "Custom iterators, streams, generator-style APIs.",
	source_tier = "portable51",
	unit = "iteration",
	units_per_n = 1,
	default_n = 100000,
	target_ms = 50,
	max_n = 50000000,
	setup = [[
		local function count(state, c)
			c = (c or 0) + 1
			if c <= state then return c end
		end
	]],
	variants = {
		{
			id = "stateless-iter",
			label = "for v in count, n",
			code = [[
				local s = 0
				for v in count, n do
					s = s + v
				end
				return s % 1000000007
			]],
		},
		{
			id = "closure-iter",
			label = "for v in nextval (closure)",
			code = [[
				local limit = n
				local c = 0
				local function nextval()
					c = c + 1
					if c <= limit then return c end
				end
				local s = 0
				for v in nextval do
					s = s + v
				end
				return s % 1000000007
			]],
		},
		{
			id = "numeric-control",
			label = "for v = 1, n",
			code = [[
				local s = 0
				for v = 1, n do
					s = s + v
				end
				return s % 1000000007
			]],
		},
	},
}

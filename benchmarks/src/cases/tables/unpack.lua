-- unpack with explicit ranges versus explicit indexing and select.
--
-- Compares every form the plan calls out: full unpack, bounded ranges, a start
-- with no end, a two-element range, plain `t[1], t[2]`, and select over the
-- unpack result. `local unpack = unpack or table.unpack` keeps the snippet
-- portable to Lua 5.4; setup is not measured.

return {
	id = "tables/unpack",
	version = 1,
	group = "tables",
	tags = { "core", "tables", "stdlib", "quick" },
	title = "unpack with explicit ranges",
	question = "What does a bounded unpack cost versus explicit indexing, and how does a start offset change it?",
	use_case = "Array code that returns a known prefix of a tuple, or reshapes a table for a vararg call.",
	source_tier = "portable51",
	unit = "call",
	default_n = 100000,
	target_ms = 50,
	max_n = 20000000,
	setup = [[
		local t = { 10, 20, 30, 40 }
		local unpack = unpack or table.unpack
	]],
	variants = {
		{
			id = "full",
			label = "unpack(t)",
			code = [[
				local sum = 0
				for i = 1, n do
					local a, b, c, d = unpack(t)
					sum = sum + a + b + c + d
				end
				return sum % 1000000007
			]],
		},
		{
			id = "range-1-2",
			label = "unpack(t, 1, 2)",
			code = [[
				local sum = 0
				for i = 1, n do
					local a, b = unpack(t, 1, 2)
					sum = sum + a + b
				end
				return sum % 1000000007
			]],
		},
		{
			id = "range-2",
			label = "unpack(t, 2)",
			code = [[
				local sum = 0
				for i = 1, n do
					local a, b, c = unpack(t, 2)
					sum = sum + a + b + c
				end
				return sum % 1000000007
			]],
		},
		{
			id = "range-2-3",
			label = "unpack(t, 2, 3)",
			code = [[
				local sum = 0
				for i = 1, n do
					local a, b = unpack(t, 2, 3)
					sum = sum + a + b
				end
				return sum % 1000000007
			]],
		},
		{
			id = "explicit",
			label = "t[1], t[2]",
			code = [[
				local sum = 0
				for i = 1, n do
					local a, b = t[1], t[2]
					sum = sum + a + b
				end
				return sum % 1000000007
			]],
		},
		{
			id = "select",
			label = "select over unpack(t)",
			code = [[
				local sum = 0
				for i = 1, n do
					local count = select("#", unpack(t))
					local a = select(2, unpack(t))
					sum = sum + count * 1000 + a
				end
				return sum % 1000000007
			]],
		},
	},
}

-- Garbage churn: short-lived tables and strings created and dropped in a loop.
--
-- No variant calls collectgarbage; collection is left to each runtime's
-- automatic policy, which is what application code sees. The `empty-table`
-- variant deliberately leaves the allocation unused, so a compiler or JIT is
-- free to sink it; the others keep the allocation reachable through a read.

return {
	id = "gc/churn",
	version = 1,
	group = "gc",
	tags = { "core", "gc", "allocation" },
	title = "short-lived allocation churn",
	question = "What does allocating and dropping small tables and strings cost before any explicit collection?",
	use_case = "Temporary records and formatted fragments in request or frame loops.",
	source_tier = "portable51",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 5000000,
	setup = [[
		local prefix = "item"
	]],
	variants = {
		{
			id = "empty-table",
			label = "local t = {} (unused)",
			code = [[
				local count = 0
				for i = 1, n do
					local t = {}
					count = count + 1
				end
				return count % 1000000007
			]],
		},
		{
			id = "three-element",
			label = "local t = { 1, 2, 3 }",
			code = [[
				local sum = 0
				for i = 1, n do
					local t = { 1, 2, 3 }
					sum = sum + t[1] + t[2] + t[3]
				end
				return sum % 1000000007
			]],
		},
		{
			id = "eight-slots",
			label = "fill t[1..8] in a fresh table",
			code = [[
				local sum = 0
				for i = 1, n do
					local t = {}
					for j = 1, 8 do
						t[j] = j
					end
					sum = sum + t[8]
				end
				return sum % 1000000007
			]],
		},
		{
			id = "short-string",
			label = "prefix .. (i % 1000)",
			code = [[
				local sum = 0
				for i = 1, n do
					local s = prefix .. (i % 1000)
					sum = sum + #s
				end
				return sum % 1000000007
			]],
		},
	},
}

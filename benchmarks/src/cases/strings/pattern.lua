-- Pattern matching: plain find, pattern find, capture match, gsub and gmatch.
--
-- The subject and pattern are ASCII, so all four implementations agree on the
-- result. gsub and gmatch allocate their output, which is part of the measured
-- work; only lengths and replacement counts reach the checksum.

return {
	id = "strings/pattern",
	version = 1,
	group = "strings",
	tags = { "core", "strings", "pattern" },
	title = "string patterns",
	question = "What do find, match, gsub and gmatch cost on a short ASCII subject?",
	use_case = "Parsing log lines, config values and simple token streams.",
	source_tier = "portable51",
	unit = "call",
	default_n = 50000,
	target_ms = 50,
	max_n = 500000,
	setup = [[
		local subject = "abc 123 def 456 ghi"
	]],
	variants = {
		{
			id = "find-plain",
			label = "find(subject, \"123\", 1, true)",
			code = [[
				local sum = 0
				for i = 1, n do
					local a, b = string.find(subject, "123", 1, true)
					sum = sum + a + b
				end
				return sum % 1000000007
			]],
		},
		{
			id = "find-pattern",
			label = "find(subject, \"%d+\")",
			code = [[
				local sum = 0
				for i = 1, n do
					local a, b = string.find(subject, "%d+")
					sum = sum + a + b
				end
				return sum % 1000000007
			]],
		},
		{
			id = "match-capture",
			label = "match(subject, \"(%a+)\")",
			code = [[
				local sum = 0
				for i = 1, n do
					local word = string.match(subject, "(%a+)")
					sum = sum + #word
				end
				return sum % 1000000007
			]],
		},
		{
			id = "gsub",
			label = "gsub(subject, \"%d\", \"#\")",
			code = [[
				local sum = 0
				for i = 1, n do
					local s, count = string.gsub(subject, "%d", "#")
					sum = sum + count + #s
				end
				return sum % 1000000007
			]],
		},
		{
			id = "gmatch",
			label = "gmatch(subject, \"%a+\")",
			code = [[
				local sum = 0
				for i = 1, n do
					for word in string.gmatch(subject, "%a+") do
						sum = sum + #word
					end
				end
				return sum % 1000000007
			]],
		},
	},
}

-- String concatenation: `..` on variables and numbers, and table.concat.
--
-- The constant-operand variant is a deliberate constant-folding control: it
-- shows what a compiler can do when both operands are literals, so it should
-- not be treated as a general concatenation cost. Checksums are totals of
-- result lengths, never string identities.

return {
	id = "strings/concat",
	version = 1,
	group = "strings",
	tags = { "core", "strings", "concat" },
	title = "string concatenation",
	question = "What do two- and four-operand concatenations, number-to-string concatenation and table.concat cost?",
	use_case = "Building keys, log lines, protocol fragments and joined output.",
	source_tier = "portable51",
	unit = "call",
	default_n = 50000,
	target_ms = 50,
	max_n = 20000000,
	setup = [[
		local parts = {}
		for i = 1, 64 do parts[i] = "p" end
		local a, b, c, d = "a", "b", "c", "d"
	]],
	variants = {
		{
			id = "two-values",
			label = "a .. b",
			code = [[
				local sum = 0
				for i = 1, n do
					local s = a .. b
					sum = sum + #s
				end
				return sum % 1000000007
			]],
		},
		{
			id = "four-values",
			label = "a .. b .. c .. d",
			code = [[
				local sum = 0
				for i = 1, n do
					local s = a .. b .. c .. d
					sum = sum + #s
				end
				return sum % 1000000007
			]],
		},
		{
			id = "number-operand",
			label = "\"x\" .. i",
			code = [[
				local sum = 0
				for i = 1, n do
					local s = "x" .. i
					sum = sum + #s
				end
				return sum % 1000000007
			]],
		},
		{
			id = "table-concat",
			label = "table.concat(parts, \",\")",
			code = [[
				local sum = 0
				for i = 1, n do
					local s = table.concat(parts, ",")
					sum = sum + #s
				end
				return sum % 1000000007
			]],
		},
		{
			id = "constant-fold",
			label = "\"ab\" .. \"cd\" (literals)",
			code = [[
				local sum = 0
				for i = 1, n do
					local s = "ab" .. "cd"
					sum = sum + #s
				end
				return sum % 1000000007
			]],
		},
	},
}

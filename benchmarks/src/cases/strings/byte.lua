-- string.byte and string.char: single-byte extraction, a multi-byte range,
-- a full scan of a fixed subject, and building then decoding a short string.
--
-- The subject is fixed ASCII, so byte values are identical on every runtime.
-- The full-scan variant does 26 byte reads per iteration; the others do one
-- call per iteration.

return {
	id = "strings/byte",
	version = 1,
	group = "strings",
	tags = { "core", "strings", "byte" },
	title = "string.byte and string.char",
	question = "What do single-byte reads, multi-byte ranges, a full scan and char/byte round-trips cost?",
	use_case = "Byte-oriented parsing, checksums and binary protocol decoding.",
	source_tier = "portable51",
	unit = "call",
	default_n = 50000,
	target_ms = 50,
	max_n = 5000000,
	setup = [[
		local subject = "The quick brown fox jumps!"
	]],
	variants = {
		{
			id = "single-byte",
			label = "byte(subject, i % 26 + 1)",
			code = [[
				local sum = 0
				for i = 1, n do
					sum = sum + string.byte(subject, (i % 26) + 1)
				end
				return sum % 1000000007
			]],
		},
		{
			id = "byte-range",
			label = "byte(subject, 1, 4)",
			code = [[
				local sum = 0
				for i = 1, n do
					local a, b, c, d = string.byte(subject, 1, 4)
					sum = sum + a + b + c + d
				end
				return sum % 1000000007
			]],
		},
		{
			id = "full-scan",
			label = "scan all 26 bytes",
			code = [[
				local sum = 0
				for i = 1, n do
					for j = 1, 26 do
						sum = sum + string.byte(subject, j)
					end
				end
				return sum % 1000000007
			]],
		},
		{
			id = "char-roundtrip",
			label = "char(a, b) then byte(s, 1, 2)",
			code = [[
				local sum = 0
				for i = 1, n do
					local s = string.char(65 + (i % 26), 97 + (i % 26))
					local a, b = string.byte(s, 1, 2)
					sum = sum + a + b
				end
				return sum % 1000000007
			]],
		},
	},
}

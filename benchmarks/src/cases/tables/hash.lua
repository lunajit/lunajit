-- Hash-part traffic: string-keyed insert and lookups, plus an integer-keyed
-- insert with sparse keys so it lands in the hash part.
--
-- `probe` and `missing` are built once in setup; the measured bodies only read
-- them, or build a fresh table, so samples are independent. No hash iteration
-- order reaches the checksum.

return {
	id = "tables/hash",
	version = 1,
	group = "tables",
	tags = { "core", "tables", "hash" },
	title = "hash-part access",
	question = "What do string-key inserts, hits, misses and sparse integer-key inserts cost?",
	use_case = "Record tables, caches and symbol maps keyed by strings.",
	source_tier = "portable51",
	unit = "iteration",
	default_n = 50000,
	target_ms = 50,
	max_n = 20000000,
	setup = [[
		local keys = {}
		local missing = {}
		for i = 1, 256 do
			keys[i] = "k" .. i
			missing[i] = "m" .. i
		end
		local probe = {}
		for i = 1, 256 do
			local key = keys[i]
			probe[key] = i
		end
	]],
	variants = {
		{
			id = "string-insert",
			label = "t[\"k\" .. i] = i",
			code = [[
				local t = {}
				for i = 1, n do
					local key = "k" .. i
					t[key] = i
				end
				return t["k" .. n] % 1000000007
			]],
		},
		{
			id = "lookup-hit",
			label = "probe[keys[i % 256 + 1]]",
			code = [[
				local sum = 0
				for i = 1, n do
					local key = keys[(i % 256) + 1]
					sum = sum + probe[key]
				end
				return sum % 1000000007
			]],
		},
		{
			id = "lookup-miss",
			label = "probe[missing key] == nil",
			code = [[
				local count = 0
				for i = 1, n do
					local key = missing[(i % 256) + 1]
					if probe[key] == nil then
						count = count + 1
					end
				end
				return count % 1000000007
			]],
		},
		{
			id = "integer-key-insert",
			label = "t[i * 1000] = i",
			code = [[
				local t = {}
				for i = 1, n do
					t[i * 1000] = i
				end
				return t[n * 1000] % 1000000007
			]],
		},
	},
}

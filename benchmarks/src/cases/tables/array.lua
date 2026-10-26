-- Array-part traffic: sequential writes, sequential reads and in-place update.
--
-- Fresh tables are built inside the measured body so repeated samples see the
-- same state; the prebuilt `a` table in setup is read-only. Indices are kept in
-- range with a modulus, which is identical on every runtime.

return {
	id = "tables/array",
	version = 1,
	group = "tables",
	tags = { "core", "tables", "array" },
	title = "array-part access",
	question = "What do sequential array stores, loads and read-modify-writes cost?",
	use_case = "Buffers, result vectors and queue storage in hot loops.",
	source_tier = "portable51",
	unit = "iteration",
	default_n = 200000,
	target_ms = 50,
	max_n = 2000000,
	setup = [[
		local a = {}
		for i = 1, 256 do a[i] = i * 3 end
	]],
	variants = {
		{
			id = "append-write",
			label = "t[i] = i",
			code = [[
				local t = {}
				for i = 1, n do
					t[i] = i
				end
				return t[n] % 1000000007
			]],
		},
		{
			id = "fill-constant",
			label = "t[i] = 1",
			code = [[
				local t = {}
				for i = 1, n do
					t[i] = 1
				end
				return (t[1] + t[n]) % 1000000007
			]],
		},
		{
			id = "sequential-read",
			label = "sum = sum + a[i]",
			code = [[
				local sum = 0
				for i = 1, n do
					sum = sum + a[(i % 256) + 1]
				end
				return sum % 1000000007
			]],
		},
		{
			id = "update-in-place",
			label = "a[i] = a[i] + 1",
			code = [[
				local t = {}
				for i = 1, 256 do t[i] = i end
				for i = 1, n do
					local j = (i % 256) + 1
					t[j] = t[j] + 1
				end
				return (t[1] + t[256]) % 1000000007
			]],
		},
	},
}

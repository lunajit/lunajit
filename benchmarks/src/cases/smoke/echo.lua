-- A permanent runner smoke case.  Its result is `n` itself, which makes the
-- protocol trivial to read; `max_n` equals `default_n` so calibration stays
-- at one value and the checksum agrees across platforms.
return {
	id = "smoke/echo",
	version = 1,
	group = "smoke",
	tags = { "smoke" },
	title = "runner smoke test",
	question = "Does the harness generate, calibrate, and measure a cell?",
	use_case = "Validating runner changes without waiting for the full suite.",
	source_tier = "portable51",
	unit = "call",
	units_per_n = 1,
	default_n = 1000,
	max_n = 1000,
	target_ms = 1,
	setup = "",
	variants = {
		{
			id = "return-n",
			label = "return n",
			code = [[
				local s = 0
				for i = 1, n do s = s + i end
				return s
			]],
		},
	},
}

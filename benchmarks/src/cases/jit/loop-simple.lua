-- Numeric loop with a growing arithmetic body.
--
-- The loop bounds, sink and unit are identical across variants; only the
-- per-iteration arithmetic changes.  This is the baseline for region/trace
-- quality: does the JIT keep the loop in one compiled region as the body
-- grows from one to four operations?

return {
	id = "jit/loop-simple",
	version = 1,
	group = "jit",
	tags = { "jit", "core" },
	title = "numeric loop with 1, 2 and 4 arithmetic ops",
	question = "How does JIT speedup scale as a tight numeric loop grows from one to four arithmetic operations per iteration?",
	use_case = "Numeric kernels, game update loops and DSP inner loops.",
	source_tier = "portable51",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 50000000,
	variants = {
		{
			id = "op1",
			label = "s = s + i",
			code = [[
        local s = 0
        for i = 1, n do
          s = s + i
        end
        return s
      ]],
		},
		{
			id = "op2",
			label = "s = s + i * 2",
			code = [[
        local s = 0
        for i = 1, n do
          s = s + i * 2
        end
        return s
      ]],
		},
		{
			id = "op4",
			label = "add, mul+add, add",
			code = [[
        local s = 0
        for i = 1, n do
          s = s + i
          s = s + i * 2
          s = s + 1
        end
        return s
      ]],
		},
	},
}

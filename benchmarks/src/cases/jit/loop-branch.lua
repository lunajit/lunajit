-- Numeric loop with a data-dependent branch.
--
-- `even` alternates predictably, `mixed` uses a short modular period, and
-- `branch-free` removes the branch entirely.  The difference isolates guard
-- insertion and side-exit cost inside a hot region/trace.

return {
	id = "jit/loop-branch",
	version = 1,
	group = "jit",
	tags = { "jit", "core" },
	title = "loop branch cost and predictability",
	question = "What does one branch per iteration cost, and does the pattern (alternating vs modular) change the JIT's guard behavior?",
	use_case = "Filtering and conditional accumulation in hot loops.",
	source_tier = "portable51",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 50000000,
	variants = {
		{
			id = "even",
			label = "if i % 2 == 0",
			code = [[
        local s = 0
        for i = 1, n do
          if i % 2 == 0 then
            s = s + i
          else
            s = s + 1
          end
        end
        return s
      ]],
		},
		{
			id = "mixed",
			label = "if (i * 13) % 17 < 8",
			code = [[
        local s = 0
        for i = 1, n do
          if (i * 13) % 17 < 8 then
            s = s + i
          else
            s = s + 2
          end
        end
        return s
      ]],
		},
		{
			id = "branch-free",
			label = "s = s + (i % 2) * i",
			code = [[
        local s = 0
        for i = 1, n do
          s = s + (i % 2) * i
        end
        return s
      ]],
		},
	},
}

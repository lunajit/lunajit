-- Ternary conditional versus `if`/`else` assignment.
--
-- `cond ? a : b` evaluates the condition once and selects one branch.  The
-- expanded reference uses an explicit `if`, which is the portable spelling and
-- shows whether the expression form avoids a temporary store or branch.

return {
	id = "syntax/ternary",
	version = 1,
	group = "syntax",
	tags = { "syntax", "conformance" },
	title = "ternary conditional vs if/else",
	question = "Does `cond ? a : b` lower to a cheaper select than an `if` statement, including when nested?",
	use_case = "Inline sign/score selection in numeric loops where an `if` would split the block.",
	source_tier = "lj_native",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	variants = {
		{
			id = "basic",
			label = "i % 2 == 0 ? i : -i",
			requires = { "syntax.ternary" },
			code = [[
        local s = 0
        for i = 1, n do
          s = s + (i % 2 == 0 ? i : -i)
        end
        return s
      ]],
		},
		{
			id = "basic-expanded",
			label = "if i % 2 == 0 then i else -i",
			code = [[
        local s = 0
        for i = 1, n do
          local v
          if i % 2 == 0 then
            v = i
          else
            v = -i
          end
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "nested",
			label = "c1 ? 3 : c2 ? 1 : 2",
			requires = { "syntax.ternary" },
			code = [[
        local s = 0
        for i = 1, n do
          local v = i % 3 == 0 ? 3 : i % 3 == 1 ? 1 : 2
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "nested-expanded",
			label = "nested if/else",
			code = [[
        local s = 0
        for i = 1, n do
          local v
          if i % 3 == 0 then
            v = 3
          else
            if i % 3 == 1 then
              v = 1
            else
              v = 2
            end
          end
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "precedence",
			label = "cond ? i + 1 : i * 2",
			requires = { "syntax.ternary" },
			code = [[
        local s = 0
        for i = 1, n do
          local v = i % 2 == 0 ? i + 1 : i * 2
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "precedence-expanded",
			label = "if/else with arithmetic branches",
			code = [[
        local s = 0
        for i = 1, n do
          local v
          if i % 2 == 0 then
            v = i + 1
          else
            v = i * 2
          end
          s = s + v
        end
        return s
      ]],
		},
	},
}

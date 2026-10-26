-- Nil coalescing versus an explicit nil test.
--
-- `a ?? d` is nil-only, unlike `a or d`: a `false` left operand must survive.
-- The expanded reference therefore uses `if a ~= nil then ... end`, never `or`.

return {
	id = "syntax/coalesce",
	version = 1,
	group = "syntax",
	tags = { "syntax", "conformance" },
	title = "nil coalescing vs explicit nil test",
	question = "Does `a ?? d` cost less than an explicit `a ~= nil` branch, and does it preserve `false`?",
	use_case = "Optional configuration and record fields where `false` is a meaningful value.",
	source_tier = "lj_native",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	variants = {
		{
			id = "value",
			label = "a ?? 11 (a always set)",
			requires = { "syntax.coalesce" },
			code = [[
        local d = 11
        local s = 0
        for i = 1, n do
          local a = i
          local v = a ?? d
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "value-expanded",
			label = "if a ~= nil then v = a else v = 11",
			code = [[
        local d = 11
        local s = 0
        for i = 1, n do
          local a = i
          local v
          if a ~= nil then
            v = a
          else
            v = d
          end
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "nil-fallback",
			label = "a ?? -7 (a often nil)",
			requires = { "syntax.coalesce" },
			code = [[
        local s = 0
        for i = 1, n do
          local a
          if i % 4 == 0 then a = i end
          local v = a ?? -7
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "nil-fallback-expanded",
			label = "if a ~= nil then v = a else v = -7",
			code = [[
        local s = 0
        for i = 1, n do
          local a
          if i % 4 == 0 then a = i end
          local v
          if a ~= nil then
            v = a
          else
            v = -7
          end
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "chain",
			label = "a ?? b ?? 5",
			requires = { "syntax.coalesce" },
			code = [[
        local s = 0
        for i = 1, n do
          local a
          local b = i % 2 == 0 and i or nil
          local v = a ?? b ?? 5
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "chain-expanded",
			label = "nested nil tests",
			code = [[
        local s = 0
        for i = 1, n do
          local a
          local b = i % 2 == 0 and i or nil
          local v
          if a ~= nil then
            v = a
          elseif b ~= nil then
            v = b
          else
            v = 5
          end
          s = s + v
        end
        return s
      ]],
		},
		{
			id = "false-kept",
			label = "false ?? 9",
			requires = { "syntax.coalesce" },
			code = [[
        local s = 0
        for i = 1, n do
          local a = i % 2 == 0 and false or nil
          local v = a ?? 9
          if v == false then
            s = s + 1
          else
            s = s + v
          end
        end
        return s
      ]],
		},
		{
			id = "false-kept-expanded",
			label = "if a == false then keep false",
			code = [[
        local s = 0
        for i = 1, n do
          local a = i % 2 == 0 and false or nil
          local v
          if a ~= nil then
            v = a
          else
            v = 9
          end
          if v == false then
            s = s + 1
          else
            s = s + v
          end
        end
        return s
      ]],
		},
	},
}

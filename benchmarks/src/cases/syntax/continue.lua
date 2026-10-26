-- `continue` versus inverted conditions and `goto`.
--
-- The native form must skip the rest of the iteration but still run the loop
-- increment (numeric for) or re-test the condition (while/repeat/generic for).
-- The expanded variants are the portable spellings: an inverted `if`, plus one
-- explicit `goto` form to show the same control edge.

return {
	id = "syntax/continue",
	version = 1,
	group = "syntax",
	tags = { "syntax", "conformance" },
	title = "continue vs inverted if and goto",
	question = "Is `continue` value-equivalent to wrapping the rest of the body in `if not skip then ... end`, in every loop kind?",
	use_case = "Filtering loop bodies without an extra indentation level, especially in parsers and scanners.",
	source_tier = "lj_native",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	setup = [[ local items = { 3 } ]],
	variants = {
		{
			id = "numeric",
			label = "numeric for: continue",
			requires = { "syntax.continue" },
			code = [[
        local s = 0
        for i = 1, n do
          if i % 3 == 0 then continue end
          s = s + i
        end
        return s
      ]],
		},
		{
			id = "numeric-expanded",
			label = "numeric for: inverted if",
			code = [[
        local s = 0
        for i = 1, n do
          if i % 3 ~= 0 then
            s = s + i
          end
        end
        return s
      ]],
		},
		{
			id = "numeric-goto",
			label = "numeric for: goto",
			code = [[
        local s = 0
        for i = 1, n do
          local skip = i % 3 == 0
          if skip then goto continue end
          s = s + i
          ::continue::
        end
        return s
      ]],
		},
		{
			id = "while",
			label = "while: continue",
			requires = { "syntax.continue" },
			code = [[
        local i, s = 0, 0
        while i < n do
          i = i + 1
          if i % 3 == 0 then continue end
          s = s + i
        end
        return s
      ]],
		},
		{
			id = "while-expanded",
			label = "while: inverted if",
			code = [[
        local i, s = 0, 0
        while i < n do
          i = i + 1
          if i % 3 ~= 0 then
            s = s + i
          end
        end
        return s
      ]],
		},
		{
			id = "repeat",
			label = "repeat: continue",
			requires = { "syntax.continue" },
			code = [[
        local i, s = 0, 0
        repeat
          i = i + 1
          if i % 3 == 0 then continue end
          s = s + i
        until i >= n
        return s
      ]],
		},
		{
			id = "repeat-expanded",
			label = "repeat: inverted if",
			code = [[
        local i, s = 0, 0
        repeat
          i = i + 1
          if i % 3 ~= 0 then
            s = s + i
          end
        until i >= n
        return s
      ]],
		},
		{
			id = "generic",
			label = "generic for: continue",
			requires = { "syntax.continue" },
			code = [[
        local s = 0
        for r = 1, n do
          for _, v in ipairs(items) do
            if r % 3 == 0 then continue end
            s = s + v + r
          end
        end
        return s
      ]],
		},
		{
			id = "generic-expanded",
			label = "generic for: inverted if",
			code = [[
        local s = 0
        for r = 1, n do
          for _, v in ipairs(items) do
            if r % 3 ~= 0 then
              s = s + v + r
            end
          end
        end
        return s
      ]],
		},
	},
}

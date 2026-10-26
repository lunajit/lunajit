-- Floor division versus `math.floor(a / b)`.
--
-- The operands are floats so the comparison is about the lowering, not Lua
-- 5.4's integer subtype.  Negative dividends are included because floor and
-- truncation diverge there.  `+ 0.0` in the expanded form keeps the checksum
-- a float on Lua 5.4, where `math.floor` returns an integer.

return {
	id = "syntax/floordiv",
	version = 1,
	group = "syntax",
	tags = { "syntax", "conformance" },
	title = "floor division vs math.floor",
	question = "Does `a // b` compile to a cheaper floor-divide than `math.floor(a / b)`, and does it round toward negative infinity?",
	use_case = "Grid/tile coordinate math and pagination where the floor rule matters.",
	source_tier = "lj_native",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	variants = {
		{
			id = "positive",
			label = "a // 2 (positive)",
			requires = { "syntax.floordiv" },
			code = [[
        local s = 0
        for i = 1, n do
          local a = i * 1.5 + 0.5
          s = s + a // 2
        end
        return s
      ]],
		},
		{
			id = "positive-expanded",
			label = "math.floor(a / 2)",
			code = [[
        local s = 0
        for i = 1, n do
          local a = i * 1.5 + 0.5
          s = s + math.floor(a / 2) + 0.0
        end
        return s
      ]],
		},
		{
			id = "negative",
			label = "a // 3 (negative dividend)",
			requires = { "syntax.floordiv" },
			code = [[
        local s = 0
        for i = 1, n do
          local a = -i * 1.5 - 0.5
          s = s + a // 3
        end
        return s
      ]],
		},
		{
			id = "negative-expanded",
			label = "math.floor(a / 3) (negative dividend)",
			code = [[
        local s = 0
        for i = 1, n do
          local a = -i * 1.5 - 0.5
          s = s + math.floor(a / 3) + 0.0
        end
        return s
      ]],
		},
		{
			id = "variable-divisor",
			label = "a // b (both computed)",
			requires = { "syntax.floordiv" },
			code = [[
        local s = 0
        for i = 1, n do
          local a = i * 7.0 + 3
          local b = i % 5 + 1.0
          s = s + a // b
        end
        return s
      ]],
		},
		{
			id = "variable-divisor-expanded",
			label = "math.floor(a / b) (both computed)",
			code = [[
        local s = 0
        for i = 1, n do
          local a = i * 7.0 + 3
          local b = i % 5 + 1.0
          s = s + math.floor(a / b) + 0.0
        end
        return s
      ]],
		},
	},
}

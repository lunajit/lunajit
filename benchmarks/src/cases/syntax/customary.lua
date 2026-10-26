-- Customary boolean aliases versus Lua's keywords.
--
-- `||`, `&&`, `!` and `!=` are pure spelling: they lower to the same logical
-- nodes as `or`, `and`, `not` and `~=`, so the checksums must match everywhere
-- the native form parses.

return {
	id = "syntax/customary",
	version = 1,
	group = "syntax",
	tags = { "syntax", "conformance" },
	title = "customary boolean operators vs Lua keywords",
	question = "Are `||`, `&&`, `!` and `!=` byte-for-byte aliases of `or`, `and`, `not` and `~=`, or only value-equivalent?",
	use_case = "Code ported from JavaScript/C-style languages that keeps its boolean spelling.",
	source_tier = "lj_native",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	variants = {
		{
			id = "chain",
			label = "a || b && !c",
			requires = { "syntax.customary" },
			code = [[
        local s = 0
        for i = 1, n do
          local a = i % 3 == 0
          local b = i % 5 == 0
          local c = i % 7 == 0
          if a || b && !c then
            s = s + i
          end
        end
        return s
      ]],
		},
		{
			id = "chain-expanded",
			label = "a or b and not c",
			code = [[
        local s = 0
        for i = 1, n do
          local a = i % 3 == 0
          local b = i % 5 == 0
          local c = i % 7 == 0
          if a or b and not c then
            s = s + i
          end
        end
        return s
      ]],
		},
		{
			id = "not-equal",
			label = "i % 7 != 0",
			requires = { "syntax.customary" },
			code = [[
        local s = 0
        for i = 1, n do
          if i % 7 != 0 then
            s = s + i
          end
        end
        return s
      ]],
		},
		{
			id = "not-equal-expanded",
			label = "i % 7 ~= 0",
			code = [[
        local s = 0
        for i = 1, n do
          if i % 7 ~= 0 then
            s = s + i
          end
        end
        return s
      ]],
		},
		{
			id = "bang",
			label = "!z",
			requires = { "syntax.customary" },
			code = [[
        local s = 0
        for i = 1, n do
          local z = i % 5 == 0
          if !z then
            s = s + i
          end
        end
        return s
      ]],
		},
		{
			id = "bang-expanded",
			label = "not z",
			code = [[
        local s = 0
        for i = 1, n do
          local z = i % 5 == 0
          if not z then
            s = s + i
          end
        end
        return s
      ]],
		},
	},
}

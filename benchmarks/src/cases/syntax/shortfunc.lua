-- Short function expressions versus `function ... end`.
--
-- `|x| -> expr` and `|| -> expr` are syntax sugar for a one-return closure.
-- The measured work is the call in the loop; the closure itself is built once
-- before the loop so the comparison isolates the call path.

return {
	id = "syntax/shortfunc",
	version = 1,
	group = "syntax",
	tags = { "syntax", "conformance" },
	title = "short lambdas vs function expressions",
	question = "Does `|x| -> expr` compile to the same closure and call path as `function(x) return expr end`?",
	use_case = "Small callbacks passed to map/filter helpers without `function ... end` noise.",
	source_tier = "lj_native",
	unit = "call",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	variants = {
		{
			id = "arg",
			label = "|x| -> x * 2",
			requires = { "syntax.shortfunc" },
			code = [[
        local f = |x| -> x * 2
        local s = 0
        for i = 1, n do
          s = s + f(i)
        end
        return s
      ]],
		},
		{
			id = "arg-expanded",
			label = "function(x) return x * 2 end",
			code = [[
        local f = function(x) return x * 2 end
        local s = 0
        for i = 1, n do
          s = s + f(i)
        end
        return s
      ]],
		},
		{
			id = "const",
			label = "|x| -> 5",
			requires = { "syntax.shortfunc" },
			code = [[
        local f = |x| -> 5
        local s = 0
        for i = 1, n do
          s = s + f(i)
        end
        return s
      ]],
		},
		{
			id = "const-expanded",
			label = "function(x) return 5 end",
			code = [[
        local f = function(x) return 5 end
        local s = 0
        for i = 1, n do
          s = s + f(i)
        end
        return s
      ]],
		},
		{
			id = "zero",
			label = "|| -> 7",
			requires = { "syntax.shortfunc" },
			code = [[
        local f = || -> 7
        local s = 0
        for i = 1, n do
          s = s + f()
        end
        return s
      ]],
		},
		{
			id = "zero-expanded",
			label = "function() return 7 end",
			code = [[
        local f = function() return 7 end
        local s = 0
        for i = 1, n do
          s = s + f()
        end
        return s
      ]],
		},
	},
}

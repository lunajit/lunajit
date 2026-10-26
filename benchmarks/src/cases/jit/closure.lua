-- Closures created and called inside a hot loop.
--
-- `create-call` allocates a fresh closure per iteration.  `cached-call` hoists
-- it and only pays the call.  `upvalue-write` keeps a shared counter, so each
-- call reads and writes an upvalue.  All make one call per iteration.

return {
	id = "jit/closure",
	version = 1,
	group = "jit",
	tags = { "jit", "core" },
	title = "closure creation and call in a loop",
	question = "Does allocating a closure per iteration prevent compilation, and what does it cost against a cached closure or an upvalue write?",
	use_case = "Per-frame callbacks, iterator factories and stateful accumulators.",
	source_tier = "portable51",
	unit = "call",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	variants = {
		{
			id = "create-call",
			label = "new closure per iteration",
			code = [[
        local k = 2
        local s = 0
        for i = 1, n do
          local f = function(x) return x + k end
          s = s + f(i)
        end
        return s
      ]],
		},
		{
			id = "cached-call",
			label = "one closure, called in the loop",
			code = [[
        local f = function(x) return x + 2 end
        local s = 0
        for i = 1, n do
          s = s + f(i)
        end
        return s
      ]],
		},
		{
			id = "upvalue-write",
			label = "closure writes a shared upvalue",
			code = [[
        local acc = 0
        local function add(x)
          acc = acc + x
          return acc
        end
        local s = 0
        for i = 1, n do
          s = s + add(1)
        end
        return s
      ]],
		},
	},
}

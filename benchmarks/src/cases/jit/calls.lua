-- Hot Lua call inside a numeric loop.
--
-- All variants make one call per iteration so `per_unit` is a call cost.  The
-- call shape changes: an upvalue function, a closure created in the measured
-- body, and a method call with `self`.

return {
	id = "jit/calls",
	version = 1,
	group = "jit",
	tags = { "jit", "core" },
	title = "hot Lua call shapes in a loop",
	question = "How much does a hot Lua call cost in a compiled loop, and does the call shape (upvalue, closure, method) change compilation?",
	use_case = "Callback-driven update loops, plugin dispatch and OO entity methods.",
	source_tier = "portable51",
	unit = "call",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	setup = [[
    local function add(a, b)
      return a + b
    end
    local obj = { k = 1 }
    function obj:add(x)
      return x + self.k
    end
  ]],
	variants = {
		{
			id = "upvalue",
			label = "add(i, 3)",
			code = [[
        local s = 0
        for i = 1, n do
          s = s + add(i, 3)
        end
        return s
      ]],
		},
		{
			id = "closure",
			label = "local f = function(x) ...; f(i)",
			code = [[
        local f = function(x) return x + 1 end
        local s = 0
        for i = 1, n do
          s = s + f(i)
        end
        return s
      ]],
		},
		{
			id = "method",
			label = "obj:add(i)",
			code = [[
        local s = 0
        for i = 1, n do
          s = s + obj:add(i)
        end
        return s
      ]],
		},
	},
}

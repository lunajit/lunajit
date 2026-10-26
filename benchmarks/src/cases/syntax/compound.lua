-- Compound assignment versus the hand-expanded store.
--
-- The local form lowers to the same two registers as `x = x + i`.  Upvalues,
-- fields and indexes need read-modify-write, and on lj the target expression
-- is evaluated once for the read and again for the store, so the side-effecting
-- pairs below are conformance checks, not speed comparisons.

return {
	id = "syntax/compound",
	version = 1,
	group = "syntax",
	tags = { "syntax", "conformance", "quick" },
	title = "compound assignment vs expanded store",
	question = "What does `+=` cost for locals, upvalues, fields and indexes, and how many times is a non-local target evaluated?",
	use_case = "Accumulators and counters in hot loops, where the extension is meant to remove a redundant store.",
	source_tier = "lj_native",
	divergence_platforms = { "lj" },
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	variants = {
		{
			id = "local-add",
			label = "x += i (local)",
			requires = { "syntax.compound" },
			code = [[
        local x = 0
        for i = 1, n do
          x += i
        end
        return x
      ]],
		},
		{
			id = "local-add-expanded",
			label = "x = x + i (local)",
			code = [[
        local x = 0
        for i = 1, n do
          x = x + i
        end
        return x
      ]],
		},
		{
			id = "upvalue-add",
			label = "u += i (upvalue)",
			setup = [[ local u = 0 ]],
			reset = [[ u = 0 ]],
			requires = { "syntax.compound" },
			code = [[
        for i = 1, n do
          u += i
        end
        return u
      ]],
		},
		{
			id = "upvalue-add-expanded",
			label = "u = u + i (upvalue)",
			setup = [[ local u = 0 ]],
			reset = [[ u = 0 ]],
			code = [[
        for i = 1, n do
          u = u + i
        end
        return u
      ]],
		},
		{
			id = "field-add",
			label = "rec.v += i (field)",
			setup = [[ local rec = { v = 0 } ]],
			reset = [[ rec.v = 0 ]],
			requires = { "syntax.compound" },
			code = [[
        for i = 1, n do
          rec.v += i
        end
        return rec.v
      ]],
		},
		{
			id = "field-add-expanded",
			label = "rec.v = rec.v + i (field)",
			setup = [[ local rec = { v = 0 } ]],
			reset = [[ rec.v = 0 ]],
			code = [[
        for i = 1, n do
          rec.v = rec.v + i
        end
        return rec.v
      ]],
		},
		{
			id = "index-add",
			label = "cells[k] += i (index)",
			setup = [[ local cells = { 0, 0, 0, 0 } ]],
			reset = [[
        for k = 1, 4 do cells[k] = 0 end
      ]],
			requires = { "syntax.compound" },
			code = [[
        for i = 1, n do
          local k = i % 4 + 1
          cells[k] += i
        end
        return cells[1] + cells[2] + cells[3] + cells[4]
      ]],
		},
		{
			id = "index-add-expanded",
			label = "cells[k] = cells[k] + i (index)",
			setup = [[ local cells = { 0, 0, 0, 0 } ]],
			reset = [[
        for k = 1, 4 do cells[k] = 0 end
      ]],
			code = [[
        for i = 1, n do
          local k = i % 4 + 1
          cells[k] = cells[k] + i
        end
        return cells[1] + cells[2] + cells[3] + cells[4]
      ]],
		},
		{
			id = "field-effect",
			label = "get().v += i (base evaluated twice on lj)",
			conformance = true,
			known_divergence = "lj evaluates the compound target once to read and once to store, so a side-effecting base runs twice; LuaJIT and the extension spec evaluate it once",
			requires = { "syntax.compound" },
			code = [[
        local ctx = { count = 0 }
        local t = { v = 0 }
        local function get()
          ctx.count = ctx.count + 1
          return t
        end
        for i = 1, n do
          get().v += i
        end
        return ctx.count * 1000003 + (t.v % 1000003)
      ]],
		},
		{
			id = "field-effect-expanded",
			label = "local q = get(); q.v = q.v + i",
			conformance = true,
			code = [[
        local ctx = { count = 0 }
        local t = { v = 0 }
        local function get()
          ctx.count = ctx.count + 1
          return t
        end
        for i = 1, n do
          local q = get()
          q.v = q.v + i
        end
        return ctx.count * 1000003 + (t.v % 1000003)
      ]],
		},
		{
			id = "index-effect",
			label = "t[key()] += i (key evaluated twice on lj)",
			conformance = true,
			known_divergence = "lj evaluates the compound target once to read and once to store, so a side-effecting key runs twice; LuaJIT and the extension spec evaluate it once",
			requires = { "syntax.compound" },
			code = [[
        local ctx = { count = 0 }
        local t = { 0 }
        local function key()
          ctx.count = ctx.count + 1
          return 1
        end
        for i = 1, n do
          t[key()] += i
        end
        return ctx.count * 1000003 + (t[1] % 1000003)
      ]],
		},
		{
			id = "index-effect-expanded",
			label = "local k = key(); t[k] = t[k] + i",
			conformance = true,
			code = [[
        local ctx = { count = 0 }
        local t = { 0 }
        local function key()
          ctx.count = ctx.count + 1
          return 1
        end
        for i = 1, n do
          local k = key()
          t[k] = t[k] + i
        end
        return ctx.count * 1000003 + (t[1] % 1000003)
      ]],
		},
	},
}

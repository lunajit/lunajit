-- Safe navigation versus explicit nil tests.
--
-- `a?.b`, `a?.[k]` and `f?.(x)` suppress the whole chain when the prefix is
-- nil.  The expanded reference nests one nil test per link; the key is only
-- evaluated once the prefix is known non-nil.

return {
	id = "syntax/safenav",
	version = 1,
	group = "syntax",
	tags = { "syntax", "conformance" },
	title = "safe navigation vs nested nil tests",
	question = "Does a `?.` chain cost less than one nested `~= nil` test per link, without changing nil semantics?",
	use_case = "Walking optional API/config/JSON structures without a nil test per level.",
	source_tier = "lj_native",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 20000000,
	setup = [[
    local recs = {
      { v = { x = 3 } },
      { v = nil },
      {},
      { v = { x = 5 } },
    }
  ]],
	variants = {
		{
			id = "dot",
			label = "r?.v?.x",
			requires = { "syntax.safe_nav" },
			code = [[
        local s = 0
        for i = 1, n do
          local r = recs[i % 4 + 1]
          local v = r?.v?.x
          s = s + (v or 0)
        end
        return s
      ]],
		},
		{
			id = "dot-expanded",
			label = "nested nil tests, one per link",
			code = [[
        local s = 0
        for i = 1, n do
          local r = recs[i % 4 + 1]
          local v
          local a = r
          if a ~= nil then
            local b = a.v
            if b ~= nil then
              local c = b.x
              if c ~= nil then v = c end
            end
          end
          s = s + (v or 0)
        end
        return s
      ]],
		},
		{
			id = "index",
			label = "r?.[\"v\"]?.x",
			requires = { "syntax.safe_nav" },
			code = [[
        local s = 0
        for i = 1, n do
          local r = recs[i % 4 + 1]
          local v = r?.["v"]?.x
          s = s + (v or 0)
        end
        return s
      ]],
		},
		{
			id = "index-expanded",
			label = "nested nil tests around the index",
			code = [[
        local s = 0
        for i = 1, n do
          local r = recs[i % 4 + 1]
          local v
          local a = r
          if a ~= nil then
            local b = a["v"]
            if b ~= nil then
              local c = b.x
              if c ~= nil then v = c end
            end
          end
          s = s + (v or 0)
        end
        return s
      ]],
		},
		{
			id = "call",
			label = "f?.(i)",
			requires = { "syntax.safe_nav" },
			setup = [[
        local fs = {
          function(x) return x + 1 end,
          nil,
          function(x) return x * 2 end,
          nil,
        }
      ]],
			code = [[
        local s = 0
        for i = 1, n do
          local f = fs[i % 4 + 1]
          local v = f?.(i)
          s = s + (v or 0)
        end
        return s
      ]],
		},
		{
			id = "call-expanded",
			label = "if f ~= nil then v = f(i) end",
			setup = [[
        local fs = {
          function(x) return x + 1 end,
          nil,
          function(x) return x * 2 end,
          nil,
        }
      ]],
			code = [[
        local s = 0
        for i = 1, n do
          local f = fs[i % 4 + 1]
          local v
          if f ~= nil then v = f(i) end
          s = s + (v or 0)
        end
        return s
      ]],
		},
	},
}

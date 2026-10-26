-- Generic-for iteration versus an indexed numeric loop.
--
-- One outer iteration walks a fixed eight-element array, so `units_per_n` is
-- eight.  `ipairs`, `pairs` and `next` exercise the iterator call path; the
-- numeric variant is the loop the JIT wants.  The checksum is a sum, so
-- `pairs` order does not leak into it.

return {
	id = "jit/generic-for",
	version = 1,
	group = "jit",
	tags = { "jit", "core" },
	title = "ipairs/pairs/next vs numeric for",
	question = "What does the generic-for iterator protocol cost against indexing an array, in compiled and interpreted modes?",
	use_case = "JSON/table processing and configuration walks where `ipairs` is the natural loop.",
	source_tier = "portable51",
	unit = "iteration",
	units_per_n = 8,
	default_n = 100000,
	target_ms = 60,
	max_n = 10000000,
	setup = [[ local arr = { 1, 2, 3, 4, 5, 6, 7, 8 } ]],
	variants = {
		{
			id = "ipairs",
			label = "for _, v in ipairs(arr)",
			code = [[
        local s = 0
        for i = 1, n do
          for _, v in ipairs(arr) do
            s = s + v
          end
        end
        return s
      ]],
		},
		{
			id = "pairs",
			label = "for _, v in pairs(arr)",
			code = [[
        local s = 0
        for i = 1, n do
          for _, v in pairs(arr) do
            s = s + v
          end
        end
        return s
      ]],
		},
		{
			id = "next",
			label = "while next(arr, k)",
			code = [[
        local s = 0
        for i = 1, n do
          local k, v = next(arr)
          while k ~= nil do
            s = s + v
            k, v = next(arr, k)
          end
        end
        return s
      ]],
		},
		{
			id = "numeric",
			label = "for j = 1, 8 do arr[j]",
			code = [[
        local s = 0
        for i = 1, n do
          for j = 1, 8 do
            s = s + arr[j]
          end
        end
        return s
      ]],
		},
	},
}

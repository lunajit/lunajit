-- Stable field access versus shape changes.
--
-- `stable` keeps one shape for the whole loop.  `add-field` transitions once
-- from `{x}` to `{x,y}` inside the measured body.  `type-change` alternates a
-- field between number and string every iteration.  The last two stress shape
-- and type guards; results must still be deterministic.

return {
	id = "jit/table-shape",
	version = 1,
	group = "jit",
	tags = { "jit", "core" },
	title = "stable field access vs field add and type change",
	question = "What do a one-time field addition and a per-iteration field type change cost relative to a stable object shape?",
	use_case = "Config/entity objects that gain optional fields or reuse one slot for different types.",
	source_tier = "portable51",
	unit = "iteration",
	default_n = 100000,
	target_ms = 60,
	max_n = 30000000,
	variants = {
		{
			id = "stable",
			label = "obj.x = obj.x + 1",
			code = [[
        local obj = { x = 0 }
        local s = 0
        for i = 1, n do
          obj.x = obj.x + 1
          s = s + obj.x
        end
        return s
      ]],
		},
		{
			id = "add-field",
			label = "add obj.y on the first iteration",
			code = [[
        local obj = { x = 0 }
        local s = 0
        for i = 1, n do
          if i == 1 then obj.y = 0 end
          obj.y = obj.y + 1
          s = s + obj.y
        end
        return s
      ]],
		},
		{
			id = "type-change",
			label = "obj.v alternates number/string",
			code = [[
        local obj = { v = 0 }
        local s = 0
        for i = 1, n do
          if i % 2 == 0 then
            obj.v = i
            s = s + obj.v
          else
            obj.v = "x"
            s = s + #obj.v
          end
        end
        return s
      ]],
		},
	},
}

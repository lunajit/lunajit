-- Metatable lookup paths: no metatable, table-valued __index, function-valued
-- __index and a method reached through __index.
--
-- The objects are built once in setup and only read in the measured bodies.

return {
	id = "tables/metatable",
	version = 1,
	group = "tables",
	tags = { "core", "tables", "metatable" },
	title = "metatable __index paths",
	question = "What do a raw field read, a table __index hit, a function __index call and a method call cost?",
	use_case = "Objects, class systems and default-valued maps.",
	source_tier = "portable51",
	unit = "iteration",
	default_n = 200000,
	target_ms = 50,
	max_n = 50000000,
	setup = [[
		local shared = { x = 1, y = 2 }
		local proto = { value = 3 }
		function proto:get() return self.value end
		local tableIndex = { __index = shared }
		local functionIndex = {
			__index = function(_, k)
				if k == "x" then return 1 end
				return 2
			end,
		}
		local plain = { x = 1, y = 2 }
		local tableObj = setmetatable({}, tableIndex)
		local funcObj = setmetatable({}, functionIndex)
		local methodObj = setmetatable({}, { __index = proto })
	]],
	variants = {
		{
			id = "raw-index",
			label = "plain.x",
			code = [[
				local sum = 0
				for i = 1, n do
					sum = sum + plain.x
				end
				return sum % 1000000007
			]],
		},
		{
			id = "table-index",
			label = "obj.x via table __index",
			code = [[
				local sum = 0
				for i = 1, n do
					sum = sum + tableObj.x
				end
				return sum % 1000000007
			]],
		},
		{
			id = "function-index",
			label = "obj.x via function __index",
			code = [[
				local sum = 0
				for i = 1, n do
					sum = sum + funcObj.x
				end
				return sum % 1000000007
			]],
		},
		{
			id = "method-call",
			label = "obj:get() via __index",
			code = [[
				local sum = 0
				for i = 1, n do
					sum = sum + methodObj:get()
				end
				return sum % 1000000007
			]],
		},
	},
}

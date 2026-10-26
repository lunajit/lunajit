return {
	id = "calls/method",
	version = 1,
	group = "calls",
	tags = { "core", "interpreter", "jit" },
	title = "method call dispatch",
	question = "What does o:m() cost versus o.m(o), a cached method, and a method reached through a metatable?",
	use_case = "Object-oriented game entities and LuaJIT-style classes.",
	source_tier = "portable51",
	unit = "call",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 50,
	max_n = 50000000,
	setup = [[
		local obj = { v = 1 }
		function obj:get() return self.v end
		local mt = {}
		mt.__index = mt
		function mt:get() return self.v end
		local mobj = setmetatable({ v = 1 }, mt)
	]],
	variants = {
		{
			id = "colon",
			label = "o:get()",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + obj:get()
				end
				return s
			]],
		},
		{
			id = "dot",
			label = "o.get(o)",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + obj.get(obj)
				end
				return s
			]],
		},
		{
			id = "cached",
			label = "cached method in a local",
			code = [[
				local get = obj.get
				local o = obj
				local s = 0
				for i = 1, n do
					s = s + get(o)
				end
				return s
			]],
		},
		{
			id = "metatable",
			label = "method through __index",
			code = [[
				local s = 0
				for i = 1, n do
					s = s + mobj:get()
				end
				return s
			]],
		},
	},
}

return {
	id = "calls/polymorphic",
	version = 1,
	group = "calls",
	tags = { "core", "interpreter", "jit" },
	title = "monomorphic versus polymorphic call sites",
	question = "What does one call site targeting many functions cost compared with a single callee?",
	use_case = "Callback tables, visitor dispatch, plugin hooks.",
	source_tier = "portable51",
	unit = "call",
	units_per_n = 1,
	default_n = 200000,
	target_ms = 50,
	max_n = 30000000,
	variants = {
		{
			id = "monomorphic",
			label = "one direct callee",
			code = [[
				local function f(x) return x + 1 end
				local s = 0
				for i = 1, n do
					s = s + f(i)
				end
				return s % 1000000007
			]],
		},
		{
			id = "polymorphic-2",
			label = "two callees from a table",
			code = [[
				local function f1(x) return x + 1 end
				local function f2(x) return x + 1 end
				local fs = { f1, f2 }
				local s = 0
				for i = 1, n do
					s = s + fs[(i % 2) + 1](i)
				end
				return s % 1000000007
			]],
		},
		{
			id = "polymorphic-4",
			label = "four callees from a table",
			code = [[
				local function f1(x) return x + 1 end
				local function f2(x) return x + 1 end
				local function f3(x) return x + 1 end
				local function f4(x) return x + 1 end
				local fs = { f1, f2, f3, f4 }
				local s = 0
				for i = 1, n do
					s = s + fs[(i % 4) + 1](i)
				end
				return s % 1000000007
			]],
		},
		{
			id = "megamorphic-8",
			label = "eight callees from a table",
			code = [[
				local function f1(x) return x + 1 end
				local function f2(x) return x + 1 end
				local function f3(x) return x + 1 end
				local function f4(x) return x + 1 end
				local function f5(x) return x + 1 end
				local function f6(x) return x + 1 end
				local function f7(x) return x + 1 end
				local function f8(x) return x + 1 end
				local fs = { f1, f2, f3, f4, f5, f6, f7, f8 }
				local s = 0
				for i = 1, n do
					s = s + fs[(i % 8) + 1](i)
				end
				return s % 1000000007
			]],
		},
	},
}

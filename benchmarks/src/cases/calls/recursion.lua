return {
	id = "calls/recursion",
	version = 1,
	group = "calls",
	tags = { "core", "interpreter", "jit" },
	title = "recursive call shapes",
	question = "How do naive recursion, a tail-call accumulator, non-tail depth, and an iterative rewrite compare?",
	use_case = "Tree walks, parsers, recursive numeric helpers.",
	source_tier = "portable51",
	unit = "iteration",
	units_per_n = 1,
	default_n = 50000,
	target_ms = 50,
	max_n = 1000000,
	variants = {
		{
			id = "fib-naive",
			label = "fib(10) naive recursion",
			code = [[
				local function fib(k)
					if k < 2 then return k end
					return fib(k - 1) + fib(k - 2)
				end
				local s = 0
				for i = 1, n do
					s = s + fib(10)
				end
				return s
			]],
		},
		{
			id = "fib-tail",
			label = "fib(10) tail-call accumulator",
			code = [[
				local function fib(k, a, b)
					if k == 0 then return a end
					return fib(k - 1, b, a + b)
				end
				local s = 0
				for i = 1, n do
					s = s + fib(10, 0, 1)
				end
				return s
			]],
		},
		{
			id = "sum-nontail",
			label = "sum(16) non-tail recursion",
			code = [[
				local function sum(k)
					if k == 0 then return 0 end
					return k + sum(k - 1)
				end
				local s = 0
				for i = 1, n do
					s = s + sum(16)
				end
				return s
			]],
		},
		{
			id = "fib-iterative",
			label = "fib(10) iterative control",
			code = [[
				local function fib(k)
					local a, b = 0, 1
					for j = 1, k do
						a, b = b, a + b
					end
					return a
				end
				local s = 0
				for i = 1, n do
					s = s + fib(10)
				end
				return s
			]],
		},
	},
}

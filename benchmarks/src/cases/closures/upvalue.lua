-- Upvalue read and write cost through a closure boundary.
--
-- The counter variants keep their state inside the closure; the last variant
-- is the plain-local control, so the difference is the upvalue indirection
-- rather than the arithmetic.

return {
	id = "closures/upvalue",
	version = 1,
	group = "closures",
	tags = { "core", "closures" },
	title = "upvalue access",
	question = "What do reads and writes of a captured local cost compared with a plain local?",
	use_case = "Counters, accumulators and generators that keep state in an enclosing scope.",
	source_tier = "portable51",
	unit = "call",
	default_n = 200000,
	target_ms = 50,
	max_n = 50000000,
	setup = [[
		local function makeCounter()
			local n = 0
			return function()
				n = n + 1
				return n
			end
		end
		local function makePair()
			local x = 0
			return function() x = x + 1 end, function() return x end
		end
	]],
	variants = {
		{
			id = "counter-increment",
			label = "counter() read-modify-write",
			code = [[
				local c = makeCounter()
				local sum = 0
				for i = 1, n do
					sum = sum + c()
				end
				return sum % 1000000007
			]],
		},
		{
			id = "upvalue-read",
			label = "closure reading an upvalue",
			code = [[
				local base = 7
				local function get() return base end
				local sum = 0
				for i = 1, n do
					sum = sum + get()
				end
				return sum % 1000000007
			]],
		},
		{
			id = "upvalue-write",
			label = "closure writing an upvalue",
			code = [[
				local bump, get = makePair()
				for i = 1, n do
					bump()
				end
				return get() % 1000000007
			]],
		},
		{
			id = "shared-pair",
			label = "two closures over one cell",
			code = [[
				local inc, get = makePair()
				local sum = 0
				for i = 1, n do
					inc()
					sum = sum + get()
				end
				return sum % 1000000007
			]],
		},
		{
			id = "plain-local",
			label = "plain local increment",
			code = [[
				local x = 0
				local sum = 0
				for i = 1, n do
					x = x + 1
					sum = sum + x
				end
				return sum % 1000000007
			]],
		},
	},
}

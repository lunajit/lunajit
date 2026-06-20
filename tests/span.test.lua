local test = require("lde-test")
local span = require("lj.compiler.span")

test.it("single line, start of line", function()
	local s = span.new(1, 3)
	local result = span.resolve(s, "abc")
	test.deepEqual(result.start, { line = 1, col = 1 })
	test.deepEqual(result.finish, { line = 1, col = 3 })
end)

test.it("single line, mid-line", function()
	local s = span.new(2, 4)
	local result = span.resolve(s, "abcdef")
	test.deepEqual(result.start, { line = 1, col = 2 })
	test.deepEqual(result.finish, { line = 1, col = 4 })
end)

test.it("multiline — first token on line 1", function()
	local src = "hello\nworld"
	local s = span.new(1, 5) -- "hello"
	local result = span.resolve(s, src)
	test.deepEqual(result.start, { line = 1, col = 1 })
	test.deepEqual(result.finish, { line = 1, col = 5 })
end)

test.it("multiline — token on line 2", function()
	local src = "hello\nworld"
	local s = span.new(7, 11) -- "world"
	local result = span.resolve(s, src)
	test.deepEqual(result.start, { line = 2, col = 1 })
	test.deepEqual(result.finish, { line = 2, col = 5 })
end)

test.it("multiline — first char of second line", function()
	local src = "abc\ndef"
	local s = span.new(5, 5) -- the 'd'
	local result = span.resolve(s, src)
	test.deepEqual(result.start, { line = 2, col = 1 })
	test.deepEqual(result.finish, { line = 2, col = 1 })
end)

test.it("multiline — last char before newline", function()
	local src = "abc\ndef"
	local s = span.new(3, 3) -- the 'c'
	local result = span.resolve(s, src)
	test.deepEqual(result.start, { line = 1, col = 3 })
	test.deepEqual(result.finish, { line = 1, col = 3 })
end)

test.it("span crossing newline boundary", function()
	local src = "abc\ndef"
	local s = span.new(3, 5) -- 'c' through 'd'
	local result = span.resolve(s, src)
	test.deepEqual(result.start, { line = 1, col = 3 })
	test.deepEqual(result.finish, { line = 2, col = 1 })
end)

test.it("three lines", function()
	local src = "a\nbc\ndef"
	local s = span.new(3, 4) -- "bc" (bytes 3-4)
	local result = span.resolve(s, src)
	test.deepEqual(result.start, { line = 2, col = 1 })
	test.deepEqual(result.finish, { line = 2, col = 2 })
end)

test.it("empty lines", function()
	local src = "a\n\nb"
	-- bytes: a=1 \n=2 \n=3 b=4
	-- line starts: 1, 3, 4
	-- byte 3 is the empty line's newline, resolves to line 2 col 1
	local s = span.new(3, 3)
	local result = span.resolve(s, src)
	test.deepEqual(result.start, { line = 2, col = 1 })
	test.deepEqual(result.finish, { line = 2, col = 1 })
end)

test.it("consecutive newlines — token on third line", function()
	local src = "a\n\n\nb"
	-- a=1, \n=2, \n=3, \n=4, b=5
	-- Line 1: "a" (offset 1)
	-- Line 2: "" (offset 3)
	-- Line 3: "" (offset 4)
	-- Line 4: "b" (offset 5)
	local s = span.new(5, 5) -- "b"
	local result = span.resolve(s, src)
	test.deepEqual(result.start, { line = 4, col = 1 })
	test.deepEqual(result.finish, { line = 4, col = 1 })
end)

local test = require("lde-test")
local span = require("lj.compiler.span")

test.it("single line, start of line", function()
	local result = span.resolve(1, 3, "abc")
	test.deepEqual(result.start, { line = 1, col = 1 })
	test.deepEqual(result.finish, { line = 1, col = 3 })
end)

test.it("single line, mid-line", function()
	local result = span.resolve(2, 4, "abcdef")
	test.deepEqual(result.start, { line = 1, col = 2 })
	test.deepEqual(result.finish, { line = 1, col = 4 })
end)

test.it("multiline — first token on line 1", function()
	local src = "hello\nworld"
	local result = span.resolve(1, 5, src) -- "hello"
	test.deepEqual(result.start, { line = 1, col = 1 })
	test.deepEqual(result.finish, { line = 1, col = 5 })
end)

test.it("multiline — token on line 2", function()
	local src = "hello\nworld"
	local result = span.resolve(7, 11, src) -- "world"
	test.deepEqual(result.start, { line = 2, col = 1 })
	test.deepEqual(result.finish, { line = 2, col = 5 })
end)

test.it("multiline — first char of second line", function()
	local src = "abc\ndef"
	local result = span.resolve(5, 5, src) -- the 'd'
	test.deepEqual(result.start, { line = 2, col = 1 })
	test.deepEqual(result.finish, { line = 2, col = 1 })
end)

test.it("multiline — last char before newline", function()
	local src = "abc\ndef"
	local result = span.resolve(3, 3, src) -- the 'c'
	test.deepEqual(result.start, { line = 1, col = 3 })
	test.deepEqual(result.finish, { line = 1, col = 3 })
end)

test.it("span crossing newline boundary", function()
	local src = "abc\ndef"
	local result = span.resolve(3, 5, src) -- 'c' through 'd'
	test.deepEqual(result.start, { line = 1, col = 3 })
	test.deepEqual(result.finish, { line = 2, col = 1 })
end)

test.it("three lines", function()
	local src = "a\nbc\ndef"
	local result = span.resolve(3, 4, src) -- "bc" (bytes 3-4)
	test.deepEqual(result.start, { line = 2, col = 1 })
	test.deepEqual(result.finish, { line = 2, col = 2 })
end)

test.it("empty lines", function()
	local src = "a\n\nb"
	local result = span.resolve(3, 3, src)
	test.deepEqual(result.start, { line = 2, col = 1 })
	test.deepEqual(result.finish, { line = 2, col = 1 })
end)

test.it("consecutive newlines — token on third line", function()
	local src = "a\n\n\nb"
	local result = span.resolve(5, 5, src) -- "b" at line 4
	test.deepEqual(result.start, { line = 4, col = 1 })
	test.deepEqual(result.finish, { line = 4, col = 1 })
end)

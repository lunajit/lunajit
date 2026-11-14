-- io correctness: whole-stream reads over a pipe must survive short fread
-- results (a pipe delivers whatever is available, not a full buffer), and
-- read("n") must push its terminating byte back on non-seekable input so a
-- following read sees it.
--- Creates a directory tree on the harness host.  cmd.exe has no `mkdir -p`
--- and its builtin rejects the flag, so a Windows host needs the plain form
--- (which does create intermediate directories).
local function mkdirp(dir)
	dir = dir:gsub("[/\\]+$", "")
	if package.config:sub(1, 1) == "\\" then
		os.execute("mkdir " .. dir:gsub("/", "\\") .. " 2>nul")
	else
		os.execute("mkdir -p " .. dir)
	end
end


local test    = require("lde-test")
local vm      = require("tests.support.vm")
local process = require("process")

local PIPE_PATH = "target/modules/io_bugs_pipe.lua"

--- Runs `src` as a script with `input` on its stdin, which is a pipe.
---@param src string
---@param input string
---@return string
local function withPipe(src, input)
	mkdirp("target/modules")
	local file = assert(io.open(PIPE_PATH, "w"))
	file:write(src)
	file:close()
	local code, stdout, stderr = process.exec(vm.binary, { PIPE_PATH }, { stdin = input, env = vm.env() })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

-- ============================================================================
-- readAll over a pipe
-- ============================================================================

test.it("readAll over a pipe returns every byte past the read buffer", function()
	test.equal(withPipe([[
		local data = io.stdin:read('a')
		print(#data, data == string.rep('ab', 5000), data:sub(1, 2), data:sub(-2))
	]], string.rep("ab", 5000)), "10000\ttrue\tab\tab")
end)

test.it("readAll over a pipe returns a length that is not a buffer multiple", function()
	-- Three full 4096-byte reads followed by a seven-byte short read.
	test.equal(withPipe([[
		local data = io.stdin:read('*a')
		local want = string.rep('0123456789abcdef', 768) .. 'tail!!!'
		print(#data, data == want)
	]], string.rep("0123456789abcdef", 768) .. "tail!!!"), "12295\ttrue")
end)

test.it("readAll over a pipe crosses the buffer growth boundary", function()
	-- Exactly one buffer then one byte: the second chunk reallocs the output.
	test.equal(withPipe([[
		local data = io.stdin:read('a')
		print(#data, data == string.rep('x', 4096) .. 'y', data:sub(-1))
	]], string.rep("x", 4096) .. "y"), "4097\ttrue\ty")
end)

test.it("readAll over a pipe preserves NUL and control bytes", function()
	test.equal(withPipe([[
		local data = io.stdin:read('a')
		local want = string.rep('\0\1\2\127', 3000)
		print(#data, data == want)
	]], string.rep("\0\1\2\127", 3000)), "12000\ttrue")
end)

test.it("readAll at the end of a pipe returns the empty string", function()
	test.equal(withPipe([[
		local f = io.stdin
		local first = f:read('a')
		local second = f:read('a')
		print(#first, second == '')
	]], string.rep("x", 4096)), "4096\ttrue")
end)

-- ============================================================================
-- read("n") over a pipe
-- ============================================================================

test.it("read('n') keeps the terminating byte for the next read on a pipe", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('n'), '[' .. f:read('a') .. ']')
	]], "42 rest"), "42\t[ rest]")
end)

test.it("read('n') leaves a newline for read('l') on a pipe", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('n'), '[' .. f:read('l') .. ']', f:read('l'))
	]], "42\nnext\n"), "42\t[]\tnext")
end)

test.it("repeated read('n') advances through the numerals on a pipe", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('n'), f:read('n'), f:read('n'), tostring(f:read('n')))
	]], "7 8 9"), "7\t8\t9\tnil")
end)

test.it("read('n') pushes a non-numeral byte back for a later format", function()
	test.equal(withPipe([[
		local f = io.stdin
		local a, b, c = f:read('n', 'n', 'l')
		print(a, tostring(b), '[' .. c .. ']')
	]], "42,99"), "42\tnil\t[,99]")
end)

test.it("read('n') returns nil but keeps a non-numeral first byte on a pipe", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(tostring(f:read('n')), '[' .. f:read('a') .. ']')
	]], "z42"), "nil\t[z42]")
end)

test.it("read('n') accepts the same numerals on a pipe as on a file", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('n'), f:read('*n'), f:read('n'), f:read('n'), f:read('n'))
	]], "  -42 3.5 1e3 0x10 6.02E2"), "-42\t3.5\t1000\t16\t602")
end)

test.it("read('n') leaves the terminator for a byte-count read", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('n'), f:read(1), f:read('a'))
	]], "42;rest"), "42\t;\trest")
end)

test.it("read('n') at the end of a pipe returns the numeral then nil", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('n'), tostring(f:read('n')))
	]], "42"), "42\tnil")
end)

test.it("read('n') pushes back trailing whitespace at end of input", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('n'), tostring(f:read('n')), '[' .. f:read('a') .. ']')
	]], "42 "), "42\tnil\t[]")
end)

test.it("read('n') handles a numeral longer than the read buffer", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(tostring(f:read('n')), '[' .. f:read('a') .. ']')
	]], string.rep("1", 5000) .. " x"), "inf\t[ x]")
end)

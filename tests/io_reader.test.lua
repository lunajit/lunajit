-- io reader: file:read("l"/"L"), read("*a"), and read("n"), on regular
-- files, pipes and across the shared read buffer's boundaries.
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
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string
local function out(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

local TMP = "target/modules/io_reader.txt"

--- Runs `src` with a fresh scratch file path available as TMP.
---@param src string
---@return string
local function withFile(src)
	mkdirp("target/modules")
	return out(("local TMP = '%s' "):format(TMP) .. src)
end

--- Runs the script file `src` with `input` on its stdin, which is a pipe.
---@param src string
---@param input string
---@return string
local function withPipe(src, input)
	mkdirp("target/modules")
	local path = "target/modules/io_reader_pipe.lua"
	local file = assert(io.open(path, "w"))
	file:write(src)
	file:close()
	local code, stdout, stderr = process.exec(VM, { path }, { stdin = input })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

-- ============================================================================
-- Lines from a file
-- ============================================================================

test.it("readLine returns file lines in order and nil at the end", function()
	test.equal(withFile([[
		io.writefile(TMP, 'one\ntwo\n')
		local f = io.open(TMP)
		print(f:read('l'), f:read('l'), f:read('l'))
	]]), "one\ttwo\tnil")
end)

test.it("readLine returns the final line even without a newline", function()
	test.equal(withFile([[
		io.writefile(TMP, 'one\ntwo')
		local f = io.open(TMP)
		print(f:read('l'), f:read('l'), f:read('l'))
	]]), "one\ttwo\tnil")
end)

test.it("readLine keeps or drops the newline for L and l", function()
	test.equal(withFile([[
		io.writefile(TMP, 'one\ntwo\n')
		local f = io.open(TMP)
		print(f:read('*l') == 'one', f:read('*L') == 'two\n')
	]]), "true\ttrue")
end)

test.it("readLine on an empty file returns nil and readAll an empty string", function()
	test.equal(withFile([[
		io.writefile(TMP, '')
		local f = io.open(TMP)
		print(f:read('l'), f:read('a') == '')
	]]), "nil\ttrue")
end)

test.it("readLine handles a line longer than the read buffer", function()
	test.equal(withFile([[
		local long = string.rep('x', 10000)
		io.writefile(TMP, long .. '\ntail\n')
		local f = io.open(TMP)
		local line = f:read('l')
		print(#line, line == long, f:read('l'), f:read('l'))
	]]), "10000\ttrue\ttail\tnil")
end)

test.it("readLine handles a long final line without a newline", function()
	test.equal(withFile([[
		local long = string.rep('y', 9999)
		io.writefile(TMP, long)
		local f = io.open(TMP)
		local line = f:read('l')
		print(#line, line == long, f:read('l'))
	]]), "9999\ttrue\tnil")
end)

-- ============================================================================
-- Numerals from a file
-- ============================================================================

test.it("readNumber parses negative, decimal, exponent and hex numerals", function()
	test.equal(withFile([[
		io.writefile(TMP, '  -42 3.5 1e3 0x10 6.02E2')
		local f = io.open(TMP)
		print(f:read('n'), f:read('*n'), f:read('n'), f:read('n'), f:read('n'))
	]]), "-42\t3.5\t1000\t16\t602")
end)

test.it("readNumber leaves the byte after the numeral for the next read", function()
	test.equal(withFile([[
		io.writefile(TMP, '42 rest')
		local f = io.open(TMP)
		print(f:read('n'), '[' .. f:read('a') .. ']')
	]]), "42\t[ rest]")
end)

test.it("readNumber leaves the newline after the numeral", function()
	test.equal(withFile([[
		io.writefile(TMP, '42\nnext\n')
		local f = io.open(TMP)
		print(f:read('n'), '[' .. f:read('l') .. ']', f:read('l'))
	]]), "42\t[]\tnext")
end)

test.it("readNumber returns nil but keeps a non-numeral first byte", function()
	test.equal(withFile([[
		io.writefile(TMP, 'z42')
		local f = io.open(TMP)
		print(f:read('n'), f:read('a'))
	]]), "nil\tz42")
end)

-- ============================================================================
-- Pipes (non-seekable input)
-- ============================================================================

test.it("readLine reads lines from a pipe", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('l'), f:read('l'), f:read('l'))
	]], "alpha\nbeta\n"), "alpha\tbeta\tnil")
end)

test.it("readNumber on a pipe keeps the byte after the numeral", function()
	-- The old reader pushed back with fseek(-1), which fails on a pipe, so the
	-- space after 42 was lost.
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('n'), '[' .. f:read('a') .. ']')
	]], "42 rest"), "42\t[ rest]")
end)

test.it("readNumber on a pipe leaves the newline for readLine", function()
	test.equal(withPipe([[
		local f = io.stdin
		print(f:read('n'), '[' .. f:read('l') .. ']', f:read('l'))
	]], "42\nnext\n"), "42\t[]\tnext")
end)

test.it("readAll from a pipe larger than the read buffer", function()
	test.equal(withPipe([[
		local data = io.stdin:read('a')
		print(#data, string.sub(data, 1, 2), string.sub(data, -2))
	]], string.rep("ab", 5000)), "10000\tab\tab")
end)

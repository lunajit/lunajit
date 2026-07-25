---@module "lj.init"

local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

--- Path to the C interpreter.
local VM = os.getenv("LJ_VM") or "vm/target/lj"

local function usage()
	io.stderr:write([[
usage: lde run -- <command> <file>

commands:
  run <file>       Compile <file> and execute it on the lj VM
  compile <file>   Compile <file> to bytecode (.ljbc)
  dis <file>       Disassemble <file>

]])
	os.exit(1)
end

---@param path string
---@return lj.Proto
local function protoOf(path)
	local f, err = io.open(path, "r")
	if not f then
		io.stderr:write("lj: " .. tostring(err) .. "\n")
		os.exit(1)
	end
	local src = f:read("*a")
	f:close()

	local ok, proto = pcall(function() return compile(parse(lex(src, path), path)) end)
	if not ok then
		io.stderr:write("lj: " .. path .. ": " .. tostring(proto) .. "\n")
		os.exit(1)
	end
	if not proto then
		io.stderr:write("lj: " .. path .. ": empty chunk\n")
		os.exit(1)
	end
	return proto
end

---@param path string
local function runFile(path)
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = protoOf(path):bytecode() })
	io.write(stdout or "")
	io.stderr:write(stderr or "")
	os.exit(code or 1)
end

---@param path string
local function compileFile(path)
	local out = path:gsub("%.lua$", "") .. ".ljbc"
	local f, err = io.open(out, "wb")
	if not f then
		io.stderr:write("lj: " .. out .. ": " .. tostring(err) .. "\n")
		os.exit(1)
	end
	f:write(protoOf(path):bytecode())
	f:close()
	print("wrote " .. out)
end

local args = { ... }

if #args == 0 then
	usage()
elseif args[1] == "compile" then
	if #args < 2 then usage() end
	compileFile(args[2])
elseif args[1] == "dis" then
	if #args < 2 then usage() end
	print(protoOf(args[2]):disasm(args[2]))
elseif args[1] == "run" then
	if #args < 2 then usage() end
	runFile(args[2])
else
	runFile(args[1])
end

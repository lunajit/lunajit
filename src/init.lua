---@module "lj.init"

local lj = require("lj.api")

---@param L lj.State
local function setup(L)
	L:globals().print = print
	L:globals().type = type
	L:globals().tostring = tostring
	L:globals().tonumber = tonumber
	L:globals().pairs = pairs
	L:globals().ipairs = ipairs
	L:globals().next = next
	L:globals().math = math
	L:globals().string = string
	L:globals().table = table
	L:globals().error = error
	L:globals().pcall = pcall
	L:globals().xpcall = xpcall
	L:globals().select = select
	L:globals().unpack = unpack
	L:globals().setmetatable = setmetatable
	L:globals().getmetatable = getmetatable
	L:globals().rawget = rawget
	L:globals().rawset = rawset
	L:globals().rawequal = rawequal
	L:globals().rawlen = rawlen
end

local function usage()
	io.stderr:write([[
usage: lde run -- <command> <file>

commands:
  run <file>       Execute a .lua file through the lj VM
  compile <file>   Compile a .lua file to bytecode (.lj)

]])
	os.exit(1)
end

---@param L lj.State
---@param path string
local function runFile(L, path)
	local chunk, err = L:loadfile(path)
	if not chunk then
		io.stderr:write("lj: " .. path .. ": " .. err .. "\n")
		os.exit(1)
	end
	local ok, result = pcall(chunk.exec, chunk)
	if not ok then
		io.stderr:write("lj: " .. path .. ": " .. tostring(result) .. "\n")
		os.exit(1)
	end
	if result ~= nil then
		print(result)
	end
end

---@param L lj.State
---@param path string
local function compileFile(L, path)
	local chunk, err = L:loadfile(path)
	if not chunk then
		io.stderr:write("lj: " .. path .. ": " .. err .. "\n")
		os.exit(1)
	end
	local proto = chunk:proto()
	local out = path:gsub("%.lua$", "") .. ".lj"
	local f, ferr = io.open(out, "w")
	if not f then
		io.stderr:write("lj: " .. out .. ": " .. ferr .. "\n")
		os.exit(1)
	end
	f:write(proto:dump())
	f:close()
	print("wrote " .. out)
end

local args = { ... }
local L = lj.new()
setup(L)

if #args == 0 then
	usage()
elseif args[1] == "run" then
	if #args < 2 then usage() end
	runFile(L, args[2])
elseif args[1] == "compile" then
	if #args < 2 then usage() end
	compileFile(L, args[2])
else
	-- Treat first arg as a file to run (shorthand)
	runFile(L, args[1])
end

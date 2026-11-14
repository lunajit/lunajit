-- The lj compiler entry point: source text to a Proto, which serializes to an
-- ljb4 image through proto:bytecode() and lists through proto:disasm().
--
--   local compile = require("lj.compiler")
--   local proto = compile(src, name)      -- throws on a syntax error
--   local image = proto:bytecode()        -- debug runs kept
--   local stripped = proto:bytecode({ debug = false })
---
---@module "lj.compiler"

local lexer = require("lj.compiler.lexer")
local parser = require("lj.compiler.parser")
local Func = require("lj.compiler.func")
local stmt = require("lj.compiler.stmt")
local emit = require("lj.compiler.emit")

require("lj.compiler.serialize").attach(emit)
require("lj.compiler.disasm").attach(emit)

local compileChunk

--- Compiles a block node into a Proto.  `parent` is the enclosing FuncState
--- for a nested function (upvalue resolution) or nil for the root chunk.
---@param node Node
---@param params? string[]
---@param isvararg? boolean
---@param varargName? string
---@param parent? lj.Func
---@param src string
---@return lj.Proto
compileChunk = function(node, params, isvararg, varargName, parent, src)
	local f = Func.new(params, isvararg, varargName, parent, src)
	f.compileFn = compileChunk
	stmt.compileBlock(f, node)
	-- Falling off the end returns no values.  The body's own returns are
	-- terminators; this one is also the landing spot of dangling forward jumps.
	f.p:emit("RET0", 0, 0, 0)
	f.p.uvdesc = f.uvdesc
	f.p.framesize = f.maxreg
	return f.p
end

--- Compiles `src` into a Proto.  A syntax error is raised as a Lua error whose
--- message names the position; the caller's pcall turns it into a diagnostic.
---@param src string
---@param name? string  chunk name, for diagnostics only
---@return lj.Proto
local function compile(src, name)
	local block = parser(lexer(src, name or "=(load)"), src)
	-- The top-level chunk is vararg: it receives the script's arguments.
	return compileChunk(block, nil, true, nil, nil, src)
end

return compile

---@class lj.Value
---@field _value any
local Value    = {}

---@class lj.Table : lj.Value
local Table    = {}

---@class lj.Function : lj.Value
local Function = {}

--- ============================================================================
--- Value
--- ============================================================================

Value.__index  = Value
Value.__name   = "lj.Value"

---@private
---@param v any
---@return lj.Value | lj.Table | lj.Function
function Value.wrap(v)
	if v == nil then
		return nil
	end
	if type(v) == "table" then
		if v._isValue then return v end
		if v._isTable then return v end
		-- Tables get the full Table proxy so you can chain field access.
		return Table.wrap(v)
	end
	if type(v) == "function" then
		return Function.wrap(v)
	end
	return setmetatable({ _value = v, _isValue = true }, Value)
end

---@private
function Value.unwrap(v)
	if type(v) ~= "table" then return v end
	if v._isFunction then return v._value end
	if v._isTable then return v._table end
	if v._isValue then return v._value end
	return v
end

---Returns the Lua type name.
---@return string
function Value:type()
	if self._isTable then return "table" end
	if self._isFunction then return "function" end
	local v = self._value
	if v == nil then return "nil" end
	return type(v)
end

---@return boolean
function Value:isnil()
	return self._value == nil
end

---@return boolean
function Value:toboolean()
	return not not self._value
end

---@return number?
function Value:tonumber()
	local v = self:_unwrap()
	if type(v) == "number" then return v end
	return tonumber(v)
end

---@return string?
function Value:tostring()
	local v = self:_unwrap()
	if type(v) == "string" then return v end
	if v == nil then return nil end
	return tostring(v)
end

---@return table? the raw Lua table, or nil
function Value:totable()
	local v = self:_unwrap()
	if type(v) == "table" then return v end
	return nil
end

---@return function? the raw Lua function, or nil
function Value:tofunction()
	local v = self:_unwrap()
	if type(v) == "function" then return v end
	return nil
end

---@return integer?
function Value:tointeger()
	local v = self:_unwrap()
	if type(v) == "number" then
		return math.floor(v)
	end
	local n = tonumber(v)
	if n then return math.floor(n) end
	return nil
end

---@return boolean
function Value:equals(other)
	local a = self:_unwrap()
	local b = Value.unwrap(other)
	return a == b
end

function Value:__tostring()
	local v = self:_unwrap()
	if v == nil then return "nil" end
	return tostring(v)
end

---@private
function Value:_unwrap()
	if self._isFunction then return self._value end
	if self._isTable then return self._table end
	return self._value
end

--- ============================================================================
--- Function — wraps a Lua function with call / pcall methods.
--- ============================================================================

---@class lj.Function : lj.Value
Function.__name = "lj.Function"

Function.__index = function(self, k)
	-- Own methods
	local method = rawget(Function, k)
	if method ~= nil then return method end
	-- Fall back to Value methods
	return Value[k]
end

---@private
---@param fn function
---@return lj.Function
function Function.wrap(fn)
	return setmetatable({ _value = fn, _isValue = true, _isFunction = true }, Function)
end

---Call the wrapped function.  Vararg-friendly — passes all arguments through.
---
---```lua
---L:globals().print:call("hello", "world")
---```
---
---@param ... any
---@return ...
function Function:call(...)
	return self._value(...)
end

---Protected call.  Returns `true, result` on success, `false, errorMessage` on error.
---
---```lua
---local ok, result = L:globals().tonumber:pcall("not a number")
---```
---
---@param ... any
---@return boolean ok
---@return any ...
function Function:pcall(...)
	return pcall(self._value, ...)
end

function Function:__tostring()
	return "lj.Function: " .. tostring(self._value)
end

--- ============================================================================
--- Table — proxy over a raw Lua table.  Inherits all lj.Value methods.
--- ============================================================================

Table.__name = "lj.Table"

---Table's __index chains: own methods → table field access → Value methods.
---
---Note: nil-valued keys in the underlying table are indistinguishable from
---absent keys (just like regular Lua table access), so they fall through to
---Value methods.  Method names (pairs, raw, len, type, tonumber, etc.) will
---shadow same-named table keys.
Table.__index = function(self, k)
	-- 1) Instance methods defined directly on Table.
	local method = rawget(Table, k)
	if method ~= nil then return method end

	-- 2) Look up in the underlying raw table.
	local raw = self._table
	if k ~= nil then
		local v = raw[k]
		if v ~= nil then
			return Value.wrap(v)
		end
	end

	-- 3) Fall back to Value methods (type, tonumber, etc.).
	return Value[k]
end

---@private
---@param raw table
---@return lj.Table
function Table.wrap(raw)
	return setmetatable({ _table = raw, _value = raw, _isTable = true, _isValue = true }, Table)
end

function Table:__newindex(k, v)
	self._table[k] = Value.unwrap(v)
end

---Iterate over key-value pairs, yielding (key, lj.Value).
---@return fun(): any, lj.Value
function Table:pairs()
	local raw = self._table
	local function iter(t, k)
		local nk, nv = next(t, k)
		if nk == nil then return nil end
		return nk, Value.wrap(nv)
	end
	return iter, raw, nil
end

---Length of the underlying table.
---@return integer
function Table:len()
	return #self._table
end

---@return string
function Table:__tostring()
	return "lj.Table: " .. tostring(self._table)
end

---Return the raw Lua table.
---@return table
function Table:raw()
	return self._table
end

--- ============================================================================
--- Chunk — compiled Lua source code.
--- ============================================================================

---@class lj.Chunk
---@field private _proto lj.Proto
---@field private _vm lj.VM
local Chunk = {}
Chunk.__index = Chunk
Chunk.__name = "lj.Chunk"

---@private
function Chunk._new(proto, vm)
	return setmetatable({ _proto = proto, _vm = vm }, Chunk)
end

---Execute the chunk as a statement block.
---
---```lua
---local fn = L:load("x = x + 1")
---fn:exec()
---```
---
---@return any
function Chunk:exec()
	return self._vm:run(self._proto)
end

---Evaluate the chunk and return its result.  This behaves identically to
---:exec() when the chunk contains `return <expr>`.
---
---```lua
---local fn = L:load("return x + 1")
---print(fn:eval())  --> 43
---```
---
---@return any
function Chunk:eval()
	return self._vm:run(self._proto)
end

---Access the raw VM bytecode proto.
---@return lj.Proto
function Chunk:proto()
	return self._proto
end

--- ============================================================================
--- State — a Lua VM instance.
--- ============================================================================

local VM      = require("lj.interpreter.vm")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")

---@class lj.State
local State   = {}
State.__index = State
State.__name  = "lj.State"

---Create a new Lua VM state.
---
---Usage:
---```lua
---local lj = require("lj.api")
---local L = lj.new()
---L:globals().print = print
---L:globals().x = 42
---L:dostring("print(x)")
---```
---
---@param globals? table<string, any>  pre-seed the global environment
---@return lj.State
local function new(globals)
	local vm = VM.new(globals or {})
	return setmetatable({
		_vm = vm,
		_globals = nil, -- cached Table wrapper
	}, State)
end

---Access the global environment table.
---
---```lua
---local g = L:globals()
---g.x = 42
---local v = g.x  -- lj.Value wrapping 42
---print(v:type())  --> "number"
---```
---
---@return lj.Table
function State:globals()
	if not self._globals then
		self._globals = Table.wrap(self._vm.env)
	end
	return self._globals
end

---Compile and execute a string of Lua source code.
---@param src string
---@return any
function State:dostring(src)
	return self._vm:doString(src)
end

---Compile a string into a callable chunk.
---
---```lua
---local fn = L:load("return x + 1")
---print(fn:eval())  --> 43
---```
---
---@param src string
---@param name? string  source name for error messages
---@return lj.Chunk
function State:load(src, name)
	local proto = compile(parse(lex(src), name or src))
	if not proto then
		error("compilation returned nil for: " .. (name or src))
	end
	return Chunk._new(proto, self._vm)
end

---Load and compile a Lua source file.
---
---```lua
---local fn = L:loadfile("script.lua")
---fn:exec()
---```
---
---@param path string
---@return lj.Chunk?
---@return string? error
function State:loadfile(path)
	local f, err = io.open(path, "r")
	if not f then
		return nil, err
	end
	local src = f:read("*a")
	f:close()
	return self:load(src, path)
end

---Execute a compiled chunk or raw function with arguments.
---
---Chunks run in the state's global environment.  Raw functions are called
---directly (not inside the VM), which means they cannot access VM locals,
---upvalues, or the VM environment table — only the arguments they receive.
---
---```lua
---local fn = L:load("return a + b")
---L:call(fn)               -- both a and b are nil → error
---
---L:globals().a = 10
---L:globals().b = 20
---L:call(fn)               -- returns 30
---```
---
---@param chunkOrFn lj.Chunk | lj.Proto | function
---@param ... any           arguments (for functions only; chunks read from globals)
---@return any
function State:call(chunkOrFn, ...)
	if type(chunkOrFn) == "function" then
		return chunkOrFn(...)
	end
	-- Accept lj.Chunk or raw Proto
	local proto = chunkOrFn
	if type(chunkOrFn) == "table" and chunkOrFn._proto then
		proto = chunkOrFn._proto
	end
	return self._vm:run(proto)
end

---Access the raw VM instance (for advanced use).
---@return lj.VM
function State:vm()
	return self._vm
end

--- ============================================================================
--- Module
--- ============================================================================

---@class lj.api
local api = {
	new      = new,
	Value    = Value,
	Function = Function,
	Table    = Table,
	Chunk    = Chunk,
	State    = State,
}

return api

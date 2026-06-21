---@class lj.Value
---@field _value any
local Value    = {}

---@class lj.Table : lj.Value
---@field _table table
local Table    = {}

---@class lj.Function : lj.Value
local Function = {}

Value.__index  = Value

---@private
function Value.wrap(v)
	if v == nil then return nil end
	if type(v) == "table" then
		if v._isValue then return v end
		if v._isTable then return v end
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

---@return string
function Value:type()
	if self._isTable then return "table" end
	if self._isFunction then return "function" end
	local v = self._value
	if v == nil then return "nil" end
	return type(v)
end

---@return boolean
function Value:isnil() return self._value == nil end

---@return boolean
function Value:toboolean() return not not self._value end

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

---@return table?
function Value:totable()
	local v = self:_unwrap()
	return type(v) == "table" and v or nil
end

---@return function?
function Value:tofunction()
	local v = self:_unwrap()
	return type(v) == "function" and v or nil
end

---@return integer?
function Value:tointeger()
	local v = self:_unwrap()
	if type(v) == "number" then return math.floor(v) end
	local n = tonumber(v)
	return n and math.floor(n) or nil
end

---@param other any
---@return boolean
function Value:equals(other)
	return self:_unwrap() == Value.unwrap(other)
end

function Value:__tostring()
	local v = self:_unwrap()
	return v == nil and "nil" or tostring(v)
end

---@private
function Value:_unwrap()
	if self._isFunction then return self._value end
	if self._isTable then return self._table end
	return self._value
end

-- ============================================================================
-- Function
-- ============================================================================

Function.__index = function(self, k)
	return rawget(Function, k) or Value[k]
end

---@private
function Function.wrap(fn)
	return setmetatable({ _value = fn, _isValue = true, _isFunction = true }, Function)
end

---@param ... any
---@return ...
function Function:call(...)
	return self._value(...)
end

---@param ... any
---@return boolean ok
---@return any ...
function Function:pcall(...)
	return pcall(self._value, ...)
end

function Function:__tostring()
	return "lj.Function: " .. tostring(self._value)
end

-- ============================================================================
-- Table
-- ============================================================================

-- __index chain: own methods → raw table field → Value methods.
-- Method names shadow same-named table keys.  Nil-valued keys fall through
-- to Value methods (indistinguishable from absent keys, just like rawget).
Table.__index = function(self, k)
	local method = rawget(Table, k)
	if method ~= nil then return method end

	local raw = self._table
	if k ~= nil then
		local v = raw[k]
		if v ~= nil then return Value.wrap(v) end
	end

	return Value[k]
end

---@private
function Table.wrap(raw)
	return setmetatable({ _table = raw, _value = raw, _isTable = true, _isValue = true }, Table)
end

---@param k any
---@param v any
function Table:__newindex(k, v)
	self._table[k] = Value.unwrap(v)
end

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

---@return integer
function Table:len() return #self._table end

---@return table
function Table:raw() return self._table end

function Table:__tostring()
	return "lj.Table: " .. tostring(self._table)
end

-- ============================================================================
-- Chunk
-- ============================================================================

---@class lj.Chunk
---@field private _proto lj.Proto
---@field private _vm lj.VM
local Chunk = {}
Chunk.__index = Chunk

---@private
function Chunk._new(proto, vm)
	return setmetatable({ _proto = proto, _vm = vm }, Chunk)
end

---@return any
function Chunk:exec() return self._vm:run(self._proto) end

---@return any
function Chunk:eval() return self._vm:run(self._proto) end

---@return lj.Proto
function Chunk:proto() return self._proto end

-- ============================================================================
-- State
-- ============================================================================

local VM      = require("lj.interpreter.vm")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")

---@class lj.State
local State   = {}
State.__index = State

---@param globals? table<string, any>
---@return lj.State
local function new(globals)
	local vm = VM.new(globals or {})
	return setmetatable({ _vm = vm }, State)
end

---@return lj.VM
function State:vm() return self._vm end

---@return lj.Table
function State:globals()
	if not self._globals then
		self._globals = Table.wrap(self._vm.env)
	end
	return self._globals
end

---@param src string
---@return any
function State:dostring(src)
	return self._vm:doString(src)
end

---@param src string
---@param name? string
---@return lj.Chunk
function State:load(src, name)
	local proto = compile(parse(lex(src), name or src))
	if not proto then
		error("compilation returned nil for: " .. (name or src))
	end
	return Chunk._new(proto, self._vm)
end

---@param path string
---@return lj.Chunk?
---@return string? err
function State:loadfile(path)
	local f, err = io.open(path, "r")
	if not f then return nil, err end
	local src = f:read("*a")
	f:close()
	return self:load(src, path)
end

-- chunks run in the VM's global env; raw functions run directly with just the
-- arguments they receive (no VM locals, upvalues, or env).
---@param chunkOrFn lj.Chunk | lj.Proto | function
---@param ... any
---@return any
function State:call(chunkOrFn, ...)
	if type(chunkOrFn) == "function" then
		return chunkOrFn(...)
	end
	local proto = chunkOrFn
	if type(chunkOrFn) == "table" and chunkOrFn._proto then
		proto = chunkOrFn._proto
	end
	return self._vm:run(proto)
end

return {
	new      = new,
	Value    = Value,
	Function = Function,
	Table    = Table,
	Chunk    = Chunk,
	State    = State,
}

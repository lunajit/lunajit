---@class Token.Base
---@field span Span

---@class Token.Ident: Token.Base
---@field type "ident"
---@field value string

---@class Token.Number: Token.Base
---@field type "number"
---@field value number

---@class Token.String: Token.Base
---@field type "string"
---@field value string

---@alias Token
--- | Token.Ident
--- | Token.Number
--- | Token.String
--- | { type: string }

---@format disable-next
local special = {
	["if"] = true, ["true"] = true, ["false"] = true, ["then"] = true, ["elseif"] = true, ["else"] = true,
	["nil"] = true, ["while"] = true, ["do"] = true, ["end"] = true, ["function"] = true, ["return"] = true,
	["local"] = true, ["break"] = true, ["goto"] = true, ["not"] = true, ["and"] = true, ["or"] = true,
	["("] = true, [")"] = true, ["["] = true, ["]"] = true, ["{"] = true, ["}"] = true,
	["for"] = true, ["in"] = true, ["repeat"] = true, ["until"] = true, ["="] = true, ["=="] = true,
	["..."] = true, ["."] = true, [".."] = true, [","] = true, [";"] = true, [":"] = true,
	["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["//"] = true, ["%"] = true, ["^"] = true,
	["<"] = true, [">"] = true, ["<="] = true, [">="] = true, ["~="] = true, ["#"] = true,
	["<<"] = true, [">>"] = true, ["~>>"] = true, ["|"] = true, ["~"] = true, ["&"] = true,
	["!"] = true, ["&&"] = true, ["||"] = true, ["!="] = true, ["??"] = true, ["?."] = true,
	["?"] = true, ["->"] = true, ["@"] = true,
	["+="] = true, ["-="] = true, ["*="] = true, ["/="] = true, ["//="] = true, ["%="] = true,
	["&="] = true, ["|="] = true, ["<<="] = true, [">>="] = true, ["~>>="] = true, ["..="] = true,
}

local span = require("lj.compiler.span")

local sub, char, byte = string.sub, string.char, string.byte
local rep = string.rep
local find = string.find
local concat = table.concat
local tonumber = tonumber

local simpleEscapes = {
	['n'] = '\n', ['t'] = '\t', ['r'] = '\r', ['\\'] = '\\', ['"'] = '"', ["'"] = "'",
	['a'] = '\a', ['b'] = '\b', ['f'] = '\f', ['v'] = '\v',
}

---@param b integer
---@return boolean
local function isHexDigit(b)
	return (b >= 48 and b <= 57) or (b >= 65 and b <= 70) or (b >= 97 and b <= 102)
end

---@param b integer|nil
---@return boolean
local function isAlnum(b)
	return b ~= nil and ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122))
end

---@param raw string
---@return string
local function stripUnderscores(raw)
	if not find(raw, "_", 1, true) then return raw end
	local out = {}
	for i = 1, #raw do
		local b = byte(raw, i)
		if b ~= 95 then out[#out + 1] = char(b) end
	end
	return concat(out)
end

--- Long bracket at `offset`: returns level, one past the closing bracket, and
--- the offset of the first body byte, or nothing if there is no long bracket.
---@param src string
---@param len integer
---@param offset integer
---@return integer?, integer?, integer?
local function scanLongBracket(src, len, offset)
	if offset > len or byte(src, offset) ~= 91 then return end
	local level = 0
	local p = offset + 1
	while p <= len and byte(src, p) == 61 do
		level = level + 1
		p = p + 1
	end
	if p > len or byte(src, p) ~= 91 then return end
	local bodyStart = p + 1
	local _, closePos = find(src, "]" .. rep("=", level) .. "]", bodyStart, true)
	if closePos then return level, closePos + 1, bodyStart end
end

local Lexer = {}
Lexer.__index = Lexer

---@param src string
---@return Lexer
function Lexer:new(src)
	return setmetatable({
		src = src,
		ptr = 1,
		len = #src,
		tokens = {},
	}, Lexer)
end

---@return integer|nil
function Lexer:byteAt(offset)
	return byte(self.src, offset)
end

---@param predicate fun(b: integer|nil): boolean
function Lexer:consumeWhile(predicate)
	local start = self.ptr
	while self.ptr <= self.len and predicate(self:byteAt(self.ptr)) do
		self.ptr = self.ptr + 1
	end
	return self.ptr > start
end

---@param b integer|nil
---@return boolean
local function isSpace(b)
	return b == 32 or b == 9 or b == 10 or b == 13
end

---@param b integer|nil
---@return boolean
local function isDecimalDigit(b)
	return b ~= nil and b >= 48 and b <= 57
end

---@param b integer|nil
---@return boolean
local function isBinaryDigit(b)
	return b == 48 or b == 49
end

---@param b integer|nil
---@return boolean
local function isHexDigitByte(b)
	return b ~= nil and isHexDigit(b)
end

---@param kind string
---@param offset integer
function Lexer:errorAt(kind, offset)
	local pos = span.resolve(offset, offset, self.src).start
	error(string.format("%s at line %d, col %d", kind, pos.line, pos.col))
end

---@param start integer
---@param finishTokenType string
function Lexer:addToken(start, finishTokenType)
	self.tokens[#self.tokens + 1] = { type = finishTokenType, s = start, e = self.ptr }
end

--- Already positioned on `--`.
function Lexer:consumeComment()
	if self.ptr + 3 <= self.len and self:byteAt(self.ptr + 2) == 91 then
		local level, closePos = scanLongBracket(self.src, self.len, self.ptr + 2)
		if level then
			if not closePos then error("unfinished long comment") end
			self.ptr = closePos
			return
		end
	end
	self.ptr = self.ptr + 2
	while self.ptr <= self.len and self:byteAt(self.ptr) ~= 10 do
		self.ptr = self.ptr + 1
	end
end

--- Skips an exponent after one of `markers`.
---@param markers string
function Lexer:consumeExponent(markers)
	local b = self:byteAt(self.ptr)
	if not (b and find(markers, char(b), 1, true)) then return end
	self.ptr = self.ptr + 1
	local sign = self:byteAt(self.ptr)
	if sign == 43 or sign == 45 then self.ptr = self.ptr + 1 end
	local digitsStart = self.ptr
	self:consumeWhile(function(d) return isDecimalDigit(d) or d == 95 end)
end

---@param start integer
---@return boolean
function Lexer:scanHexNumber(start)
	self.ptr = self.ptr + 2
	local hasDigits = self:consumeWhile(function(b) return isHexDigitByte(b) or b == 95 end)
	if self:byteAt(self.ptr) == 46 then
		self.ptr = self.ptr + 1
		if self:consumeWhile(function(b) return isHexDigitByte(b) or b == 95 end) then hasDigits = true end
	end
	if hasDigits then self:consumeExponent("pP") end
	if not hasDigits then
		self.ptr = start
		return false
	end
	local value = tonumber(stripUnderscores(sub(self.src, start, self.ptr - 1)))
	self:addToken(start, "number")
	self.tokens[#self.tokens].value = value
	return true
end

---@param start integer
---@return boolean
function Lexer:scanBinaryNumber(start)
	self.ptr = self.ptr + 2
	local digitsStart = self.ptr
	self:consumeWhile(function(b) return isBinaryDigit(b) or b == 95 end)
	if self.ptr == digitsStart then
		self.ptr = start
		return false
	end
	local value = tonumber(stripUnderscores(sub(self.src, digitsStart, self.ptr - 1)), 2)
	self:addToken(start, "number")
	self.tokens[#self.tokens].value = value
	return true
end

---@param start integer
---@return boolean
function Lexer:scanDecimalNumber(start)
	local digitsStart = self.ptr
	self:consumeWhile(function(b) return isDecimalDigit(b) or b == 95 end)
	if self:byteAt(self.ptr) == 46 then
		self.ptr = self.ptr + 1
		self:consumeWhile(function(b) return isDecimalDigit(b) or b == 95 end)
	end
	self:consumeExponent("eE")
	if self.ptr == digitsStart then return false end
	local value = tonumber(stripUnderscores(sub(self.src, digitsStart, self.ptr - 1)))
	if not value then return false end
	self:addToken(start, "number")
	self.tokens[#self.tokens].value = value
	return true
end

--- Decodes one escape after the backslash; self.ptr stays on the last byte it used.
---@param chars string[]
function Lexer:consumeStringEscape(chars)
	local escaped = sub(self.src, self.ptr, self.ptr)
	local simple = simpleEscapes[escaped]
	if simple then
		chars[#chars + 1] = simple
	elseif escaped == 'x' then
		if self.ptr + 2 > self.len then error("invalid hex escape") end
		local high = self:byteAt(self.ptr + 1)
		local low = self:byteAt(self.ptr + 2)
		if not isHexDigit(high) or not isHexDigit(low) then error("invalid hex escape") end
		chars[#chars + 1] = char(tonumber(sub(self.src, self.ptr + 1, self.ptr + 2), 16))
		self.ptr = self.ptr + 2
	elseif escaped == 'z' then
		self:consumeWhile(isSpace)
		self.ptr = self.ptr - 1
	elseif isDecimalDigit(self:byteAt(self.ptr)) then
		local digits = { escaped }
		while #digits < 3 and self.ptr + #digits <= self.len do
			local b = self:byteAt(self.ptr + #digits)
			if not isDecimalDigit(b) then break end
			digits[#digits + 1] = char(b)
		end
		chars[#chars + 1] = char(tonumber(concat(digits)))
		self.ptr = self.ptr + #digits - 1
	else
		chars[#chars + 1] = escaped
	end
end

---@param start integer
function Lexer:scanQuotedString(start)
	local quote = self:byteAt(self.ptr)
	self.ptr = self.ptr + 1
	local chars = {}
	while self.ptr <= self.len do
		local b = self:byteAt(self.ptr)
		if b == quote then
			self.ptr = self.ptr + 1
			break
		elseif b == 92 then
			self.ptr = self.ptr + 1
			self:consumeStringEscape(chars)
			self.ptr = self.ptr + 1
		elseif b == 10 then
			error("unfinished string")
		else
			chars[#chars + 1] = char(b)
			self.ptr = self.ptr + 1
		end
	end
	self.tokens[#self.tokens + 1] = { type = "string", value = concat(chars), s = start, e = self.ptr }
end

--- `::name::`; `::` also opens a label, so this runs before the operator ladder.
---@param start integer
function Lexer:scanLabel(start)
	self.ptr = self.ptr + 2
	if self.ptr > self.len then self:errorAt("unfinished label", self.ptr) end
	if not (isAlnum(self:byteAt(self.ptr)) or self:byteAt(self.ptr) == 95) then
		self:errorAt("invalid label", self.ptr)
	end
	local nameStart = self.ptr
	self:consumeWhile(function(b) return isAlnum(b) or b == 95 end)
	local name = sub(self.src, nameStart, self.ptr - 1)
	if self:byteAt(self.ptr) ~= 58 or self:byteAt(self.ptr + 1) ~= 58 then
		self:errorAt("expected '::' after label", self.ptr)
	end
	self.ptr = self.ptr + 2
	self.tokens[#self.tokens + 1] = { type = "label", value = name, s = start, e = self.ptr }
end

--- Longest-match operator, `~>>=` before `~>>` before `~`.
---@param start integer
---@return boolean
function Lexer:scanOperator(start)
	for length = 4, 1, -1 do
		-- The candidate spans src[start .. start+length-1], so it fits exactly
		-- when start+length-1 is still inside the buffer.
		if start + length - 1 <= self.len then
			local text = sub(self.src, start, start + length - 1)
			if special[text] then
				-- ptr is the next unread byte and e is the exclusive end of the
				-- token, exactly as addToken records them.  Both must move past
				-- the operator: leaving ptr on it re-lexes it forever, and
				-- stopping e a byte short breaks every span the parser resolves.
				self.ptr = start + length - 1
				self.tokens[#self.tokens + 1] = { type = text, s = start, e = self.ptr + 1 }
				return true
			end
		end
	end
	return false
end

---@return Token[]
function Lexer:lex()
	while self.ptr <= self.len do
		self:consumeWhile(isSpace)
		while self.ptr <= self.len do
			if self:byteAt(self.ptr) == 45 and self:byteAt(self.ptr + 1) == 45 then
				self:consumeComment()
			elseif self:byteAt(self.ptr) == 92 and self:byteAt(self.ptr + 1) == 10 then
				self.ptr = self.ptr + 2
			else
				break
			end
			self:consumeWhile(isSpace)
		end
		if self.ptr <= self.len then self:lexToken() end
	end
	return self.tokens
end

function Lexer:lexToken()
	local start = self.ptr
	local b = self:byteAt(self.ptr)

	if b == 91 then
		local level, closePos, bodyStart = scanLongBracket(self.src, self.len, self.ptr)
		if level then
			if not closePos then error("unfinished long string") end
			local content = sub(self.src, bodyStart, closePos - #rep("=", level) - 3)
			if byte(content, 1) == 10 then content = sub(content, 2) end
			self.ptr = closePos
			self.tokens[#self.tokens + 1] = { type = "string", value = content, s = start, e = self.ptr }
			return
		end
	end

	-- A rejected number scan rewinds, so it falls through to the ladder below.
	if b == 48 and (self:byteAt(self.ptr + 1) == 120 or self:byteAt(self.ptr + 1) == 88) then
		if self:scanHexNumber(start) then return end
	elseif b == 48 and (self:byteAt(self.ptr + 1) == 98 or self:byteAt(self.ptr + 1) == 66) then
		if self:scanBinaryNumber(start) then return end
	elseif b == 46 or isDecimalDigit(b) then
		if self:scanDecimalNumber(start) then return end
	end

	if b == 34 or b == 39 then
		self:scanQuotedString(start)
		return
	elseif isAlnum(b) or b == 95 then
		self:consumeWhile(function(c) return isAlnum(c) or c == 95 end)
		local name = sub(self.src, start, self.ptr - 1)
		if special[name] then
			self.tokens[#self.tokens + 1] = { type = name, s = start, e = self.ptr }
		else
			self.tokens[#self.tokens + 1] = { type = "ident", value = name, s = start, e = self.ptr }
		end
		return
	elseif b == 58 and self:byteAt(self.ptr + 1) == 58 then
		self:scanLabel(start)
		return
	end

	if self:scanOperator(start) then return end

	self:errorAt("unexpected character: " .. sub(self.src, self.ptr, self.ptr + 1), self.ptr)
end

---@param src string
---@return Token[]
local function lex(src)
	return Lexer:new(src):lex()
end

return lex

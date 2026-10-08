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
	"if", "true", "false", "then", "elseif", "else", "nil", "while", "do", "end",
	"function", "return", "local", "break", "goto", "not", "and", "or", "(", ")", "[", "]", "{", "}",
	"for", "in", "repeat", "until", "=", "==", "...", ".", "..", ",", ";", ":", "+", "-", "*", "/", "//",
	"%", "^", "<", ">", "<=", ">=", "~=", "#", "<<", ">>", "~>>", "|", "~", "&",
	"!", "&&", "||", "!=", "??", "?.", "?", "->", "@",
	"+=", "-=", "*=", "/=", "//=", "%=", "&=", "|=", "<<=", ">>=", "~>>=", "..="
}

for _, k in ipairs(special) do
	special[k] = true
end

local span = require("lj.compiler.span")

local sub, char, byte = string.sub, string.char, string.byte
local rep = string.rep
local find = string.find
local concat = table.concat
local tonumber = tonumber

---@param b integer
---@return boolean
local function isHex(b)
	return (b >= 48 and b <= 57) or (b >= 65 and b <= 70) or (b >= 97 and b <= 102)
end

---@param raw string
---@return string
local function cleanNumber(raw)
	for i = 1, #raw do
		if byte(raw, i) == 95 then
			local out = {}
			for j = 1, #raw do
				local b = byte(raw, j)
				if b ~= 95 then out[#out + 1] = char(b) end
			end
			return concat(out)
		end
	end
	return raw
end

---Try to scan a long bracket at `pos`.  Returns level, closePos, bodyStart
---or nothing if it's not a long bracket.
local function scanLongBracket(src, len, pos)
	if pos > len or byte(src, pos) ~= 91 then return end
	local level = 0
	local p = pos + 1
	while p <= len and byte(src, p) == 61 do
		level = level + 1
		p = p + 1
	end
	if p > len or byte(src, p) ~= 91 then return end
	local bodyStart = p + 1
	local close = "]" .. rep("=", level) .. "]"
	local _, closePos = find(src, close, bodyStart, true)
	if closePos then
		return level, closePos + 1, bodyStart
	end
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

---@return boolean
function Lexer:consumeComment()
	-- Already confirmed starts with --
	if self.ptr + 3 <= self.len and byte(self.src, self.ptr + 2) == 91 then
		local level, closePos = scanLongBracket(self.src, self.len, self.ptr + 2)
		if level then
			if not closePos then error("unfinished long comment") end
			self.ptr = closePos
			return true
		end
	end
	self.ptr = self.ptr + 2
	while self.ptr <= self.len do
		if byte(self.src, self.ptr) == 10 then break end
		self.ptr = self.ptr + 1
	end
	return true
end

---@return Token[]
function Lexer:lex()
	while self.ptr <= self.len do
		-- Skip whitespace, comments, line continuations
		while self.ptr <= self.len do
			local b = byte(self.src, self.ptr)
			if b == 32 or b == 9 or b == 10 or b == 13 then
				while true do
					self.ptr = self.ptr + 1
					if self.ptr > self.len then break end
					local nb = byte(self.src, self.ptr)
					if nb ~= 32 and nb ~= 9 and nb ~= 10 and nb ~= 13 then break end
				end
			elseif b == 45 and self.ptr + 1 <= self.len and byte(self.src, self.ptr + 1) == 45 then
				self:consumeComment()
			elseif b == 92 and self.ptr + 1 <= self.len and byte(self.src, self.ptr + 1) == 10 then
				self.ptr = self.ptr + 2
			else
				break
			end
		end
		if self.ptr > self.len then break end
		local start = self.ptr
		local b = byte(self.src, self.ptr)

		repeat
			if b == 91 then -- '['
				local level, closePos, bodyStart = scanLongBracket(self.src, self.len, self.ptr)
				if level then
					if not closePos then error("unfinished long string") end
					local content = sub(self.src, bodyStart, closePos - #rep("=", level) - 3)
					if byte(content, 1) == 10 then content = sub(content, 2) end
					self.ptr = closePos
					self.tokens[#self.tokens + 1] = { type = "string", value = content, s = start, e = self.ptr }
					break
				end
			end

			if b == 48 and self.ptr + 1 <= self.len and (byte(self.src, self.ptr + 1) == 120 or byte(self.src, self.ptr + 1) == 88) then
				self.ptr = self.ptr + 2
				local has_digits = false
				while self.ptr <= self.len do
					local hb = byte(self.src, self.ptr)
					if (hb >= 48 and hb <= 57) or (hb >= 65 and hb <= 70) or (hb >= 97 and hb <= 102) then
						self.ptr = self.ptr + 1
						has_digits = true
					elseif hb == 95 then
						self.ptr = self.ptr + 1
					else
						break
					end
				end
				if self.ptr <= self.len and byte(self.src, self.ptr) == 46 then
					self.ptr = self.ptr + 1
					while self.ptr <= self.len do
						local hb = byte(self.src, self.ptr)
						if (hb >= 48 and hb <= 57) or (hb >= 65 and hb <= 70) or (hb >= 97 and hb <= 102) then
							self.ptr = self.ptr + 1
							has_digits = true
						elseif hb == 95 then
							self.ptr = self.ptr + 1
						else
							break
						end
					end
				end
				if has_digits and self.ptr <= self.len then
					local pb = byte(self.src, self.ptr)
					if pb == 112 or pb == 80 then
						self.ptr = self.ptr + 1
						if self.ptr <= self.len then
							local sb = byte(self.src, self.ptr)
							if sb == 43 or sb == 45 then self.ptr = self.ptr + 1 end
						end
						local es = self.ptr
						while self.ptr <= self.len do
							local db = byte(self.src, self.ptr)
							if db >= 48 and db <= 57 then
								self.ptr = self.ptr + 1
							elseif db == 95 then
								self.ptr = self.ptr + 1
							else
								break
							end
						end
						if self.ptr == es then self.ptr = es end
					end
				end
				if has_digits then
					local raw = sub(self.src, start, self.ptr - 1)
					local val = tonumber(cleanNumber(raw))
					self.tokens[#self.tokens + 1] = { type = "number", value = val, s = start, e = self.ptr }
					break
				end
				self.ptr = start
			end

			if b == 48 and self.ptr + 1 <= self.len and (byte(self.src, self.ptr + 1) == 98 or byte(self.src, self.ptr + 1) == 66) then
				self.ptr = self.ptr + 2
				local bin_start = self.ptr
				while self.ptr <= self.len do
					local bb = byte(self.src, self.ptr)
					if bb == 48 or bb == 49 then
						self.ptr = self.ptr + 1
					elseif bb == 95 then
						self.ptr = self.ptr + 1
					else
						break
					end
				end
				if self.ptr > bin_start then
					local raw = sub(self.src, bin_start, self.ptr - 1)
					local val = tonumber(cleanNumber(raw), 2)
					self.tokens[#self.tokens + 1] = { type = "number", value = val, s = start, e = self.ptr }
					break
				end
				self.ptr = start
			end

			if b == 46 or (b >= 48 and b <= 57) then
				local ns = self.ptr
				while self.ptr <= self.len do
					local db = byte(self.src, self.ptr)
					if db >= 48 and db <= 57 then
						self.ptr = self.ptr + 1
					elseif db == 95 then
						self.ptr = self.ptr + 1
					else
						break
					end
				end
				if self.ptr <= self.len and byte(self.src, self.ptr) == 46 then
					self.ptr = self.ptr + 1
					while self.ptr <= self.len do
						local db = byte(self.src, self.ptr)
						if db >= 48 and db <= 57 then
							self.ptr = self.ptr + 1
						elseif db == 95 then
							self.ptr = self.ptr + 1
						else
							break
						end
					end
				end
				if self.ptr <= self.len then
					local eb = byte(self.src, self.ptr)
					if eb == 101 or eb == 69 then
						self.ptr = self.ptr + 1
						if self.ptr <= self.len then
							eb = byte(self.src, self.ptr)
							if eb == 43 or eb == 45 then self.ptr = self.ptr + 1 end
						end
						local es = self.ptr
						while self.ptr <= self.len do
							local db = byte(self.src, self.ptr)
							if db >= 48 and db <= 57 then
								self.ptr = self.ptr + 1
							elseif db == 95 then
								self.ptr = self.ptr + 1
							else
								break
							end
						end
						if self.ptr == es then self.ptr = es end
					end
				end
				if self.ptr > ns then
					local raw = sub(self.src, ns, self.ptr - 1)
					local val = tonumber(cleanNumber(raw))
					if val then
						self.tokens[#self.tokens + 1] = { type = "number", value = val, s = start, e = self.ptr }
						break
					end
				end
				self.ptr = start
			end

			if b == 34 or b == 39 then
				local q = b
				local sstart = self.ptr
				self.ptr = self.ptr + 1
				local chars = {}
				while self.ptr <= self.len do
					local cb = byte(self.src, self.ptr)
					if cb == q then
						self.ptr = self.ptr + 1
						break
					elseif cb == 92 then -- '\\'
						self.ptr = self.ptr + 1
						local esc = sub(self.src, self.ptr, self.ptr)
						if esc == 'n' then
							chars[#chars + 1] = '\n'
						elseif esc == 't' then
							chars[#chars + 1] = '\t'
						elseif esc == 'r' then
							chars[#chars + 1] = '\r'
						elseif esc == '\\' then
							chars[#chars + 1] = '\\'
						elseif esc == '"' then
							chars[#chars + 1] = '"'
						elseif esc == "'" then
							chars[#chars + 1] = "'"
						elseif esc == 'a' then
							chars[#chars + 1] = '\a'
						elseif esc == 'b' then
							chars[#chars + 1] = '\b'
						elseif esc == 'f' then
							chars[#chars + 1] = '\f'
						elseif esc == 'v' then
							chars[#chars + 1] = '\v'
						elseif esc == 'x' then
							if self.ptr + 2 > self.len then
								error("invalid hex escape")
							end
							local h1 = byte(self.src, self.ptr + 1)
							local h2 = byte(self.src, self.ptr + 2)
							if not isHex(h1) or not isHex(h2) then
								error("invalid hex escape")
							end
							chars[#chars + 1] = char(tonumber(sub(self.src, self.ptr + 1, self.ptr + 2), 16))
							self.ptr = self.ptr + 2
						elseif esc == 'z' then
							while self.ptr <= self.len do
								local zb = byte(self.src, self.ptr)
								if zb == 32 or zb == 9 or zb == 10 or zb == 13 then
									self.ptr = self.ptr + 1
								else
									break
								end
							end
							self.ptr = self.ptr - 1
						else
							local eb = byte(self.src, self.ptr)
							if eb >= 48 and eb <= 57 then
								local digits = { esc }
								local n = 1
								while n < 3 and self.ptr + n <= self.len do
									local nb = byte(self.src, self.ptr + n)
									if nb >= 48 and nb <= 57 then
										digits[#digits + 1] = char(nb)
										n = n + 1
									else
										break
									end
								end
								chars[#chars + 1] = char(tonumber(concat(digits)))
								self.ptr = self.ptr + n - 1
							else
								chars[#chars + 1] = esc
							end
						end
						self.ptr = self.ptr + 1
					elseif cb == 10 then
						error("unfinished string")
					else
						chars[#chars + 1] = sub(self.src, self.ptr, self.ptr); self.ptr = self.ptr + 1
					end
				end
				self.tokens[#self.tokens + 1] = { type = "string", value = concat(chars), s = sstart, e = self.ptr }
				break
			end

			if (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then
				local id_start = self.ptr
				while true do
					self.ptr = self.ptr + 1
					if self.ptr > self.len then break end
					local nb = byte(self.src, self.ptr)
					if not ((nb >= 48 and nb <= 57) or (nb >= 65 and nb <= 90) or (nb >= 97 and nb <= 122) or nb == 95) then break end
				end
				local ident = sub(self.src, id_start, self.ptr - 1)
				if special[ident] then
					self.tokens[#self.tokens + 1] = { type = ident, s = start, e = self.ptr }
				else
					self.tokens[#self.tokens + 1] = { type = "ident", value = ident, s = start, e = self.ptr }
				end
				break
			end

			-- Label: ::name::
			if b == 58 and self.ptr + 1 <= self.len and byte(self.src, self.ptr + 1) == 58 then
				self.ptr = self.ptr + 2
				if self.ptr > self.len then
					local pos = span.resolve(self.ptr, self.ptr, self.src).start
					error(string.format("unfinished label at line %d, col %d", pos.line, pos.col))
				end
				local lb = byte(self.src, self.ptr)
				if not ((lb >= 65 and lb <= 90) or (lb >= 97 and lb <= 122) or lb == 95) then
					local pos = span.resolve(self.ptr, self.ptr, self.src).start
					error(string.format("invalid label at line %d, col %d", pos.line, pos.col))
				end
				local label_start = self.ptr
				while true do
					self.ptr = self.ptr + 1
					if self.ptr > self.len then break end
					local nb = byte(self.src, self.ptr)
					if not ((nb >= 48 and nb <= 57) or (nb >= 65 and nb <= 90) or (nb >= 97 and nb <= 122) or nb == 95) then break end
				end
				local label = sub(self.src, label_start, self.ptr - 1)
				if self.ptr + 1 > self.len or byte(self.src, self.ptr) ~= 58 or byte(self.src, self.ptr + 1) ~= 58 then
					local pos = span.resolve(self.ptr, self.ptr, self.src).start
					error(string.format("expected '::' after label at line %d, col %d", pos.line, pos.col))
				end
				self.ptr = self.ptr + 2
				self.tokens[#self.tokens + 1] = { type = "label", value = label, s = start, e = self.ptr }
				break
			end

			if self.ptr + 3 <= self.len then
				local four = sub(self.src, self.ptr, self.ptr + 3)
				if special[four] then
					self.tokens[#self.tokens + 1] = { type = four, s = start, e = self.ptr + 4 }
					self.ptr = self.ptr + 4
					break
				end
			end

			if self.ptr + 2 <= self.len then
				local three = sub(self.src, self.ptr, self.ptr + 2)
				if special[three] then
					self.tokens[#self.tokens + 1] = { type = three, s = start, e = self.ptr + 3 }
					self.ptr = self.ptr + 3
					break
				end
			end

			if self.ptr + 1 <= self.len then
				local two = sub(self.src, self.ptr, self.ptr + 1)
				if special[two] then
					self.tokens[#self.tokens + 1] = { type = two, s = start, e = self.ptr + 2 }
					self.ptr = self.ptr + 2
					break
				end
			end

			local one = sub(self.src, self.ptr, self.ptr)
			if special[one] then
				-- `e` is the exclusive end of the token, and the pointer has
				-- not moved yet, so a one-character token ends one byte on --
				-- not two, which is the offset a two-character token needs.
				self.tokens[#self.tokens + 1] = { type = one, s = start, e = self.ptr + 1 }
				self.ptr = self.ptr + 1
				break
			end

			local pos = span.resolve(self.ptr, self.ptr, self.src).start
			error(string.format("unexpected character: %s at line %d, col %d", sub(self.src, self.ptr, self.ptr + 1),
				pos.line, pos.col))
		until true
	end
	return self.tokens
end

---@param src string
---@return Token[]
local function lex(src)
	return Lexer:new(src):lex()
end

return lex

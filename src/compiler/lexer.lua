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
	"%", "^", "<", ">", "<=", ">=", "~=", "#", "<<", ">>", "|", "~", "&"
}

for _, k in ipairs(special) do
	special[k] = true
end

local span = require("lj.compiler.span")

local match, rep, find, sub, char = string.match, string.rep, string.find, string.sub, string.char
local concat = table.concat
local tonumber = tonumber

---@param src string
---@return Token[]
local function lex(src)
	local ptr, len = 1, #src

	---@param pattern string
	---@return string?
	local function consume(pattern)
		local start, finish, m = find(src, pattern, ptr)
		if start then
			ptr = finish + 1
			return m or true
		end
	end

	local consumeWhitespace = function()
		return consume("^%s+")
	end

	local consumeComment = function()
		-- Fast-path: skip if not a comment
		if ptr + 1 > len then return end
		if sub(src, ptr, ptr + 1) ~= "--" then return end

		-- Long comment --[[...]] or --[=[...]=]
		if ptr + 2 <= len and sub(src, ptr + 2, ptr + 2) == "[" then
			local lb = match(src, "^%-%-%[(=*)%[", ptr)
			if lb then
				local level = #lb
				local body_start = ptr + level + 4
				local close_pat = "%]" .. rep("=", level) .. "%]"
				local close_start, close_finish = find(src, close_pat, body_start)
				if close_start then
					ptr = close_finish + 1
					return true
				end
				error("unfinished long comment")
			end
		end
		return consume("^%-%-[^\n]*")
	end

	local tokens = {}
	while ptr <= len do
		-- Skip whitespace, comments, line continuations (first-char fast path)
		while ptr <= len do
			local c = sub(src, ptr, ptr)
			if c == ' ' or c == '\t' or c == '\n' or c == '\r' then
				consumeWhitespace()
			elseif c == '-' and ptr + 1 <= len and sub(src, ptr + 1, ptr + 1) == '-' then
				consumeComment()
			elseif c == '\\' and ptr + 1 <= len and sub(src, ptr + 1, ptr + 1) == '\n' then
				ptr = ptr + 2
			else
				break
			end
		end
		if ptr > len then break end
		local start = ptr
		local c = sub(src, ptr, ptr)

		repeat -- token dispatch (break exits, no goto)
			-- Dispatch by first character
			if c == '[' then
				local lb_str = match(src, "^%[(=*)%[", ptr)
				if lb_str then
					local level = #lb_str
					local body_start = ptr + level + 2
					local close_pat = "%]" .. rep("=", level) .. "%]"
					local close_start, close_finish = find(src, close_pat, body_start)
					if not close_start then
						error("unfinished long string")
					end
					local content = sub(src, body_start, close_start - 1)
					if sub(content, 1, 1) == "\n" then
						content = sub(content, 2)
					end
					ptr = close_finish + 1
					tokens[#tokens + 1] = { type = "string", value = content, span = { start, ptr } }
					break
				end
				-- Fall through to operator handling below
			end

			if c == '0' and ptr + 1 <= len and (sub(src, ptr + 1, ptr + 1) == 'x' or sub(src, ptr + 1, ptr + 1) == 'X') then
				local hex = consume("^(0[xX][0-9a-fA-F]+)")
				if hex then
					tokens[#tokens + 1] = { type = "number", value = tonumber(hex), span = { start, ptr } }
					break
				end
			elseif c == '.' or (c >= '0' and c <= '9') then
				local num = consume("^(%d+%.?%d*[eE][%+%-]?%d+)")
					or consume("^(%.%d+[eE][%+%-]?%d+)")
					or consume("^(%d+%.%d*)")
					or consume("^(%.%d+)")
					or consume("^(%d+)")
				if num then
					tokens[#tokens + 1] = { type = "number", value = tonumber(num), span = { start, ptr } }
					break
				end
			end

			if c == '"' then
				local sstart = ptr
				ptr = ptr + 1
				local chars = {}
				while ptr <= len do
					local ch = sub(src, ptr, ptr)
					if ch == '"' then
						ptr = ptr + 1
						break
					elseif ch == '\\' then
						ptr = ptr + 1
						local esc = sub(src, ptr, ptr)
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
						elseif esc == 'z' then
							while ptr <= len and find(sub(src, ptr, ptr), "^%s$") do
								ptr = ptr + 1
							end
							ptr = ptr - 1
						elseif esc:match("^%d$") then
							local digits = match(src, "^(%d%d?%d?)", ptr)
							if digits then
								chars[#chars + 1] = char(tonumber(digits))
								ptr = ptr + #digits - 1
							else
								chars[#chars + 1] = esc
							end
						else
							chars[#chars + 1] = esc
						end
						ptr = ptr + 1
					elseif ch == '\n' then
						error("unfinished string")
					else
						chars[#chars + 1] = ch
						ptr = ptr + 1
					end
				end
				tokens[#tokens + 1] = { type = "string", value = concat(chars), span = { sstart, ptr } }
				break
			end

			if (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' then
				local ident = consume("^([%w_]+)")
				if ident then
					if special[ident] then
						tokens[#tokens + 1] = { type = ident, span = { start, ptr } }
					else
						tokens[#tokens + 1] = { type = "ident", value = ident, span = { start, ptr } }
					end
					break
				end
			end

			-- Operators (any remaining character)
			if ptr + 2 <= len then
				local three = sub(src, ptr, ptr + 2)
				if special[three] then
					tokens[#tokens + 1] = { type = three, span = { start, ptr + 3 } }
					ptr = ptr + 3
					break
				end
			end

			if ptr + 1 <= len then
				local two = sub(src, ptr, ptr + 1)
				if special[two] then
					tokens[#tokens + 1] = { type = two, span = { start, ptr + 2 } }
					ptr = ptr + 2
					break
				end
			end

			local one = sub(src, ptr, ptr)
			if special[one] then
				tokens[#tokens + 1] = { type = one, span = { start, ptr + 2 } }
				ptr = ptr + 1
				break
			end

			local pos = span.resolve(span.new(ptr, ptr), src).start
			error(string.format("unexpected character: %s at line %d, col %d", sub(src, ptr, ptr + 1),
				pos.line, pos.col))
		until true
	end

	return tokens
end

return lex

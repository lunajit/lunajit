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

---@param src string
---@return Token[]
local function lex(src)
	local ptr, len = 1, #src

	---@param pattern string
	---@return string?
	local function consume(pattern)
		local start, finish, m = string.find(src, pattern, ptr)
		if start then
			ptr = finish + 1
			return m or true
		end
	end

	local consumeWhitespace = function()
		return consume("^%s+")
	end

	local consumeComment = function()
		-- Long comment --[[...]] or --[=[...]=]
		local lb = string.match(src, "^%-%-%[(=*)%[", ptr)
		if lb then
			local level = #lb
			local body_start = ptr + level + 4
			local close_pat = "%]" .. string.rep("=", level) .. "%]"
			local close_start, close_finish = string.find(src, close_pat, body_start)
			if close_start then
				ptr = close_finish + 1
				return true
			end
			error("unfinished long comment")
		end
		-- Single-line comment
		return consume("^%-%-[^\n]*")
	end

	local tokens = {}
	while ptr <= len do
		while true do
			if consumeWhitespace() or consumeComment() then
				-- continue
			elseif consume("^\\\n") then
				-- line continuation, skip
			else
				break
			end
		end
		if ptr > len then break end
		local start = ptr

		-- Long bracket (string)
		local lb_str = string.match(src, "^%[(=*)%[", ptr)
		if lb_str then
			local level = #lb_str
			local body_start = ptr + level + 2
			local close_pat = "%]" .. string.rep("=", level) .. "%]"
			local close_start, close_finish = string.find(src, close_pat, body_start)
			if not close_start then
				error("unfinished long string")
			end
			local content = string.sub(src, body_start, close_start - 1)
			if string.sub(content, 1, 1) == "\n" then
				content = string.sub(content, 2)
			end
			ptr = close_finish + 1
			tokens[#tokens + 1] = { type = "string", value = content, span = { start, ptr } }
			goto continue
		end

		local hex = consume("^(0[xX][0-9a-fA-F]+)")
		if hex then
			tokens[#tokens + 1] = { type = "number", value = tonumber(hex), span = { start, ptr } }
			goto continue
		end

		local num = consume("^(%d+%.?%d*[eE][%+%-]?%d+)") -- with exponent
			or consume("^(%.%d+[eE][%+%-]?%d+)")    -- .5e10
			or consume("^(%d+%.%d*)")               -- 1.5, 1.
			or consume("^(%.%d+)")                  -- .5
			or consume("^(%d+)")                    -- 123
		if num then
			tokens[#tokens + 1] = { type = "number", value = tonumber(num), span = { start, ptr } }
			goto continue
		end

		if string.sub(src, ptr, ptr) == '"' then
			local sstart = ptr
			ptr = ptr + 1
			local chars = {}
			while ptr <= len do
				local c = string.sub(src, ptr, ptr)
				if c == '"' then
					ptr = ptr + 1
					break
				elseif c == '\\' then
					ptr = ptr + 1
					local esc = string.sub(src, ptr, ptr)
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
						-- skip whitespace after \z
						while ptr <= len and string.find(string.sub(src, ptr, ptr), "^%s$") do
							ptr = ptr + 1
						end
						ptr = ptr - 1 -- will be incremented below
					elseif esc:match("^%d$") then
						-- decimal escape \ddd
						local digits = string.match(src, "^(%d%d?%d?)", ptr)
						if digits then
							chars[#chars + 1] = string.char(tonumber(digits))
							ptr = ptr + #digits - 1
						else
							chars[#chars + 1] = esc
						end
					else
						chars[#chars + 1] = esc
					end
					ptr = ptr + 1
				elseif c == '\n' then
					error("unfinished string")
				else
					chars[#chars + 1] = c
					ptr = ptr + 1
				end
			end
			tokens[#tokens + 1] = { type = "string", value = table.concat(chars), span = { sstart, ptr } }
			goto continue
		end

		local ident = consume("^([%w_]+)")
		if ident then
			if special[ident] then
				tokens[#tokens + 1] = { type = ident, span = { start, ptr } }
			else
				tokens[#tokens + 1] = { type = "ident", value = ident, span = { start, ptr } }
			end

			goto continue
		end

		if ptr + 2 <= len then
			local three = string.sub(src, ptr, ptr + 2)
			if special[three] then
				tokens[#tokens + 1] = { type = three, span = { start, ptr + 3 } }
				ptr = ptr + 3
				goto continue
			end
		end

		if ptr + 1 <= len then
			local two = string.sub(src, ptr, ptr + 1)
			if special[two] then
				tokens[#tokens + 1] = { type = two, span = { start, ptr + 2 } }
				ptr = ptr + 2
				goto continue
			end
		end

		local one = string.sub(src, ptr, ptr)
		if special[one] then
			tokens[#tokens + 1] = { type = one, span = { start, ptr + 2 } }
			ptr = ptr + 1
			goto continue
		end

		local pos = span.resolve(span.new(ptr, ptr), src).start
		error(string.format("unexpected character: %s at line %d, col %d", string.sub(src, ptr, ptr + 1), pos.line,
			pos.col))

		::continue::
	end

	return tokens
end

return lex

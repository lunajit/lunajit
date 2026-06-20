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
		return consume("^%-%-[^\n]*")
	end

	local tokens = {}
	while ptr <= len do
		while consumeWhitespace() or consumeComment() do end
		if ptr > len then break end
		local start = ptr

		local decimal = consume("^(%d+%.%d+)")
		if decimal then
			tokens[#tokens + 1] = { type = "number", value = tonumber(decimal), span = { start, ptr } }
			goto continue
		end

		local integer = consume("^(%d+)")
		if integer then
			tokens[#tokens + 1] = { type = "number", value = tonumber(integer), span = { start, ptr } }
			goto continue
		end

		local str = consume("^(\"[^\"]*\")")
		if str then
			tokens[#tokens + 1] = { type = "string", value = str, span = { start, ptr } }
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

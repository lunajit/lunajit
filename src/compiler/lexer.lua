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

local match, rep, find, sub, char, byte = string.match, string.rep, string.find, string.sub, string.char, string.byte
local concat = table.concat
local tonumber = tonumber

---@param src string
---@return Token[]
local function lex(src)
	local ptr, len = 1, #src

	---@param pattern string
	---@return string?
	local function consume(pattern)
		local s, f, m = find(src, pattern, ptr)
		if s then
			ptr = f + 1; return m or true
		end
	end

	local consumeComment = function()
		-- Already confirmed starts with --
		-- Long comment --[[...]] or --[=[...]=]
		if ptr + 3 <= len and byte(src, ptr + 2) == 91 then
			local lb = match(src, "^%[(=*)%[", ptr + 2)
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
		-- Single-line: scan to newline
		ptr = ptr + 2
		while ptr <= len do
			if byte(src, ptr) == 10 then break end
			ptr = ptr + 1
		end
		return true
	end

	local tokens = {}
	while ptr <= len do
		-- Skip whitespace, comments, line continuations
		while ptr <= len do
			local b = byte(src, ptr)
			if b == 32 or b == 9 or b == 10 or b == 13 then
				-- Scan all contiguous whitespace
				while true do
					ptr = ptr + 1
					if ptr > len then break end
					local nb = byte(src, ptr)
					if nb ~= 32 and nb ~= 9 and nb ~= 10 and nb ~= 13 then break end
				end
			elseif b == 45 and ptr + 1 <= len and byte(src, ptr + 1) == 45 then
				consumeComment()
			elseif b == 92 and ptr + 1 <= len and byte(src, ptr + 1) == 10 then
				ptr = ptr + 2
			else
				break
			end
		end
		if ptr > len then break end
		local start = ptr
		local b = byte(src, ptr)

		repeat     -- token dispatch (break exits, no goto)
			-- Dispatch by first byte
			if b == 91 then -- '['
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
					if byte(content, 1) == 10 then -- \n
						content = sub(content, 2)
					end
					ptr = close_finish + 1
					tokens[#tokens + 1] = { type = "string", value = content, span = { start, ptr } }
					break
				end
			end

			if b == 48 and ptr + 1 <= len and (byte(src, ptr + 1) == 120 or byte(src, ptr + 1) == 88) then -- 0x/0X
				ptr = ptr + 2
				local hex_start = ptr
				while ptr <= len do
					local hb = byte(src, ptr)
					if (hb >= 48 and hb <= 57) or (hb >= 65 and hb <= 70) or (hb >= 97 and hb <= 102) then
						ptr = ptr + 1
					else
						break
					end
				end
				if ptr > hex_start then
					tokens[#tokens + 1] = { type = "number", value = tonumber(sub(src, start, ptr - 1)), span = { start, ptr } }
					break
				end
				ptr = start
			end

			if b == 46 or (b >= 48 and b <= 57) then -- '.' or '0'-'9'
				local ns = ptr
				while ptr <= len and byte(src, ptr) >= 48 and byte(src, ptr) <= 57 do ptr = ptr + 1 end
				if ptr <= len and byte(src, ptr) == 46 then
					ptr = ptr + 1
					while ptr <= len and byte(src, ptr) >= 48 and byte(src, ptr) <= 57 do ptr = ptr + 1 end
				end
				if ptr <= len then
					local eb = byte(src, ptr)
					if eb == 101 or eb == 69 then
						ptr = ptr + 1
						if ptr <= len then
							eb = byte(src, ptr)
							if eb == 43 or eb == 45 then ptr = ptr + 1 end
						end
						local es = ptr
						while ptr <= len and byte(src, ptr) >= 48 and byte(src, ptr) <= 57 do ptr = ptr + 1 end
						if ptr == es then ptr = es - 1 end
					end
				end
				if ptr > ns then
					local val = tonumber(sub(src, ns, ptr - 1))
					if val then
						tokens[#tokens + 1] = { type = "number", value = val, span = { start, ptr } }
						break
					end
				end
				ptr = start
			end

			if b == 34 then -- '"'
				local sstart = ptr
				ptr = ptr + 1
				local chars = {}
				while ptr <= len do
					local cb = byte(src, ptr)
					if cb == 34 then -- '"'
						ptr = ptr + 1
						break
					elseif cb == 92 then -- '\\'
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
							while ptr <= len do
								local zb = byte(src, ptr)
								if zb == 32 or zb == 9 or zb == 10 or zb == 13 then
									ptr = ptr + 1
								else
									break
								end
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
					elseif cb == 10 then -- '\n'
						error("unfinished string")
					else
						chars[#chars + 1] = sub(src, ptr, ptr)
						ptr = ptr + 1
					end
				end
				tokens[#tokens + 1] = { type = "string", value = concat(chars), span = { sstart, ptr } }
				break
			end

			if (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then -- A-Z, a-z, _
				local id_start = ptr
				while true do
					ptr = ptr + 1
					if ptr > len then break end
					local nb = byte(src, ptr)
					if not ((nb >= 48 and nb <= 57) or (nb >= 65 and nb <= 90) or (nb >= 97 and nb <= 122) or nb == 95) then
						break
					end
				end
				local ident = sub(src, id_start, ptr - 1)
				if special[ident] then
					tokens[#tokens + 1] = { type = ident, span = { start, ptr } }
				else
					tokens[#tokens + 1] = { type = "ident", value = ident, span = { start, ptr } }
				end
				break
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

---@alias Span { start: integer, end: integer }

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
	"if", "true", "false", "then", "nil", "while", "do", "end",
	"function", "return", "local", "break", "goto", "(", ")", "[", "]", "{", "}",
	"for", "in"
}

for i, k in ipairs(special) do
	special[k] = true
end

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
		return consume("^%s+")
	end

	local tokens = {}
	while ptr <= len do
		while consumeWhitespace() or consumeComment() do end
		if ptr > len then break end
		local start = ptr

		local decimal = consume("^(%d+%.%d+)")
		if decimal then
			tokens[#tokens + 1] = { type = "number", value = tonumber(decimal), span = { start, ptr } }
		end

		local integer = consume("^(%d+)")
		if integer then
			tokens[#tokens + 1] = { type = "number", value = tonumber(integer), span = { start, ptr } }
		end

		local str = consume("^(\"[^\"]*\")")
		if str then
			tokens[#tokens + 1] = { type = "string", value = str, span = { start, ptr } }
		end

		local ident = consume("^(%a+)")
		if ident then
			if special[ident] then
				tokens[#tokens + 1] = { type = ident, span = { start, ptr } }
			else
				tokens[#tokens + 1] = { type = "ident", value = ident, span = { start, ptr } }
			end
		end
	end

	return tokens
end

---@class Node.Base
---@field span Span

---@class Node.Ident: Node.Base
---@field type "ident"
---@field value string

---@class Node.Number: Node.Base
---@field type "number"
---@field value number

---@class Node.String: Node.Base
---@field type "string"
---@field value string

---@class Node.If: Node.Base
---@field type "if"
---@field cond Node
---@field body Node
---@field elseifs { cond: Node?, body: Node }[]

---@class Node.While: Node.Base
---@field type "while"
---@field cond Node
---@field body Node

---@class Node.ForRange: Node.Base
---@field type "ifor"
---@field idents string[]
---@field start Node
---@field finish Node
---@field step Node?
---@field body Node

---@class Node.ForIter: Node.Base
---@field type "tfor"
---@field idents string[]
---@field exprs Node[]
---@field body Node

---@class Node.Block: Node.Base
---@field type "block"
---@field body Node[]

---@class Node.Local: Node.Base
---@field type "local"
---@field idents string[]
---@field exprs Node[]

---@class Node.Bool: Node.Base
---@field type "bool"
---@field value boolean

---@alias Node
--- | Node.Ident
--- | Node.Number
--- | Node.String
--- | Node.Bool
--- | Node.If
--- | Node.While
--- | Node.Local
--- | Node.Block

---@param tokens Token[]
local function parse(tokens)
	local i, len = 1, #tokens

	---@param t string
	local function consume(t)
		local token = tokens[i]
		if token and token.type == t then
			i = i + 1
			return token
		end
	end

	local ident = function()
		return consume("ident") --[[@as Token.Ident]]
	end

	local number = function()
		return consume("number") --[[@as Token.Number]]
	end

	local string = function()
		return consume("string") --[[@as Token.String]]
	end

	local consumeAtom = function()
		if consume("true") then return { type = "bool", value = true } end
		if consume("false") then return { type = "bool", value = false } end
		return ident() or number() or string() --[[@as Node?]]
	end

	---@return Node?
	local consumeExpr = function()
		return consumeAtom()
	end

	local consumeStmt

	---@param start "then" | "repeat" | "do" | nil
	---@param finish "end" | "until"
	---@return Node.Block?
	local function consumeBlock(start, finish)
		if start and not consume(start) then
			return
		end

		local stmts = {}
		while true do
			assert(i <= len, "expected '" .. finish .. "'")
			if consume(finish) then break end
			stmts[#stmts + 1] = assert(consumeStmt())
		end

		return { type = "block", body = stmts }
	end

	---@return Node?
	function consumeStmt()
		if consume("if") then
			local e = assert(consumeExpr(), "expected expression")
			local t = assert(consumeBlock("then", "end"), "expected 'then'")
			return { type = "if", cond = e, body = t, elseifs = {} }
		end

		if consume("while") then
			local e = assert(consumeExpr(), "expected expression")
			local b = assert(consumeBlock("do", "end"), "expected 'do'")
			return { type = "while", cond = e, body = b }
		end

		if consume("local") then
			local idents = {}
			while true do
				local i = assert(ident(), "expected identifier")
				idents[#idents + 1] = i.value
				if not consume(",") then break end
			end

			local exprs = {}
			while true do
				local expr = assert(consumeExpr(), "expected expression")
				exprs[#exprs + 1] = expr
				if not consume(",") then break end
			end

			return { type = "local", idents = idents, exprs = exprs }
		end
	end

	local stmts = {}
	while i <= len do
		stmts[#stmts + 1] = assert(consumeStmt(), "expected statement")
	end

	return { type = "block", body = stmts }
end

---@param node Node
local function display(node)
	if node.type == "ident" then
		return node.value
	elseif node.type == "bool" then
		return tostring(node.value)
	elseif node.type == "block" then
		local out = {}
		for _, stmt in ipairs(node.body) do
			out[#out + 1] = display(stmt)
		end

		return table.concat(out, "\n")
	elseif node.type == "if" then
		if #node.elseifs > 0 then
			error("fuck")
		end

		return string.format("if %s then\n%s\nend", display(node.cond), display(node.body))
	elseif node.type == "while" then
		return string.format("while %s do\n%s\nend", display(node.cond), display(node.body))
	end

	error("unexpected node type: " .. node.type)
end

print(display(parse(lex("while true do local x = 2; end"))))

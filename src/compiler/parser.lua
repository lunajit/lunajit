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

---@class Node.Break: Node.Base
---@field type "break"

---@class Node.Goto: Node.Base
---@field type "goto"
---@field label string

---@class Node.Assign: Node.Base
---@field type "assign"
---@field idents string[]
---@field exprs Node[]

---@alias Node
--- | Node.Ident
--- | Node.Number
--- | Node.String
--- | Node.Bool
--- | Node.If
--- | Node.While
--- | Node.Local
--- | Node.Block
--- | Node.Break
--- | Node.Goto
--- | Node.Assign

---@param tokens Token[]
local function parse(tokens)
	local i, len = 1, #tokens

	local function formatMessage(message)
		local token = tokens[i - 1]
		return message .. " at (" .. token.span[1] .. ", " .. token.span[2] .. ")"
	end

	-- Wrapping error rather than dealing with pcall overhead
	local _error = error

	---@param message string
	---@param level integer?
	local function error(message, level)
		_error(formatMessage(message), level)
	end

	---@generic T
	---@param cond T
	---@param message string
	local function assert(cond, message)
		if not cond then
			_error(formatMessage(message), 0)
		end

		return cond
	end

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
	local consumeBlock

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
			local stmt = consumeStmt()
			if stmt then
				stmts[#stmts + 1] = stmt
			end
		end

		return { type = "block", body = stmts }
	end

	local function consumeIfBody()
		local stmts = {}
		while true do
			assert(i <= len, "expected block terminator")
			local t = tokens[i]
			if t and (t.type == "end" or t.type == "elseif" or t.type == "else") then
				return { type = "block", body = stmts }
			end
			local stmt = consumeStmt()
			if stmt then
				stmts[#stmts + 1] = stmt
			end
		end
	end

	---@return Node?
	function consumeStmt()
		while consume(";") do end
		if consume("if") then
			local cond = assert(consumeExpr(), "expected expression")
			assert(consume("then"), "expected 'then'")
			local body = consumeIfBody()
			local elseifs = {}
			while consume("elseif") do
				local econd = assert(consumeExpr(), "expected expression")
				assert(consume("then"), "expected 'then'")
				local ebody = consumeIfBody()
				elseifs[#elseifs + 1] = { cond = econd, body = ebody }
			end
			if consume("else") then
				local ebody = consumeIfBody()
				elseifs[#elseifs + 1] = { cond = nil, body = ebody }
			end
			assert(consume("end"), "expected 'end'")
			return { type = "if", cond = cond, body = body, elseifs = elseifs }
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

			assert(consume("="), "expected '='")

			local exprs = {}
			while true do
				local expr = assert(consumeExpr(), "expected expression")
				exprs[#exprs + 1] = expr
				if not consume(",") then break end
			end

			return { type = "local", idents = idents, exprs = exprs }
		end

		-- Assignment (non-local): peek at ident before consuming
		local current = tokens[i]
		if current and current.type == "ident" then
			local next = tokens[i + 1]
			if next and (next.type == "=" or next.type == ",") then
				local idents = { assert(ident(), "expected identifier").value }
				while consume(",") do
					local id = assert(ident(), "expected identifier")
					idents[#idents + 1] = id.value
				end

				assert(consume("="), "expected '='")

				local exprs = {}
				while true do
					local expr = assert(consumeExpr(), "expected expression")
					exprs[#exprs + 1] = expr
					if not consume(",") then break end
				end

				return { type = "assign", idents = idents, exprs = exprs }
			end
		end

		if consume("break") then
			return { type = "break" }
		end

		if consume("goto") then
			local label = assert(ident(), "expected label after 'goto'")
			return { type = "goto", label = label.value }
		end

		if i <= len then
			error("unexpected token: " .. tokens[i].type)
		end
	end

	local stmts = {}
	while i <= len do
		local stmt = consumeStmt()
		if stmt then
			stmts[#stmts + 1] = stmt
		end
	end

	return { type = "block", body = stmts }
end

return parse

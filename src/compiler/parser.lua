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
---@field vars Node[]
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
---@field vars Node[]
---@field exprs Node[]

---@class Node.Binary: Node.Base
---@field lhs Node
---@field rhs Node

---@class Node.Or: Node.Binary
---@field type "or"

---@class Node.And: Node.Binary
---@field type "and"

---@class Node.Lt: Node.Binary
---@field type "<"

---@class Node.Gt: Node.Binary
---@field type ">"

---@class Node.Le: Node.Binary
---@field type "<="

---@class Node.Ge: Node.Binary
---@field type ">="

---@class Node.Ne: Node.Binary
---@field type "~="

---@class Node.Eq: Node.Binary
---@field type "=="

---@class Node.Bor: Node.Binary
---@field type "|"

---@class Node.Bxor: Node.Binary
---@field type "~"

---@class Node.Band: Node.Binary
---@field type "&"

---@class Node.Shl: Node.Binary
---@field type "<<"

---@class Node.Shr: Node.Binary
---@field type ">>"

---@class Node.Concat: Node.Binary
---@field type ".."

---@class Node.Add: Node.Binary
---@field type "+"

---@class Node.Sub: Node.Binary
---@field type "-"

---@class Node.Mul: Node.Binary
---@field type "*"

---@class Node.Div: Node.Binary
---@field type "/"

---@class Node.Mod: Node.Binary
---@field type "%"

---@class Node.Pow: Node.Binary
---@field type "^"

---@class Node.Nil: Node.Base
---@field type "nil"

---@class Node.Vararg: Node.Base
---@field type "vararg"

---@class Node.Return: Node.Base
---@field type "return"
---@field exprs Node[]

---@class Node.Repeat: Node.Base
---@field type "repeat"
---@field cond Node
---@field body Node

---@class Node.Field
---@field key Node?               -- for [expr] = value
---@field value Node
---@field name string?             -- for name = value

---@class Node.Table: Node.Base
---@field type "table"
---@field fields Node.Field[]

---@class Node.Func: Node.Base
---@field type "func"
---@field params string[]
---@field vararg boolean
---@field body Node

---@class Node.Dot: Node.Base
---@field type "dot"
---@field prefix Node
---@field field string

---@class Node.Index: Node.Base
---@field type "index"
---@field prefix Node
---@field key Node

---@class Node.Call: Node.Base
---@field type "call"
---@field prefix Node
---@field args Node[]
---@field method string?

---@class Node.Not: Node.Base
---@field type "not"
---@field rhs Node

---@class Node.Unm: Node.Base
---@field type "unm"
---@field rhs Node

---@class Node.Len: Node.Base
---@field type "len"
---@field rhs Node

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
--- | Node.Or
--- | Node.And
--- | Node.Lt
--- | Node.Gt
--- | Node.Le
--- | Node.Ge
--- | Node.Ne
--- | Node.Eq
--- | Node.Bor
--- | Node.Bxor
--- | Node.Band
--- | Node.Shl
--- | Node.Shr
--- | Node.Concat
--- | Node.Add
--- | Node.Sub
--- | Node.Mul
--- | Node.Div
--- | Node.Mod
--- | Node.Pow
--- | Node.ForRange
--- | Node.ForIter
--- | Node.Nil
--- | Node.Vararg
--- | Node.Return
--- | Node.Repeat
--- | Node.Table
--- | Node.Func
--- | Node.Dot
--- | Node.Index
--- | Node.Call
--- | Node.Not
--- | Node.Unm
--- | Node.Len

local span = require("lj.compiler.span")

---@format disable-next
local operators = {
	["or"]  = { prec = 1 }, ["and"] = { prec = 2 },
	["<"]   = { prec = 3 }, [">"]   = { prec = 3 }, ["<="]  = { prec = 3 }, [">="]  = { prec = 3 }, ["~="]  = { prec = 3 }, ["=="]  = { prec = 3 },
	["|"] = { prec = 4 },
	["~"]  = { prec = 5 },
	["&"]   = { prec = 6 },
	["<<"]  = { prec = 7 }, [">>"]  = { prec = 7 },
	[".."]  = { prec = 8, right = true },
	["+"]   = { prec = 9 }, ["-"]   = { prec = 9 },
	["*"]   = { prec = 10 }, ["/"]   = { prec = 10 }, ["%"]   = { prec = 10 },
	["^"]   = { prec = 12, right = true },
}

---@param tokens Token[]
---@param src string
local function parse(tokens, src)
	local i, len = 1, #tokens

	local function formatMessage(message)
		local token = tokens[i - 1]
		local pos = span.resolve(token.span, src).start
		return string.format("%s at line %d, col %d", message, pos.line, pos.col)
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

	---@param t string
	local function peek(t)
		local token = tokens[i]
		return token and token.type == t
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

	---@return Node?
	local consumeExpr

	local consumeAtom

	---@return Node?
	local function parseUnary()
		if consume("-") then return { type = "unm", rhs = parseUnary() } end
		if consume("not") then return { type = "not", rhs = parseUnary() } end
		if consume("#") then return { type = "len", rhs = parseUnary() } end
		return consumeAtom()
	end

	---@return Node
	local consumePrefix

	---@return Node.Func
	local parseFuncBody

	consumeAtom = function()
		if consume("true") then return { type = "bool", value = true } end
		if consume("false") then return { type = "bool", value = false } end
		if consume("nil") then return { type = "nil" } end
		if consume("...") then return { type = "vararg" } end

		if consume("(") then
			local e = consumeExpr()
			assert(consume(")"), "expected ')'")
			return e
		end

		if consume("{") then
			local fields = {}
			while not consume("}") do
				if consume("[") then
					local key = assert(consumeExpr(), "expected expression")
					assert(consume("]"), "expected ']'")
					assert(consume("="), "expected '='")
					local value = assert(consumeExpr(), "expected expression")
					fields[#fields + 1] = { key = key, value = value }
				elseif peek("ident") then
					local saved = i
					local name = assert(ident(), "expected identifier")
					if consume("=") then
						local value = assert(consumeExpr(), "expected expression")
						fields[#fields + 1] = { name = name.value, value = value }
					else
						i = saved
						local value = assert(consumeExpr(), "expected expression")
						fields[#fields + 1] = { value = value }
					end
				else
					local value = assert(consumeExpr(), "expected expression")
					fields[#fields + 1] = { value = value }
				end
				if not consume(",") and not consume(";") then
					assert(consume("}"), "expected '}' or separator")
					break
				end
			end
			return { type = "table", fields = fields }
		end

		if consume("function") then
			return parseFuncBody()
		end

		return ident() or number() or string() --[[@as Node?]]
	end

	consumePrefix = function()
		local node = parseUnary()
		if not node then return nil end
		while true do
			if consume(".") then
				local field = assert(ident(), "expected field name")
				node = { type = "dot", prefix = node, field = field.value }
			elseif consume("[") then
				local key = assert(consumeExpr(), "expected expression")
				assert(consume("]"), "expected ']'")
				node = { type = "index", prefix = node, key = key }
			elseif consume("(") then
				local args = {}
				if not consume(")") then
					while true do
						args[#args + 1] = assert(consumeExpr(), "expected expression")
						if not consume(",") then break end
					end
					assert(consume(")"), "expected ')'")
				end
				node = { type = "call", prefix = node, args = args }
			elseif consume(":") then
				local method = assert(ident(), "expected method name")
				assert(consume("("), "expected '('")
				local args = {}
				if not consume(")") then
					while true do
						args[#args + 1] = assert(consumeExpr(), "expected expression")
						if not consume(",") then break end
					end
					assert(consume(")"), "expected ')'")
				end
				node = { type = "call", prefix = node, method = method.value, args = args }
			else
				break
			end
		end
		return node
	end

	---@param minPrec integer?
	---@return Node?
	local function parseExpr(minPrec)
		minPrec = minPrec or 0

		local lhs = consumePrefix()
		if not lhs then return nil end
		while true do
			local tok = tokens[i]
			local op = tok and operators[tok.type]
			if not op or op.prec < minPrec then break end

			i = i + 1

			lhs = {
				type = tok.type,
				lhs = lhs,
				rhs = parseExpr(op.right and op.prec or (op.prec + 1)),
			}
		end

		return lhs
	end

	consumeExpr = function()
		return parseExpr()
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

	parseFuncBody = function()
		assert(consume("("), "expected '('")
		local params = {}
		local vararg = false
		while not consume(")") do
			if consume("...") then
				vararg = true
				assert(consume(")"), "expected ')' after '...'")
				break
			end
			local p = assert(ident(), "expected parameter name")
			params[#params + 1] = p.value
			if not consume(",") then
				assert(consume(")"), "expected ')'")
				break
			end
		end
		local body = assert(consumeBlock(nil, "end"), "expected function body")
		return { type = "func", params = params, vararg = vararg, body = body }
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
			if consume("function") then
				local name = assert(ident(), "expected function name")
				local funcNode = parseFuncBody()
				return { type = "local", vars = { { type = "ident", value = name.value } }, exprs = { funcNode } }
			end
			local vars = {}
			while true do
				local id = assert(ident(), "expected identifier")
				vars[#vars + 1] = { type = "ident", value = id.value }
				if not consume(",") then break end
			end

			if consume("=") then
				local exprs = {}
				while true do
					local expr = assert(consumeExpr(), "expected expression")
					exprs[#exprs + 1] = expr
					if not consume(",") then break end
				end
				return { type = "local", vars = vars, exprs = exprs }
			end

			return { type = "local", vars = vars, exprs = {} }
		end

		-- Function call as statement (must be checked before assignment)
		if peek("ident") or peek("(") then
			local saved = i
			local node = consumePrefix()
			if node.type == "call" then
				return node
			end
			i = saved
		end

		if peek("ident") then
			local vars = {}
			while true do
				vars[#vars + 1] = consumePrefix()
				if not consume(",") then break end
			end

			assert(consume("="), "expected '='")

			local exprs = {}
			while true do
				local expr = assert(consumeExpr(), "expected expression")
				exprs[#exprs + 1] = expr
				if not consume(",") then break end
			end

			return { type = "assign", vars = vars, exprs = exprs }
		end

		if consume("function") then
			local name = assert(ident(), "expected function name")
			local vars = { { type = "ident", value = name.value } }
			local selfParam = false
			while true do
				if consume(".") then
					local field = assert(ident(), "expected field name")
					vars[#vars] = { type = "dot", prefix = vars[#vars], field = field.value }
				elseif consume(":") then
					local method = assert(ident(), "expected method name")
					vars[#vars] = { type = "dot", prefix = vars[#vars], field = method.value }
					selfParam = true
					break
				else
					break
				end
			end
			local funcNode = parseFuncBody()
			if selfParam then
				table.insert(funcNode.params, 1, "self")
			end
			return { type = "assign", vars = vars, exprs = { funcNode } }
		end

		if consume("do") then
			return assert(consumeBlock(nil, "end"), "expected 'end'")
		end

		if consume("break") then
			return { type = "break" }
		end

		if consume("goto") then
			local label = assert(ident(), "expected label after 'goto'")
			return { type = "goto", label = label.value }
		end

		if consume("return") then
			local exprs = {}
			while true do
				local e = consumeExpr()
				if not e then break end
				exprs[#exprs + 1] = e
				if not consume(",") then break end
			end
			return { type = "return", exprs = exprs }
		end

		if consume("repeat") then
			local b = assert(consumeBlock(nil, "until"), "expected 'until'")
			local cond = assert(consumeExpr(), "expected expression")
			return { type = "repeat", cond = cond, body = b }
		end

		if consume("for") then
			local first = assert(ident(), "expected identifier")
			if consume("=") then
				-- numeric for: name = start, finish[, step]
				local start = assert(consumeExpr(), "expected expression")
				assert(consume(","), "expected ','")
				local finishVal = assert(consumeExpr(), "expected expression")
				local step = nil
				if consume(",") then
					step = assert(consumeExpr(), "expected expression")
				end
				local body = assert(consumeBlock("do", "end"), "expected 'do'")
				return {
					type = "ifor",
					idents = { first.value },
					start = start,
					finish = finishVal,
					step = step,
					body =
						body
				}
			else
				-- generic for: namelist in explist
				local idents = { first.value }
				while consume(",") do
					idents[#idents + 1] = assert(ident(), "expected identifier").value
				end
				assert(consume("in"), "expected 'in'")
				local exprs = {}
				while true do
					local e = assert(consumeExpr(), "expected expression")
					exprs[#exprs + 1] = e
					if not consume(",") then break end
				end
				local body = assert(consumeBlock("do", "end"), "expected 'do'")
				return { type = "tfor", idents = idents, exprs = exprs, body = body }
			end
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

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

---@class Node.Label: Node.Base
---@field type "label"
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
---@field key Node?
---@field value Node
---@field name string?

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
--- | Node.Label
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

local _error = error

local Parser = {}
Parser.__index = Parser

function Parser:new(tokens, src)
	return setmetatable({
		tokens = tokens,
		src = src,
		i = 1,
		len = #tokens,
	}, Parser)
end

function Parser:_formatMessage(message)
	local token = self.tokens[self.i - 1] or self.tokens[self.i]
	local pos = token and span.resolve(token.s, token.e, self.src).start or { line = "?", col = "?" }
	return string.format("%s at line %d, col %d", message, pos.line, pos.col)
end

function Parser:_error(message, level)
	_error(self:_formatMessage(message), level)
end

function Parser:assert(cond, message)
	if not cond then
		self:_error(message, 0)
	end
	return cond
end

function Parser:consume(t)
	local token = self.tokens[self.i]
	if token and token.type == t then
		self.i = self.i + 1
		return token
	end
end

function Parser:peek(t)
	local token = self.tokens[self.i]
	return token and token.type == t
end

function Parser:ident()
	return self:consume("ident") --[[@as Token.Ident]]
end

function Parser:number()
	return self:consume("number") --[[@as Token.Number]]
end

function Parser:string()
	return self:consume("string") --[[@as Token.String]]
end

function Parser:separated(fn)
	local items = {}
	while true do
		local item = fn(self)
		if not item then break end
		items[#items + 1] = item
		if not self:consume(",") then break end
	end
	return items
end

function Parser:delimited(fn)
	local items = {}
	if not self:consume(")") then
		items = self:separated(fn)
		self:assert(self:consume(")"), "expected ')'")
	end
	return items
end

--- Expression parsers (used as `separated` methods)
function Parser:exprParser()
	return self:assert(self:consumeExpr(), "expected expression")
end

function Parser:optExprParser()
	return self:consumeExpr()
end

function Parser:identParser()
	return { type = "ident", value = self:assert(self:ident(), "expected identifier").value }
end

function Parser:parseUnary()
	if self:consume("-") then return { type = "unm", rhs = self:consumePrefix() } end
	if self:consume("not") then return { type = "not", rhs = self:consumePrefix() } end
	if self:consume("#") then return { type = "len", rhs = self:consumePrefix() } end
	return self:consumeAtom()
end

function Parser:consumeAtom()
	if self:consume("true") then return { type = "bool", value = true } end
	if self:consume("false") then return { type = "bool", value = false } end
	if self:consume("nil") then return { type = "nil" } end
	if self:consume("...") then return { type = "vararg" } end

	if self:consume("(") then
		local e = self:consumeExpr()
		self:assert(self:consume(")"), "expected ')'")
		return e
	end

	if self:consume("{") then
		local fields = {}
		while not self:consume("}") do
			if self:consume("[") then
				local key = self:assert(self:consumeExpr(), "expected expression")
				self:assert(self:consume("]"), "expected ']'")
				self:assert(self:consume("="), "expected '='")
				local value = self:assert(self:consumeExpr(), "expected expression")
				fields[#fields + 1] = { key = key, value = value }
			elseif self:peek("ident") then
				local saved = self.i
				local name = self:assert(self:ident(), "expected identifier")
				if self:consume("=") then
					local value = self:assert(self:consumeExpr(), "expected expression")
					fields[#fields + 1] = { name = name.value, value = value }
				else
					self.i = saved
					local value = self:assert(self:consumeExpr(), "expected expression")
					fields[#fields + 1] = { value = value }
				end
			else
				local value = self:assert(self:consumeExpr(), "expected expression")
				fields[#fields + 1] = { value = value }
			end
			if not self:consume(",") and not self:consume(";") then
				self:assert(self:consume("}"), "expected '}' or separator")
				break
			end
		end
		return { type = "table", fields = fields }
	end

	if self:consume("function") then
		return self:parseFuncBody()
	end

	return self:ident() or self:number() or self:string() --[[@as Node?]]
end

function Parser:consumePrefix()
	local node = self:parseUnary()
	if not node then return nil end
	while true do
		if self:consume(".") then
			local field = self:assert(self:ident(), "expected field name")
			node = { type = "dot", prefix = node, field = field.value }
		elseif self:consume("[") then
			local key = self:assert(self:consumeExpr(), "expected expression")
			self:assert(self:consume("]"), "expected ']'")
			node = { type = "index", prefix = node, key = key }
		elseif self:consume("(") then
			local args = self:delimited(self.exprParser)
			node = { type = "call", prefix = node, args = args }
		elseif self:consume(":") then
			local method = self:assert(self:ident(), "expected method name")
			self:assert(self:consume("("), "expected '('")
			local args = self:delimited(self.exprParser)
			node = { type = "call", prefix = node, method = method.value, args = args }
		else
			break
		end
	end
	return node
end

function Parser:parseExpr(minPrec)
	minPrec = minPrec or 0
	local lhs = self:consumePrefix()
	if not lhs then return nil end
	while true do
		local tok = self.tokens[self.i]
		local op = tok and operators[tok.type]
		if not op or op.prec < minPrec then break end
		self.i = self.i + 1
		lhs = {
			type = tok.type,
			lhs = lhs,
			rhs = self:parseExpr(op.right and op.prec or (op.prec + 1)),
		}
	end
	return lhs
end

function Parser:consumeExpr()
	return self:parseExpr()
end

function Parser:parseFuncBody()
	self:assert(self:consume("("), "expected '('")
	local params = {}
	local vararg = false
	while not self:consume(")") do
		if self:consume("...") then
			vararg = true
			self:assert(self:consume(")"), "expected ')' after '...'")
			break
		end
		local p = self:assert(self:ident(), "expected parameter name")
		params[#params + 1] = p.value
		if not self:consume(",") then
			self:assert(self:consume(")"), "expected ')'")
			break
		end
	end
	local body = self:assert(self:consumeBlock(nil, "end"), "expected function body")
	return { type = "func", params = params, vararg = vararg, body = body }
end

function Parser:consumeBlock(start, finish)
	if start and not self:consume(start) then return end
	local stmts = {}
	while true do
		while self:consume(";") do end
		self:assert(self.i <= self.len, "expected '" .. finish .. "'")
		if self:consume(finish) then break end
		local stmt = self:consumeStmt()
		if stmt then stmts[#stmts + 1] = stmt end
	end
	return { type = "block", body = stmts }
end

function Parser:consumeIfBody()
	local stmts = {}
	while true do
		while self:consume(";") do end
		self:assert(self.i <= self.len, "expected block terminator")
		local t = self.tokens[self.i]
		if t and (t.type == "end" or t.type == "elseif" or t.type == "else") then
			return { type = "block", body = stmts }
		end
		local stmt = self:consumeStmt()
		if stmt then stmts[#stmts + 1] = stmt end
	end
end

function Parser:consumeStmt()
	while self:consume(";") do end
	if self:consume("if") then
		local cond = self:assert(self:consumeExpr(), "expected expression")
		self:assert(self:consume("then"), "expected 'then'")
		local body = self:consumeIfBody()
		local elseifs = {}
		while self:consume("elseif") do
			local econd = self:assert(self:consumeExpr(), "expected expression")
			self:assert(self:consume("then"), "expected 'then'")
			local ebody = self:consumeIfBody()
			elseifs[#elseifs + 1] = { cond = econd, body = ebody }
		end
		if self:consume("else") then
			local ebody = self:consumeIfBody()
			elseifs[#elseifs + 1] = { cond = nil, body = ebody }
		end
		self:assert(self:consume("end"), "expected 'end'")
		return { type = "if", cond = cond, body = body, elseifs = elseifs }
	end

	if self:consume("while") then
		local e = self:assert(self:consumeExpr(), "expected expression")
		local b = self:assert(self:consumeBlock("do", "end"), "expected 'do'")
		return { type = "while", cond = e, body = b }
	end

	if self:consume("local") then
		if self:consume("function") then
			local name = self:assert(self:ident(), "expected function name")
			local funcNode = self:parseFuncBody()
			return { type = "local", vars = { { type = "ident", value = name.value } }, exprs = { funcNode } }
		end
		local vars = self:separated(self.identParser)
		if self:consume("=") then
			local exprs = self:separated(self.exprParser)
			return { type = "local", vars = vars, exprs = exprs }
		end
		return { type = "local", vars = vars, exprs = {} }
	end

	if self:peek("ident") or self:peek("(") then
		local saved = self.i
		local node = self:consumePrefix()
		if node.type == "call" then return node end
		self.i = saved
	end

	if self:peek("ident") then
		local vars = {}
		while true do
			vars[#vars + 1] = self:consumePrefix()
			if not self:consume(",") then break end
		end
		self:assert(self:consume("="), "expected '='")
		local exprs = self:separated(self.exprParser)
		return { type = "assign", vars = vars, exprs = exprs }
	end

	if self:consume("function") then
		local name = self:assert(self:ident(), "expected function name")
		local vars = { { type = "ident", value = name.value } }
		local selfParam = false
		while true do
			if self:consume(".") then
				local field = self:assert(self:ident(), "expected field name")
				vars[#vars] = { type = "dot", prefix = vars[#vars], field = field.value }
			elseif self:consume(":") then
				local method = self:assert(self:ident(), "expected method name")
				vars[#vars] = { type = "dot", prefix = vars[#vars], field = method.value }
				selfParam = true
				break
			else
				break
			end
		end
		local funcNode = self:parseFuncBody()
		if selfParam then table.insert(funcNode.params, 1, "self") end
		return { type = "assign", vars = vars, exprs = { funcNode } }
	end

	if self:consume("do") then
		return self:assert(self:consumeBlock(nil, "end"), "expected 'end'")
	end

	if self:consume("break") then
		return { type = "break" }
	end

	if self:consume("goto") then
		local label = self:assert(self:ident(), "expected label after 'goto'")
		return { type = "goto", label = label.value }
	end

	local labelTok = self:consume("label")
	if labelTok then
		return { type = "label", label = labelTok.value }
	end

	if self:consume("return") then
		local exprs = self:separated(self.optExprParser)
		return { type = "return", exprs = exprs }
	end

	if self:consume("repeat") then
		local b = self:assert(self:consumeBlock(nil, "until"), "expected 'until'")
		local cond = self:assert(self:consumeExpr(), "expected expression")
		return { type = "repeat", cond = cond, body = b }
	end

	if self:consume("for") then
		local first = self:assert(self:ident(), "expected identifier")
		if self:consume("=") then
			local start = self:assert(self:consumeExpr(), "expected expression")
			self:assert(self:consume(","), "expected ','")
			local finishVal = self:assert(self:consumeExpr(), "expected expression")
			local step = nil
			if self:consume(",") then step = self:assert(self:consumeExpr(), "expected expression") end
			local body = self:assert(self:consumeBlock("do", "end"), "expected 'do'")
			return { type = "ifor", idents = { first.value }, start = start, finish = finishVal, step = step, body = body }
		else
			local idents = { first.value }
			while self:consume(",") do
				idents[#idents + 1] = self:assert(self:ident(), "expected identifier").value
			end
			self:assert(self:consume("in"), "expected 'in'")
			local exprs = self:separated(self.exprParser)
			local body = self:assert(self:consumeBlock("do", "end"), "expected 'do'")
			return { type = "tfor", idents = idents, exprs = exprs, body = body }
		end
	end

	if self.i <= self.len then
		self:_error("unexpected token: " .. self.tokens[self.i].type)
	end
end

function Parser:parse()
	local stmts = {}
	while self.i <= self.len do
		local stmt = self:consumeStmt()
		if stmt then stmts[#stmts + 1] = stmt end
	end
	local block = { type = "block", body = stmts }
	return block
end

local validate

---@param tokens Token[]
---@param src string
local function parse(tokens, src)
	local block = Parser:new(tokens, src):parse()
	validate = validate or require("lj.compiler.validate")
	validate(block)
	return block
end

return parse

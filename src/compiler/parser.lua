local validate = require("lj.compiler.validate")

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
---@field isConst? boolean

---@class Node.Bool: Node.Base
---@field type "bool"
---@field value boolean

---@class Node.Break: Node.Base
---@field type "break"

---@class Node.Continue: Node.Base
---@field type "continue"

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
---@field compound? string  -- set for compound assignments like +=, -=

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

---@class Node.Ne: Node.Binary
---@field type "~="

---@class Node.FloorDiv: Node.Binary
---@field type "//"

---@class Node.AShr: Node.Binary
---@field type "~>>"

---@class Node.Ternary: Node.Base
---@field type "?:"
---@field cond Node
---@field consequent Node
---@field alternate Node

---@class Node.NilCoalesce: Node.Binary
---@field type "??"

---@class Node.BNot: Node.Base
---@field type "bnot"
---@field rhs Node

---@class Node.SafeDot: Node.Base
---@field type "safedot"
---@field prefix Node
---@field field string

---@class Node.SafeIndex: Node.Base
---@field type "safeindex"
---@field prefix Node
---@field key Node

---@class Node.SafeCall: Node.Base
---@field type "safecall"
---@field prefix Node
---@field args Node[]
---@field method string?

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
---@field varargName string?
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
--- | Node.Continue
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
--- | Node.FloorDiv
--- | Node.AShr
--- | Node.Ternary
--- | Node.NilCoalesce
--- | Node.BNot
--- | Node.SafeDot
--- | Node.SafeIndex
--- | Node.SafeCall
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

local sub, find = string.sub, string.find

---@format disable-next
local operators = {
	["or"]  = { prec = 1     }, ["and"]  = { prec = 2     }, ["||"]   = { prec = 1     }, ["&&"]  = { prec = 2      },
	["<"]   = { prec = 3     }, [">"]   = { prec = 3     }, ["<="]   = { prec = 3     }, [">="]  = { prec = 3      }, ["~="]  = { prec = 3     }, ["!="] = { prec = 3     }, ["=="] = { prec = 3      },
	["?"]   = { prec = 3.5, ternary = true, right = true },
	["|"]   = { prec = 4     },
	["~"]   = { prec = 5     },
	["&"]   = { prec = 6     },
	["<<"]  = { prec = 7     }, [">>"]  = { prec = 7     }, ["~>>"]  = { prec = 7      },
	["??"]  = { prec = 7.5   },
	[".."]  = { prec = 8,     right = true },
	["+"]   = { prec = 9     }, ["-"]   = { prec = 9     },
	["*"]   = { prec = 10    }, ["/"]   = { prec = 10    }, ["//"]   = { prec = 10     }, ["%"]  = { prec = 10     },
	["^"]   = { prec = 12,    right = true },
}

local customaryAlias = { ["||"] = "or", ["&&"] = "and", ["!="] = "~=" }

local compoundOp = {
	["+="] = "+", ["-="] = "-", ["*="] = "*", ["/="] = "/", ["//="] = "//",
	["%="] = "%", ["&="] = "&", ["|="] = "|", ["~="] = "~", ["<<="] = "<<",
	[">>="] = ">>", ["~>>="] = "~>>", ["..="] = "..",
}

-- The parser is recursive descent, so a pathological source nests one Lua
-- call (and, when the compiler itself has been compiled by the JIT, one C
-- stack frame) per level.  The VM's stack budget catches the Lua case, but it
-- cannot protect a JIT-compiled compiler's C stack, and the resulting signal
-- is uncatchable.  Bound the structural recursion explicitly; the limit is
-- generous compared with LuaJIT's own 200-level syntax limit, while leaving
-- room for the several calls each level makes.
local MAX_DEPTH = 600

local Parser = {}
Parser.__index = Parser

function Parser:new(tokens, src)
	return setmetatable({
		tokens = tokens,
		src = src,
		i = 1,
		len = #tokens,
		depth = 0,
	}, Parser)
end

--- Enters one structural nesting level, refusing the chunk when the parser
--- would recurse deeper than MAX_DEPTH.  Every caller must pair this with
--- `leave` on the success path; an error unwinds the parser object itself.
function Parser:enter()
	local depth = self.depth + 1
	if depth > MAX_DEPTH then
		self:_error("chunk has too many nested levels", 0)
	end
	self.depth = depth
end

function Parser:leave()
	self.depth = self.depth - 1
end

function Parser:_formatMessage(message)
	local token = self.tokens[self.i - 1] or self.tokens[self.i]
	local pos = token and span.resolve(token.s, token.e, self.src).start or { line = "?", col = "?" }
	return string.format("%s at line %d, col %d", message, pos.line, pos.col)
end

function Parser:_error(message, level)
	error(self:_formatMessage(message), level)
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
	self:enter()
	local node
	if self:consume("-") then node = { type = "unm", rhs = self:consumePrefix() }
	elseif self:consume("not") or self:consume("!") then node = { type = "not", rhs = self:consumePrefix() }
	elseif self:consume("#") then node = { type = "len", rhs = self:consumePrefix() }
	elseif self:consume("~") then node = { type = "bnot", rhs = self:consumePrefix() }
	else node = self:consumeAtom() end
	self:leave()
	return node
end

--- Tokens that end a type annotation written at nesting depth zero.
--- The keywords are what bounds the damage from an odd annotation: they can
--- never continue a type, so it stops instead of eating a statement.
local typeStops = {
	["="] = true, [","] = true, [")"] = true, ["}"] = true, [";"] = true,
	["in"] = true, ["do"] = true, ["then"] = true, ["end"] = true,
	["local"] = true, ["return"] = true, ["if"] = true, ["while"] = true,
	["for"] = true, ["repeat"] = true, ["until"] = true, ["break"] = true,
	["goto"] = true, ["else"] = true, ["elseif"] = true,
}

--- How a token moves the type-nesting depth.  `>>` is a single token (a
--- shift), so `map<string, list<number>>` closes two levels at once; without
--- that the annotation never returns to depth zero and swallows the line.
local typeDepth = {
	["<"] = 1, ["("] = 1, ["["] = 1, ["{"] = 1, ["<<"] = 2,
	[">"] = -1, [")"] = -1, ["]"] = -1, ["}"] = -1, [">>"] = -2,
}

--- Consumes a `: type` annotation and returns its source text.
---
--- Types are documentation: the parser records the text and nothing reads it,
--- so the grammar only has to be forgiving enough to find where the type ends.
--- `<`, `(`, `[` and `{` open a nested type, so commas inside `table<a, b>`
--- or a function type do not terminate it; at depth zero the annotation ends
--- at whatever follows a type in a declaration (`=`, `,`, `)`), at a statement
--- keyword, or at a line break -- the last one is what lets `local x: T` with
--- no initializer stop before the next statement.
---@return string?
function Parser:consumeTypeAnnotation()
	if not self:consume(":") then return nil end
	local first, last, depth = nil, nil, 0
	while true do
		local tok = self.tokens[self.i]
		if not tok then break end
		if depth == 0 and typeStops[tok.type] then break end
		-- A line break at depth zero ends the annotation, which is what lets
		-- `local x: T` with no initializer stop before the next statement.
		if depth == 0 and last and find(sub(self.src, last.e, tok.s - 1), "\n", 1, true) then break end
		local d = typeDepth[tok.type]
		if d then
			if depth + d < 0 then break end   -- the annotation's container closes here
			depth = depth + d
		end
		self.i = self.i + 1
		first = first or tok
		last = tok
	end
	if not first then return "" end
	return sub(self.src, first.s, last.e - 1)
end

--- One annotated name: `x` or `x: table<number, foo[]>`.
---@return Node
function Parser:parseAnnotatedName()
	local n = self:assert(self:ident(), "expected identifier")
	local node = { type = "ident", value = n.value }
	local ty = self:consumeTypeAnnotation()
	if ty then node.annotation = ty end
	return node
end

--- Identifiers separated by commas, each optionally annotated with a type.
---@return Node[]
function Parser:parseAnnotatedNames()
	local names = { self:parseAnnotatedName() }
	while self:consume(",") do
		names[#names + 1] = self:parseAnnotatedName()
	end
	return names
end

function Parser:consumeAtom()
	self:enter()
	local node = self:consumeAtomInner()
	self:leave()
	return node
end

function Parser:consumeAtomInner()
	if self:consume("true") then return { type = "bool", value = true } end
	if self:consume("false") then return { type = "bool", value = false } end
	if self:consume("nil") then return { type = "nil" } end
	if self:consume("...") then return { type = "vararg" } end

	if self:consume("(") then
		-- Parentheses re-enable ':' method calls inside a ternary branch.
		local outerTernary = self.ternary
		self.ternary = 0
		local e = self:consumeExpr()
		self.ternary = outerTernary
		self:assert(self:consume(")"), "expected ')'")
		-- Parentheses are not just grouping: they truncate a call or `...` to a
		-- single value, so the node has to remember it was wrapped.
		if e then e.paren = true end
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

	-- Short function: || -> expr  or  |params| -> (expr | do ... end)
	if self:consume("||") then
		self:assert(self:consume("->"), "expected '->'")
		if self:consume("do") then
			return { type = "func", params = {}, vararg = false, body = self:assert(self:consumeBlock(nil, "end"), "expected 'end'") }
		end
		local expr = self:assert(self:consumeExpr(), "expected expression")
		return { type = "func", params = {}, vararg = false, body = { type = "block", body = { { type = "return", exprs = { expr } } } } }
	end

	if self:consume("|") then
		local saved = self.i
		local params = self:separated(self.identParser)
		if not self:consume("|") then
			self.i = saved
		else
			self:assert(self:consume("->"), "expected '->'")
			local names = {}
			for _, p in ipairs(params) do names[#names + 1] = p.value end
			if self:consume("do") then
				return { type = "func", params = names, vararg = false, body = self:assert(self:consumeBlock(nil, "end"), "expected 'end'") }
			end
			local expr = self:assert(self:consumeExpr(), "expected expression")
			return { type = "func", params = names, vararg = false, body = { type = "block", body = { { type = "return", exprs = { expr } } } } }
		end
	end

	return self:ident() or self:number() or self:string() --[[@as Node?]]
end

function Parser:consumePrefix(noColon)
	local node = self:parseUnary()
	if not node then return nil end
	while true do
		if self:consume(".") then
			local field = self:assert(self:ident(), "expected field name")
			node = { type = "dot", prefix = node, field = field.value }
		elseif self:consume("?.") then
			if self:consume(":") then
				local method = self:assert(self:ident(), "expected method name")
				self:consume("?.")
				self:assert(self:consume("("), "expected '('")
				local args = self:delimited(self.exprParser)
				node = { type = "safecall", prefix = node, method = method.value, args = args }
			elseif self:consume("(") then
				local args = self:delimited(self.exprParser)
				node = { type = "safecall", prefix = node, args = args }
			elseif self:consume("[") then
				local key = self:assert(self:consumeExpr(), "expected expression")
				self:assert(self:consume("]"), "expected ']'")
				node = { type = "safeindex", prefix = node, key = key }
			else
				local field = self:assert(self:ident(), "expected field name")
				node = { type = "safedot", prefix = node, field = field.value }
			end
		elseif self:consume("[") then
			local key = self:assert(self:consumeExpr(), "expected expression")
			self:assert(self:consume("]"), "expected ']'")
			node = { type = "index", prefix = node, key = key }
		elseif self:consume("(") then
			local args = self:delimited(self.exprParser)
			node = { type = "call", prefix = node, args = args }
		elseif self:peek("{") or self:peek("string") then
			-- Lua's argument shorthand: `f{...}` and `f"..."` are `f({...})`
			-- and `f("...")`.  `X { foo = 5 }` is the ffi case that needs it.
			node = { type = "call", prefix = node, args = { self:consumeAtom() } }
		elseif not noColon and (self.ternary or 0) == 0 and self:consume(":") then
			local method = self:assert(self:ident(), "expected method name")
			if self:consume("(") then
				local args = self:delimited(self.exprParser)
				node = { type = "call", prefix = node, method = method.value, args = args }
			elseif self:peek("{") or self:peek("string") then
				node = { type = "call", prefix = node, method = method.value, args = { self:consumeAtom() } }
			else
				self:_error("expected '(' after method name")
			end
		else
			break
		end
	end
	return node
end

function Parser:parseExpr(minPrec)
	self:enter()
	minPrec = minPrec or 0
	local lhs = self:consumePrefix()
	if not lhs then self:leave() return nil end
	while true do
		local tok = self.tokens[self.i]
		local op = tok and operators[tok.type]
		if not op or op.prec < minPrec then break end
		local tokType = customaryAlias[tok.type] or tok.type

		if op.ternary then
			-- Inside a ternary consequent a ':' is the branch separator, never
			-- a method call, all the way down the nested expression.
			self.i = self.i + 1
			self.ternary = (self.ternary or 0) + 1
			local consequent = self:consumePrefix(true)
			while true do
				local t2 = self.tokens[self.i]
				if not t2 or t2.type == ":" then break end
				local op2 = operators[t2.type]
				if not op2 then break end
				self.i = self.i + 1
				consequent = {
					type = customaryAlias[t2.type] or t2.type,
					lhs = consequent,
					rhs = self:assert(self:parseExpr(op2.right and op2.prec or (op2.prec + 1)), "expected expression"),
				}
			end
			self.ternary = self.ternary - 1
			self:assert(self:consume(":"), "expected ':' for ternary")
			lhs = { type = "?:", cond = lhs, consequent = consequent, alternate = self:parseExpr() }
		else
			self.i = self.i + 1
			lhs = {
				type = tokType,
				lhs = lhs,
				rhs = self:assert(self:parseExpr(op.right and op.prec or (op.prec + 1)), "expected expression after '" .. tokType .. "'"),
			}
		end
	end
	self:leave()
	return lhs
end

function Parser:consumeExpr()
	return self:parseExpr()
end

function Parser:parseFuncBody()
	self:assert(self:consume("("), "expected '('")
	local params = {}
	local paramTypes
	local vararg = false
	local varargName = nil
	while not self:consume(")") do
		if self:consume("...") then
			vararg = true
			local nameTok = self:ident()
			if nameTok then
				varargName = nameTok.value
			end
			self:assert(self:consume(")"), "expected ')' after '...'")
			break
		end
		local p = self:assert(self:ident(), "expected parameter name")
		params[#params + 1] = p.value
		local ty = self:consumeTypeAnnotation()
		if ty then paramTypes = paramTypes or {}; paramTypes[#params] = ty end
		if not self:consume(",") then
			self:assert(self:consume(")"), "expected ')'")
			break
		end
	end
	local body = self:assert(self:consumeBlock(nil, "end"), "expected function body")
	return { type = "func", params = params, vararg = vararg, varargName = varargName,
		paramTypes = paramTypes, body = body }
end

--- Consumes statements until `isStop(parser)` reports the enclosing block's
--- terminator.  The terminator is left unconsumed; callers own it so
--- `consumeBlock` can report the expected token and `consumeIfBody` can stop
--- on any of `end`/`elseif`/`else`.
function Parser:consumeStmtsUntil(isStop, message)
	self:enter()
	local stmts = {}
	while true do
		while self:consume(";") do end
		self:assert(self.i <= self.len, message)
		if isStop(self) then break end
		local stmt = self:consumeStmt()
		if stmt then stmts[#stmts + 1] = stmt end
	end
	self:leave()
	return { type = "block", body = stmts }
end

function Parser:consumeBlock(start, finish)
	if start and not self:consume(start) then return end
	return self:consumeStmtsUntil(function(p) return p:consume(finish) end, "expected '" .. finish .. "'")
end

function Parser:consumeIfBody()
	return self:consumeStmtsUntil(function(p)
		local t = p.tokens[p.i]
		return t and (t.type == "end" or t.type == "elseif" or t.type == "else")
	end, "expected block terminator")
end

--- Parses `name` plus its optional `.field`/`:method` suffix.
--- `isLocal` names (`local function f`) take no suffix.
---@return Token.Ident name
---@return Node[] vars assignment targets, base ident first
---@return boolean selfParam whether a `:` method declared the implicit `self`
function Parser:parseFunctionName(isLocal)
	local name = self:assert(self:ident(), "expected function name")
	local vars = { { type = "ident", value = name.value } }
	local selfParam = false
	if not isLocal then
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
	end
	return name, vars, selfParam
end

function Parser:parseLocalFunction(isConst)
	local name = self:assert(self:ident(), "expected function name")
	local funcNode = self:parseFuncBody()
	-- `recursive`: the name is in scope inside its own body.
	return { type = "local", isConst = isConst or nil, recursive = true,
		vars = { { type = "ident", value = name.value } }, exprs = { funcNode } }
end

--- `@dec` ... `@dec` before a function declaration wraps the function value,
--- so `@dec local function f() end` is `local f = dec(function() end)` and
--- `@dec function t.f() end` is `t.f = dec(function() end)`.  The innermost
--- decorator (the one nearest the declaration) is applied first.
---@param decs Node[]
---@param isLocal boolean
---@return Node
function Parser:parseDecoratedFunction(decs, isLocal)
	local name, vars, selfParam = self:parseFunctionName(isLocal)
	local funcNode = self:parseFuncBody()
	if selfParam then table.insert(funcNode.params, 1, "self") end
	local expr = funcNode
	for i = #decs, 1, -1 do
		expr = { type = "call", prefix = decs[i], args = { expr } }
	end
	if isLocal then
		-- No `recursive`: the decorated name is not in scope inside the body,
		-- exactly as `local f = dec(function() end)` would leave it.
		return { type = "local", vars = { { type = "ident", value = name.value } }, exprs = { expr } }
	end
	return { type = "assign", vars = vars, exprs = { expr } }
end

function Parser:consumeStmtImpl()
	while self:consume(";") do end
	if self:consume("@") then
		local decs = {}
		while true do
			decs[#decs + 1] = self:assert(self:consumePrefix(), "expected decorator expression")
			if not self:consume("@") then break end
		end
		local isLocal = self:consume("local")
		self:assert(self:consume("function"), "a decorator must precede a function declaration")
		return self:parseDecoratedFunction(decs, isLocal)
	end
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
			return self:parseLocalFunction(false)
		end
		local vars = self:parseAnnotatedNames()
		if self:consume("=") then
			local exprs = self:separated(self.exprParser)
			return { type = "local", vars = vars, exprs = exprs }
		end
		return { type = "local", vars = vars, exprs = {} }
	end

	local constTok = self:consume("ident")
	if constTok and constTok.value == "const" then
		if self:consume("function") then
			return self:parseLocalFunction(true)
		end
		local vars = self:parseAnnotatedNames()
		if self:consume("=") then
			local exprs = self:separated(self.exprParser)
			return { type = "local", isConst = true, vars = vars, exprs = exprs }
		end
		return { type = "local", isConst = true, vars = vars, exprs = {} }
	end
	if constTok then self.i = self.i - 1 end

	local contTok = self:consume("ident")
	if contTok and contTok.value == "continue" then
		return { type = "continue" }
	end
	if contTok then self.i = self.i - 1 end

	if self:peek("ident") or self:peek("(") then
		local saved = self.i
		local node = self:consumePrefix()
		if node.type == "call" then return node end
		self.i = saved
	end

	if self:peek("ident") then
		local saved = self.i
		local vars = self:separated(function(s)
			return s:consumePrefix()
		end)
		if #vars == 0 then
			self.i = saved
		else
			local tok = self.tokens[self.i]
			if tok and compoundOp[tok.type] then
				self:consume(tok.type)
				return { type = "assign", vars = vars, exprs = self:separated(self.exprParser), compound = compoundOp[tok.type] }
			end
			self:assert(self:consume("="), "expected '='")
			local exprs = self:separated(self.exprParser)
			return { type = "assign", vars = vars, exprs = exprs }
		end
	end

	if self:consume("function") then
		local _, vars, selfParam = self:parseFunctionName(false)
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
		local first = self:parseAnnotatedName()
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
				idents[#idents + 1] = self:parseAnnotatedName().value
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

--- Every statement node gets the span of the tokens it was parsed from,
--- for the compiler's debug info (pc -> line/col tracebacks).
function Parser:consumeStmt()
	local s = self.tokens[self.i] and self.tokens[self.i].s
	local stmt = self:consumeStmtImpl()
	if stmt and s then
		local prev = self.tokens[self.i - 1]
		stmt.span = { s, prev and prev.e or s }
	end
	return stmt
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

---@param tokens Token[]
---@param src string
local function parse(tokens, src)
	local block = Parser:new(tokens, src):parse()
	block.src = src   -- codegen resolves span offsets against it
	validate(block)
	return block
end

return parse

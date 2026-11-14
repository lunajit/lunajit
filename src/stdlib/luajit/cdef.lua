-- lj — the C declaration parser behind require("ffi.luajit") (LuaJIT's
-- ffi.cdef).  It builds ctypes ONLY through the native constructors
-- (ffi.ptr, ffi.array, ffi.struct, ffi.union, ffi.fn): the VM is the single
-- layout engine, so no size/offset arithmetic lives here.
--
-- Supported: typedefs, struct/union definitions, references and forward
-- declarations, enums, function and variable declarations, function-pointer
-- typedefs, pointers, fixed arrays T[n], parenthesized/multiple declarators,
-- const/volatile/restrict, storage classes, the basic specifiers,
-- intN_t/uintN_t/size_t/ssize_t, and integer constant expressions.  LP64.
-- Loudly rejected: bitfields, VLAs, unsized arrays, attributes/packing,
-- variadic prototypes, initializers, anonymous members, recursive or
-- incomplete aggregate use, long double/complex/vector types.  Enums lower to
-- ffi.i32 and their members become integer constants.
local sub, M = string.sub, {}
local function floor(x) local i = x - x % 1 if i > x then i = i - 1 end return i end
local function trunc(x) local i = x - x % 1 if x < 0 and i ~= x then i = i + 1 end return i end
local function isAlpha(c) return (c >= "a" and c <= "z") or (c >= "A" and c <= "Z") or c == "_" end
local function isDigit(c) return c >= "0" and c <= "9" end
local function isAlnum(c) return isAlpha(c) or isDigit(c) end
local function isSpace(c) return c == " " or c == "\t" or c == "\n" or c == "\r" or c == "\v" or c == "\f" end
local function isHex(c) return isDigit(c) or (c >= "a" and c <= "f") or (c >= "A" and c <= "F") end
local function join(parts, sep)
	local out = ""
	for i = 1, #parts do out = out .. (i > 1 and sep or "") .. parts[i] end
	return out
end
-- C keywords that may never be a declarator name.  `bool` is a builtin here.
local C_KEYWORDS = {
	auto = true, ["break"] = true, case = true, char = true, const = true, continue = true,
	default = true, ["do"] = true, double = true, ["else"] = true, enum = true, extern = true,
	float = true, ["for"] = true, ["goto"] = true, ["if"] = true, inline = true, int = true, long = true,
	register = true, restrict = true, ["return"] = true, short = true, signed = true,
	sizeof = true, static = true, struct = true, switch = true, typedef = true,
	union = true, unsigned = true, void = true, volatile = true, ["while"] = true, bool = true,
	_Bool = true, _Complex = true, _Imaginary = true, _Atomic = true, _Alignas = true,
	_Alignof = true, _Generic = true, _Noreturn = true, _Static_assert = true,
	_Thread_local = true,
}
-- Extensions this front-end does not implement, named for a precise diagnostic.
local UNSUPPORTED = {
	__attribute__ = "attributes", __attribute = "attributes", __declspec = "attributes",
	__asm__ = "asm labels", __asm = "asm labels", __extension__ = "GNU extensions",
	__alignof__ = "alignment extensions", __typeof__ = "typeof", __typeof = "typeof", typeof = "typeof",
	__int8 = "MSVC fixed-width types", __int16 = "MSVC fixed-width types",
	__int32 = "MSVC fixed-width types", __int64 = "MSVC fixed-width types",
	__int128 = "128-bit integers", __int128_t = "128-bit integers", __uint128_t = "128-bit integers",
	__ptr32 = "pointer-size annotations", __ptr64 = "pointer-size annotations",
	__cdecl = "calling conventions", __fastcall = "calling conventions",
	__stdcall = "calling conventions", __thiscall = "calling conventions",
	__vectorcall = "calling conventions", __builtin_va_list = "va_list",
	__gnuc_va_list = "va_list", va_list = "va_list",
	_Complex = "complex types", complex = "complex types", _Imaginary = "complex types",
	__m128 = "vector types", __m128d = "vector types", __m128i = "vector types",
	__m256 = "vector types", __m256d = "vector types", __m256i = "vector types",
}
local MULTI_PUNCT = {
	["..."] = true, ["<<"] = true, [">>"] = true, ["<="] = true, [">="] = true,
	["=="] = true, ["!="] = true, ["&&"] = true, ["||"] = true, ["->"] = true,
	["++"] = true, ["--"] = true, ["+="] = true, ["-="] = true, ["*="] = true,
	["/="] = true, ["%="] = true, ["&="] = true, ["|="] = true, ["^="] = true,
	["<<="] = true, [">>="] = true, ["::"] = true,
}
local PUNCT_CHARS = "{}[]();,*=:+-/%&|^~!<>?#."
local SINGLE_PUNCT = {}
for i = 1, #PUNCT_CHARS do SINGLE_PUNCT[sub(PUNCT_CHARS, i, i)] = true end
local function posOf(tok, ctx)
	local where = " at line " .. tok.line .. ", column " .. tok.col
	if tok.kind == "eof" then return where .. " (at end of input)" end
	return where .. " (near '" .. tostring(tok.value) .. "')"
end
--- Tokenizes `src`; tokens carry 1-based line/column positions.
local function lex(src, ctx)
	local toks, i, line, col, n = {}, 1, 1, 1, #src
	local function advance(k)
		for _ = 1, k do
			if sub(src, i, i) == "\n" then line = line + 1 col = 1 else col = col + 1 end
			i = i + 1
		end
	end
	local function push(kind, value, l, c) toks[#toks + 1] = { kind = kind, value = value, line = l, col = c } end
	while i <= n do
		local c, sl, sc = sub(src, i, i), line, col
		if isSpace(c) then
			advance(1)
		elseif c == "/" and sub(src, i + 1, i + 1) == "/" then
			while i <= n and sub(src, i, i) ~= "\n" do advance(1) end
		elseif c == "/" and sub(src, i + 1, i + 1) == "*" then
			advance(2)
			local closed = false
			while i <= n do
				if sub(src, i, i) == "*" and sub(src, i + 1, i + 1) == "/" then
					advance(2) closed = true break
				end
				advance(1)
			end
			if not closed then error(ctx .. ": unterminated comment at line " .. sl .. ", column " .. sc, 0) end
		elseif c == "#" then
			error(ctx .. ": preprocessor directives are not supported at line " .. sl .. ", column " .. sc, 0)
		elseif isAlpha(c) then
			local start = i
			while i <= n and isAlnum(sub(src, i, i)) do advance(1) end
			push("id", sub(src, start, i - 1), sl, sc)
		elseif isDigit(c) then
			local start, base = i, 10
			if c == "0" and (sub(src, i + 1, i + 1) == "x" or sub(src, i + 1, i + 1) == "X") then
				base = 16
				advance(2)
				local dstart = i
				while i <= n and isHex(sub(src, i, i)) do advance(1) end
				if i == dstart then
					error(ctx .. ": malformed hexadecimal constant at line " .. sl .. ", column " .. sc, 0)
				end
			else
				if c == "0" and i + 1 <= n and isDigit(sub(src, i + 1, i + 1)) then base = 8 end
				while i <= n and isDigit(sub(src, i, i)) do advance(1) end
			end
			local text = sub(src, start, i - 1)
			local nextc = sub(src, i, i)
			if nextc == "." or nextc == "e" or nextc == "E" then
				error(ctx .. ": floating-point constants are not supported in declarations at line "
					.. sl .. ", column " .. sc, 0)
			end
			local sstart = i
			while i <= n do
				local s = sub(src, i, i)
				if s == "u" or s == "U" or s == "l" or s == "L" then advance(1) else break end
			end
			local suffix = sub(src, sstart, i - 1)
			for k = 1, #suffix do
				local s = sub(suffix, k, k)
				if s ~= "u" and s ~= "U" and s ~= "l" and s ~= "L" then
					error(ctx .. ": invalid integer suffix '" .. suffix .. "' at line " .. sl .. ", column " .. sc, 0)
				end
			end
			local value = tonumber(text, base)
			if value == nil then
				error(ctx .. ": malformed integer constant '" .. text .. "' at line " .. sl .. ", column " .. sc, 0)
			end
			push("num", value, sl, sc)
		elseif c == "'" then
			error(ctx .. ": character constants are not supported at line " .. sl .. ", column " .. sc, 0)
		elseif c == '"' then
			error(ctx .. ": string literals are not supported at line " .. sl .. ", column " .. sc, 0)
		else
			local three, two = sub(src, i, i + 2), sub(src, i, i + 1)
			if MULTI_PUNCT[three] then push("punct", three, sl, sc) advance(3)
			elseif MULTI_PUNCT[two] then push("punct", two, sl, sc) advance(2)
			elseif SINGLE_PUNCT[c] then push("punct", c, sl, sc) advance(1)
			else error(ctx .. ": unexpected character '" .. c .. "' at line " .. sl .. ", column " .. sc, 0) end
		end
	end
	push("eof", "<eof>", line, col)
	return toks
end
local newParser
local Registry = {}; Registry.__index = Registry
local function display(d) return d.display or d.canon end
function Registry:err(msg, tok)
	local text = (self.ctx or "ffi.compat") .. ": " .. msg
	if tok then text = text .. posOf(tok, self.ctx) end
	error(text, 0)
end
function Registry:whereOf(tok)
	if not tok then return "an unknown location" end
	return "line " .. tok.line .. ", column " .. tok.col
end
function Registry:newDesc(canon, kind, props)
	if self.byCanon[canon] then return self.byCanon[canon] end
	local d = { canon = canon, kind = kind }
	if props then for k, v in next, props do d[k] = v end end
	self.byCanon[canon] = d
	return d
end
function Registry:initBuiltins()
	local ffi = self.ffi
	local order = { "f32", "f64", "i8", "u8", "i16", "u16", "i32", "u32", "i64", "u64" }
	local sizes = { f32 = 4, f64 = 8, i8 = 1, u8 = 1, i16 = 2, u16 = 2, i32 = 4, u32 = 4, i64 = 8, u64 = 8 }
	for i = 1, #order do
		local name = order[i]
		local d = self:newDesc(name, "builtin",
			{ ffiName = name, ctype = ffi[name], size = sizes[name], align = sizes[name], display = name })
		self.builtin[name] = d
		self.descByCtype[d.ctype] = d
	end
	local void = self:newDesc("void", "builtin",
		{ ffiName = "void", ctype = ffi.void, size = 0, align = 1, display = "void" })
	self.builtin.void = void
	self.descByCtype[ffi.void] = void
	local bool = self:newDesc("bool", "builtin",
		{ ffiName = "bool", ctype = ffi.bool, size = 1, align = 1, display = "bool" })
	self.builtin.bool = bool
	self.descByCtype[ffi.bool] = bool
	-- The unrefined ffi.ptr type has no C spelling (C pointers have a base).
	self.genericPtr = self:newDesc("<generic ptr>", "ptr",
		{ base = void, size = self.ptrSize, align = self.ptrSize, display = "void *", ctype = ffi.ptr })
	self.descByCtype[ffi.ptr] = self.genericPtr
	local ptr = self.ptrSize
	local longBits, longU = ptr == 8 and "i64" or "i32", ptr == 8 and "u64" or "u32"
	for name, ffiName in next, {
		size_t = "u64", ssize_t = "i64", int8_t = "i8", uint8_t = "u8",
		int16_t = "i16", uint16_t = "u16", int32_t = "i32", uint32_t = "u32",
		int64_t = "i64", uint64_t = "u64", intptr_t = longBits, uintptr_t = longU,
		ptrdiff_t = longBits,
	} do
		self.typedefs[name] = self.builtin[ffiName]
	end
end
function Registry:isVoid(d) return d.kind == "builtin" and d.ffiName == "void" end
function Registry:descSize(d)
	if d.kind == "func" then self:err("function type '" .. display(d) .. "' has no size") end
	if d.incomplete then self:err("incomplete type '" .. display(d) .. "' cannot be used here", d.where) end
	return self.ffi.sizeof(self:ctypeOf(d))
end
function Registry:descAlign(d)
	if d.kind == "func" then self:err("function type '" .. display(d) .. "' has no alignment") end
	if d.incomplete then self:err("incomplete type '" .. display(d) .. "' cannot be used here", d.where) end
	return self.ffi.alignof(self:ctypeOf(d))
end
function Registry:ptrTo(base)
	local canon = base.canon .. " *"
	local d = self.byCanon[canon]
	if d then return d end
	d = { canon = canon, kind = "ptr", base = base, size = self.ptrSize, align = self.ptrSize }
	self.byCanon[canon] = d
	return d
end
function Registry:arrayOf(base, n)
	if self:isVoid(base) then self:err("an array cannot have element type void") end
	if base.kind == "func" then self:err("an array cannot have a function element type") end
	local canon = base.canon .. "[" .. n .. "]"
	local d = self.byCanon[canon]
	if d then return d end
	d = { canon = canon, kind = "array", base = base, n = n }
	self.byCanon[canon] = d
	return d
end
function Registry:funcOf(ret, params)
	if ret.kind == "array" then self:err("a function cannot return an array type") end
	if ret.kind == "func" then self:err("a function cannot return a function type") end
	if ret.kind == "struct" or ret.kind == "union" then
		self:err("by-value aggregate returns are not supported yet (" .. display(ret) .. "); return a pointer")
	end
	local parts = {}
	for i = 1, #params do parts[i] = params[i].canon end
	local canon = "(" .. ret.canon .. ")(" .. join(parts, ",") .. ")"
	local d = self.byCanon[canon]
	if d then return d end
	d = { canon = canon, kind = "func", ret = ret, params = params }
	self.byCanon[canon] = d
	return d
end
local function sameFields(a, b)
	if #a ~= #b then return false end
	for i = 1, #a do
		if a[i].name ~= b[i].name or a[i].type ~= b[i].type then return false end
	end
	return true
end
function Registry:defineAggregate(d, fields, tok)
	if #fields == 0 then
		self:err("empty " .. d.kind .. " '" .. display(d) .. "' is not supported", tok)
	end
	if d.fields then
		if sameFields(d.fields, fields) then return d end
		self:err("conflicting redefinition of " .. d.kind .. " '" .. display(d) .. "'"
			.. " (previously defined at " .. self:whereOf(d.definedAt) .. ")", tok)
	end
	d.fields = fields
	d.incomplete = false
	d.definedAt = tok
	self:ctypeOf(d, tok)   -- the VM computes size/align and records the ctype
	return d
end
function Registry:ctypeOf(d, tok)
	if d.ctype then return d.ctype end
	local kind, ct = d.kind
	if kind == "ptr" then
		ct = self.ffi.ptr(self:ctypeOf(d.base, tok))
	elseif kind == "array" then
		ct = self.ffi.array(self:ctypeOf(d.base, tok), d.n)
	elseif kind == "func" then
		local args = {}
		for i = 1, #d.params do args[i] = self:ctypeOf(d.params[i], tok) end
		ct = self.ffi.fn(args, self:ctypeOf(d.ret, tok))
	elseif kind == "struct" or kind == "union" then
		if d.incomplete then
			self:err("incomplete type '" .. display(d) .. "' cannot be used here", tok)
		end
		if d.materializing then
			self:err("recursive type '" .. display(d) .. "' is not supported:"
				.. " the VM has no forward/patch ctype primitive yet", tok)
		end
		d.materializing = true
		local ok, res = pcall(function()
			local spec = {}
			for i = 1, #d.fields do
				spec[i] = { d.fields[i].name, self:ctypeOf(d.fields[i].type, d.fields[i].where or tok) }
			end
			return (kind == "union" and self.ffi.union or self.ffi.struct)(spec)
		end)
		d.materializing = false
		if not ok then error(res, 0) end
		ct = res
		d.size = self.ffi.sizeof(ct)
		d.align = self.ffi.alignof(ct)
	else
		ct = d.ctype
	end
	if not ct then self:err("cannot materialize type '" .. display(d) .. "'", tok) end
	d.ctype = ct
	self.descByCtype[ct] = d
	return ct
end
function Registry:registerTypedef(name, d, tok)
	local existing = self.typedefs[name]
	if existing then
		if existing == d then return end
		self:err("conflicting redefinition of typedef '" .. name .. "' (previously "
			.. (self.typedefSites[name] and "defined at " .. self:whereOf(self.typedefSites[name])
				or "a builtin type") .. ")", tok)
	end
	if self.symbols[name] then
		self:err("conflicting declaration of '" .. name
			.. "': the name is already a function, variable or constant", tok)
	end
	self.typedefs[name] = d
	self.typedefSites[name] = tok
end
function Registry:checkSymbol(name, tok)
	if self.typedefs[name] then
		self:err("conflicting declaration of '" .. name .. "': the name is already a typedef", tok)
	end
	if self.constants[name] ~= nil then
		self:err("conflicting declaration of '" .. name .. "': the name is already an enum constant", tok)
	end
end
function Registry:registerFunction(name, d, tok)
	local existing = self.functions[name]
	if existing then
		if existing == d then return end
		self:err("conflicting declaration of function '" .. name .. "' (previously declared at "
			.. self:whereOf(self.symbolSites[name]) .. ")", tok)
	end
	self:checkSymbol(name, tok)
	self.functions[name] = d
	self.symbolSites[name] = tok
	self.symbols[name] = true
end
function Registry:registerVariable(name, d, isConst, tok)
	local existing = self.variables[name]
	if existing then
		if existing.type == d and existing["const"] == isConst then return end
		self:err("conflicting declaration of variable '" .. name .. "' (previously declared at "
			.. self:whereOf(self.symbolSites[name]) .. ")", tok)
	end
	self:checkSymbol(name, tok)
	self.variables[name] = { type = d, ["const"] = isConst, site = tok }
	self.symbolSites[name] = tok
	self.symbols[name] = true
end
function Registry:registerConstant(name, value, tok)
	if value % 1 ~= 0 then self:err("enum constant '" .. name .. "' must have an integer value", tok) end
	if value < -2147483648 or value > 2147483647 then
		self:err("enum constant '" .. name .. "' does not fit the int32 enum type", tok)
	end
	local existing = self.constants[name]
	if existing ~= nil then
		if existing ~= value then
			self:err("conflicting value for enum constant '" .. name .. "' (previously "
				.. existing .. " at " .. self:whereOf(self.constSites[name]) .. ")", tok)
		end
		return
	end
	self:checkSymbol(name, tok)
	self.constants[name] = value
	self.constSites[name] = tok
	self.symbols[name] = true
end
--- Parses a declaration string that must name one type.
function Registry:typeName(text)
	local saved = self.ctx
	self.ctx = saved or "ffi.compat.typeof"
	local parser = newParser(self, text, self.ctx)
	local base = parser:parseDeclSpecs()
	local name, d = parser:parseDeclarator(base)
	if name then parser:err("expected a type name, not a declaration of '" .. name .. "'", parser:tok()) end
	parser:parseTail()
	local t = parser:tok()
	if t.kind ~= "eof" then parser:err("unexpected '" .. tostring(t.value) .. "' after the type name", t) end
	return d
end
-- Parser
local Parser = {}; Parser.__index = Parser
function newParser(reg, src, ctx)
	return setmetatable({ reg = reg, toks = lex(src, ctx), pos = 1, ctx = ctx }, Parser)
end
function Parser:tok() return self.toks[self.pos] end
function Parser:peek(k) return self.toks[self.pos + (k or 1)] end
function Parser:is(value)
	local t = self.toks[self.pos]
	return (t.kind == "punct" or t.kind == "id") and t.value == value
end
function Parser:advance() local t = self.toks[self.pos] self.pos = self.pos + 1 return t end
function Parser:err(msg, tok) self.reg.ctx = self.ctx self.reg:err(msg, tok or self:tok()) end
function Parser:expect(value, what)
	if not self:is(value) then self:err("expected '" .. value .. "'" .. (what and " " .. what or "")) end
	return self:advance()
end
function Parser:expectId(what)
	local t = self:tok()
	if t.kind ~= "id" then self:err("expected " .. (what or "an identifier")) end
	if C_KEYWORDS[t.value] then
		self:err("expected " .. (what or "an identifier") .. ", found keyword '" .. t.value .. "'", t)
	end
	return self:advance()
end
function Parser:rejectUnsupported(t)
	t = t or self:tok()
	if t.kind == "id" and UNSUPPORTED[t.value] then
		self:err("unsupported C construct '" .. t.value .. "' (" .. UNSUPPORTED[t.value]
			.. " are not implemented by this front-end)", t)
	end
end
function Parser:parseTail() self:rejectUnsupported(self:tok()) end
-- --- constant expressions ---------------------------------------------------
local BIN_PREC = { ["|"] = 1, ["^"] = 2, ["&"] = 3, ["<<"] = 4, [">>"] = 4,
	["+"] = 5, ["-"] = 5, ["*"] = 6, ["/"] = 6, ["%"] = 6 }
local COMPARE_OPS = { ["<"] = true, [">"] = true, ["<="] = true, [">="] = true,
	["=="] = true, ["!="] = true, ["&&"] = true, ["||"] = true }
local function bitwise(op, a, b)
	if a % 1 ~= 0 or b % 1 ~= 0 then error("bitwise operands must be integers", 0) end
	if a < 0 or b < 0 then error("negative bitwise operands are not supported in constant expressions", 0) end
	local result, place = 0, 1
	while a > 0 or b > 0 do
		local abit, bbit, out = a % 2, b % 2
		if op == "&" then out = (abit == 1 and bbit == 1) and 1 or 0
		elseif op == "|" then out = (abit == 1 or bbit == 1) and 1 or 0
		else out = (abit ~= bbit) and 1 or 0 end
		result = result + out * place
		a, b, place = floor(a / 2), floor(b / 2), place * 2
	end
	return result
end
function Parser:parseConstExpr() return self:parseBinary(1) end
function Parser:parseBinary(minPrec)
	local lhs = self:parseUnary()
	while true do
		local t = self:tok()
		if t.kind ~= "punct" then break end
		if COMPARE_OPS[t.value] or t.value == "?" then
			self:err("operator '" .. t.value .. "' is not supported in constant expressions", t)
		end
		local prec = BIN_PREC[t.value]
		if not prec or prec < minPrec then break end
		self:advance()
		local rhs = self:parseBinary(prec + 1)
		if t.value == "+" then lhs = lhs + rhs
		elseif t.value == "-" then lhs = lhs - rhs
		elseif t.value == "*" then lhs = lhs * rhs
		elseif t.value == "/" then
			if rhs == 0 then self:err("division by zero in a constant expression", t) end
			lhs = trunc(lhs / rhs)
		elseif t.value == "%" then
			if rhs == 0 then self:err("division by zero in a constant expression", t) end
			lhs = lhs - trunc(lhs / rhs) * rhs
		elseif t.value == "<<" then
			if rhs < 0 or rhs % 1 ~= 0 then self:err("shift count must be a non-negative integer", t) end
			lhs = lhs * 2 ^ rhs
		elseif t.value == ">>" then
			if rhs < 0 or rhs % 1 ~= 0 then self:err("shift count must be a non-negative integer", t) end
			lhs = floor(lhs / 2 ^ rhs)
		else
			local ok, res = pcall(bitwise, t.value, lhs, rhs)
			if not ok then self:err(res, t) end
			lhs = res
		end
	end
	return lhs
end
function Parser:parseUnary()
	local t = self:tok()
	if t.kind == "punct" then
		if t.value == "+" then self:advance() return self:parseUnary()
		elseif t.value == "-" then self:advance() return -self:parseUnary()
		elseif t.value == "~" then
			self:advance()
			local v = self:parseUnary()
			if v % 1 ~= 0 then self:err("bitwise not expects an integer", t) end
			return -v - 1
		elseif t.value == "!" then
			self:advance()
			return self:parseUnary() == 0 and 1 or 0
		end
	end
	if t.kind == "id" and t.value == "sizeof" then
		self:advance()
		self:expect("(", "after sizeof")
		local base = self:parseDeclSpecs()
		local name, d = self:parseDeclarator(base)
		if name then self:err("sizeof expects a type name", t) end
		self:expect(")", "after the sizeof type")
		if self.reg:isVoid(d) or d.kind == "func" then
			self:err("sizeof is not valid for '" .. display(d) .. "'", t)
		end
		return self.reg:descSize(d)
	end
	return self:parsePrimary()
end
function Parser:parsePrimary()
	local t = self:tok()
	if t.kind == "num" then self:advance() return t.value end
	if t.kind == "id" then
		local v = self.reg.constants[t.value]
		if v == nil then
			if C_KEYWORDS[t.value] then
				self:err("expected an integer constant expression, found keyword '" .. t.value .. "'", t)
			end
			self:err("unknown constant '" .. t.value .. "' in a constant expression", t)
		end
		self:advance()
		return v
	end
	if t.kind == "punct" and t.value == "(" then
		self:advance()
		local v = self:parseConstExpr()
		self:expect(")", "after the constant expression")
		return v
	end
	self:err("expected an integer constant expression")
end
-- --- declaration specifiers -------------------------------------------------
function Parser:parseDeclSpecs()
	local first = self:tok()
	local spec = { where = first, isTypedef = false, storage = nil, ["const"] = false,
		signed = false, unsigned = false, shorts = 0, longs = 0, baseKw = nil,
		base = nil, hasTag = false }
	local function typed() return spec.baseKw or spec.shorts > 0 or spec.longs > 0 or spec.signed or spec.unsigned end
	local seenType = false
	while true do
		local t = self:tok()
		if t.kind ~= "id" then break end
		local w = t.value
		if UNSUPPORTED[w] then
			self:err("unsupported C construct '" .. w .. "' (" .. UNSUPPORTED[w]
				.. " are not implemented by this front-end)", t)
		end
		if w == "typedef" then
			if spec.isTypedef then self:err("duplicate 'typedef'", t) end
			spec.isTypedef = true
			self:advance()
		elseif w == "extern" or w == "static" or w == "inline" or w == "auto"
			or w == "register" or w == "_Noreturn" or w == "_Thread_local" then
			if spec.storage and spec.storage ~= w then self:err("conflicting storage class '" .. w .. "'", t) end
			spec.storage = w
			self:advance()
		elseif w == "const" or w == "volatile" or w == "restrict" or w == "__restrict" then
			if w == "const" then spec["const"] = true end
			self:advance()
		elseif w == "signed" then spec.signed = true self:advance()
		elseif w == "unsigned" then spec.unsigned = true self:advance()
		elseif w == "short" then spec.shorts = spec.shorts + 1 self:advance()
		elseif w == "long" then spec.longs = spec.longs + 1 self:advance()
		elseif w == "struct" or w == "union" then
			if seenType or typed() then self:err("invalid combination of type specifiers", t) end
			spec.base = self:parseStructOrUnion(w)
			spec.hasTag, seenType = true, true
		elseif w == "enum" then
			if seenType or typed() then self:err("invalid combination of type specifiers", t) end
			spec.base = self:parseEnum()
			spec.hasTag, seenType = true, true
		elseif w == "int" or w == "char" or w == "void" or w == "float"
			or w == "double" or w == "_Bool" or w == "bool" then
			if spec.baseKw and spec.baseKw ~= w then
				self:err("invalid combination of type specifiers ('" .. spec.baseKw .. "' and '" .. w .. "')", t)
			end
			spec.baseKw = spec.baseKw or w
			self:advance()
		else
			if seenType or typed() then break end
			local d = self.reg.typedefs[w]
			if d then
				spec.base, seenType = d, true
				self:advance()
			else
				if w == "sizeof" then self:err("expected a type specifier before 'sizeof'", t) end
				break
			end
		end
	end
	if spec.base then
		if typed() then self:err("invalid combination of type specifiers", first) end
		return spec.base, spec
	end
	if not spec.baseKw then
		if spec.signed or spec.unsigned or spec.shorts > 0 or spec.longs > 0 then
			spec.baseKw = "int"
		else
			self:err("expected a type specifier", first)
		end
	end
	if spec.signed and spec.unsigned then self:err("both 'signed' and 'unsigned' given", first) end
	if spec.shorts > 1 then self:err("duplicate 'short'", first) end
	if spec.longs > 2 then self:err("too many 'long' specifiers", first) end
	if spec.shorts > 0 and spec.longs > 0 then self:err("both 'short' and 'long' given", first) end
	local kw, d = spec.baseKw
	if kw == "void" then
		d = self.reg.builtin.void
	elseif kw == "float" then
		if spec.signed or spec.unsigned or spec.longs > 0 or spec.shorts > 0 then
			self:err("invalid specifiers for 'float'", first)
		end
		d = self.reg.builtin.f32
	elseif kw == "double" then
		if spec.signed or spec.unsigned or spec.shorts > 0 then
			self:err("invalid specifiers for 'double'", first)
		end
		if spec.longs > 0 then self:err("'long double' is not supported; use 'double'", first) end
		d = self.reg.builtin.f64
	elseif kw == "_Bool" or kw == "bool" then
		if spec.signed or spec.unsigned or spec.longs > 0 or spec.shorts > 0 then
			self:err("invalid specifiers for 'bool'", first)
		end
		d = self.reg.builtin.bool
	elseif kw == "char" then
		if spec.longs > 0 or spec.shorts > 0 then self:err("invalid specifiers for 'char'", first) end
		d = spec.unsigned and self.reg.builtin.u8 or self.reg.builtin.i8
	else
		local bits = spec.shorts > 0 and 16 or (spec.longs > 0 and 64 or 32)
		d = self.reg.builtin[(spec.unsigned and "u" or "i") .. bits]
	end
	spec.base = d
	return d, spec
end
-- --- aggregate definitions ---------------------------------------------------
function Parser:parseStructOrUnion(kind)
	local kwTok = self:advance()
	self:rejectUnsupported(self:tok())
	local tag
	if self:tok().kind == "id" and not C_KEYWORDS[self:tok().value] then tag = self:advance().value end
	local key, d
	if tag then
		key = kind .. " " .. tag
		d = self.reg.tags[key]
		if not d then
			d = self.reg:newDesc(key, kind, { tag = tag, display = key, incomplete = true, where = kwTok })
			self.reg.tags[key] = d
		end
	end
	self:rejectUnsupported(self:tok())
	if self:is("{") then
		self:advance()
		local fields = self:parseFields(kind, d)
		self:expect("}", "after the " .. kind .. " body")
		self:rejectUnsupported(self:tok())
		if not d then
			self.reg.anonCount = self.reg.anonCount + 1
			local canon = kind .. " <anonymous:" .. self.reg.anonCount .. ">"
			d = self.reg:newDesc(canon, kind, { display = canon, incomplete = true, where = kwTok })
		end
		self.reg:defineAggregate(d, fields, kwTok)
	elseif not d then
		if not tag then self:err("expected '{' or a tag after '" .. kind .. "'", self:tok()) end
		local canon = kind .. " " .. tag
		d = self.reg:newDesc(canon, kind, { tag = tag, display = canon, incomplete = true, where = kwTok })
		self.reg.tags[canon] = d
	end
	return d
end
function Parser:parseFields(kind, owner)
	local fields, seen = {}, {}
	while not self:is("}") do
		if self:tok().kind == "eof" then self:err("unexpected end of input in the " .. kind .. " body") end
		local base = self:parseDeclSpecs()
		if self:is(":") then self:err("bitfields are not supported", self:tok()) end
		if self:is(";") then
			self:err("anonymous struct/union members are not supported in "
				.. (owner and display(owner) or ("this " .. kind)), self:tok())
		end
		while true do
			local nameTok = self:tok()
			local name, ftype = self:parseDeclarator(base)
			if self:is(":") then self:err("bitfields are not supported", self:tok()) end
			self:parseTail()
			if not name then self:err("a " .. kind .. " field needs a name", nameTok) end
			if seen[name] then
				self:err("duplicate field '" .. name .. "' in " .. kind .. " '"
					.. (owner and display(owner) or "<anonymous>") .. "'", nameTok)
			end
			seen[name] = true
			if ftype.kind == "func" then
				self:err("a " .. kind .. " cannot contain a function member; use a function pointer", nameTok)
			end
			if self.reg:isVoid(ftype) then self:err("a " .. kind .. " field cannot have type void", nameTok) end
			fields[#fields + 1] = { name = name, type = ftype, where = nameTok }
			if self:is(",") then self:advance() else break end
		end
		self:expect(";", "after a " .. kind .. " field")
	end
	return fields
end
function Parser:parseEnum()
	local kwTok = self:advance()
	self:rejectUnsupported(self:tok())
	local tag
	if self:tok().kind == "id" and not C_KEYWORDS[self:tok().value] then tag = self:advance().value end
	local key = tag and ("enum " .. tag) or nil
	self:rejectUnsupported(self:tok())
	if self:is("{") then
		self:advance()
		local members, nextValue = {}, 0
		while not self:is("}") do
			local nameTok = self:expectId("an enum constant name")
			local name, value = nameTok.value, nextValue
			if self:is("=") then self:advance() value = self:parseConstExpr() end
			self.reg:registerConstant(name, value, nameTok)
			members[#members + 1] = { name = name, value = value }
			nextValue = value + 1
			if self:is(",") then self:advance() else break end
		end
		self:expect("}", "after the enum body")
		self:rejectUnsupported(self:tok())
		if key then
			local prev = self.reg.enums[key]
			local same = prev and not prev.incomplete and #prev.members == #members
			if same then
				for i = 1, #members do
					if prev.members[i].name ~= members[i].name
						or prev.members[i].value ~= members[i].value then same = false break end
				end
			end
			if prev and not prev.incomplete then
				if not same then
					self:err("conflicting redefinition of " .. key .. " (previously defined at "
						.. self.reg:whereOf(prev.where) .. ")", kwTok)
				end
			else
				self.reg.enums[key] = { members = members, where = kwTok }
			end
			self.reg.tags[key] = self.reg.builtin.i32
		end
	elseif key then
		if not self.reg.enums[key] then self.reg.enums[key] = { incomplete = true, where = kwTok } end
		self.reg.tags[key] = self.reg.builtin.i32
	else
		self:err("expected '{' or a tag after 'enum'", self:tok())
	end
	return self.reg.builtin.i32
end
-- --- declarators -------------------------------------------------------------
function Parser:parseArraySize()
	local t = self:tok()
	if t.kind == "punct" and t.value == "?" then self:err("variable-length array '[?]' is not supported", t) end
	if t.kind == "punct" and t.value == "*" then self:err("variable-length array '[*]' is not supported", t) end
	if self:is("]") then self:err("unsized array '[]' is not supported; use T[0] for a flexible array", t) end
	local n = self:parseConstExpr()
	if n % 1 ~= 0 then self:err("array size must be an integer", t) end
	if n < 0 then self:err("array size must be non-negative", t) end
	return n
end
function Parser:parseParamList()
	local params = {}
	if self:is(")") then return params end
	if self:is("void") and self:peek().kind == "punct" and self:peek().value == ")" then
		self:advance()
		return params
	end
	while true do
		if self:is("...") then self:err("variadic function declarations are not supported", self:tok()) end
		local base, specs = self:parseDeclSpecs()
		local _, d = self:parseDeclarator(base)
		self:parseTail()
		if d.kind == "array" then d = self.reg:ptrTo(d.base)       -- decay to a pointer
		elseif d.kind == "func" then d = self.reg:ptrTo(d) end
		if self.reg:isVoid(d) then self:err("a parameter cannot have type void", specs.where) end
		if d.kind == "struct" or d.kind == "union" then
			self:err("by-value aggregate parameters are not supported yet ("
				.. display(d) .. "); pass a pointer", specs.where)
		end
		params[#params + 1] = d
		if self:is(",") then self:advance() else break end
	end
	return params
end
function Parser:parseDirect()
	local name, g = nil, function(d) return d end
	if self:is("(") then
		self:advance()
		name, g = self:parseDeclaratorRaw()
		self:expect(")", "after the parenthesized declarator")
	elseif self:tok().kind == "id" then
		local w = self:tok().value
		if C_KEYWORDS[w] then self:err("unexpected keyword '" .. w .. "' in a declarator", self:tok()) end
		name = self:advance().value
	end
	while true do
		local t = self:tok()
		if t.kind == "punct" and t.value == "[" then
			self:advance()
			local n = self:parseArraySize()
			self:expect("]", "after the array size")
			local prev = g
			g = function(b) return prev(self.reg:arrayOf(b, n)) end
		elseif t.kind == "punct" and t.value == "(" then
			self:advance()
			local params = self:parseParamList()
			self:expect(")", "after the parameter list")
			local prev = g
			g = function(b) return prev(self.reg:funcOf(b, params)) end
		else
			break
		end
	end
	return name, g
end
function Parser:parseDeclaratorRaw()
	local ptrCount = 0
	while self:is("*") do
		self:advance()
		while self:is("const") or self:is("volatile") or self:is("restrict") or self:is("__restrict") do
			self:advance()
		end
		self:rejectUnsupported(self:tok())
		ptrCount = ptrCount + 1
	end
	local name, g = self:parseDirect()
	for _ = 1, ptrCount do
		local prev = g
		g = function(b) return prev(self.reg:ptrTo(b)) end
	end
	return name, g
end
function Parser:parseDeclarator(base)
	local name, g = self:parseDeclaratorRaw()
	return name, g(base)
end
-- --- top-level declarations --------------------------------------------------
function Parser:parseProgram()
	while true do
		local t = self:tok()
		if t.kind == "eof" then return end
		if self:is(";") then self:advance() else self:parseDeclaration() end
	end
end
function Parser:parseDeclaration()
	local base, spec = self:parseDeclSpecs()
	if self:is(";") then
		if spec.isTypedef then self:err("typedef needs a declarator name", self:tok()) end
		if not spec.hasTag then self:err("declaration needs a declarator name", self:tok()) end
		self:advance()
		return
	end
	while true do
		local nameTok = self:tok()
		local name, d = self:parseDeclarator(base)
		self:parseTail()
		if spec.isTypedef then
			if not name then self:err("typedef needs a declarator name", nameTok) end
			self.reg:registerTypedef(name, d, nameTok)
		else
			if not name then self:err("declaration needs a declarator name", nameTok) end
			if self.reg:isVoid(d) then
				self:err("variable '" .. name .. "' cannot have type void", nameTok)
			elseif d.kind == "func" then
				self.reg:registerFunction(name, d, nameTok)
			else
				self.reg:registerVariable(name, d, spec["const"], nameTok)
			end
		end
		if self:is("=") then self:err("variable initializers are not supported in ffi.compat.cdef", self:tok()) end
		if self:is(",") then self:advance() else break end
	end
	self:expect(";", "after the declaration")
end
-- Public entry points
function M.new(ffi)
	local reg = setmetatable({
		ffi = ffi, byCanon = {}, builtin = {}, typedefs = {}, typedefSites = {},
		tags = {}, enums = {}, functions = {}, variables = {}, constants = {},
		constSites = {}, symbols = {}, symbolSites = {}, descByCtype = {},
		parsed = {}, anonCount = 0, ctx = "ffi.compat.cdef",
	}, Registry)
	reg.ptrSize = ffi.sizeof(ffi.ptr)
	reg:initBuiltins()
	return reg
end
function Registry:cdef(text)
	if type(text) ~= "string" then
		self.ctx = "ffi.compat.cdef"
		self:err("ffi.compat.cdef expects a string")
	end
	if self.parsed[text] then return end
	local saved = self.ctx
	self.ctx = "ffi.compat.cdef"
	newParser(self, text, self.ctx):parseProgram()
	self.parsed[text] = true
	self.ctx = saved
end
return M

-- C declaration parser for the FFI. A port of LuaJIT's lj_cparse.c: functions keep the
-- structure of their C counterparts, because type ids are given out in the order
-- of the calls below.
--
-- Tokens are the strings the error messages print for them; keywords are upper
-- case class names. CT_*, CTF_*, ... are replaced by numbers in build.lua.
-- Info and size words are signed 32 bit numbers, as bit.* returns them, so
-- the size of an incomplete type is -1. An id is an index into the C type table, 0 is none.

-- Private copies of the libraries, the primitives in src/ffi/cparse.c, and what depends
-- on the target. There are no other globals. Running this chunk creates one
-- instance of the parser.
local base, string, bit, throw, get, set, setsib, nameof, new, intern, setname, lookup, typeinfo, getfield, repr, typeparam,
  PTRSIZE, LONGSIZE, LDSIZE, UCHAR = ...
local byte, char, sub, find, match = string.byte, string.char, string.sub, string.find, string.match
local gmatch, format = string.gmatch, string.format
local band, bor, bxor, bnot, tobit = bit.band, bit.bor, bit.bxor, bit.bnot, bit.tobit
local lshift, rshift, arshift = bit.lshift, bit.rshift, bit.arshift
local tonumber, type = base.tonumber, base.type
local PTRINFO = CTINFO_PTR + (PTRSIZE == 8 and 3 or 2) * CTALIGN_1

-- Character classes. Everything else is a token of its own.
local CLASS, CHAR = {}, {}
for c = 0, 255 do
  CHAR[c] = char(c)
  CLASS[c] = c >= 128 and 1 or false
end
for c in gmatch("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_", ".") do CLASS[byte(c)] = 1 end
for c in gmatch(" \t\v\f", ".") do CLASS[byte(c)] = 2 end
for c = 48, 57 do CLASS[c] = 3 end
CLASS[10] = 4; CLASS[13] = 4
for c in gmatch("\"'/|&=!<>-$", ".") do CLASS[byte(c)] = 5 end

-- Second characters of the two character tokens.
local PAIR = {
  ["|"] = { [124] = "||" }, ["&"] = { [38] = "&&" }, ["="] = { [61] = "==" },
  ["!"] = { [61] = "!=" }, ["<"] = { [61] = "<=", [60] = "<<" },
  [">"] = { [61] = ">=", [62] = ">>" }, ["-"] = { [62] = "->" }, ["/"] = {},
}
local ESCAPE = {
  [97] = "\a", [98] = "\b", [102] = "\f", [110] = "\n", [114] = "\r",
  [116] = "\t", [118] = "\v", [101] = "\27",
}

-- Keywords: name to token and to size. They are behind the predefined types in
-- the C type table, with a number for the token. ORDER CTOK
local KW, KWSIZE, ISKW = {}, {}, {}
do
  local TOKEN = {}
  for token in gmatch([[VOID BOOL CHAR INT FP LONG LONGLONG SHORT COMPLEX SIGNED UNSIGNED CONST VOLATILE
      RESTRICT INLINE TYPEDEF EXTERN STATIC AUTO REGISTER EXTENSION ASM ATTRIBUTE DECLSPEC CCDECL
      PTRSZ STRUCT UNION ENUM SIZEOF ALIGNOF]], "%u+") do
    TOKEN[#TOKEN + 1] = token
    ISKW[token] = true
  end
  local id, name = CTID_CTYPEID, nil
  repeat
    id = id + 1
    local info, size = get(id)
    name = nameof(id)
    if rshift(info, 28) == CT_KW then
      KW[name] = TOKEN[band(info, 0xffff) - 268]
      KWSIZE[name] = size
    end
  until name == "__alignof__"
end

-- A string parameter can declare a name that is spelled like a keyword, and hides
-- it from then on: cdef("enum { $ };", "int"). After the first such name, every
-- keyword is looked up, too.
local hidden

-- Tokens that set a flag in the declaration specifier.
local CBIT = {
  VOID = CDF_VOID, BOOL = CDF_BOOL, CHAR = CDF_CHAR, INT = CDF_INT, FP = CDF_FP,
  LONG = CDF_LONG, SHORT = CDF_SHORT, COMPLEX = CDF_COMPLEX,
  SIGNED = CDF_SIGNED, UNSIGNED = CDF_UNSIGNED, INLINE = CDF_INLINE,
  TYPEDEF = CDF_TYPEDEF, EXTERN = CDF_EXTERN, STATIC = CDF_STATIC,
  AUTO = CDF_AUTO, REGISTER = CDF_REGISTER,
}
-- Tokens handled by decl_attributes().
local ISATTR = {
  CONST = true, VOLATILE = true, RESTRICT = true, EXTENSION = true,
  ATTRIBUTE = true, ASM = true, DECLSPEC = true, CCDECL = true, PTRSZ = true,
}
-- Binary operators by precedence.
local PRI = {
  ["?"] = 0, ["||"] = 1, ["&&"] = 2, ["|"] = 3, ["^"] = 4, ["&"] = 5,
  ["=="] = 6, ["!="] = 6, ["<"] = 7, [">"] = 7, ["<="] = 7, [">="] = 7,
  ["<<"] = 8, [">>"] = 8, ["+"] = 9, ["-"] = 9, ["*"] = 10, ["/"] = 10, ["%"] = 10,
}
local GCCATTR = {
  aligned = "aligned", __aligned__ = "aligned", packed = "packed", __packed__ = "packed",
  mode = "mode", __mode__ = "mode", vector_size = "vector", __vector_size__ = "vector",
}
local MODESIZE = { Q = 1, H = 2, S = 4, D = 8, T = 16, O = 32 }

-- Lexer state.
local src, pos, line
local tok
local str                    -- text of a name, keyword or string; nil for a number
local numpos                 -- start of the last number
local val, valid             -- value of an integer; type id of an integer or name
local tokinfo, toksize       -- info of the type element of a name; size of a keyword
local tags                   -- names are looked up as struct/union/enum tags
local skipping               -- in a function body: accept any number
local splices                -- offsets behind removed line continuations, or nil
local params, nparams, parampos
local depth, mode, curpack
local PACK = {}

-- Declaration stack, shared by all nested declarations. A declaration owns the
-- elements from DBASE on; only the innermost one adds elements.
local SINFO, SSIZE, SSIB, SNEXT = {}, {}, {}, {}
local stop                   -- first free element
-- Declarations, indexed by nesting level.
local DBASE, DPOS, DSPEC, DMODE, DNAME, DREDIR, DNAMEID, DATTR, DSATTR, DBITS =
  {}, {}, {}, {}, {}, {}, {}, {}, {}, {}
local dtop

local declarator, decl_spec, decl_abstract, expr_unary, expr_sub

local function addname(id, name)
  if KW[name] then hidden = true end
  setname(id, name, hidden)
end

-- Errors ------------------------------------------------------------------

local function cstr(s)
  return match(s, "^%Z*")
end

local function curline()
  if not splices then return line end
  local n = line
  for i = 1, #splices do
    if splices[i] > pos then break end
    n = n + 1
  end
  return n
end

local function setline(n)
  line = 0
  line = n - curline()
end

local function tok2str(t)
  if find(t, "^%c$") then return format("char(%d)", byte(t)) end
  return t
end

-- Raise an error. near is a token, or nil. text replaces the token's text.
local function errmsg(near, msg, text)
  if near then
    if near == "<identifier>" or near == "<integer>" or near == "<string>" or ISKW[near] then
      if not text then  -- A name or number given as a parameter prints as "$".
        text = byte(src, pos - 1) == 36 and "$" or str or match(src, "^[%w_\128-\255]+", numpos)
      end
      if text == "" then text = "$" end
      text = cstr(text)
    else
      text = tok2str(near)
    end
    msg = msg .. " near '" .. text .. "'"
  end
  local n = tobit(curline())
  if n > 1 then msg = msg .. " at line " .. format("%d", n) end
  throw(msg)
end

local function err_token(t, text)
  errmsg(tok, "'" .. tok2str(t) .. "' expected", text)
end

local function err_levels(near)
  errmsg(near, "chunk has too many syntax levels")
end

local function err_badidx(id)
  errmsg(nil, "'" .. cstr(repr(id)) .. "' cannot be indexed")
end

local function err_badval(near)
  errmsg(near, "invalid value")
end

local function err_invsize()
  errmsg(nil, "size of C type is unknown or too large")
end

local function err_invtype()
  errmsg(nil, "invalid C type")
end

local function err_redef(name)
  errmsg(nil, "attempt to redefine '" .. cstr(name) .. "'")
end

local function err_symbol()
  errmsg(tok, "unexpected symbol")
end

local function err_numparam()
  errmsg(nil, "wrong number of type parameters")
end

-- Lexer -------------------------------------------------------------------

-- Remove backslash-escaped line breaks and remember where they were.
local function splice(s)
  local out, from, n = "", 1, 0
  splices = {}
  while true do
    local p = find(s, "\\[\r\n]", from)
    if not p then break end
    out = out .. sub(s, from, p - 1)
    local c, c2 = byte(s, p + 1, p + 2)
    from = p + 2
    if (c2 == 10 or c2 == 13) and c2 ~= c then from = p + 3 end
    n = n + 1
    splices[n] = #out + 1
  end
  return out .. sub(s, from)
end

-- Position behind the line break at p. "\r\n" and "\n\r" are one line break.
local function skip_newline(p)
  local c, c2 = byte(src, p, p + 1)
  line = line + 1
  if (c2 == 10 or c2 == 13) and c2 ~= c then
    if splices then
      for i = 1, #splices do
        if splices[i] == p + 1 then return p + 1 end
      end
    end
    return p + 2
  end
  return p + 1
end

-- Number literals other than plain decimal ones. Sets val and valid, returns
-- false if the number does not fit an int32_t or uint32_t.
local function number(s)
  local digits, base, u, x = nil, 10, nil, nil
  if byte(s) == 48 then
    digits, u = match(s, "^0[xX](%x+)([uUlL]*)$")
    base = 16
    if not digits then
      digits, u = match(s, "^0[bB]([01]+)([uUlL]*)$")
      base = 2
    end
    if not digits then
      digits, u = match(s, "^([0-7]+)([uUlL]*)$")
      base = 8
    end
  else
    digits, u = match(s, "^(%d+)([uUlL]*)$")
  end
  if not digits then return false end
  if u ~= "" and not find(u, "^[uU]$") then
    if LONGSIZE == 8 or not (find(u, "^[lL]$") or find(u, "^[uU][lL]$") or find(u, "^[lL][uU]$")) then
      return false
    end
  end
  digits = match(digits, "^0*(.*)$")
  if #digits > 32 then return false end
  if digits == "" then
    x = 0
  elseif base == 8 then
    x = 0
    for i = 1, #digits do x = x * 8 + byte(digits, i) - 48 end
  else
    x = tonumber(digits, base)
  end
  if x >= 4294967296 then return false end
  val = tobit(x)
  if x >= 2147483648 or find(u, "[uU]") then valid = CTID_UINT32 else valid = CTID_INT32 end
  return true
end

-- Scan a string or character constant which starts at pos.
local function string_token(delim)
  local p = pos + 1
  local out = ""
  local plain = delim == 34 and "^[^\"\\]+" or "^[^'\\]+"
  while true do
    local c = byte(src, p)
    if c == delim then
      break
    elseif not c then
      pos = p
      errmsg("<eof>", "unfinished string")
    elseif c == 92 then
      c = byte(src, p + 1)
      if not c then
        pos = p + 1
        errmsg("<eof>", "unfinished string")
      elseif c == 120 then
        local s = match(src, "^%x*", p + 2)
        out = out .. char(tonumber(sub("00" .. s, -2), 16))
        p = p + 2 + #s
      elseif c >= 48 and c <= 57 then
        local s = match(src, "^%d%d?%d?", p + 1)
        local x = 0
        for i = 1, #s do x = x * 8 + byte(s, i) - 48 end
        out = out .. char(x % 256)
        p = p + 1 + #s
      else
        out = out .. (ESCAPE[c] or CHAR[c])
        p = p + 2
      end
    else
      local s = match(src, plain, p)
      out = out .. s
      p = p + #s
    end
  end
  pos = p + 1
  if delim == 34 then
    str = out
    tok = "<string>"
  else
    if #out ~= 1 then err_token("'", out) end
    str = out
    val = byte(out)
    if val >= 128 and UCHAR == 0 then val = val - 256 end
    valid = CTID_INT32
    tok = "<integer>"
  end
end

local function param_token()
  local c = byte(src, pos + 1)
  pos = pos + 1
  if c and (CLASS[c] == 1 or CLASS[c] == 3 or c == 36) then
    errmsg(CHAR[c], "syntax error")
  end
  if parampos > nparams then err_numparam() end
  local v = params[parampos]
  parampos = parampos + 1
  local t = type(v)
  if t == "string" then
    str = v
    valid = 0
    tokinfo = CTINFO_BAD
    tok = "<identifier>"
  elseif t == "number" then  -- Already converted to an integer.
    str = ""
    val = v
    valid = CTID_INT32
    tok = "<integer>"
  elseif t == "cdata" then
    valid = typeparam(v)
    tok = "$"
  else
    throw(parampos)  -- Bad argument: the first parameter is argument 2.
  end
end

local function next()
  while true do
    local c = byte(src, pos)
    local class = CLASS[c]
    if class == 1 then
      local s = match(src, "^[%w_\128-\255]+", pos)
      pos = pos + #s
      str = s
      local t = KW[s]
      if t and not hidden then
        toksize = KWSIZE[s]
        tok = t
        return
      end
      valid, tokinfo = lookup(s, tags)
      if t and valid == 0 then
        toksize = KWSIZE[s]
        tok = t
        return
      end
      tok = "<identifier>"
      return
    elseif class == 2 then
      pos = pos + 1
      if CLASS[byte(src, pos)] == 2 then
        pos = find(src, "[^ \t\v\f]", pos) or #src + 1
      end
    elseif not class then
      if not c then
        tok = "<eof>"
        return
      end
      pos = pos + 1
      tok = CHAR[c]
      return
    elseif class == 3 then
      local p = pos
      local c2 = CLASS[byte(src, p + 1)]
      numpos = p
      if c2 ~= 1 and c2 ~= 3 then
        pos = p + 1
        val = c - 48
        valid = CTID_INT32
      else
        local s = match(src, "^[%w_\128-\255]+", p)
        pos = p + #s
        if c ~= 48 and #s < 10 and not find(s, "%D") then
          val = tonumber(s)
          valid = CTID_INT32
        elseif not number(s) and not skipping then
          str = nil
          errmsg("<integer>", "malformed number")
        end
      end
      str = nil
      tok = "<integer>"
      return
    elseif class == 4 then
      pos = skip_newline(pos)
    elseif c == 34 or c == 39 then
      return string_token(c)
    elseif c == 36 then
      return param_token()
    else
      local c2 = byte(src, pos + 1)
      if c == 47 and c2 == 42 then
        local _, e = find(src, "*/", pos + 2, true)
        local p = find(src, "[\r\n]", pos + 2)
        e = e or #src
        while p and p < e do
          p = find(src, "[\r\n]", skip_newline(p))
        end
        if p == e and byte(src, e) ~= 47 then skip_newline(p) end
        pos = e + 1
      elseif c == 47 and c2 == 47 then
        pos = find(src, "[\r\n]", pos + 2) or #src + 1
      else
        local t = CHAR[c]
        local t2 = PAIR[t][c2]
        if t2 then
          pos = pos + 2
          tok = t2
        else
          pos = pos + 1
          tok = t
        end
        return
      end
    end
  end
end

local function opt(t)
  if tok == t then
    next()
    return true
  end
  return false
end

local function check(t)
  if tok ~= t then err_token(t) end
  next()
end

-- Type helpers ------------------------------------------------------------

local function fls(x)
  local n = 0
  x = rshift(x, 1)
  while x ~= 0 do
    x = rshift(x, 1)
    n = n + 1
  end
  return n
end

-- Skip attributes. Returns the id, info and size of the raw type.
local function raw(id)
  local info, size = get(id)
  while rshift(info, 28) == CT_ATTRIB do
    id = band(info, 0xffff)
    info, size = get(id)
  end
  return id, info, size
end

local function isref(info)
  return band(info, CTMASK_NUM + CTF_REF) == CTINFO_PTR + CTF_REF
end

-- Skip attributes and references.
local function rawref(id)
  local info, size = get(id)
  while rshift(info, 28) == CT_ATTRIB or isref(info) do
    id = band(info, 0xffff)
    info, size = get(id)
  end
  return id, info, size
end

local function ispointer(info)  -- Pointer or array.
  return rshift(info, 29) == 1
end

local function istypedecl()
  if tok == "<identifier>" then return rshift(tokinfo, 28) == CT_TYPEDEF end
  return CBIT[tok] ~= nil or ISATTR[tok] == true or tok == "$" or
         tok == "STRUCT" or tok == "UNION" or tok == "ENUM"
end

-- Constant expressions ----------------------------------------------------
-- All values are 32 bit and held as signed numbers. Every function returns the
-- value and its type id. Only CTID_INT32 makes an operation signed.

local function expr_comma()
  local v, id
  repeat v, id = expr_sub(0) until not opt(",")
  return v, id
end

local function expr_sizeof(wantsz)
  local v, id = 0, nil
  next()
  if opt("(") then
    if istypedecl() then
      id = decl_abstract()
    else
      v, id = expr_comma()
    end
    check(")")
  else
    v, id = expr_unary()
  end
  local info = get(id)
  local info, size = typeinfo(isref(info) and band(info, 0xffff) or id)
  if not wantsz then
    v = lshift(1, band(rshift(info, 16), 15))
  elseif size ~= -1 then
    v = size
  elseif id ~= CTID_A_CCHAR then  -- sizeof("string") keeps the value.
    err_invsize()
  end
  return v, CTID_UINT32
end

local function expr_prefix()
  local t = tok
  if t == "<integer>" then
    local v, id = val, valid
    next()
    return v, id
  elseif t == "<identifier>" then
    local v, id
    local ct = rshift(tokinfo, 28)
    if ct == CT_CONSTVAL then
      local _
      _, v = get(valid)
      id = band(tokinfo, 0xffff)
    elseif ct == CT_EXTERN then
      v, id = valid, band(tokinfo, 0xffff)
    elseif ct == CT_FUNC then
      v, id = valid, valid
    else
      err_symbol()
    end
    next()
    return v, id
  elseif t == "(" then
    next()
    if istypedecl() then  -- Cast: changes the type, does not convert.
      local id = decl_abstract()
      check(")")
      return expr_unary(), id
    end
    local v, id = expr_comma()
    check(")")
    return v, id
  elseif t == "-" then
    next()
    local v, id = expr_unary()
    return tobit(-v), id
  elseif t == "+" then
    next()
    return expr_unary()
  elseif t == "~" then
    next()
    local v, id = expr_unary()
    return bnot(v), id
  elseif t == "!" then
    next()
    return expr_unary() == 0 and 1 or 0, CTID_INT32
  elseif t == "SIZEOF" then
    return expr_sizeof(true)
  elseif t == "ALIGNOF" then
    return expr_sizeof(false)
  elseif t == "*" then
    next()
    local _, id = expr_unary()
    local rid, info = rawref(id)
    if not ispointer(info) then err_badidx(rid) end
    return 0, band(info, 0xffff)
  elseif t == "&" then
    next()
    local v, id = expr_unary()
    return v, intern(PTRINFO + id, PTRSIZE)
  elseif t == "<string>" then
    local size = 1
    repeat
      size = size + #str
      next()
    until tok ~= "<string>"
    return size, CTID_A_CCHAR
  end
  err_symbol()
end

function expr_unary()
  depth = depth + 1
  if depth > 20 then err_levels() end
  local v, id = expr_prefix()
  while true do
    if tok == "[" then
      next()
      local _, id2 = expr_comma()
      local _, info = rawref(id)
      if not ispointer(info) then
        local rid
        rid, info = rawref(id2)
        if not ispointer(info) then err_badidx(rid) end
      end
      check("]")
      v, id = 0, band(info, 0xffff)
    elseif tok == "." or tok == "->" then
      local rid, info, size = rawref(id)
      if tok == "->" then
        if not ispointer(info) then err_badidx(rid) end
        rid, info, size = rawref(band(info, 0xffff))
      end
      next()
      if tok ~= "<identifier>" then err_token("<identifier>") end
      local fid = rshift(info, 28) == CT_STRUCT and size ~= -1 and getfield(rid, str) or 0
      if fid ~= 0 then info, size = get(fid) end
      if fid == 0 or rshift(info, 28) == CT_BITFIELD then
        errmsg(nil, "'" .. cstr(repr(rid)) .. "' has no member named '" .. cstr(str) .. "'")
      end
      v = rshift(info, 28) == CT_CONSTVAL and size or 0
      id = band(info, 0xffff)
      next()
    else
      break
    end
  end
  depth = depth - 1
  return v, id
end

local function multiply(a, b)
  local hi = arshift(a, 16)
  return tobit(hi * b % 65536 * 65536 + (a - hi * 65536) * b)
end

local function divide(op, a, b, id)
  if b == 0 or (id == CTID_INT32 and a == -2147483648 and b == -1) then err_badval() end
  if id ~= CTID_INT32 then
    a, b = a % 4294967296, b % 4294967296
  end
  local q = a / b
  if q < 0 then q = q + -q % 1 else q = q - q % 1 end
  return tobit(op == "/" and q or a - q * b)
end

function expr_sub(pri)
  local v, id = expr_unary()
  while true do
    local op = tok
    local p = PRI[op]
    if not p or p < pri then return v, id end
    next()
    if p == 0 then
      local v2, id2 = expr_comma()
      check(":")
      local v3, id3 = expr_sub(0)
      v = v ~= 0 and v2 or v3
      id = id2 > id3 and id2 or id3
    else
      local v2, id2
      if p == 10 then v2, id2 = expr_unary() else v2, id2 = expr_sub(p + 1) end
      if p == 8 then  -- Shifts keep the type of the left operand.
        if op == "<<" then
          v = lshift(v, v2)
        elseif id == CTID_INT32 then
          v = arshift(v, v2)
        else
          v = rshift(v, v2)
        end
      elseif p <= 2 or p == 6 or p == 7 then
        local r
        if op == "||" then r = v ~= 0 or v2 ~= 0
        elseif op == "&&" then r = v ~= 0 and v2 ~= 0
        elseif op == "==" then r = v == v2
        elseif op == "!=" then r = v ~= v2
        else
          if id ~= CTID_INT32 or id2 ~= CTID_INT32 then
            v, v2 = v % 4294967296, v2 % 4294967296
          end
          if op == "<" then r = v < v2
          elseif op == ">" then r = v > v2
          elseif op == "<=" then r = v <= v2
          else r = v >= v2 end
        end
        v, id = r and 1 or 0, CTID_INT32
      else
        if id2 > id then id = id2 end
        if op == "|" then v = bor(v, v2)
        elseif op == "+" then v = tobit(v + v2)
        elseif op == "-" then v = tobit(v - v2)
        elseif op == "*" then v = multiply(v, v2)
        elseif op == "&" then v = band(v, v2)
        elseif op == "^" then v = bxor(v, v2)
        else v = divide(op, v, v2, id) end
      end
    end
  end
end

local function expr_kint()
  local v, id = expr_sub(0)
  local _, info = raw(id)
  if band(info, CTMASK_NUM + CTF_BOOL + CTF_FP) ~= 0 then err_badval() end
  return v, id
end

local function expr_ksize()
  local v = expr_kint()
  if v < 0 then err_invsize() end
  return v
end

-- Declaration stack -------------------------------------------------------

-- Add an element behind the insertion position.
local function add(d, info, size, sib)
  local top = stop
  if top == DBASE[d] then
    SNEXT[top] = 0
  else
    if top - DBASE[d] >= 100 then err_levels() end
    local at = DPOS[d]
    SNEXT[top] = SNEXT[at]
    SNEXT[at] = top
  end
  SINFO[top] = info
  SSIZE[top] = size
  SSIB[top] = sib
  stop = top + 1
  return top
end

local function push(d, info, size, sib)
  DPOS[d] = add(d, info, size, sib)
end

-- Push an unrolled type and merge qualifiers.
local function push_type(d, id)
  local info, size, sib = get(id)
  local t = rshift(info, 28)
  if t == CT_STRUCT or t == CT_ENUM then
    push(d, CTINFO_TYPEDEF + id, 0, 0)  -- Unique types are not copied.
    local qual = band(DATTR[d], CTF_QUAL)
    if qual ~= 0 then
      push(d, CTINFO_QUAL, qual, 0)
      DATTR[d] = band(DATTR[d], bnot(CTF_QUAL))
    end
  elseif t == CT_ATTRIB then
    if band(info, CTMASK_XATTRIB) == CTINFO_QUAL then
      DATTR[d] = band(DATTR[d], bnot(size))
    end
    push_type(d, band(info, 0xffff))
    push(d, band(info, bnot(0xffff)), size, 0)
  elseif t == CT_ARRAY then
    if band(info, CTF_VECTOR + CTF_COMPLEX) ~= 0 then
      info = bor(info, band(DATTR[d], CTF_QUAL))
      DATTR[d] = band(DATTR[d], bnot(CTF_QUAL))
    end
    push_type(d, band(info, 0xffff))
    push(d, band(info, bnot(0xffff)), size, 1)  -- 1: checked and sized.
  elseif t == CT_FUNC then
    push(d, info, size, sib)  -- The parameters are shared.
  else
    push(d, bor(info, band(DATTR[d], CTF_QUAL)), size, 0)
    DATTR[d] = band(DATTR[d], bnot(CTF_QUAL))
  end
end

local function skip_attribs(idx)
  while idx ~= 0 and rshift(SINFO[idx], 28) == CT_ATTRIB do idx = SNEXT[idx] end
  return idx
end

-- Intern the C type described by the chain of elements of a declaration.
local function decl_intern(d)
  local id, idx = 0, DBASE[d]
  local csize, cinfo = -1, 0
  repeat
    local info, size, sib = SINFO[idx], SSIZE[idx], SSIB[idx]
    local t = rshift(info, 28)
    idx = SNEXT[idx]
    if t == CT_TYPEDEF then
      id = band(info, 0xffff)
      cinfo, csize = get(id)
    elseif t == CT_FUNC then
      if id ~= 0 then
        local _, rinfo = raw(id)
        if rshift(rinfo, 28) == CT_FUNC or
           band(rinfo, CTMASK_NUM + CTF_VECTOR + CTF_COMPLEX) == CTINFO_ARRAY then
          err_invtype()
        end
      end
      idx = skip_attribs(idx)
      csize = -1
      cinfo = info + id
      id = new(cinfo, size)
      if sib ~= 0 then setsib(id, sib) end
    elseif t == CT_ATTRIB then
      local x = band(info, CTMASK_XATTRIB)
      if x == CTINFO_QUAL then
        cinfo = bor(cinfo, size)
      elseif x == CTINFO_ALIGN then
        cinfo = bor(band(cinfo, bnot(CTF_ALIGN)), lshift(band(size, 15), 16))
      end
      id = intern(info + id, size)
    else
      if t == CT_NUM then  -- Handle mode and vector size attributes.
        local attr = DATTR[d]
        if band(attr, 0xfff0) ~= 0 and band(info, CTF_BOOL) == 0 then
          local msize = band(rshift(attr, 8), 255)
          local vsize = band(rshift(attr, 4), 15)
          if msize ~= 0 and (band(info, CTF_FP) == 0 or msize == 4 or msize == 8) then
            local malign = fls(msize)
            if malign > 4 then malign = 4 end
            info = bor(band(info, bnot(CTF_ALIGN)), lshift(malign, 16))
            size = msize
          end
          if vsize ~= 0 and vsize >= fls(size) then
            id = intern(info, size)
            size = lshift(1, vsize)
            if vsize > 4 then vsize = 4 end
            local align = band(rshift(info, 16), 15)
            if align > vsize then vsize = align end
            info = CTINFO_ARRAY + CTF_VECTOR + band(info, CTF_QUAL) + lshift(vsize, 16)
          end
        end
      elseif t == CT_PTR then
        if id ~= 0 then
          local _, rinfo = raw(id)
          if isref(rinfo) then err_invtype() end
        end
        if band(info, CTF_REF) ~= 0 then  -- Always const, never volatile.
          info = band(info, bnot(CTF_VOLATILE))
          idx = skip_attribs(idx)
        end
      elseif t == CT_ARRAY then
        if sib == 0 then
          if isref(cinfo) then err_invtype() end
          local ct = rshift(cinfo, 28)
          if csize == -1 or
             (band(cinfo, CTF_VLA) ~= 0 and (ct == CT_STRUCT or ct == CT_ARRAY)) then
            err_invsize()
          end
          if size ~= -1 then
            size = size * (csize % 4294967296)
            if size >= 2147483648 then err_invsize() end
          end
        end
        if band(cinfo, CTF_ALIGN) > band(info, CTF_ALIGN) then
          info = bor(band(info, bnot(CTF_ALIGN)), band(cinfo, CTF_ALIGN))
        end
        info = bor(info, band(cinfo, CTF_QUAL))
      end
      csize = size
      cinfo = info + id
      id = intern(cinfo, size)
    end
  until idx == 0
  return id
end

-- Reset a declaration to its declaration specifier.
local function decl_reset(d)
  local spec = DSPEC[d]
  DPOS[d] = spec
  stop = spec + 1
  SNEXT[spec] = 0
  DATTR[d] = DSATTR[d]
  DNAME[d] = nil
  DREDIR[d] = nil
end

-- Remove the innermost declaration.
local function decl_end(d)
  stop = DBASE[d]
  dtop = d - 1
end

-- Attributes --------------------------------------------------------------

-- Parse a constant initializer. Returns the info and value of the constant.
local function decl_constinit(id)
  local id, info, size = raw(id)
  if band(info, CTMASK_NUM + CTF_BOOL + CTF_FP + CTF_CONST) ~= CTF_CONST or
     size > 4 or size < 0 then
    err_invtype()
  end
  check("=")
  local v = expr_sub(0)
  local n = 8 * (4 - size)
  v = lshift(v, n)
  if band(info, CTF_UNSIGNED) ~= 0 then v = rshift(v, n) else v = arshift(v, n) end
  return CTINFO_CONSTVAL + CTF_CONST + id, v
end

local function decl_sizeattr()
  local old = tags
  tags = false
  check("(")
  local size = expr_ksize()
  tags = old
  check(")")
  return size
end

local function decl_align(d)
  local al = 4  -- Unspecified alignment is 16 bytes.
  if tok == "(" then
    al = decl_sizeattr()
    al = al ~= 0 and fls(al) or 0
  end
  DATTR[d] = bor(band(DATTR[d], bnot(CTF_ALIGN)), lshift(band(al, 15), 16), CTFP_ALIGNED)
end

local function decl_asm(d)
  next()
  check("(")
  if tok == "<string>" then
    local s = str
    next()
    while tok == "<string>" do
      s = cstr(s) .. cstr(str)
      next()
    end
    DREDIR[d] = s
  end
  check(")")
end

local function set_msize(d, size)
  DATTR[d] = bor(band(DATTR[d], bnot(0xff00)), lshift(band(size, 255), 8))
end

local function set_vsize(d, size)
  DATTR[d] = bor(band(DATTR[d], bnot(0xf0)), lshift(band(fls(size), 15), 4))
end

local function decl_mode(d)
  check("(")
  if tok == "<identifier>" then
    local s = cstr(str)
    if sub(s, 1, 2) == "__" then s = sub(s, 3) end
    local vlen = 0
    if byte(s) == 86 then
      vlen = (byte(s, 2) or 0) - 48
      s = sub(s, 3)
      local digit = match(s, "^%d")
      if digit then
        vlen = vlen * 10 + byte(digit) - 48
        s = sub(s, 2)
      end
    end
    local size = MODESIZE[sub(s, 1, 1)]
    if size and find(s, "^.[IF]") then
      set_msize(d, size)
      if vlen ~= 0 then set_vsize(d, tobit(vlen * size)) end
    end
    next()
  end
  check(")")
end

local function skip_attr()
  if opt("(") then
    while tok ~= ")" and tok ~= "<eof>" do next() end
    check(")")
  end
end

local function decl_gccattribute(d)
  next()
  check("(")
  check("(")
  while tok ~= ")" do
    if tok == "<identifier>" then
      local attr = GCCATTR[str]
      next()
      if attr == "aligned" then
        decl_align(d)
      elseif attr == "packed" then
        DATTR[d] = bor(DATTR[d], CTFP_PACKED)
      elseif attr == "mode" then
        decl_mode(d)
      elseif attr == "vector" then
        local size = decl_sizeattr()
        if size ~= 0 then set_vsize(d, size) end
      else
        skip_attr()
      end
    elseif ISKW[tok] then  -- For __attribute((const)) etc.
      next()
      skip_attr()
    else
      break
    end
    if not opt(",") then break end
  end
  check(")")
  check(")")
end

local function decl_msvcattribute(d)
  next()
  check("(")
  while tok == "<identifier>" do
    local attr = str
    next()
    if attr == "align" then decl_align(d) else skip_attr() end
  end
  check(")")
end

-- Parse attributes and qualifiers. The caller has checked ISATTR[tok].
local function decl_attributes(d)
  repeat
    local t = tok
    if t == "ATTRIBUTE" then
      decl_gccattribute(d)
    elseif t == "ASM" then
      decl_asm(d)
    elseif t == "DECLSPEC" then
      decl_msvcattribute(d)
    else
      if t == "CONST" then
        DATTR[d] = bor(DATTR[d], CTF_CONST)
      elseif t == "VOLATILE" then
        DATTR[d] = bor(DATTR[d], CTF_VOLATILE)
      elseif t == "PTRSZ" and PTRSIZE == 8 then
        set_msize(d, toksize)
      end
      next()
    end
  until not ISATTR[tok]
end

-- Struct, union and enum --------------------------------------------------

local function struct_name(d, info)
  local id, size, sib, _
  tags = true
  next()
  if ISATTR[tok] then decl_attributes(d) end
  tags = false
  if tok ~= "{" then
    if tok ~= "<identifier>" then err_token("<identifier>") end
    id = valid
    if id ~= 0 then
      if band(bxor(tokinfo, info), CTMASK_NUM + CTF_UNION) ~= 0 then err_redef(nameof(id)) end
      _, size, sib = get(id)
    else
      if mode == MODE_TYPE then
        errmsg(nil, "undeclared or implicit tag '" .. cstr(str) .. "'")
      end
      id = new(info, -1)
      addname(id, str)
      size, sib = -1, 0
    end
    next()
  else
    id = new(info, -1)
    size, sib = -1, 0
  end
  if tok == "{" then
    if size ~= -1 or sib ~= 0 then err_redef(nameof(id)) end
    setsib(id, 1)  -- The type is being defined.
  end
  return id
end

-- Lay out the fields. Until now their size word holds the field attributes, and
-- the container size of a bit field info holds the number of bits.
local function struct_layout(sid, sattr)
  local bofs, bmaxofs = 0, 0
  local maxalign = band(rshift(sattr, 16), 15)
  local sinfo, _, fid = get(sid)
  local pack = PACK[curpack]
  while fid ~= 0 do
    local finfo, attr, sib = get(fid)
    local isfield = rshift(finfo, 28) == CT_FIELD
    if isfield or (band(finfo, CTMASK_XATTRIB) == CTINFO_SUBTYPE and attr ~= 0) then
      local cid = band(finfo, 0xffff)
      local info, size = typeinfo(cid)
      sinfo = bor(sinfo, band(info, CTF_QUAL + CTF_VLA))
      -- Check for overflow. a[] and a[?] count as empty.
      if size < 0 or size >= 0x20000000 or bofs + 8 * size >= 4294967296 or
         band(info, CTF_VLA) ~= 0 then
        if size ~= -1 or rshift(info, 28) ~= CT_ARRAY or band(sinfo, CTF_UNION) ~= 0 then
          err_invsize()
        end
        size = 0
      end
      local csz = 8 * size
      local align = band(rshift(info, 16), 15)
      local packed = band(bor(attr, sattr), CTFP_PACKED) ~= 0
      local aligned = band(attr, CTFP_ALIGNED) ~= 0
      local falign = band(rshift(attr, 16), 15)
      if packed or (aligned and falign > align) then align = falign end
      if pack < align then align = pack end
      local bsz = band(rshift(finfo, 16), 127)
      if align > maxalign and bsz ~= 0 then maxalign = align end
      local unit = lshift(8, align)
      local used = bofs % unit
      if bsz == 127 or not isfield then
        bsz = csz
        if used ~= 0 then bofs = (bofs - used + unit) % 4294967296 end
        if isfield then finfo = CTINFO_FIELD + cid + lshift(align, 16) end
        set(fid, finfo, bofs / 8)
      else
        if bsz == 0 or aligned or (not packed and used + bsz > csz) then
          if used ~= 0 then bofs = (bofs - used + unit) % 4294967296 end
          used = 0
        end
        if bsz == csz and used == 0 then  -- Prefer a regular field.
          set(fid, CTINFO_FIELD + cid + lshift(fls(size), 16), bofs / 8)
        else
          if csz > unit and bsz <= unit then csz = unit end
          local at = bofs % csz
          set(fid, CTINFO_BITFIELD + band(info, CTF_QUAL + CTF_UNSIGNED + CTF_BOOL) +
                   csz * 8192 + bsz * 256 + at, (bofs - at) / 8)
        end
      end
      if band(sinfo, CTF_UNION) ~= 0 then
        if bsz > bmaxofs then bmaxofs = bsz end
      else
        bofs = (bofs + bsz) % 4294967296
      end
    end
    fid = sib
  end
  if band(sinfo, CTF_UNION) ~= 0 then bofs = bmaxofs end
  local unit = lshift(8, maxalign)
  local used = bofs % unit
  if used ~= 0 then bofs = (bofs - used + unit) % 4294967296 end
  set(sid, sinfo + lshift(maxalign, 16), bofs / 8)
end

local function decl_struct(sd, sinfo)
  local sid = struct_name(sd, sinfo)
  if not opt("{") then return sid end
  local lastid, lastdecl = sid, false
  while tok ~= "}" do
    local scl, d = decl_spec(CDF_STATIC)
    DMODE[d] = scl ~= 0 and MODE_DIRECT or MODE_DIRECT + MODE_ABSTRACT + MODE_FIELD
    while true do
      if lastdecl then err_token("}") end
      DBITS[d] = -1
      declarator(d)
      local id = decl_intern(d)
      local name = DNAME[d]
      local fid
      if scl ~= 0 then  -- Static constant in the struct namespace.
        local info, size = decl_constinit(id)
        fid = new(info, size, name)
      else
        local bsz = DBITS[d]
        local _, info, size = raw(id)
        local t = rshift(info, 28)
        if bsz == -1 then
          if t == CT_ARRAY and size == -1 then lastdecl = true end
          if name then
            fid = new(CTINFO_FIELD + id + 127 * 65536, DATTR[d], name)
          else  -- Transparent struct, union or enum.
            if t == CT_STRUCT and band(info, CTF_VLA) == 0 then
              fid = new(CTINFO_SUBTYPE + id, bor(DATTR[d], -2147483648))
            elseif t == CT_ENUM then
              fid = new(CTINFO_SUBTYPE + id, 0)
            else
              err_token("<identifier>")
            end
          end
        else
          if band(info, CTMASK_NUM + CTF_FP) ~= 0 or (bsz == 0 and name) or size > 4 or
             bsz > (band(info, CTF_BOOL) ~= 0 and 1 or 8 * size) then
            err_badval(":")
          end
          fid = new(CTINFO_FIELD + id + bsz * 65536, DATTR[d], name)
        end
      end
      setsib(lastid, fid)
      lastid = fid
      if not opt(",") then break end
      decl_reset(d)
    end
    check(";")
    decl_end(d)
  end
  next()
  setsib(lastid, 0)  -- Drops the 1 of an empty struct.
  if ISATTR[tok] then decl_attributes(sd) end
  struct_layout(sid, DATTR[sd])
  return sid
end

local function decl_enum(d)
  local eid = struct_name(d, CTINFO_ENUM + CTID_VOID)
  if not opt("{") then return eid end
  local einfo = CTINFO_ENUM + 2 * CTALIGN_1 + CTID_UINT32
  local v, id = 0, CTID_INT32
  local lastid = eid
  repeat
    if tok ~= "<identifier>" then err_token("<identifier>") end
    local name = str
    if valid ~= 0 then err_redef(name) end
    next()
    if opt("=") then
      v, id = expr_kint()
      if id == CTID_UINT32 then  -- Constants like 0x80000000 stay unsigned.
        if v >= 0 then id = CTID_INT32 end
      else
        id = CTID_INT32
        if v < 0 then einfo = CTINFO_ENUM + 2 * CTALIGN_1 + CTID_INT32 end
      end
    end
    local cid = new(CTINFO_CONSTVAL + CTF_CONST + id, v)
    setsib(lastid, cid)
    lastid = cid
    v = tobit(v + 1)
    if v == -2147483648 then id = CTID_UINT32 end
    addname(cid, name)
    if not opt(",") then break end
  until tok == "}"
  check("}")
  set(eid, einfo, 4)
  return eid
end

-- Declarations ------------------------------------------------------------

-- Parse declaration specifiers. Creates a declaration, which the caller removes
-- with decl_end(). Returns the storage class and the declaration.
function decl_spec(scl)
  local d = dtop + 1
  local cds, size, tdef = 0, 0, 0
  dtop = d
  DBASE[d] = stop
  DMODE[d] = mode
  DNAME[d] = nil
  DREDIR[d] = nil
  DATTR[d] = 0
  while true do
    if ISATTR[tok] then decl_attributes(d) end
    local cbit = CBIT[tok]
    if cbit then
      if toksize ~= 0 then
        if size ~= 0 then break end
        size = toksize
      end
      if cbit == CDF_LONG and band(cds, CDF_LONG) ~= 0 then cds = bor(cds, CDF_LONGLONG) end
      cds = bor(cds, cbit)
      if cbit >= CDF_TYPEDEF then
        if band(scl, cbit) == 0 then errmsg(tok, "bad storage class") end
      elseif tdef ~= 0 then
        break
      end
      next()
    elseif size ~= 0 or tdef ~= 0 or
           band(cds, CDF_SHORT + CDF_LONG + CDF_SIGNED + CDF_UNSIGNED + CDF_COMPLEX) ~= 0 then
      break
    elseif tok == "<identifier>" then
      if rshift(tokinfo, 28) ~= CT_TYPEDEF then break end
      tdef = band(tokinfo, 0xffff)
      next()
    elseif tok == "STRUCT" then
      tdef = decl_struct(d, CTINFO_STRUCT)
    elseif tok == "UNION" then
      tdef = decl_struct(d, CTINFO_STRUCT + CTF_UNION)
    elseif tok == "ENUM" then
      tdef = decl_enum(d)
    elseif tok == "$" then
      tdef = valid
      next()
    else
      break
    end
  end

  if band(cds, CDF_COMPLEX) ~= 0 then
    tdef = size == 4 and CTID_COMPLEX_FLOAT or CTID_COMPLEX_DOUBLE
  end
  if tdef ~= 0 then
    push_type(d, tdef)
  else
    local info, align = 0, nil
    if band(cds, CDF_VOID) ~= 0 then
      info, size, align = CTINFO_VOID, -1, 0
    else
      if band(cds, CDF_UNSIGNED) ~= 0 then info = CTF_UNSIGNED end
      if band(cds, CDF_BOOL) ~= 0 then
        if band(cds, bnot(CDF_SCL + CDF_BOOL + CDF_INT + CDF_SIGNED + CDF_UNSIGNED)) ~= 0 then
          err_invtype()
        end
        info = bor(info, CTF_BOOL)
        if band(cds, CDF_SIGNED) == 0 then info = bor(info, CTF_UNSIGNED) end
        if size == 0 then size = 1 end
      elseif band(cds, CDF_FP) ~= 0 then
        info = CTF_FP
        if band(cds, CDF_LONG) ~= 0 then size = LDSIZE end
      elseif band(cds, CDF_CHAR) ~= 0 then
        if band(cds, CDF_SIGNED + CDF_UNSIGNED) == 0 then info = bor(info, UCHAR) end
      elseif band(cds, CDF_SHORT) ~= 0 then
        size = 2
      elseif band(cds, CDF_LONGLONG) ~= 0 then
        size = 8
      elseif band(cds, CDF_LONG) ~= 0 then
        info = info + CTF_LONG
        size = LONGSIZE
      elseif size == 0 then
        if band(cds, CDF_SIGNED + CDF_UNSIGNED) == 0 then
          errmsg(tok, "declaration specifier expected")
        end
        size = 4
      end
      align = fls(size)
    end
    local attr = DATTR[d]
    push(d, info + band(attr, CTF_QUAL) + lshift(align, 16), size, 0)
    DATTR[d] = band(attr, bnot(CTF_QUAL))
  end
  DSPEC[d] = DPOS[d]
  DSATTR[d] = DATTR[d]
  return band(cds, CDF_SCL), d
end

local function decl_array(d)
  local info, nelem = CTINFO_ARRAY, -1
  if ISATTR[tok] then decl_attributes(d) end
  if opt("?") then
    info = CTINFO_ARRAY + CTF_VLA
  elseif tok ~= "]" then
    nelem = expr_ksize()
  end
  check("]")
  add(d, info, nelem, 0)
end

local function decl_func(fd)
  local nargs, info = 0, CTINFO_FUNC
  local lastid, anchor = 0, 0
  if tok ~= ")" then
    repeat
      if opt(".") then
        check(".")
        check(".")
        info = CTINFO_FUNC + CTF_VARARG
        break
      end
      local _, d = decl_spec(CDF_REGISTER)
      DMODE[d] = MODE_DIRECT + MODE_ABSTRACT
      declarator(d)
      local id = decl_intern(d)
      local name = DNAME[d]
      decl_end(d)
      local _, pinfo = raw(id)
      local t = rshift(pinfo, 28)
      if t == CT_VOID then
        break
      elseif t == CT_ARRAY then
        if band(pinfo, CTF_VECTOR + CTF_COMPLEX) == 0 then
          id = intern(PTRINFO + band(pinfo, 0xffff), PTRSIZE)
        end
      elseif t == CT_FUNC then
        id = intern(PTRINFO + id, PTRSIZE)
      end
      local fid = new(CTINFO_FIELD + id, nargs, name)
      if anchor ~= 0 then setsib(lastid, fid) else anchor = fid end
      lastid = fid
      nargs = nargs + 1
    until not opt(",")
  end
  check(")")
  if tok == "{" then  -- Skip a function body.
    local level = 1
    next()
    skipping = true
    while true do
      if tok == "{" then
        level = level + 1
      elseif tok == "}" then
        level = level - 1
        if level == 0 then break end
      elseif tok == "<eof>" then
        err_token("}")
      end
      next()
    end
    skipping = false
    tok = ";"  -- Fine for decl_multi(), an error in decl_single().
  end
  add(fd, info, nargs, anchor)
end

function declarator(d)
  depth = depth + 1
  if depth > 20 then err_levels() end

  while true do  -- Head of the declarator.
    if tok == "*" then
      next()
      if ISATTR[tok] then decl_attributes(d) end
      local attr = DATTR[d]
      local info, size = PTRINFO, PTRSIZE
      if attr ~= 0 then
        if PTRSIZE == 8 and band(attr, 0xff00) == 0x400 then
          info, size = CTINFO_PTR + 2 * CTALIGN_1, 4
        end
        info = info + band(attr, CTF_QUAL + CTF_REF)
        DATTR[d] = band(attr, bnot(CTF_QUAL + 0xff00))
      end
      push(d, info, size, 0)
    elseif tok == "&" or tok == "&&" then
      next()
      DATTR[d] = band(DATTR[d], bnot(CTF_QUAL + 0xff00))
      push(d, PTRINFO + CTF_CONST + CTF_REF, PTRSIZE, 0)
    else
      break
    end
  end

  if tok == "<identifier>" then
    if band(DMODE[d], MODE_DIRECT) == 0 then err_token("<eof>") end
    DNAME[d] = str
    DNAMEID[d] = valid
    next()
  elseif tok == "(" then  -- Inner declarator or first function parameter.
    next()
    if ISATTR[tok] then decl_attributes(d) end
    if band(DMODE[d], MODE_ABSTRACT) ~= 0 and (tok == ")" or istypedecl()) then
      decl_func(d)
    else
      local at = DPOS[d]
      declarator(d)
      check(")")
      DPOS[d] = at
    end
  elseif band(DMODE[d], MODE_ABSTRACT) == 0 then
    err_token("<identifier>")
  end

  while true do  -- Tail of the declarator.
    if tok == "(" then
      next()
      decl_func(d)
    elseif tok == "[" then
      next()
      decl_array(d)
    else
      break
    end
  end

  if tok == ":" and band(DMODE[d], MODE_FIELD) ~= 0 then
    next()
    DBITS[d] = expr_ksize()
  end

  if ISATTR[tok] then decl_attributes(d) end
  local attr = DATTR[d]
  if band(attr, CTFP_ALIGNED) ~= 0 and band(DMODE[d], MODE_FIELD) == 0 and
     rshift(SINFO[DPOS[d]], 28) ~= CT_FUNC then
    push(d, CTINFO_ALIGN, band(rshift(attr, 16), 15), 0)
  end
  depth = depth - 1
end

function decl_abstract()
  local _, d = decl_spec(0)
  DMODE[d] = MODE_ABSTRACT
  declarator(d)
  local id = decl_intern(d)
  decl_end(d)
  return id
end

local function pragma(pragmaline)
  next()
  if tok ~= "<identifier>" or str ~= "pack" then  -- Ignore other pragmas.
    while tok ~= "<eof>" and curline() == pragmaline do next() end
    return
  end
  next()
  check("(")
  if tok == "<identifier>" then
    if str == "push" then
      if curpack >= 6 then err_levels(tok) end
      PACK[curpack + 1] = PACK[curpack]
      curpack = curpack + 1
    elseif str == "pop" then
      if curpack > 0 then curpack = curpack - 1 end
    else
      err_symbol()
    end
    next()
    if not opt(",") then return check(")") end
  end
  if tok == "<integer>" then
    PACK[curpack] = val ~= 0 and fls(val) or 0
    next()
  else
    PACK[curpack] = 255
  end
  check(")")
end

-- Handle a line marker: "# 1 file" or "#line 1 file".
local function line_marker(hashline)
  local newline = val
  while tok ~= "<eof>" and curline() == hashline do next() end
  setline(newline)
end

local function decl_multi()
  local first = true
  while tok ~= "<eof>" do
    if tok == ";" then
      next()
      first = false
    elseif tok == "#" then
      local hashline = curline()
      next()
      if tok == "<integer>" then
        line_marker(hashline)
      elseif tok == "<identifier>" and str == "line" then
        next()
        if tok ~= "<integer>" then err_token("<identifier>") end
        line_marker(hashline)
      elseif tok == "<identifier>" and str == "pragma" then
        pragma(hashline)
      else
        err_symbol()
      end
    else
      local scl, d = decl_spec(CDF_TYPEDEF + CDF_EXTERN + CDF_STATIC)
      -- A struct, union or enum may come without a declarator.
      if not ((tok == ";" or tok == "<eof>") and
              rshift(SINFO[DBASE[d]], 28) == CT_TYPEDEF) then
        while true do
          declarator(d)
          local id = decl_intern(d)
          local name = DNAME[d]
          if name and DNAMEID[d] == 0 then  -- Redeclarations are ignored.
            if band(scl, CDF_TYPEDEF) ~= 0 then
              id = new(CTINFO_TYPEDEF + id, 0)
            else
              local redir = DREDIR[d]
              local info, _, sib = get(id)
              if rshift(info, 28) ~= CT_FUNC then
                sib = 0
                if band(scl, CDF_STATIC) ~= 0 then
                  local info, size = decl_constinit(id)
                  id = new(info, size)
                  redir = nil
                else
                  id = new(CTINFO_EXTERN + id, 0)
                end
              end
              if redir then
                local aid = new(CTINFO_REDIR, 0, redir)
                if sib ~= 0 then setsib(aid, sib) end
                setsib(id, aid)
              end
            end
            addname(id, name)
          end
          if not opt(",") then break end
          decl_reset(d)
        end
      end
      decl_end(d)
      if tok == "<eof>" and first then break end  -- One may omit the ';'.
      first = false
      check(";")
    end
  end
end

-- Parse source, with an array of n type parameters. With multi these are
-- declarations. Otherwise it is one abstract type, and its id is returned. Nothing
-- that a failed parse leaves behind matters to the next one.
return function(source, multi, kwhidden, n, parameters)
  source = match(source, "^%Z*")
  splices = nil
  if find(source, "\\", 1, true) then source = splice(source) end
  src, pos, line = source, 1, 1
  tok = nil
  tags, skipping = false, false
  hidden = kwhidden
  params, nparams, parampos = parameters, n, 1
  depth, curpack = 0, 0
  PACK[0] = 255
  stop, dtop = 1, 0
  mode = multi and MODE_CDEF or MODE_TYPE
  local id
  next()
  if multi then
    decl_multi()
  else
    local _, d = decl_spec(0)
    declarator(d)
    id = decl_intern(d)
    if tok ~= "<eof>" then err_token("<eof>") end
  end
  if parampos <= nparams then err_numparam() end
  params = nil
  return id
end

-- Lua to LuaJIT bytecode compiler. One pass, a port of LuaJIT's lj_lex.c and
-- lj_parse.c. Functions keep the structure of their C counterparts, because
-- register allocation, constant order and line numbers must come out the same.
--
-- Tokens are the strings LuaJIT prints for them, so comparing one is a single
-- bytecode. BC_* and V_* are replaced by numbers in build.lua.
-- Bytecode positions are absolute indexes into one shared instruction stack:
-- a nested function is built above its parent, like ls->bcstack in C.

-- Private copies of the libraries, and the primitives in src/compile/compile.c. There are
-- no other globals. Running this chunk creates one instance of the compiler.
local base, string, bit, throw, more, concat, number, negate, ktab, newproto = ...
local byte, char, sub, find, match = string.byte, string.char, string.sub, string.find, string.match
local gsub, gmatch = string.gsub, string.gmatch
local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
local lshift, rshift, arshift = bit.lshift, bit.rshift, bit.arshift
local tonumber, type, error, pcall = base.tonumber, base.type, base.error, base.pcall

-- One function cannot have all the locals.
local function instance()

-- Lexer state.
local src, chunk, pos, line, lastline
local tok, tokval
local tokstart               -- start of the last number or string token
local iscdata                -- the last number token was an FFI literal
local counted                -- token whose line breaks lookahead() counted
local eol                    -- "\n" if the source has no "\r", else nil
local relined                -- a line directive was seen: lines may go back
local level
local partial                -- the reader may have more source
local stopat                 -- what the token cut off by the end of src waits for
local failed = true          -- fail() has raised an error, or not used yet
local fr2                    -- 1 for two-slot frames, 0 to generate for one-slot

-- Expression descriptors, indexed by expression slot. The jump lists ET and EF
-- are -1 in every slot that has none, so only their owners write them. A slot
-- is used per nested expression, and nesting is limited to 200 levels.
local EK, EI, EA, EV, ET, EF = {}, {}, {}, {}, {}, {}
local ebase                  -- first slot free for the current statement

-- Instruction stack with line numbers. RD holds D, or B*256+C.
local OP, RA, RD, LN = {}, {}, {}, {}

-- Current function.
local pc, pcbase, lasttarget, jpc, freereg, nactvar, framesize
local kt, kgc, kn, nkgc, nkn
local vbase, abase, numparams, fline
local vararg, haschild, hasreturn, fixupreturn, hasffi, hasbitop
local bl, blbase             -- current scope, outermost scope of the function
local fl                     -- function nesting level

-- Per nesting level, reused: upvalue maps and what inner functions need.
local FUVMAP, FUVTMP, FUVIDX, FNUV, FVBASE, FBL, FLINE = {}, {}, {}, {}, {}, {}, {}
local FKGC, FKN = {}, {}
local short_pos, short_vtop, short_base  -- after a short function: see short_text()
local FMIN, FMAX = {}, {}    -- lines of dropped instructions

-- Variable stack, shared by variables, gotos and labels.
-- VNAME: name, number of a hidden loop variable, BREAK, CONTINUE, or false for
-- a resolved goto. VINFO: false, true (assigned), "const", "goto" or "label".
local VNAME, VINFO, VSLOT, VPREV, VSTART, VEND = {}, {}, {}, {}, {}, {}
local BREAK, CONTINUE = "(break)", "(continue)"
local vtop
local vmap                   -- name -> innermost variable
local ACT = {}               -- abase + register -> variable

-- Scope stack.
local SNACT, SVSTART, SLOOP, SUPVAL, SJUMPS = {}, {}, {}, {}, {}

-- Names, and keywords that are names unless a statement of their own follows.
local SOFT = { ["<name>"] = true, ["goto"] = true, ["const"] = true, ["continue"] = true }
local ISEND = { ["else"] = true, ["elseif"] = true, ["end"] = true, ["until"] = true, ["<eof>"] = true }

-- Binary operators in the order of lj_parse.c, then the ternary operator.
-- Floor division has no opcode of its own, and comes first.
local OPR = { ["//"]=0, ["+"]=1, ["-"]=2, ["*"]=3, ["/"]=4, ["%"]=5, ["^"]=6,
  ["&"]=7, ["|"]=8, ["~"]=9, ["<<"]=10, [">>"]=11, ["~>>"]=12, [".."]=13,
  ["~="]=14, ["!="]=14, ["=="]=15, ["<"]=16, [">="]=17, ["<="]=18, [">"]=19,
  ["and"]=20, ["&&"]=20, ["or"]=21, ["||"]=21, ["??"]=22, ["?"]=23 }

-- Errors ----------------------------------------------------------------------

local function shortname()
  local c = byte(chunk)
  if c == 64 then
    if #chunk > 60 then return "..." .. match(sub(chunk, #chunk - 55), "^%Z*") end
    return match(chunk, "^%Z*", 2)
  end
  local s = match(chunk, "^%Z*")
  if c == 61 then return sub(s, 2, 60) end
  local n = #match(sub(s, 1, 48), "^[^%z\1-\31]*")
  if #s > n then return '[string "' .. sub(s, 1, n > 45 and 45 or n) .. '..."]' end
  return '[string "' .. s .. '"]'
end

-- Give up on the current token if the character at p is not there yet. pat finds
-- the characters which can end the token or make it invalid.
local function need(p, pat)
  if partial and p > #src then
    stopat = pat
    error()
  end
end

local function fail(msg, near)
  msg = shortname() .. ":" .. line .. ": " .. msg
  if near then msg = msg .. " near '" .. match(near, "^%Z*") .. "'" end
  failed = true
  throw(msg)
end

-- A token as LuaJIT prints it. It leaves out a zero byte.
local function tokstr(t)
  if t == "\0" then return nil end
  if #t == 1 and find(t, "%c") then return "char(" .. byte(t) .. ")" end
  return t
end

-- Text of the number at p without underscores, and the position after it.
local function number_text(p)
  local s = match(src, "^%.?[%w_.\128-\255]+", p)
  p = p + #s
  local exponent = find(s, "^0_*[xX]") and "[pP]_*$" or "[eE]_*$"
  while find(s, exponent) and find(src, "^[+-]", p) do
    local m = match(src, "^[+-][%w_.\128-\255]*", p)
    s = s .. m
    p = p + #m
  end
  return gsub(s, "_", ""), p
end

local function uleb(n)
  local s = ""
  while n >= 128 do
    local r = n % 128
    s = s .. char(r + 128)
    n = (n - r) / 128
  end
  return s .. char(n)
end

-- LuaJIT writes the variable info of a finished function to the buffer that
-- holds the token text. A short function ends after its next token was read, so
-- an error at that token shows the start of the variable info instead.
local function short_text()
  local f = fl + 1
  if FNUV[f] > 0 then return VNAME[FUVMAP[f][0]] end
  local s, lastpc = "", short_base
  for v = FVBASE[f], short_vtop - 1 do
    local n = VNAME[v]
    if VINFO[v] ~= "goto" and VINFO[v] ~= "label" then
      if type(n) == "string" then return s .. n end
      s = s .. char(n) .. uleb(VSTART[v] - lastpc) .. uleb(VEND[v] - VSTART[v])
      if find(s, "%z") then return s end
      lastpc = VSTART[v]
    end
  end
  return s
end

local function err_near(msg)
  local s = tok
  if pos == short_pos and (s == "<name>" or s == "<number>" or s == "<string>") then
    s = short_text()
  elseif s == "<name>" then
    s = tokval
  elseif s == "<number>" then
    s = number_text(tokstart)
  elseif s == "<string>" then
    local d = match(src, "^%[=*%[", tokstart) or sub(src, tokstart, tokstart)
    s = d .. tokval .. gsub(d, "%[", "]")
  else
    s = tokstr(s)
  end
  fail(msg, s)
end

local function err_expected(t)
  err_near("'" .. t .. "' expected")
end

local function err_limit(limit, what, l)
  if l == 0 then fail("main function has more than " .. limit .. " " .. what) end
  fail("function at line " .. l .. " has more than " .. limit .. " " .. what)
end

-- Lexer -----------------------------------------------------------------------

local next, lex_init
do

-- Character classes: 0 a token of its own, 1 identifier, 2 digit, 3 blank,
-- 4 newline, 5 "-", 6 "[", 7 quote, 8 other multi-character token, 9 "=", 10 ".".
local CLASS, SINGLE = {}, {}
for c = 0, 255 do
  CLASS[c] = c >= 128 and 1 or 0
  SINGLE[c] = char(c)
end
for c = 48, 57 do CLASS[c] = 2 end
for c = 65, 90 do CLASS[c] = 1; CLASS[c + 32] = 1 end
CLASS[95] = 1
CLASS[32], CLASS[9], CLASS[11], CLASS[12] = 3, 3, 3, 3
CLASS[10], CLASS[13] = 4, 4
CLASS[45], CLASS[91], CLASS[34], CLASS[39] = 5, 6, 7, 7
for c in gmatch("<>~!:?&|/", ".") do CLASS[byte(c)] = 8 end
CLASS[61], CLASS[46] = 9, 10

local KEYWORD = {}
for w in gmatch([[and break const continue do else elseif end false for function
goto if in local nil not or repeat return then true until while]], "%a+") do
  KEYWORD[w] = w
end

local function lex_number(p)
  tokstart = p
  local s
  s, pos = number_text(p)
  need(pos)
  tokval, iscdata = number(s)
  if not tokval then fail("malformed number", s) end
  tok = "<number>"
end

local function too_many_lines()
  line = 0x7fffff00
  fail("chunk has too many lines", SOFT[tok] and "" or tokstr(tok or "\0"))
end

-- Count and normalize line breaks in a piece of source.
local function lines_slow(s)
  local t, n, p = {}, 0, 1
  while true do
    local q = find(s, "[\r\n]", p)
    if not q then break end
    n = n + 1
    t[n] = sub(s, p, q - 1)
    local a, b = byte(s, q, q + 1)
    p = q + ((b == 10 or b == 13) and b ~= a and 2 or 1)
  end
  line = line + n
  if line >= 0x7fffff00 then too_many_lines() end
  t[n + 1] = sub(s, p)
  return concat(t, "\n")
end

-- Read a long bracket. p is the first "[", q the second one.
local function lex_long(p, q, comment)
  local eq = sub(src, p + 1, q - 1)
  local a, b = find(src, "]" .. eq .. "]", q + 1, true)
  if not a then
    need(#src + 1, "]")
    lines_slow(sub(src, q + 1))
    fail(comment and "unfinished long comment" or "unfinished long string", "<eof>")
  end
  pos = b + 1
  if eol then
    local n, e = line, find(src, "\n", q + 1, true)
    while e and e < a do
      n = n + 1
      e = find(src, "\n", e + 1, true)
    end
    if p ~= counted then line = n end
    if n >= 0x7fffff00 then too_many_lines() end
    if comment then return end
    if byte(src, q + 1) == 10 then q = q + 1 end
    return sub(src, q + 1, a - 1)
  end
  local l = line
  local s = lines_slow(sub(src, q + 1, a - 1))
  if p == counted then line = l end
  return byte(s) == 10 and sub(s, 2) or s  -- A leading line break is dropped.
end

local ESC = { [97]="\a", [98]="\b", [102]="\f", [110]="\n", [114]="\r", [116]="\t",
  [118]="\v", [92]="\\", [34]='"', [39]="'" }

-- Read a string with escapes or errors. start replaces the quote in errors.
local function lex_string(p, d, start)
  local t, n = { start or char(d) }, 1
  local l0 = line
  local pat = d == 34 and '^[^"\\\r\n]*' or "^[^'\\\r\n]*"
  local q = p + 1
  local function bad(at)
    need(at)
    fail("invalid escape sequence", concat(t))
  end
  while true do
    local s = match(src, pat, q)
    n = n + 1
    t[n] = s
    q = q + #s
    local c = byte(src, q)
    if c == d then break end
    if not c then
      need(q, d == 34 and '["\\\r\n]' or "['\\\r\n]")
      fail("unfinished string", "<eof>")
    end
    if c ~= 92 then fail("unfinished string", concat(t)) end
    c = byte(src, q + 1)
    q = q + 2
    local e = ESC[c]
    if not e then
      if c == 10 or c == 13 then
        local b = byte(src, q)
        if (b == 10 or b == 13) and b ~= c then q = q + 1 end
        line = line + 1
        e = "\n"
      elseif c == 120 then
        local h = match(src, "^%x%x", q)
        if not h then bad(find(src, "^%x", q) and q + 1 or q) end
        e = char(tonumber(h, 16))
        q = q + 2
      elseif c == 122 then
        local w = match(src, "^%s*", q)
        lines_slow(w)
        q = q + #w
        e = ""
      elseif c == 117 then
        if byte(src, q) ~= 123 then bad(q) end
        local u = 0
        repeat
          q = q + 1
          local h = match(src, "^%x", q)
          if not h then bad(q) end
          u = u * 16 + tonumber(h, 16)
          if u >= 0x110000 then bad(q) end
        until byte(src, q + 1) == 125
        q = q + 2
        if u >= 0xd800 and u < 0xe000 then bad(q - 1) end
        if u < 0x80 then
          e = char(u)
        elseif u < 0x800 then  -- char() drops the fractions.
          e = char(0xc0 + u / 64, 0x80 + u % 64)
        elseif u < 0x10000 then
          e = char(0xe0 + u / 4096, 0x80 + u / 64 % 64, 0x80 + u % 64)
        else
          e = char(0xf0 + u / 262144, 0x80 + u / 4096 % 64, 0x80 + u / 64 % 64, 0x80 + u % 64)
        end
      elseif not c then
        need(q - 1)
        fail("unfinished string", "<eof>")
      else
        local m = match(src, "^%d%d?%d?", q - 1)
        if not m or tonumber(m) > 255 then bad(q - 1) end
        e = char(tonumber(m))
        q = q - 1 + #m
        if #m < 3 then need(q) end
      end
    end
    n = n + 1
    t[n] = e
  end
  t[1] = ""
  pos = q + 1
  if p == counted then line = l0 end
  return concat(t)
end

-- Line directive: # line ["chunkname"]. p is the "#" at the start of a line.
-- Returns the start of the next line, or nil if it is a normal "#".
local function lex_linedir(p)
  local bad = "malformed line number directive"
  p = match(src, "^[ \t]*()", p + 1)
  need(p)
  if not find(src, "^%d", p) then return nil end
  local n
  p = p - 1
  repeat
    if n and n >= 214748338 then fail(bad) end  -- LuaJIT's overflow limit.
    p = p + 1
    n = (n or 0) * 10 + byte(src, p) - 48
  until not find(src, "^%d", p + 1)
  p = match(src, "^[ \t]*()", p + 1)
  need(p)
  if byte(src, p) == 34 then
    local l = line
    local prefix = find(src, "^[=@ ]", p + 1) and "" or "@"
    local name = lex_string(p, 34, '"' .. prefix)
    need(pos)
    if line ~= l then fail(bad, '"') end
    chunk = prefix .. name
    p = match(src, "^[ \t]*()", pos)
    need(p)
  end
  local a, b = byte(src, p, p + 1)
  if a == 10 or a == 13 then
    need(p + 1)
    line = line + 1
    if line >= 0x7fffff00 then too_many_lines() end
    p = p + ((b == 10 or b == 13) and b ~= a and 2 or 1)
  elseif a then
    fail(bad, tokstr(char(a)))
  end
  line = n
  relined = true
  return p
end

-- Tokens that may be longer than one character, except "-", "[" and "=".
local function lex_multi(p, c, d)
  local t
  if c == 46 then
    if d == 46 then
      t = byte(src, p + 2) == 46 and "..." or ".."
    elseif d and d >= 48 and d <= 57 then
      return lex_number(p)
    else
      t = "."
    end
  elseif c == 126 then
    if d == 61 then
      t = "~="
    elseif d == 62 then
      if byte(src, p + 2) ~= 62 then
        need(p + 2)
        fail("unexpected symbol", "~")
      end
      t = "~>>"
    else
      t = "~"
    end
  elseif c == 60 then
    t = d == 61 and "<=" or d == 60 and "<<" or "<"
  elseif c == 62 then
    t = d == 61 and ">=" or d == 62 and ">>" or ">"
  elseif c == 58 then
    t = d == 58 and "::" or ":"
  elseif c == 33 then
    t = d == 61 and "!=" or "!"
  elseif c == 63 then
    t = d == 46 and "?." or d == 63 and "??" or "?"
  elseif c == 38 then
    t = d == 38 and "&&" or "&"
  elseif c == 47 then
    t = d == 47 and "//" or "/"
  else
    t = d == 124 and "||" or "|"
  end
  tok = t
  pos = p + #t
end

-- Read the next token. Like lj_lex_next.
local function lex()
  lastline = line
  local p = pos
  local c, d, x = byte(src, p, p + 2)
  if c == 32 then
    p = p + 1
    c = d
    d = x
  end
  while true do
    local k = CLASS[c]
    if k == 1 then
      local s = match(src, "^[%w_\128-\255]+", p)
      pos = p + #s
      tokval = s
      tok = KEYWORD[s] or "<name>"
      return
    end
    if k == 0 then
      pos = p + 1
      tok = SINGLE[c]
      return
    elseif k == 10 and CLASS[d] == 1 then
      pos = p + 1
      tok = "."
      return
    elseif k == 4 then
      line = line + 1
      if line >= 0x7fffff00 then
        need(p + 1)
        too_many_lines()
      end
      p = p + 1
      x = c
      c, d = byte(src, p, p + 1)
      if c ~= x and (c == 10 or c == 13) then
        p = p + 1
        c, d = byte(src, p, p + 1)
      end
      if c == 32 or c == 9 then
        p = find(src, "[^ \t]", p) or #src + 1
        c, d = byte(src, p, p + 1)
      else
        while c == 35 do
          local q = lex_linedir(p)
          if not q then break end
          p = q
          c, d = byte(src, p, p + 1)
        end
      end
    elseif k == 9 then
      if d == 61 then
        pos = p + 2
        tok = "=="
        return
      end
      pos = p + 1
      tok = "="
      return
    elseif k == 8 or k == 10 then
      return lex_multi(p, c, d)
    elseif k == 3 then
      p = p + 1
      c, d = byte(src, p, p + 1)
    elseif k == 7 then
      local s = match(src, c == 34 and '^[^"\\\r\n]*' or "^[^'\\\r\n]*", p + 1)
      local e = p + #s + 1
      if byte(src, e) == c then
        pos = e + 1
      else
        s = lex_string(p, c)
      end
      tok, tokval, tokstart = "<string>", s, p
      return
    elseif k == 2 then
      d = CLASS[d]
      if d ~= 1 and d ~= 2 and d ~= 10 then
        pos = p + 1
        tok, tokval, tokstart = "<number>", c - 48, p
        iscdata = false
        return
      end
      return lex_number(p)
    elseif k == 5 then
      if d ~= 45 then
        if d == 62 then
          pos = p + 2
          tok = "->"
          return
        end
        pos = p + 1
        tok = "-"
        return
      end
      p = p + 2
      local q
      if byte(src, p) == 91 then
        local _
        _, q = find(src, "^=*%[", p + 1)
      end
      if q then
        lex_long(p, q, true)
        p = pos
      else
        q = eol and find(src, eol, p, true) or not eol and find(src, "[\r\n]", p)
        if not q then
          q = #src + 1
          need(q, not find(src, "^%[?=*$", p) and "[\r\n]" or nil)
        end
        p = q
      end
      c, d = byte(src, p, p + 1)
    elseif k == 6 then
      if d == 91 or d == 61 then
        local _, q = find(src, "^=*%[", p + 1)
        if not q then
          local s = match(src, "^%[=*", p)
          need(p + #s)
          fail("invalid long string delimiter", s)
        end
        tokstart = p
        tokval = lex_long(p, q)
        tok = "<string>"
        return
      end
      pos = p + 1
      tok = "["
      return
    else
      pos = p
      tok = "<eof>"
      return
    end
  end
end

-- The same for source in pieces. LuaJIT looks at the character after a token, and
-- asks the reader for the next piece when it needs a character it does not have.
-- So a token at the end of a piece is read again together with the next piece.
local function lex_partial()
  while true do
    local p, l, s, r = pos, line, chunk, relined
    stopat = nil
    local ok, err = pcall(lex)
    if ok then
      if pos <= #src then return end
    elseif failed then
      throw(err)
    elseif err then  -- Out of memory.
      error(err, 0)
    end
    line, chunk, relined = l, s, r
    local t, n = { sub(src, p) }, 1
    repeat
      s = more()
      if not s then break end
      n = n + 1
      t[n] = s
      if eol and find(s, "\r", 1, true) then eol = nil end
    until not stopat or find(s, stopat)
    src = concat(t)
    pos = 1
    counted = counted - p + 1
    short_pos = 0
    if not s then
      partial = false
      next = lex
      return lex()
    end
  end
end

-- Start with a piece of source. See the end of this file for the arguments.
function lex_init(source, first, ispartial)
  src, partial = source, ispartial
  pos, line, lastline = 1, first, first
  if first == 0 then  -- Line directives are recognized after a line break.
    src = "\n" .. source
  end
  eol = not find(src, "\r", 1, true) and "\n" or nil
  next = ispartial and lex_partial or lex
end

end

-- Kind of the token after the current one. As in LuaJIT, the line number moves
-- on to that token. The token is read again later, without counting its lines.
local function lookahead()
  local l, t, v, s = lastline, tok, tokval, tokstart
  next()
  local r, p = tok, pos
  if r == "<string>" or r == "<number>" then
    p = tokstart
  elseif r == "<name>" then
    p = p - #tokval
  elseif r ~= "<eof>" then
    p = p - #r
  end
  counted = p
  pos, lastline, tok, tokval, tokstart = p, l, t, v, s
  return r
end

local function check(t)
  if tok ~= t then err_expected(t) end
  next()
end

local function check_match(what, who, l)
  if tok ~= what then
    if l == line then err_expected(what) end
    err_near("'" .. what .. "' expected (to close '" .. who .. "' at line " .. l .. ")")
  end
  next()
end

local function name()
  if not SOFT[tok] then err_expected("<name>") end
  local s = tokval
  next()
  return s
end

-- Constants -------------------------------------------------------------------

local function const_num(v)
  local i = kt[v]
  if i then return i end
  i = nkn
  kt[v] = i
  kn[i] = v
  nkn = i + 1
  return i
end

local function const_str(s)
  local i = kt[s]
  if i then return i end
  i = nkgc
  kt[s] = i
  kgc[i] = s
  nkgc = i + 1
  return i
end

-- Add a prototype, template table or FFI literal.
local function const_gc(o)
  local i = nkgc
  kgc[i] = o
  nkgc = i + 1
  return i
end

-- Jump lists ------------------------------------------------------------------
-- A jump is stored biased by 0x8000. -1 ends a list.

local function jmp_novalue(list)
  while list ~= -1 do
    local p = list > pcbase and list - 1 or list
    local o = OP[p]
    if o ~= BC_ISTC and o ~= BC_ISFC and RA[p] ~= 255 then return true end
    local d = RD[list]
    if d == 0x7fff then return false end
    list = list + d - 0x7fff
  end
  return false
end

local function jmp_patchtestreg(p, reg)
  local i = p > pcbase and p - 1 or p
  local o = OP[i]
  if o == BC_ISTC or o == BC_ISFC then
    if reg ~= 255 and reg ~= RD[i] then
      RA[i] = reg
    else
      OP[i] = o + 2
      RA[i] = 0
    end
  elseif RA[i] == 255 then
    if reg == 255 then
      OP[i] = BC_JMP
      RA[i] = RA[p]
      RD[i] = 0x8000
    else
      RA[i] = reg
      if reg >= RA[i + 1] then RA[i + 1] = reg + 1 end
    end
  else
    return false
  end
  return true
end

local function jmp_dropval(list)
  while list ~= -1 do
    jmp_patchtestreg(list, 255)
    local d = RD[list]
    if d == 0x7fff then return end
    list = list + d - 0x7fff
  end
end

local function jmp_patchins(p, dest)
  local d = dest - p + 0x7fff
  if d < 0 or d > 65535 then err_near("control structure too long") end
  RD[p] = d
end

-- Append list l2 to l1 and return the result.
local function jmp_append(l1, l2)
  if l2 == -1 then return l1 end
  if l1 == -1 then return l2 end
  local list = l1
  while true do
    local d = RD[list]
    if d == 0x7fff then break end
    list = list + d - 0x7fff
  end
  jmp_patchins(list, l2)
  return l1
end

local function jmp_patchval(list, vtarget, reg, dtarget)
  while list ~= -1 do
    local d = RD[list]
    local nxt = d == 0x7fff and -1 or list + d - 0x7fff
    jmp_patchins(list, jmp_patchtestreg(list, reg) and vtarget or dtarget)
    list = nxt
  end
end

local function jmp_tohere(list)
  lasttarget = pc
  if list ~= -1 then
    jpc = jpc == -1 and list or jmp_append(jpc, list)
  end
end

local function jmp_patch(list, target)
  if target == pc then
    jmp_tohere(list)
  else
    jmp_patchval(list, target, 255, target)
  end
end

-- Registers and emitter -------------------------------------------------------

local function reg_bump(n)
  if n >= 250 then err_near("function or expression too complex") end
  framesize = n
end

local function reg_reserve(n)
  n = freereg + n
  if n > framesize then reg_bump(n) end
  freereg = n
end

local function emit(o, a, d)
  local p = pc
  if jpc ~= -1 then
    local list = jpc
    jpc = -1
    jmp_patchval(list, p, 255, p)
  end
  OP[p] = o
  RA[p] = a
  RD[p] = d
  LN[p] = lastline
  pc = p + 1
  return p
end

-- The line of instruction p is about to be lost. It still counts for the line
-- range of the function, if a line directive follows.
local function drop_line(p)
  local l = LN[p]
  if l < FMIN[fl] then FMIN[fl] = l end
  if l > FMAX[fl] then FMAX[fl] = l end
end

local function set_line(p, l)
  drop_line(p)
  LN[p] = l
end

local function emit_jmp()
  local list = jpc
  local j = pc - 1
  jpc = -1
  if j >= lasttarget and OP[j] == BC_UCLO then
    RD[j] = 0x7fff
    lasttarget = j + 1
  else
    j = emit(BC_JMP, freereg, 0x7fff)
  end
  if list ~= -1 then jmp_patchins(j, list) end
  return j
end

local function emit_nil(from, n)
  if pc > lasttarget then
    local p = pc - 1
    local o, pfrom = OP[p], RA[p]
    if o == BC_KPRI then
      if RD[p] == 0 then
        if from == pfrom then
          if n == 1 then return end
          OP[p] = BC_KNIL
          RD[p] = from + n - 1
          return
        elseif from == pfrom + 1 then
          OP[p] = BC_KNIL
          RD[p] = from + n - 1
          return
        end
      end
    elseif o == BC_KNIL then
      local pto = RD[p]
      if pfrom <= from and from <= pto + 1 then
        if from + n - 1 > pto then RD[p] = from + n - 1 end
        return
      end
    end
  end
  if n == 1 then emit(BC_KPRI, from, 0) else emit(BC_KNIL, from, from + n - 1) end
end

-- Expressions to registers ----------------------------------------------------

-- Discharge a non-constant expression to any register. Returns the new kind.
local function discharge(e)
  local k = EK[e]
  if k == V_NONRELOC or k <= V_KNUM then
    return k
  elseif k == V_LOCAL then
    EK[e] = V_NONRELOC
    return V_NONRELOC
  elseif k == V_INDEXED then
    local rc, t = EA[e], EI[e]
    if rc < 0 then
      k = emit(BC_TGETS, 0, t * 256 - 1 - rc)
    elseif rc > 255 then
      k = emit(BC_TGETB, 0, t * 256 + rc - 256)
    else
      if rc >= nactvar then freereg = freereg - 1 end
      k = emit(BC_TGETV, 0, t * 256 + rc)
    end
    if t >= nactvar then freereg = freereg - 1 end
  elseif k == V_GLOBAL then
    k = emit(BC_GGET, 0, const_str(EV[e]))
  elseif k == V_UPVAL then
    k = emit(BC_UGET, 0, EI[e])
  elseif k == V_CALL or k == V_CALLNAV then
    EI[e] = EA[e]
    EK[e] = V_NONRELOC
    return V_NONRELOC
  else
    return k
  end
  EI[e] = k
  EK[e] = V_RELOC
  return V_RELOC
end

-- Discharge to a specific register, ignoring branches.
local function toreg_nobranch(e, reg)
  local k = discharge(e)
  if k == V_RELOC then
    RA[EI[e]] = reg
  elseif k == V_NONRELOC then
    local r = EI[e]
    if r ~= reg then emit(BC_MOV, reg, r) end
  elseif k == V_KSTR then
    emit(BC_KSTR, reg, const_str(EV[e]))
  elseif k == V_KNUM then
    local v = EV[e]
    if v >= -32768 and v <= 32767 and v % 1 == 0 then
      emit(BC_KSHORT, reg, v < 0 and v + 65536 or v)
    else
      emit(BC_KNUM, reg, const_num(v))
    end
  elseif k == V_KNIL then
    emit_nil(reg, 1)
  elseif k <= V_KTRUE then
    emit(BC_KPRI, reg, k)
  elseif k == V_KCDATA then
    hasffi = true
    emit(BC_KCDATA, reg, const_gc(EV[e]))
  else
    return k
  end
  EI[e] = reg
  EK[e] = V_NONRELOC
  return V_NONRELOC
end

local function toreg(e, reg)
  local k = toreg_nobranch(e, reg)
  local t, f = ET[e], EF[e]
  if k == V_JMP then t = jmp_append(t, EI[e]) end
  if t ~= f then
    local jfalse, jtrue = -1, -1
    if jmp_novalue(t) or jmp_novalue(f) then
      local jval = k == V_JMP and -1 or emit_jmp()
      jfalse = emit(BC_KPRI, reg, 1)
      emit(BC_JMP, freereg, 0x8001)
      jtrue = emit(BC_KPRI, reg, 2)
      jmp_tohere(jval)
    end
    local jend = pc
    lasttarget = jend
    jmp_patchval(f, jend, reg, jfalse)
    jmp_patchval(t, jend, reg, jtrue)
    ET[e], EF[e] = -1, -1
  end
  EI[e] = reg
  EK[e] = V_NONRELOC
end

local function tonextreg(e)
  -- Variables, fields and plain constants: emit the final register at once.
  local k, r, o, d = EK[e], freereg
  if k == V_LOCAL then
    o = BC_MOV
    d = EI[e]
  elseif k == V_INDEXED then
    local t = EI[e]
    d = EA[e]
    if t >= nactvar then r = r - 1 end
    if d < 0 then
      o = BC_TGETS
      d = t * 256 - 1 - d
    elseif d > 255 then
      o = BC_TGETB
      d = t * 256 + d - 256
    else
      if d >= nactvar then r = r - 1 end
      o = BC_TGETV
      d = t * 256 + d
    end
  elseif k == V_GLOBAL then
    o = BC_GGET
    d = kt[EV[e]] or const_str(EV[e])
  elseif k == V_UPVAL then
    o = BC_UGET
    d = EI[e]
  elseif k == V_KSTR and ET[e] == EF[e] then
    o = BC_KSTR
    d = kt[EV[e]] or const_str(EV[e])
  elseif k == V_CALL then  -- Already there.
    EI[e] = EA[e]
    EK[e] = V_NONRELOC
    return
  elseif ET[e] == EF[e] then
    if k == V_RELOC then
      RA[EI[e]] = r
      if r >= framesize then reg_bump(r + 1) end
      freereg = r + 1
      EI[e] = r
      EK[e] = V_NONRELOC
      return
    elseif k == V_KNUM then
      d = EV[e]
      if d >= -32768 and d <= 32767 and d % 1 == 0 then
        o = BC_KSHORT
        if d < 0 then d = d + 65536 end
      else
        o = BC_KNUM
        d = kt[d] or const_num(d)
      end
    end
  end
  if o then
    freereg = r + 1
    if r >= framesize then reg_bump(r + 1) end
    if jpc ~= -1 then
      emit(o, r, d)
    else
      local p = pc
      OP[p] = o
      RA[p] = r
      RD[p] = d
      LN[p] = lastline
      pc = p + 1
    end
    EI[e] = r
    EK[e] = V_NONRELOC
    return
  end
  k = discharge(e)
  if k == V_NONRELOC and EI[e] >= nactvar then freereg = freereg - 1 end
  r = freereg
  if r >= framesize then reg_bump(r + 1) end
  freereg = r + 1
  if k == V_JMP or ET[e] ~= EF[e] then
    toreg(e, r)
  else
    toreg_nobranch(e, r)
  end
end

local function toanyreg(e)
  local k = EK[e]
  if k == V_LOCAL then
    EK[e] = V_NONRELOC
    return EI[e]
  elseif k >= V_NONRELOC then
    discharge(e)
    if ET[e] == EF[e] then return EI[e] end
    if EI[e] >= nactvar then
      toreg(e, EI[e])
      return EI[e]
    end
  end
  tonextreg(e)
  return EI[e]
end

local function toval(e)
  if ET[e] ~= EF[e] then toanyreg(e) else discharge(e) end
end

local function store(v, e)
  local k = EK[v]
  if k == V_LOCAL then
    VINFO[EA[v]] = true
    if EK[e] == V_NONRELOC and EI[e] >= nactvar then freereg = freereg - 1 end
    toreg(e, EI[v])
    return
  elseif k == V_INDEXED then
    local ra, rc, t = toanyreg(e), EA[v], EI[v]
    if rc < 0 then
      emit(BC_TSETS, ra, t * 256 - 1 - rc)
    elseif rc > 255 then
      emit(BC_TSETB, ra, t * 256 + rc - 256)
    else
      emit(BC_TSETV, ra, t * 256 + rc)
    end
  elseif k == V_GLOBAL then
    local ra = toanyreg(e)
    emit(BC_GSET, ra, const_str(EV[v]))
  else
    VINFO[EA[v]] = true
    toval(e)
    k = EK[e]
    if k <= V_KTRUE then
      emit(BC_USETP, EI[v], k)
    elseif k == V_KSTR then
      emit(BC_USETS, EI[v], const_str(EV[e]))
    elseif k == V_KNUM then
      emit(BC_USETN, EI[v], const_num(EV[e]))
    else
      local ra = toanyreg(e)
      emit(BC_USETV, EI[v], ra)
    end
  end
  if EK[e] == V_NONRELOC and EI[e] >= nactvar then freereg = freereg - 1 end
end

local function method(e, key)
  local obj = toanyreg(e)
  if obj >= nactvar then freereg = freereg - 1 end
  local func = freereg
  emit(BC_MOV, func + 1 + fr2, obj)
  local idx = const_str(key)
  if idx <= 255 then
    reg_reserve(2 + fr2)
    emit(BC_TGETS, func, obj * 256 + idx)
  else
    reg_reserve(3 + fr2)
    emit(BC_KSTR, func + 2 + fr2, idx)
    emit(BC_TGETV, func, obj * 256 + func + 2 + fr2)
    freereg = freereg - 1
  end
  EI[e] = func
  EK[e] = V_NONRELOC
end

-- Branches --------------------------------------------------------------------

-- Opcodes of a comparison and its opposite differ in the lowest bit.
local function invert(p)
  local o = OP[p]
  OP[p] = o % 2 == 0 and o + 1 or o - 1
end

local function branch(e, cond)
  local k = EK[e]
  if k == V_RELOC then
    local p = EI[e]
    if OP[p] == BC_NOT then
      OP[p] = cond and BC_ISF or BC_IST
      RA[p] = 0
      return emit_jmp()
    end
  end
  if k ~= V_NONRELOC then
    reg_reserve(1)
    toreg_nobranch(e, freereg - 1)
  end
  emit(cond and BC_ISTC or BC_ISFC, 255, EI[e])
  local p = emit_jmp()
  if EI[e] >= nactvar then freereg = freereg - 1 end
  return p
end

local function branch_t(e)
  local k, p = discharge(e)
  if k == V_JMP then
    p = EI[e]
    invert(p - 1)
  elseif k == V_KSTR or k == V_KNUM or k == V_KTRUE then
    p = -1
  elseif k <= V_KFALSE then
    toreg_nobranch(e, 255)
    p = emit_jmp()
  else
    p = branch(e, false)
  end
  EF[e] = jmp_append(EF[e], p)
  jmp_tohere(ET[e])
  ET[e] = -1
end

local function branch_f(e)
  local k, p = discharge(e)
  if k == V_JMP then
    p = EI[e]
  elseif k <= V_KFALSE then
    p = -1
  elseif k <= V_KNUM then
    toreg_nobranch(e, 255)
    p = emit_jmp()
  else
    p = branch(e, true)
  end
  ET[e] = jmp_append(ET[e], p)
  jmp_tohere(EF[e])
  EF[e] = -1
end

-- Operators -------------------------------------------------------------------

local binop_left, binop, unop
do

local function isnum(e)
  return EK[e] == V_KNUM and ET[e] == EF[e]
end

local function fold(op, e1, e2)
  if not (isnum(e1) and isnum(e2)) then return false end
  local a, b, n = EV[e1], EV[e2]
  if op == 1 then n = a + b
  elseif op == 2 then n = a - b
  elseif op == 3 then n = a * b
  elseif op == 4 then n = a / b
  elseif op == 5 then n = a % b
  elseif op == 6 then n = a ^ b
  elseif op == 7 then n = band(a, b)
  elseif op == 8 then n = bor(a, b)
  elseif op == 9 then n = bxor(a, b)
  elseif op == 10 then n = lshift(a, b)
  elseif op == 11 then n = rshift(a, b)
  elseif op == 12 then n = arshift(a, b)
  else
    n = a / b
    n = n - n % 1
  end
  if n ~= n or (n == 0 and 1 / n < 0) then return false end
  EV[e1] = n
  return true
end

local function emit_arith(op, e1, e2)
  local rb, rc
  local floor = op == 0
  if floor then op = 4 end
  if op >= 6 then
    if op > 6 then hasbitop = true end
    op = op == 6 and BC_POW or op - 7 + BC_BAND
    rc = toanyreg(e2)
    rb = toanyreg(e1)
  else
    op = op - 1 + BC_ADDVV
    toval(e2)
    local k2 = EK[e2] == V_KNUM
    if k2 then rc = const_num(EV[e2]) end
    if k2 and rc <= 255 then
      op = op - 10
    else
      rc = toanyreg(e2)
      k2 = false
    end
    toval(e1)
    local t
    if EK[e1] == V_KNUM and not k2 then t = const_num(EV[e1]) end
    if t and t <= 255 then
      rb = rc
      rc = t
      op = op - 5
    else
      rb = toanyreg(e1)
    end
  end
  if EK[e1] == V_NONRELOC and EI[e1] >= nactvar then freereg = freereg - 1 end
  if EK[e2] == V_NONRELOC and EI[e2] >= nactvar then freereg = freereg - 1 end
  local p = emit(op, 0, rb * 256 + rc)
  if floor then  -- DIV to a temporary, then round down: BCX_IDIV in vm/bc.h.
    local r = freereg
    if r >= framesize then reg_bump(r + 1) end
    RA[p] = r
    p = emit(BC_ISTYPE, 0, 0xff00 + r)
  end
  EI[e1] = p
  EK[e1] = V_RELOC
end

local function emit_comp(op, e1, e2)
  local ret, ra, rd = e1
  toval(e1)
  if op <= 15 then
    op = op == 15 and BC_ISEQV or BC_ISNEV
    if EK[e1] <= V_KNUM then e1, e2 = e2, e1 end
    ra = toanyreg(e1)
    toval(e2)
    local k = EK[e2]
    if k <= V_KTRUE then
      op = op + 6
      rd = k
    elseif k == V_KSTR then
      op = op + 2
      rd = const_str(EV[e2])
    elseif k == V_KNUM then
      op = op + 4
      rd = const_num(EV[e2])
    else
      rd = toanyreg(e2)
    end
  else
    op = op - 16 + BC_ISLT
    if op == BC_ISGE or op == BC_ISGT then  -- Swap operands: LE or LT.
      op = 3 - op
      e1, e2 = e2, e1
      toval(e1)
      ra = toanyreg(e1)
      rd = toanyreg(e2)
    else
      rd = toanyreg(e2)
      ra = toanyreg(e1)
    end
  end
  if EK[e1] == V_NONRELOC and EI[e1] >= nactvar then freereg = freereg - 1 end
  if EK[e2] == V_NONRELOC and EI[e2] >= nactvar then freereg = freereg - 1 end
  emit(op, ra, rd)
  EI[ret] = emit_jmp()
  EK[ret] = V_JMP
end

function binop_left(op, e)
  if op <= 12 then
    if EK[e] ~= V_KNUM or ET[e] ~= EF[e] then toanyreg(e) end
  elseif op == 13 then
    tonextreg(e)
  elseif op <= 15 then
    if EK[e] > V_KNUM or ET[e] ~= EF[e] then toanyreg(e) end
  elseif op <= 19 then
    if EK[e] ~= V_KNUM or ET[e] ~= EF[e] then toanyreg(e) end
  elseif op == 20 then
    branch_t(e)
  elseif op == 21 then
    branch_f(e)
  else
    tonextreg(e)
    emit(BC_ISNEP, EI[e], 0)
    EA[e] = emit_jmp()
    if EI[e] >= nactvar then freereg = freereg - 1 end
  end
end

function binop(op, e1, e2)
  if op <= 12 then
    if not fold(op, e1, e2) then emit_arith(op, e1, e2) end
  elseif op == 13 then
    toval(e2)
    local p = EI[e2]
    if EK[e2] == V_RELOC and OP[p] == BC_CAT then
      local r = EI[e1]
      if EK[e1] == V_NONRELOC and r >= nactvar then freereg = freereg - 1 end
      RD[p] = r * 256 + RD[p] % 256
      EI[e1] = p
    else
      tonextreg(e2)
      if EI[e2] >= nactvar then freereg = freereg - 1 end
      if EI[e1] >= nactvar then freereg = freereg - 1 end
      EI[e1] = emit(BC_CAT, 0, EI[e1] * 256 + EI[e2])
    end
    EK[e1] = V_RELOC
  elseif op <= 19 then
    emit_comp(op, e1, e2)
  elseif op == 22 then
    tonextreg(e2)
    jmp_tohere(EA[e1])
  else
    discharge(e2)
    if op == 20 then
      EF[e1] = jmp_append(EF[e2], EF[e1])
      ET[e1] = ET[e2]
    else
      ET[e1] = jmp_append(ET[e2], ET[e1])
      EF[e1] = EF[e2]
    end
    ET[e2] = -1
    EF[e2] = -1
    EK[e1] = EK[e2]
    EI[e1] = EI[e2]
    EA[e1] = EA[e2]
    EV[e1] = EV[e2]
  end
end

function unop(op, e)
  if op == BC_NOT then
    ET[e], EF[e] = EF[e], ET[e]
    jmp_dropval(EF[e])
    jmp_dropval(ET[e])
    local k = discharge(e)
    if k <= V_KFALSE then
      EK[e] = V_KTRUE
      return
    elseif k <= V_KCDATA then
      EK[e] = V_KFALSE
      return
    elseif k == V_JMP then
      invert(EI[e] - 1)
      return
    elseif k == V_RELOC then
      reg_reserve(1)
      RA[EI[e]] = freereg - 1
      EI[e] = freereg - 1
      EK[e] = V_NONRELOC
    end
  else
    if op == BC_UNM and ET[e] == EF[e] then
      if EK[e] == V_KNUM and EV[e] ~= 0 then
        EV[e] = -EV[e]
        return
      elseif EK[e] == V_KCDATA then
        negate(EV[e])
        return
      end
    elseif op == BC_BNOT then
      if isnum(e) then
        EV[e] = bnot(EV[e])
        return
      end
      hasbitop = true
    end
    toanyreg(e)
  end
  if EK[e] == V_NONRELOC and EI[e] >= nactvar then freereg = freereg - 1 end
  EI[e] = emit(op, 0, EI[e])
  EK[e] = V_RELOC
end

end

-- Variables -------------------------------------------------------------------

local function vstack_full()
  fail("chunk has more than 65476 local variables")
end

-- Define a variable. n is the number of variables already waiting for var_add.
local function var_new(n, s)
  local v = vmap[s]
  if v and VINFO[v] == "const" then
    fail("attempt to re-declare const variable '" .. s .. "'")
  end
  if nactvar + n >= 200 then err_limit(200, "local variables", fline) end
  v = vtop
  if v >= 65476 then vstack_full() end
  VNAME[v] = s
  VINFO[v] = false
  vtop = v + 1
  return v
end

-- Activate n variables, starting with v.
local function var_add(n, v)
  local r = nactvar
  for i = v, v + n - 1 do
    local s = VNAME[i]
    VSLOT[i] = r
    VSTART[i] = pc
    ACT[abase + r] = i
    r = r + 1
    VPREV[i] = vmap[s] or false
    vmap[s] = i
  end
  nactvar = r
end

local function lookup_upval(e, v)
  local l = fl
  EK[e] = V_UPVAL
  EA[e] = v
  local i = FUVIDX[l][v]
  if i then
    EI[e] = i
    return
  end
  EI[e] = FNUV[l]
  while true do
    local n = FNUV[l]
    if n >= 60 then err_limit(60, "upvalues", FLINE[l]) end
    FUVMAP[l][n] = v
    FUVIDX[l][v] = n
    FNUV[l] = n + 1
    local tmp = FUVTMP[l]
    l = l - 1
    if v >= FVBASE[l] then
      tmp[n] = v
      local b, slot = FBL[l], VSLOT[v]
      while SNACT[b] > slot do b = b - 1 end
      SUPVAL[b] = true
      return
    end
    i = FUVIDX[l][v]
    if i then
      tmp[n] = 65476 + i
      return
    end
    tmp[n] = 65476 + FNUV[l]
  end
end

local function lookup(e, s)
  local v = vmap[s]
  if not v then
    EK[e] = V_GLOBAL
    EV[e] = s
  elseif v >= vbase then
    EK[e] = V_LOCAL
    EI[e] = VSLOT[v]
    EA[e] = v
  else
    lookup_upval(e, v)
  end
end

-- Check for an assignment to a const variable.
local function var_assign(e)
  local k = EK[e]
  if (k == V_LOCAL or k == V_UPVAL) and VINFO[EA[e]] == "const" then
    fail("attempt to assign to const variable '" .. VNAME[EA[e]] .. "'")
  end
end

-- Goto and labels -------------------------------------------------------------

local scope_jump, gola_new, gola_resolve, scope_begin, scope_end, scope_continue
do

-- What the jumps of a scope are. Only valid if SJUMPS is set.
local SBREAK, SCONTINUE, SGOTO = {}, {}, {}

function scope_jump(b, s)
  if not SJUMPS[b] then
    SJUMPS[b] = true
    SBREAK[b] = false
    SCONTINUE[b] = false
    SGOTO[b] = false
  end
  if s == BREAK then SBREAK[b] = true
  elseif s == CONTINUE then SCONTINUE[b] = true
  else SGOTO[b] = true end
end

-- Add a goto or label for position p.
function gola_new(s, info, p)
  local v = vtop
  if v >= 65476 then vstack_full() end
  VNAME[v] = s
  VINFO[v] = info
  VSTART[v] = p
  VSLOT[v] = nactvar
  vtop = v + 1
  return v
end

local function gola_patch(vg, vl)
  local p = VSTART[vg]
  VNAME[vg] = false
  RA[p] = VSLOT[vl]
  jmp_patch(p, VSTART[vl])
end

-- Turn a goto into UCLO.
local function gola_close(vg)
  local p = VSTART[vg]
  RA[p] = VSLOT[vg]
  if OP[p] == BC_JMP then
    local d = RD[p]
    if d ~= 0x7fff then jmp_patch(p + d - 0x7fff, p) end
    OP[p] = BC_UCLO
    RD[p] = 0x7fff
  end
end

-- Resolve pending forward gotos of scope b for label vl.
function gola_resolve(b, vl)
  local s = VNAME[vl]
  for vg = SVSTART[b], vl - 1 do
    if VNAME[vg] == s and VINFO[vg] == "goto" then
      if VSLOT[vg] < VSLOT[vl] then
        line = LN[VSTART[vg]]
        fail((s == CONTINUE and "<continue>" or "<goto " .. s .. ">") ..
          " jumps into the scope of local '" .. VNAME[ACT[abase + VSLOT[vg]]] .. "'")
      end
      gola_patch(vg, vl)
    end
  end
end

-- Resolve or pass on the remaining gotos and drop the labels of scope b.
local function gola_fixup(b)
  for v = SVSTART[b], vtop - 1 do
    local s, info = VNAME[v], VINFO[v]
    if s and info == "label" then
      VNAME[v] = false
      for vg = v + 1, vtop - 1 do
        if VNAME[vg] == s and VINFO[vg] == "goto" then
          if SUPVAL[b] and VSLOT[vg] > VSLOT[v] then gola_close(vg) end
          gola_patch(vg, v)
        end
      end
    elseif s and info == "goto" then
      if b == blbase then
        line = LN[VSTART[v]]
        fail(s == BREAK and "no loop to break" or s == CONTINUE and "no loop to continue"
          or "undefined label '" .. s .. "'")
      end
      scope_jump(b - 1, s)
      VSLOT[v] = SNACT[b]
      if SUPVAL[b] then gola_close(v) end
    end
  end
end

-- Scopes ----------------------------------------------------------------------

function scope_begin(loop)
  local b = bl + 1
  bl = b
  SNACT[b] = nactvar
  SVSTART[b] = vtop
  SLOOP[b] = loop
  SUPVAL[b] = false
  SJUMPS[b] = false
end

-- Add the hidden label of break or continue and resolve it.
local function hidden_label(b, s, p)
  local v = gola_new(s, "label", p)
  vtop = v
  gola_resolve(b, v)
end

function scope_end(noclose)
  local b, endpc = bl, pc
  local n = SNACT[b]
  bl = b - 1
  for r = nactvar - 1, n, -1 do
    local v = ACT[abase + r]
    vmap[VNAME[v]] = VPREV[v]
    VEND[v] = endpc
  end
  nactvar = n
  freereg = n
  if SUPVAL[b] and not noclose then emit(BC_UCLO, n, 0x8000) end
  if SJUMPS[b] then
    if SLOOP[b] and SBREAK[b] then
      SBREAK[b] = false
      hidden_label(b, BREAK, pc)
    end
    if SGOTO[b] or SBREAK[b] or SCONTINUE[b] then gola_fixup(b) end
  end
end

-- Let continue in the current scope jump to p.
function scope_continue(p)
  local b = bl
  if SJUMPS[b] and SCONTINUE[b] then
    SCONTINUE[b] = false
    hidden_label(b, CONTINUE, p)
  end
end

end

-- Prototypes ------------------------------------------------------------------

local finish
do

local proto = newproto(OP, RA, RD, LN, VNAME, VINFO, VSLOT, VSTART, VEND)

local function isret(o)
  return o == BC_CALLMT or o == BC_CALLT or (o >= BC_RETM and o <= BC_RET1)
end

local function fixup_ret()
  local lastpc = pc
  if lastpc <= lasttarget or not isret(OP[lastpc - 1]) then
    if SUPVAL[bl] then emit(BC_UCLO, 0, 0x8000) end
    emit(BC_RET0, 0, 1)
  end
  scope_end(true)
  if not fixupreturn then return end
  -- Returns before the first closure did not close upvalues.
  for p = pcbase + 1, lastpc - 1 do
    local o = OP[p]
    if o == BC_FNEW then return end
    if isret(o) then
      local q = emit(o, RA[p], RD[p])
      LN[q] = LN[p]
      local d = q - p + 0x7fff
      if d > 65535 then err_near("function too long for return fixup") end
      OP[p] = BC_UCLO
      RA[p] = 0
      RD[p] = d
    end
  end
end

-- Finish the current function and return its prototype.
function finish()
  local minline, maxline = fline, line
  if relined then
    if FMIN[fl] < minline then minline = FMIN[fl] end
    maxline = maxline > fline and maxline or fline
    if FMAX[fl] > maxline then maxline = FMAX[fl] end
    if line < minline then minline = line end
    for p = pcbase, pc - 1 do
      local l = LN[p]
      if l < minline then minline = l end
      if l > maxline then maxline = l end
    end
  end
  fixup_ret()
  if nkn > 65536 or nkgc > 65536 then err_limit(65536, "constants", fline) end
  local nuv, map, idx = FNUV[fl], FUVMAP[fl], FUVIDX[fl]
  for j = 0, nuv - 1 do idx[map[j]] = nil end
  local flags = (haschild and 1 or 0) + (vararg and 2 or 0) + (hasffi and 4 or 0) + (hasbitop and 128 or 0)
  local pt = proto(fr2 == 1, chunk, flags, numparams, framesize, pcbase, pc, vbase, vtop,
    minline, maxline, nuv, FUVTMP[fl], map, nkgc, kgc, nkn, kn)
  vtop = vbase
  return pt
end

end

-- Expression parser -----------------------------------------------------------

local binexpr, primary, field, exprlist, body, block, chunk_body
do

local args

-- Turn t into an index of table t by e. toval(e) was already called.
local function index(t, e)
  local k = EK[e]
  EK[t] = V_INDEXED
  if k == V_KSTR then
    local i = const_str(EV[e])
    if i <= 255 then
      EA[t] = -1 - i
      return
    end
  elseif k == V_KNUM then
    local v = EV[e]
    if v >= 0 and v <= 255 and v % 1 == 0 then
      EA[t] = 256 + v
      return
    end
  end
  EA[t] = toanyreg(e)
end

local function init_str(e, s)
  EK[e] = V_KSTR
  EV[e] = s
end

function field(e)
  toanyreg(e)
  local s
  if tok == "<name>" then
    s = tokval
    next()
  else
    s = name()
  end
  local i = kt[s] or const_str(s)
  if i <= 255 then
    EK[e] = V_INDEXED
    EA[e] = -1 - i
  else
    init_str(e + 1, s)
    index(e, e + 1)
  end
end

local function bracket(e)
  next()
  binexpr(e, 0)
  toval(e)
  check("]")
end

-- Constant expression to a value in a template table.
local function kvalue(e)
  local k = EK[e]
  if k >= V_KSTR then return EV[e] end
  if k == V_KNIL then return nil end
  return k == V_KTRUE
end

-- Is the name just read a key? If so, move on to the "=".
local function is_key()
  local c, d, x = byte(src, pos, pos + 2)
  local p = pos
  if partial then
    c = nil
  elseif c == 32 then
    p = p + 1
    c = d
    d = x
  end
  if c == 61 and d ~= 61 then
    pos = p + 1
    return true
  elseif c == 44 or c == 46 or c == 40 or c == 125 then  -- , . ( }
    return false
  elseif lookahead() == "=" then
    next()
    return true
  end
  return false
end

-- Hash size as a power of two for n entries.
local function hbits(n)
  local b = 0
  if n == 1 then return 1 end
  while n > 2 ^ b do b = b + 1 end
  return b
end

local function constructor(e)
  local l = line
  local t                    -- template table
  local vcall, needarr = false, false
  local narr, nhash = 1, 0
  local freg = freereg
  local tpc = emit(BC_TNEW, freg, 0)
  local key, val = e + 1, e + 2
  EK[e] = V_NONRELOC
  EI[e] = freg
  reg_reserve(1)
  freg = freg + 1
  next()
  while tok ~= "}" do
    vcall = false
    local s = tokval
    if tok == "[" then
      bracket(key)
      local k = EK[key]
      if k > V_KNUM then index(e, key) end
      if k == V_KNUM and EV[key] == 0 then needarr = true else nhash = nhash + 1 end
      check("=")
    elseif SOFT[tok] and is_key() then
      EK[key] = V_KSTR
      EV[key] = s
      next()
      nhash = nhash + 1
    else
      EK[key] = V_KNUM
      EV[key] = narr
      narr = narr + 1
      needarr = true
      vcall = true
    end
    binexpr(val, 0)
    local kk = EK[key]
    local const = EK[val] <= V_KNUM and ET[val] == EF[val]
    if kk <= V_KNUM and kk ~= V_KNIL and (kk == V_KSTR or const) then
      if not t then
        t = ktab(needarr and narr or 0, nhash)
        OP[tpc] = BC_TDUP
        RD[tpc] = const_gc(t)
      end
      vcall = false
      -- The table itself marks a nil value or one that is stored later.
      local v = t
      if const then
        v = kvalue(val)
        if v == nil and kk == V_KSTR then v = t end
      end
      t[kvalue(key)] = v
    else
      const = false
    end
    if not const then
      if EK[val] ~= V_CALL then
        toanyreg(val)
        vcall = false
      end
      if kk <= V_KNUM then index(e, key) end
      store(e, val)
    end
    freereg = freg
    if tok ~= "," and tok ~= ";" then break end
    next()
  end
  check_match("}", "{", l)
  if vcall then
    local p = pc - 1
    if narr > 256 then
      drop_line(p)
      pc = p
      p = p - 1
    end
    OP[p] = BC_TSETM
    RA[p] = freg
    RD[p] = const_num(2 ^ 52 + narr - 1)
    RD[p - 1] = RD[p - 1] % 256
  end
  if tpc == pc - 1 then
    EI[e] = tpc
    freereg = freereg - 1
    EK[e] = V_RELOC
  else
    EK[e] = V_NONRELOC
  end
  if t then
    if needarr then ktab(narr, t) end
  else
    if not needarr then narr = 0
    elseif narr < 3 then narr = 3
    elseif narr > 0x7ff then narr = 0x7ff end
    RD[tpc] = narr + hbits(nhash) * 2048
  end
end

-- Parse an expression list. The last expression is left open.
function exprlist(e)
  local n = 1
  binexpr(e, 0)
  while tok == "," do
    next()
    tonextreg(e)
    binexpr(e, 0)
    n = n + 1
  end
  return n
end

-- Parse call arguments for the function in expression e.
function args(e)
  local l, t = line, tok
  local a = e + 1
  if t == "(" then
    if l ~= lastline then err_near("ambiguous syntax (function call x new statement)") end
    next()
    if tok == ")" then
      EK[a] = V_VOID
      next()
    else
      binexpr(a, 0)
      while tok == "," do
        next()
        tonextreg(a)
        binexpr(a, 0)
      end
      if EK[a] == V_CALL then RD[EI[a]] = RD[EI[a]] % 256 end
      if tok == ")" then next() else check_match(")", "(", l) end
    end
  elseif t == "<string>" then
    init_str(a, tokval)
    next()
  elseif t == "{" then
    constructor(a)
  else
    err_near("function arguments expected")
  end
  local base, k, p = EI[e], EK[a]
  if k == V_CALL then
    p = emit(BC_CALLM, base, 511 - fr2 + EA[a] - base)
  else
    if k ~= V_VOID then tonextreg(a) end
    p = emit(BC_CALL, base, 512 - fr2 + freereg - base)
  end
  if l ~= lastline then set_line(p, l) end
  EI[e] = p
  EK[e] = V_CALL
  EA[e] = base
  freereg = base + 1
end

local SUFFIX = { ["."]=true, ["("]=true, ["<string>"]=true, ["{"]=true, [":"]=true, ["["]=true, ["?."]=true, ["->"]=true }

-- Skip the rest of a chain if expression e is nil. xpc is the list of exits.
local function nav_check(e, xpc)
  next()
  local r = toanyreg(e)
  emit(BC_ISEQP, r, 0)
  return jmp_append(xpc, emit_jmp())
end

-- Parse a primary expression with its suffixes. nocolon: inside "? :", where a
-- colon does not start a method call. mode "stmt": the result is not used; the
-- jumps taken by "?." are returned. mode "lhs": "?." is not allowed.
function primary(e, nocolon, mode)
  if tok == "<name>" or tok ~= "(" and SOFT[tok] then
    local s = tokval
    next()
    local v = vmap[s]
    if not v then
      EK[e] = V_GLOBAL
      EV[e] = s
    elseif v >= vbase then
      EK[e] = V_LOCAL
      EI[e] = VSLOT[v]
      EA[e] = v
    elseif tok ~= "->" then
      lookup_upval(e, v)
    end
    if not SUFFIX[tok] then
      return -1
    elseif tok == "->" and mode ~= "stmt" then
      return body(e, false, lastline, s, nocolon)
    end
  elseif tok == "(" then
    local l = line
    next()
    binexpr(e, 0)
    check_match(")", "(", l)
    discharge(e)
  else
    err_near("unexpected symbol")
  end
  local xpc = -1
  while true do
    local t = tok
    if not SUFFIX[t] then
      break
    elseif t == "." then
      next()
      field(e)
    elseif t == "(" or t == "<string>" or t == "{" then
      tonextreg(e)
      freereg = freereg + fr2
      if freereg > framesize then reg_bump(freereg) end
      args(e)
    elseif t == "[" then
      toanyreg(e)
      bracket(e + 1)
      index(e, e + 1)
    elseif t == ":" and nocolon or t == "?." and mode == "lhs" or t == "->" then
      break
    else
      local nav = t == "?."
      if nav then
        xpc = nav_check(e, xpc)
        t = tok
      end
      if t == ":" then
        if nocolon then err_near("unexpected symbol") end
        next()
        method(e, name())
        nav = tok == "?." and mode ~= "lhs"
        if nav then xpc = nav_check(e, xpc) end
        args(e)
      elseif t == "(" or t == "<string>" or t == "{" then
        tonextreg(e)
        reg_reserve(fr2)
        args(e)
      elseif t == "[" then
        bracket(e + 1)
        index(e, e + 1)
      else
        field(e)
      end
      if nav and mode ~= "stmt" then
        -- A final call stays open.
        if EK[e] == V_CALL and (not SUFFIX[tok] or tok == "->") then break end
        tonextreg(e)
      end
    end
  end
  if xpc == -1 or mode == "stmt" then return xpc end
  -- The skipped part of the chain evaluates to nil.
  if EK[e] == V_INDEXED then tonextreg(e) end
  local around = emit_jmp()
  jmp_tohere(xpc)
  if EK[e] == V_CALL then
    EK[e] = V_CALLNAV
    emit(BC_KPRI, EA[e], 0)
  else
    emit(BC_KPRI, EI[e], 0)
  end
  jmp_tohere(around)
end

local function simple(e, nocolon)
  local t = tok
  if t == "<number>" then
    EK[e] = iscdata and V_KCDATA or V_KNUM
    EV[e] = tokval
  elseif t == "nil" then
    EK[e] = V_KNIL
  elseif t == "true" then
    EK[e] = V_KTRUE
  elseif t == "false" then
    EK[e] = V_KFALSE
  elseif t == "{" then
    return constructor(e)
  elseif t == "function" then
    next()
    return body(e, false, line)
  elseif t == "..." then
    if not vararg then err_near("cannot use '...' outside a vararg function") end
    reg_reserve(1)
    EA[e] = freereg - 1
    EI[e] = emit(BC_VARG, freereg - 1, 512 + numparams)
    EK[e] = V_CALL
  elseif t == "|" or t == "||" then
    return body(e, false, line, true, nocolon)
  else
    return primary(e, nocolon)
  end
  next()
end

-- Parse the rest of "e ? b : c".
local function ternary(e)
  branch_t(e)
  local cond = EF[e]
  EF[e] = -1
  binexpr(e, 0, true)
  tonextreg(e)
  local reg, escape = EI[e], emit_jmp()
  jmp_tohere(cond)
  check(":")
  if reg >= nactvar then freereg = freereg - 1 end
  binexpr(e, 0)
  tonextreg(e)
  jmp_tohere(escape)
end

local UNOP = { ["not"] = BC_NOT, ["!"] = BC_NOT, ["-"] = BC_UNM, ["#"] = BC_LEN, ["~"] = BC_BNOT }

-- Left and right priority of each operator in OPR. The ternary operator binds
-- weaker than all others.
local LPRI = { [0] = 11, 10, 10, 11, 11, 11, 14, 6, 4, 5, 7, 7, 7, 9, 3, 3, 3, 3, 3, 3, 2, 1, 1, 0.5 }
local RPRI = { [0] = 11, 10, 10, 11, 11, 11, 13, 6, 4, 5, 7, 7, 7, 8, 3, 3, 3, 3, 3, 3, 2, 1, 1 }

-- Parse operators with a priority above the limit.
function binexpr(e, limit, nocolon)
  local l = level + 1
  level = l
  if l >= 200 then fail("chunk has too many syntax levels") end
  if tok == "<name>" then
    primary(e, nocolon)
  elseif tok == "<string>" then
    EK[e] = V_KSTR
    EV[e] = tokval
    next()
  else
    local u = UNOP[tok]
    if u then
      next()
      binexpr(e, 12, nocolon)
      unop(u, e)
    else
      simple(e, nocolon)
    end
  end
  local op = OPR[tok]
  while op and LPRI[op] > limit do
    next()
    if op == 23 then
      ternary(e)
      break
    end
    binop_left(op, e)
    binexpr(e + 1, RPRI[op], nocolon)
    binop(op, e, e + 1)
    op = OPR[tok]
  end
  level = l - 1
end

end

-- Parse a condition. Returns the list of jumps taken if it is false.
local function condition()
  local e = ebase
  binexpr(e, 0)
  if EK[e] == V_KNIL then EK[e] = V_KFALSE end
  branch_t(e)
  local list = EF[e]
  EF[e] = -1
  return list
end

-- Functions -------------------------------------------------------------------

local fs_init, proto_begin, parse_return
do

function fs_init(l)
  local f = fl + 1
  fl = f
  if not FUVMAP[f] then
    FUVMAP[f], FUVTMP[f], FUVIDX[f], FKGC[f], FKN[f] = {}, {}, {}, {}, {}
  end
  FNUV[f] = 0
  FVBASE[f] = vtop
  FLINE[f] = l
  FMIN[f] = l
  FMAX[f] = l
  vbase = vtop
  fline = l
  pcbase = pc
  lasttarget = pc
  jpc = -1
  freereg = 0
  nactvar = 0
  framesize = 1
  numparams = 0
  kt = {}
  kgc = FKGC[f]
  kn = FKN[f]
  nkgc = 0
  nkn = 0
  vararg = false
  haschild = false
  hasreturn = false
  fixupreturn = false
  hasffi = false
  hasbitop = false
  scope_begin(false)
  blbase = bl
end

-- Placeholder for the function header, looked at but never written.
function proto_begin()
  emit(BC_FUNCF, 0, 0)
end

-- Returns the variable for the table of varargs, if it has a name.
local function params(needself, before, after)
  local v, n, va = vtop, 0
  check(before)
  if needself then
    var_new(0, "self")
    n = 1
  end
  if tok ~= after then
    while true do
      if SOFT[tok] then
        var_new(n, name())
        n = n + 1
      elseif tok == "..." then
        next()
        vararg = true
        if SOFT[tok] then
          va = var_new(n, name())
          VINFO[va] = "const"
        end
        break
      else
        err_near("<name> or '...' expected")
      end
      if tok ~= "," then break end
      next()
    end
  end
  var_add(n, v)
  reg_reserve(n)
  check(after)
  numparams = n
  return va
end

-- Start the code of a function. va: result of params().
local function body_begin(va)
  proto_begin()
  if va then  -- Create the table: BCX_VARGT in vm/bc.h.
    emit(BC_ISTYPE, nactvar, 0xfe00 + numparams)
    var_add(1, va)
    reg_reserve(1)
  end
end

-- Parse a function starting at line l, after "function" and its name.
-- short: the name of the only parameter, or true for a list between "|".
function body(e, needself, l, short, nocolon)
  FBL[fl] = bl
  local s_pc, s_pcbase, s_lasttarget, s_jpc = pc, pcbase, lasttarget, jpc
  local s_freereg, s_nactvar, s_framesize = freereg, nactvar, framesize
  local s_kt, s_kgc, s_kn, s_nkgc, s_nkn = kt, kgc, kn, nkgc, nkn
  local s_vbase, s_abase, s_numparams, s_fline = vbase, abase, numparams, fline
  local s_vararg, s_haschild, s_hasreturn, s_fixup = vararg, haschild, hasreturn, fixupreturn
  local s_hasffi, s_hasbitop = hasffi, hasbitop
  local s_blbase, s_ebase = blbase, ebase

  abase = abase + nactvar
  ebase = e + 1
  fs_init(l)
  if not short then
    body_begin(params(needself, "(", ")"))
    chunk_body()
    if tok ~= "end" then check_match("end", "function", l) end
  else
    local va
    if short ~= true then
      var_add(1, var_new(0, short))
      reg_reserve(1)
      numparams = 1
    elseif tok == "||" then
      next()
    else
      va = params(false, "|", "|")
    end
    check("->")
    body_begin(va)
    if tok == "do" then
      next()
      chunk_body()
      check_match("end", "do", l)
    else
      parse_return(true, nocolon)
    end
  end
  lastline = line
  if short then
    short_pos = pos
    short_vtop = vtop
    short_base = pcbase
  end
  local pt = finish()
  fl = fl - 1

  pc, pcbase, lasttarget, jpc = s_pc, s_pcbase, s_lasttarget, s_jpc
  freereg, nactvar, framesize = s_freereg, s_nactvar, s_framesize
  kt, kgc, kn, nkgc, nkn = s_kt, s_kgc, s_kn, s_nkgc, s_nkn
  vbase, abase, numparams, fline = s_vbase, s_abase, s_numparams, s_fline
  vararg, hasreturn = s_vararg, s_hasreturn
  hasffi, hasbitop = s_hasffi or hasffi, s_hasbitop or hasbitop
  fixupreturn = s_fixup or (hasreturn and not s_haschild)
  haschild = true
  blbase, ebase = s_blbase, s_ebase

  EK[e] = V_RELOC
  EI[e] = emit(BC_FNEW, 0, const_gc(pt))
  if not short then next() end
  return -1
end

-- Parse the values of a return statement. single: exactly one expression.
function parse_return(single, nocolon)
  hasreturn = true
  local o, a, d
  if not single and (ISEND[tok] or tok == ";") then
    o, a, d = BC_RET0, 0, 1
  else
    local e, n = ebase, 1
    if single then binexpr(e, 0, nocolon) else n = exprlist(e) end
    if EK[e] == V_CALL then
      local p = EI[e]
      if n == 1 and OP[p] ~= BC_VARG then
        drop_line(p)
        pc = pc - 1
        o, a, d = OP[p] + 2, RA[p], RD[p] % 256
      else
        RD[p] = RD[p] % 256
        o, a, d = BC_RETM, nactvar, EA[e] - nactvar
      end
    elseif n == 1 then
      o, a, d = BC_RET1, toanyreg(e), 2
    else
      tonextreg(e)
      o, a, d = BC_RET, nactvar, n + 1
    end
  end
  if haschild then emit(BC_UCLO, 0, 0x8000) end
  emit(o, a, d)
end

end

-- Statements ------------------------------------------------------------------

do

local assign_adjust, call_or_assign
do

-- A local on the left side is also used as table or key further left: move the
-- old value to a temporary. e0..lh are the expressions parsed so far.
local function assign_hazard(e0, lh, reg)
  local tmp, hazard = freereg, false
  for i = e0, lh do
    if EK[i] == V_INDEXED then
      if EI[i] == reg then hazard = true; EI[i] = tmp end
      if EA[i] == reg then hazard = true; EA[i] = tmp end
    end
  end
  if hazard then
    emit(BC_MOV, tmp, reg)
    reg_reserve(1)
  end
end

function assign_adjust(nvars, nexps, e)
  local extra = nvars - nexps
  local k = EK[e]
  if k == V_CALL or k == V_CALLNAV then
    extra = extra + 1
    if extra < 0 then extra = 0 end
    local p = EI[e]
    RD[p] = RD[p] % 256 + (extra + 1) * 256
    if extra > 1 then reg_reserve(extra - 1) end
    if k == V_CALLNAV then  -- CALL, JMP, KPRI: give the nil branch as many results.
      local base = EA[e]
      RA[p + 1] = base + extra
      if extra > 1 then
        OP[p + 2] = BC_KNIL
        RA[p + 2] = base
        RD[p + 2] = base + extra - 1
      end
    end
  else
    if k ~= V_VOID then tonextreg(e) end
    if extra > 0 then
      local r = freereg
      reg_reserve(extra)
      emit_nil(r, extra)
    end
  end
  if nexps > nvars then freereg = freereg - (nexps - nvars) end
end

local function assignment(lh, nvars)
  local k = EK[lh]
  if k < V_LOCAL or k > V_INDEXED then err_near("syntax error") end
  if k <= V_UPVAL then var_assign(lh) end
  local e = lh + 1
  if tok == "," then
    next()
    primary(e, false, "lhs")
    if EK[e] == V_LOCAL then assign_hazard(lh - nvars + 1, lh, EI[e]) end
    if level + nvars >= 200 then err_limit(200, "variable names", fline) end
    assignment(e, nvars + 1)
  else
    check("=")
    local nexps = exprlist(e)
    if nexps == nvars then
      if EK[e] == V_CALL then
        if OP[EI[e]] == BC_VARG then
          freereg = freereg - 1
          EK[e] = V_RELOC
        else
          EI[e] = EA[e]
          EK[e] = V_NONRELOC
        end
      end
      store(lh, e)
      return
    end
    assign_adjust(nvars, nexps, e)
  end
  EK[e] = V_NONRELOC
  EI[e] = freereg - 1
  store(lh, e)
end

-- Parse "e op= v". Returns false if it is not a compound assignment.
local function compound(e)
  local k, op = EK[e], OPR[tok]
  if k < V_LOCAL or k > V_INDEXED or not op or op > 14 or op == 6 then return false end
  var_assign(e)
  if op == 14 then
    if tok ~= "~=" then fail("'=' expected", "!") end
    op = 9
  else
    if byte(src, pos) ~= 61 then err_expected("=") end
    next()
  end
  next()
  local a, v = e + 1, e + 2
  EK[a], EI[a], EA[a], EV[a] = k, EI[e], EA[e], EV[e]
  if k == V_INDEXED then  -- Keep the table and key for the store.
    local r = freereg
    discharge(a)
    freereg = r
  end
  if op == 13 then tonextreg(a) else toanyreg(a) end
  binexpr(v, 0)
  binop(op, a, v)
  store(e, a)
  return true
end

function call_or_assign()
  local e = ebase
  local xpc = primary(e, false, "stmt")
  if EK[e] == V_CALL then
    local p = EI[e]
    RD[p] = RD[p] % 256 + 256
  else
    if xpc ~= -1 and tok == "," then err_near("syntax error") end
    if tok == "=" or not compound(e) then assignment(e, 1) end
  end
  if xpc ~= -1 then jmp_tohere(xpc) end
end

end

-- Parse "local" or "const".
local function parse_local(_, const)
  next()
  local e = ebase
  if tok == "function" then
    next()
    local v = var_new(0, name())
    if const then VINFO[v] = "const" end
    local r = freereg
    reg_reserve(1)
    var_add(1, v)
    body(e, false, line)
    toreg(e, r)
    VSTART[v] = pc  -- The upvalue is in scope, but only valid after the store.
    return
  end
  local v, n = vtop, 0
  repeat
    if n > 0 then next() end
    local s = name()
    local i = var_new(n, s)
    n = n + 1
    if const then  -- Check the names of the list against each other, too.
      VINFO[i] = "const"
      VPREV[i] = vmap[s] or false
      vmap[s] = i
    end
  until tok ~= ","
  if const then
    for i = v, vtop - 1 do vmap[VNAME[i]] = VPREV[i] end
  end
  local nexps = 0
  if tok == "=" then
    next()
    nexps = exprlist(e)
  else
    EK[e] = V_VOID
  end
  if n ~= nexps or EK[e] == V_CALLNAV then
    assign_adjust(n, nexps, e)
  elseif EK[e] ~= V_CALL then
    tonextreg(e)
  end
  var_add(n, v)
end

local function parse_function(l)
  local e = ebase
  local needself = false
  next()
  lookup(e, name())
  while tok == "." do
    next()
    field(e)
  end
  if tok == ":" then
    next()
    needself = true
    field(e)
  end
  var_assign(e)
  body(e + 1, needself, l)
  store(e, e + 1)
  set_line(pc - 1, l)
end

-- Emit the jump of break, continue or goto.
local function emit_goto(s)
  scope_jump(bl, s)
  gola_new(s, "goto", emit_jmp())
end

local function parse_goto()
  local s = name()
  for v = SVSTART[bl], vtop - 1 do
    if VNAME[v] == s and VINFO[v] == "label" then
      -- Treat a backwards goto within the same scope like a loop.
      emit(BC_LOOP, VSLOT[v], 0x7fff)
      break
    end
  end
  emit_goto(s)
end

local function parse_label()
  lasttarget = pc
  scope_jump(bl)
  next()
  local s = name()
  for v = SVSTART[bl], vtop - 1 do
    if VNAME[v] == s and VINFO[v] == "label" then fail("duplicate label '" .. s .. "'") end
  end
  local v = gola_new(s, "label", pc)
  check("::")
  while true do
    if tok == "::" then
      level = level + 1
      if level >= 200 then fail("chunk has too many syntax levels") end
      parse_label()
      level = level - 1
    elseif tok == ";" then
      next()
    else
      break
    end
  end
  -- A trailing label is considered to be outside of the scope.
  if ISEND[tok] and tok ~= "until" then VSLOT[v] = SNACT[bl] end
  gola_resolve(bl, v)
end

function block()
  scope_begin(false)
  chunk_body()
  scope_end()
end

local parse_while, parse_repeat, parse_for, parse_if
do

function parse_while(l)
  next()
  local start = pc
  lasttarget = start
  local exit = condition()
  scope_begin(true)
  check("do")
  local loop = emit(BC_LOOP, nactvar, 0x8000)
  block()
  jmp_patch(emit_jmp(), start)
  check_match("end", "while", l)
  scope_continue(start)
  scope_end()
  jmp_tohere(exit)
  jmp_patchins(loop, pc)
end

function parse_repeat(l)
  local loop = pc
  lasttarget = loop
  scope_begin(true)
  scope_begin(false)
  next()
  emit(BC_LOOP, nactvar, 0x8000)
  chunk_body()
  check_match("until", "repeat", l)
  scope_continue(pc)
  local exit = condition()
  if not SUPVAL[bl] then
    scope_end()
  else
    emit_goto(BREAK)
    jmp_tohere(exit)
    scope_end()
    exit = emit_jmp()
  end
  jmp_patch(exit, loop)
  jmp_patchins(loop, pc)
  scope_end()
end

local function nextexpr()
  binexpr(ebase, 0)
  tonextreg(ebase)
end

-- Define the hidden variables of a loop, named by LuaJIT's VARNAME_* numbers.
local function hidden_vars(first)
  var_new(0, first)
  var_new(1, first + 1)
  var_new(2, first + 2)
end

local function for_num(s, l)
  local base, v = freereg, vtop
  hidden_vars(1)
  var_new(3, s)
  next()
  nextexpr()
  check(",")
  nextexpr()
  if tok == "," then
    next()
    nextexpr()
  else
    emit(BC_KSHORT, freereg, 1)
    reg_reserve(1)
  end
  var_add(3, v)
  check("do")
  local loop = emit(BC_FORI, base, 0x7fff)
  scope_begin(false)
  var_add(1, v + 3)
  reg_reserve(1)
  block()
  scope_end()
  scope_continue(pc)
  local loopend = emit(BC_FORL, base, 0x7fff)
  set_line(loopend, l)
  jmp_patchins(loopend, loop + 1)
  jmp_patchins(loop, pc)
end

-- LuaJIT specializes a loop over what looks like next() or pairs().
local function predict_next(p)
  local o, d, s = OP[p], RD[p]
  if o == BC_GGET then
    return kt["pairs"] == d or kt["next"] == d
  elseif o == BC_MOV then
    if d >= nactvar then return false end
    s = VNAME[ACT[abase + d]]
  elseif o == BC_UGET then
    s = VNAME[FUVMAP[fl][d]]
  end
  return s == "pairs" or s == "next"
end

local function for_iter(s)
  local e, v = ebase, vtop
  local base, exprpc = freereg + 3, pc
  hidden_vars(4)
  var_new(3, s)
  local nvars = 4
  while tok == "," do
    next()
    var_new(nvars, name())
    nvars = nvars + 1
  end
  check("in")
  local l = line
  assign_adjust(3, exprlist(e), e)
  if freereg + 3 + fr2 > framesize then reg_bump(freereg + 3 + fr2) end
  local isnext = nvars <= 5 and pc > exprpc and predict_next(exprpc)
  var_add(3, v)
  check("do")
  local loop = emit(isnext and BC_ISNEXT or BC_JMP, base, 0x7fff)
  scope_begin(false)
  var_add(nvars - 3, v + 3)
  reg_reserve(nvars - 3)
  block()
  scope_end()
  jmp_patchins(loop, pc)
  scope_continue(pc)
  set_line(emit(isnext and BC_ITERN or BC_ITERC, base, (nvars - 2) * 256 + 3), l)
  local loopend = emit(BC_ITERL, base, 0x7fff)
  set_line(loopend, l)
  jmp_patchins(loopend, loop + 1)
end

function parse_for(l)
  scope_begin(true)
  next()
  local s = name()
  if tok == "=" then
    for_num(s, l)
  elseif tok == "," or tok == "in" then
    for_iter(s)
  else
    err_near("'=' or 'in' expected")
  end
  check_match("end", "for", l)
  scope_end()
end

local function parse_then()
  next()
  local exit = condition()
  check("then")
  block()
  return exit
end

function parse_if(l)
  local escape = -1
  local flist = parse_then()
  while tok == "elseif" do
    escape = jmp_append(escape, emit_jmp())
    jmp_tohere(flist)
    flist = parse_then()
  end
  if tok == "else" then
    escape = jmp_append(escape, emit_jmp())
    jmp_tohere(flist)
    next()
    block()
  else
    escape = jmp_append(escape, flist)
  end
  jmp_tohere(escape)
  check_match("end", "if", l)
end

end

-- Each gets the line of its first token and returns true if it must be last.
local STATEMENT = {
  ["if"] = parse_if,
  ["while"] = parse_while,
  ["for"] = parse_for,
  ["repeat"] = parse_repeat,
  ["function"] = parse_function,
  ["::"] = parse_label,
  [";"] = function() next() end,
  ["local"] = parse_local,
  ["do"] = function(l)
    next()
    block()
    check_match("end", "do", l)
  end,
  ["return"] = function()
    next()
    parse_return(false)
    return true
  end,
  ["break"] = function()
    next()
    emit_goto(BREAK)
    return true
  end,
  ["goto"] = function()
    if not SOFT[lookahead()] then return call_or_assign() end
    next()
    parse_goto()
  end,
  ["const"] = function()
    local t = lookahead()
    if not SOFT[t] and t ~= "function" then return call_or_assign() end
    parse_local(nil, true)
  end,
  ["continue"] = function()
    local t = lookahead()
    if not ISEND[t] and t ~= ";" then return call_or_assign() end
    next()
    emit_goto(CONTINUE)
    return true
  end,
}

function chunk_body()
  level = level + 1
  if level >= 200 then fail("chunk has too many syntax levels") end
  local t = tok
  while not ISEND[t] do
    local last
    if t == "<name>" then
      call_or_assign()
    else
      last = (STATEMENT[t] or call_or_assign)(line)
    end
    while tok == ";" do next() end
    freereg = nactvar
    if last then break end
    t = tok
  end
  level = level - 1
end

end

-- Entry point -----------------------------------------------------------------

-- source: the source or, if ispartial, its first piece. more() returns the others.
-- first: number of the first line, 0 if it may be a line directive.
-- Returns the prototype of the main function.
return function(source, chunkname, first, ispartial, isfr2)
  chunk, fr2 = chunkname, isfr2 and 1 or 0
  counted, relined, short_pos, level = 0, false, 0, 0
  if failed then
    for i = 1, 1000 do ET[i] = -1; EF[i] = -1 end
    for i = 1, #FUVIDX do FUVIDX[i] = {} end
    failed = false
  end
  lex_init(source, first, ispartial)
  fl, bl, pc, vtop, ebase, abase = 0, 0, 0, 0, 1, 0
  vmap = {}
  fs_init(0)
  vararg = true
  proto_begin()
  next()
  chunk_body()
  if tok ~= "<eof>" then err_expected("<eof>") end
  return finish()
end

end
return instance()

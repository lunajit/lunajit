-- Cases the fuzzer rarely or never reaches, for check.lua: check.lua <a> <b> edge.lua
local M = dofile((arg[0]:match("^(.*)/[^/]*$") or ".") .. "/emit.lua")
local ffi = require("ffi")
M.every = 100
local n = 0
local function run(multi, s, ...)
  n = n + 1
  return M.check(s, multi, ...)
end
local function cdef(...) return run(true, ...) end
local function typeof(...) return run(false, ...) end
local rep = string.rep

-- Limits: nesting, declaration stack, pack stack, type names in messages.
for i = 17, 23 do
  cdef("int " .. rep("(", i) .. "d" .. i .. rep(")", i) .. ";")
  cdef("static const int e" .. i .. " = " .. rep("(", i) .. "1" .. rep(")", i) .. ";")
  cdef("static const int u" .. i .. " = " .. rep("-", i) .. "1;")
  cdef("static const int m" .. i .. " = " .. rep("1+(", i) .. "1" .. rep(")", i) .. ";")
  typeof("int " .. rep("(*", i) .. rep(")", i))
  typeof(rep("int(*)(", i) .. rep(")", i))
end
for i = 95, 102 do
  typeof("int " .. rep("*", i))
  typeof("int " .. rep("[1]", i))
  typeof("struct { int a; } " .. rep("*", i))
  cdef("typedef int " .. rep("*", i) .. " q" .. i .. "; q" .. i .. " *r" .. i .. ";")
end
for i = 4, 9 do
  cdef(rep("#pragma pack(push, 1)\n", i) .. "struct pp" .. i .. " { char a; double b; };" .. rep("\n#pragma pack(pop)", i + 1) ..
    "\nstruct pq" .. i .. " { char a; double b; };")
end
cdef("struct rr { int a; }; union " .. rep("u", 300) .. " { int a; };")
for i = 235, 262 do
  cdef("struct " .. rep("s", i) .. " { int a; };")
  cdef("static const int z = sizeof(((struct " .. rep("s", i) .. " *)0)->nope);")
end
for i = 60, 90 do
  cdef("static const int z = sizeof(*(int " .. "(*)" .. rep("[1]", i) .. ")0).x;")
  cdef("static const int z = ((int " .. rep("*", i * 3) .. ")0).x;")
end

-- Every kind of type in "cannot be indexed" and "has no member named".
for _, t in ipairs{ "int", "unsigned", "char", "unsigned char", "signed char", "short", "unsigned short", "long", "unsigned long",
  "long long", "bool", "float", "double", "long double", "__int128", "void", "const volatile int", "struct { int a; }", "enum { ZZ }",
  "union { int a; }", "struct rr", "const struct rr", "int()", "int(int, ...)", "float complex", "_Complex double",
  "int __attribute__((vector_size(16)))", "const float __attribute__((vector_size(32)))", "int &", "struct rr &",
  "int __attribute__((aligned(32)))", "wchar_t", "va_list" } do
  for _, e in ipairs{ "*(%s)0", "((%s)0)[1]", "((%s)0).a", "((%s)0)->a", "((%s *)0).a", "((%s **)0)->a", "((%s (*)[3])0).a",
      "((%s (*)[])0).a", "((%s (*)[?])0).a", "((%s *__ptr32)0).a", "((%s *const)0).a", "((%s (**)())0).a", "((%s *)0)->a", "sizeof(%s)",
      "__alignof__(%s)", "sizeof(%s *)", "sizeof(%s[4])", "sizeof(%s[2][0])", "&(%s)0", "sizeof(&(%s)0)", "(%s)5 / 2", "1 ? (%s)1 : 2" } do
    cdef("static const int z = " .. e:format(t) .. ";")
    typeof("char[" .. e:format(t) .. "]")
    cdef("enum { E" .. n .. " = " .. e:format(t) .. ", F" .. n .. " };")
  end
  for _, d in ipairs{ "a", "*a", "a[]", "a[?]", "a[3]", "&a", "&&a", "*&a", "&a[3]", "(&a)[3]", "*a[]", "a()", "(*a)()", "a()()", "a[2]()", "a()[2]",
      "(*a())()", "(*a[2])(int)", ":3", "a:1", "a:0", ":0", "a:8", "a:32", "a:33", "" } do
    cdef("struct T" .. n .. " { char x; " .. t .. " " .. d .. "; char y; };")
    cdef("union T" .. n .. " { char x; " .. t .. " " .. d .. "; char y; };")
    cdef("struct T" .. n .. " { char x; " .. t .. " " .. d .. "; } __attribute__((packed)) ;")
    cdef("typedef " .. t .. " " .. d:gsub("a", "t" .. n) .. ";")
    cdef("void f" .. n .. "(" .. t .. " " .. d .. ");")
    if not d:find(":") then typeof(t .. " " .. (d:gsub("a", ""))) end
  end
  for _, q in ipairs{ "const", "volatile", "__attribute__((aligned(8)))", "__attribute__((mode(DI)))", "__attribute__((mode(V4SF)))",
      "__attribute__((vector_size(8)))", "__ptr32", "__ptr64", "__declspec(align(64))", "register", "inline", "typedef", "long", "signed" } do
    typeof(q .. " " .. t); typeof(t .. " " .. q); typeof(q .. " " .. t .. " " .. q .. "*")
    cdef("struct T" .. n .. " { char x; " .. q .. " " .. t .. " a, b; } const w" .. n .. ";")
  end
end

-- Integer literals and operators at the edges of 32 bits.
local V = { "0", "1", "2", "31", "32", "33", "-1", "0x7fffffff", "0x80000000", "0xffffffff", "2147483647", "2147483648", "4294967295", "4294967296",
  "-2147483647-1", "0u", "1u", "3", "-3", "65537", "99999", "(short)-1", "(unsigned)-7", "'\\377'" }
for _, a in ipairs(V) do
  for _, b in ipairs(V) do
    for op in ("+ - * / % << >> & | ^ && || == != < > <= >="):gmatch("%S+") do
      cdef(("enum { V%d = (%s) %s (%s), W%d };"):format(n, a, op, b, n))
      if op == "*" and a == V[1] then cdef(("static const short v%d = %s; static const unsigned char w%d = %s;"):format(n, b, n, b)) end
    end
  end
end
for lit in ([[00 000 08 007 0x 0x0 0xg 0X1f 0b 0b2 0b1 0B0 1u 1U 1l 1L 1ll 1ul 1lu 1uL 1uu 1ulu 0x1u 0x1l 01u 01l 0b1u 0u 0l 1f 1e 1e1 0e1 01e1 0x1p1
  0x00000000000000000001 0x100000000 0xfffffffff 00000000000000000000000000000001 040000000000 037777777777 0777777777777777777777777 1i 1_ 1a
  4294967295u 4294967296u 00000000000000000001u 123456789012345678901 0b11111111111111111111111111111111 0b111111111111111111111111111111111
  0b0000000000000000000000000000000000000000000000001 1. .5 1.5 1e+5]]):gmatch("%S+") do
  cdef("enum { L" .. n .. " = " .. lit .. " };")
  cdef("\n\ninline int f" .. n .. "() { return " .. lit .. "; }")
end

-- Strings, characters, line counting, parameters.
for _, s in ipairs{ [['\0']], [['\x']], [['\x123']], [['\400']], [['\89']], [['\q']], [['\e']], [['\\']], [['a\
']], [['']], [['ab']], [["\"" "\x41\
b"]], [["]], [["\]], "'", "'\\", "'\0'", "'\n'", "\"\n\n\"" } do
  cdef("\nenum { S" .. n .. " = " .. s .. " };")
  cdef("enum { S" .. n .. " = sizeof(" .. s .. ") }; @")
  cdef(s) typeof(s) cdef("int " .. s) cdef("; " .. s) cdef("5 " .. s) cdef("\"x\" " .. s)
end
local nl = { "\n", "\r", "\r\n", "\n\r", "\\\n", "\\\r\n", "\\\n\r", "\\\r", "\\", "/*", "*/", "//", "x" }
for _, a in ipairs(nl) do for _, b in ipairs(nl) do for _, c in ipairs(nl) do
  cdef(a .. b .. c .. "@")
  cdef("int n" .. n .. a .. b .. c .. ";@")
  cdef("#line 5" .. a .. b .. c .. "#pragma foo" .. a .. b .. c .. "@")
  cdef("/*" .. a .. b .. c .. "*/@")
end end end
local ct = ffi.typeof("int")
for _, p in ipairs{ 1, 0, -1, 2.9, -2.9, 2 ^ 31, 2 ^ 31 - 0.5, -2 ^ 31 - 0.5, -2 ^ 31 - 1, 1e300, 0 / 0, "x", "", "a\0b", "int", ct, ffi.new("char", 1), true, {} } do
  for _, s in ipairs{ "$", "$ x", "int[$]", "int $", "$ $", "struct $", "struct $ { int $; }", "enum { $ }", "$$", "$a", "$1", "$*", "int @ $", "sizeof($)" } do
    typeof(s, p) typeof(s, p, p) typeof(s) cdef(s .. ";", p) cdef("typedef " .. s .. " x" .. n .. ";", p) cdef("enum { P" .. n .. " = " .. s .. " };", p)
    cdef("static const int P" .. n .. " = (" .. s .. ")1;", p, p)
  end
end
M.emit("end", M.sum())

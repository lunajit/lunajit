-- Everything that may change what a cached access or call means. Every access runs
-- several times, since only the first one looks at the C types.
local ffi = require("ffi")
local function try(what, f, ...)
  for i = 1, 3 do
    local r = { pcall(f, ...) }
    for j = 1, #r do r[j] = tostring(r[j]):gsub("0x%x+", "ADDR") end
    print(what, i, unpack(r))
  end
end
local function get(o, k) return o[k] end
local function set(o, k, v) o[k] = v end
local function getx(o) return o.x end
local function setx(o, v) o.x = v end

ffi.cdef [[
typedef struct { int x; const int c; int a[3]; struct { short in; }; struct { char n; } s; int b : 3; unsigned u : 5; } rec;
struct late;
typedef enum { E_A, E_B = 5 } en;
typedef struct { en e; bool f; int8_t i8; uint8_t u8; int16_t i16; uint16_t u16; uint32_t u32; int64_t i64; uint64_t u64; float f32; double f64; void *p; const char *s; en *pe; } all;
int abs(int); double fabs(double); float fabsf(float); size_t strlen(const char *); int toupper(int);
void *memcpy(void *, const void *, size_t); int memcmp(const void *, const void *, size_t);
int sprintf(char *, const char *, ...); long labs(long);
void qsort(void *, size_t, size_t, int (*)(const void *, const void *));
]]
local C = ffi.C

-- Fields, arrays, constants, bit fields, unknown names
local r = ffi.new("rec", 1, 2, { 3, 4, 5 }, 6, { 7 }, -1, 9)
local pr = ffi.cast("rec *", r)
local ppr = ffi.new("rec *[1]", pr)
for _, o in ipairs { r, pr, ppr[0] } do
  for _, k in ipairs { "x", "c", "in", "b", "u", "nope" } do try("get " .. k, get, o, k) end
  try("a[2]", function() return o.a[2] end)
  try("a[-1]", function() return o.a[-1] == o.c end)
  try("s.n", function() return o.s.n end)
  for _, k in ipairs { "x", "c", "in", "b", "a", "nope" } do try("set " .. k, set, o, k, 3) end
  try("set x to a string", set, o, "x", "y")
  try("index by a number", get, o, 0.5)
  try("index by nil", get, o, nil)
  try("index by true", set, o, true, 1)
end
local cr = ffi.cast("const rec *", r)
try("const get", getx, cr); try("const set", setx, cr, 1)
try("const array", set, ffi.new("const int[2]", 1, 2), 0, 1)
try("const element", set, ffi.cast("const int *", r), 0, 1)
try("vla", get, ffi.new("int[?]", 3, 7, 8, 9), 2)
try("void", get, ffi.cast("void *", r), 0)
try("complex", get, ffi.new("complex", 1, 2), 1)
try("complex re", get, ffi.new("complex", 1, 2), "im")
try("vector", get, ffi.new("int __attribute__((vector_size(16)))", 1, 2, 3, 4), 2)
try("reference", get, ffi.new("rec[2]", { { 11 }, { 12 } })[1], "x")
try("int", get, ffi.new("int", 1), "x")
try("function", get, C.abs, "x")
try("ctype", get, ffi.typeof("rec"), "x")

-- All numbers, at and over their limits
local a = ffi.new("all")
local vals = { 0, 1, -1, 1.5, -1.5, 127, 128, 255, 256, 32767, 65536, 2147483647, 2147483648, 4294967295, 4294967296, -2147483649, 1e10, 2 ^ 53, 9.2e18 }
for _, k in ipairs { "i8", "u8", "i16", "u16", "u32", "i64", "f32", "f64", "f", "e" } do
  for _, v in ipairs(vals) do
    print(k, v, pcall(function() a[k] = v; local x = a[k]; a[k] = v; return tostring(a[k]) == tostring(x) and tostring(x) end))
  end
end
try("u64", function() a.u64 = 2 ^ 63; return a.u64 end)
a.f = true; try("bool", get, a, "f")
a.e = "E_B"; try("enum", function() return tonumber(a.e), a.e == C.E_B, a.e == "E_A" end)
a.p = a; try("pointer", function() return a.p == ffi.cast("void *", a), a.p ~= nil end)
a.s = "hello"; try("string", function() return ffi.string(a.s) end)
a.pe = ffi.cast("en *", a); try("pointer to enum", function() return tonumber(a.pe[0]) end)
try("wrong pointer", function() a.pe = ffi.new("int[1]") end)

-- An incomplete struct is completed
local late = ffi.cast("struct late *", r)
try("incomplete", getx, late); try("incomplete [0]", get, late, 0)
ffi.cdef("struct late { short y, x; };")
try("complete", getx, late); try("complete", function() return late[0].x end)

-- A cdef with an error drops its types and gives their IDs to others
for i = 1, 20 do
  local ok = pcall(ffi.cdef, "typedef struct { int x, y; } bad" .. i .. "; typedef struct { int z, x; } worse" .. i .. "; error error;")
  local t = ffi.typeof(i % 2 == 0 and "struct { int y; float x; }" or "struct { double z; short x; }")
  local o = t(); o.x = i; io.write(tostring(ok), o.x, " ")
end
print()

-- Metatypes: added later, changed later, fields win
ffi.cdef("typedef struct { int x; } mt; typedef struct { int y; } mf; typedef struct { int z; } mn;")
local m = ffi.new("mt", 1)
try("no metatype", get, m, "foo")
local index = { foo = 1, x = 99 }
local meta = { __index = index, __call = function(s, v) return s.x, v end }
ffi.metatype("mt", meta)
try("metatype", get, m, "foo"); try("field wins", get, m, "x")
index.foo = 2; try("changed value", get, m, "foo")
index.foo = nil; try("removed value", get, m, "foo")
setmetatable(index, { __index = function(_, k) return "chain " .. k end }); try("chain", get, m, "foo")
meta.__index = function(o, k) return o.x .. k end; try("function", get, m, "foo")
meta.__index = { foo = 3 }; try("new table", get, m, "foo")
meta.__newindex = function(o, k, v) o.x = v end; try("newindex", function() m.bar = 5; return m.x end)
try("call", function() return m(4) end)
meta.__call = nil; try("no call", function() return m(4) end)
ffi.metatype("mf", { __index = function(o, k) return k end })
try("pointer to metatype", get, ffi.new("mf *[1]", ffi.new("mf"))[0], "abc")
for i = 1, 300 do -- names are collected and their addresses used again
  local n = "name" .. i
  local v = ffi.new("mn"); assert(not pcall(get, v, n))
  if i % 50 == 0 then collectgarbage() end
end

-- Calls: number of arguments, conversions, kinds of pointers
try("abs", function() return C.abs(-3), C.abs(-3.7), C.abs(ffi.new("int", -4)), C.abs(-5LL) end)
try("abs ''", function() return C.abs("x") end)
try("abs nil", function() return C.abs(nil) end)
try("too few", function() return C.abs() end)
try("too many", function() return C.abs(1, 2) end)
try("abs", function() return C.abs(-3) end)
try("fabsf", function() return C.fabsf(-1.5), C.fabs(-0.5), C.labs(-2 ^ 40) end)
try("strlen", function() return tonumber(C.strlen("abc")), tonumber(C.strlen(ffi.new("char[4]", "xy"))), tonumber(C.strlen(ffi.cast("const char *", "z"))) end)
try("strlen int", function() return C.strlen(ffi.new("int[2]")) end)
try("strlen number", function() return C.strlen(5) end)
local buf, i4 = ffi.new("uint8_t[8]", 1, 2, 3), ffi.new("int[2]", 7)
try("memcmp", function()
  local n = 0
  for _, x in ipairs { buf, i4, ffi.cast("void *", buf), r, pr, ppr[0].s, "abc" } do
    for _, y in ipairs { buf, i4, "abc" } do n = n * 2 + (C.memcmp(x, y, 1) == 0 and 1 or 0) end
  end
  return n
end)
try("memcpy", function() C.memcpy(buf, i4, 4); return buf[0], buf[1], C.memcpy(buf, "\5\6", 2) == ffi.cast("void *", buf), buf[1] end)
try("varargs", function() local n = C.sprintf(buf, "%d%s", ffi.new("int", 42), "ab"); local s = ffi.string(buf, n); C.sprintf(buf, "%.1f", 2.5); return s, ffi.string(buf) end)
try("callback", function()
  local arr, n = ffi.new("int[5]", 5, 3, 4, 1, 2), 0
  C.qsort(arr, 5, 4, function(x, y) n = C.abs(1); return ffi.cast("const int *", x)[0] - ffi.cast("const int *", y)[0] end)
  return arr[0], arr[1], arr[4], n
end)
local fp = ffi.cast("int (*)(int)", C.abs)
try("function pointer", function() return fp(-8), pcall(fp) end)
try("extern", function() return C.no_such_function end)
local co = coroutine.wrap(function() for i = 1, 3 do coroutine.yield(C.abs(-i)) end end)
print(co(), co(), co())
local function deep(n) if n == 0 then return C.abs(-9) end return deep(n - 1) + 0 end
print(deep(5000))

-- Hooks see the calls
local calls = {}
local function touch() local _ = r.x; r.x = 5; _ = C.abs(-1); _ = r.a[1]; r.a[1] = 2 end
for _ = 1, 3 do touch() end
debug.sethook(function() local i = debug.getinfo(2, "S"); calls[#calls + 1] = i.what end, "c")
touch()
debug.sethook()
print(table.concat(calls, " "))
try("after hooks", getx, r)

-- Metamethods of all cdata are replaced
local cmt = debug.getmetatable(r)
local old = { __index = cmt.__index, __newindex = cmt.__newindex, __call = cmt.__call }
cmt.__index = function(o, k) return "index " .. tostring(k) end
try("replaced __index", getx, r); try("replaced __index", get, r.a, 1)
cmt.__index = nil; try("no __index", getx, r)
rawset(cmt, "__index", old.__index); try("restored", getx, r)
cmt.__newindex = function(o, k, v) io.write("newindex ", k, " ") end; try("replaced __newindex", setx, r, 6)
cmt.__newindex = old.__newindex; try("restored", setx, r, 7); try("restored", getx, r)
cmt.__call = function(f, ...) return "call", ... end; try("replaced __call", function() return C.abs(-1) end)
cmt.__call = nil; try("no __call", function() return C.abs(-1) end)
cmt.__call = old.__call; try("restored", function() return C.abs(-1) end)
debug.setmetatable(r, {}); try("empty metatable", getx, r); try("empty metatable", function() return C.abs(-1) end)
debug.setmetatable(r, nil); try("no metatable", getx, r)
debug.setmetatable(r, cmt); try("restored", getx, r); try("restored", function() return C.abs(-1) end)
local lmt = debug.getmetatable(C)
local oi = lmt.__index
lmt.__index = function(_, k) return "lib " .. k end; try("replaced C.x", function() return C.abs end)
lmt.__index = oi; try("restored", function() return C.abs(-2) end)

local ffi = require("ffi")
ffi.cdef[[
typedef struct { double x, y; } V2;
typedef struct { uint64_t id; } Future;
typedef struct { float f[1]; } F1;
typedef union { int i; float f; } U;
typedef struct { char s[3]; } C3;
typedef struct { int a[200]; } Big;
typedef struct {} Empty;
typedef struct { const char *data; size_t len; } StrView;
int64_t t_i64(int64_t a, uint64_t b);
uint64_t t_u64(void);
bool t_mix(int a, int64_t b, float c, double d, int64_t e);
float t_f(float a);
double t_d(double a, float b);
V2 t_v2(V2 a, double k);
Future t_future(Future f);
F1 t_f1(F1 a);
U t_u(U a);
C3 t_c3(C3 a);
int t_big(Big b, Big c, Empty e, int k);
double complex t_cplx(double complex a, float complex b);
int8_t t_i8(int8_t a);
uint16_t t_u16(uint16_t a);
bool t_not(bool a);
void *t_ptr(void *p);
bool t_va(const char *types, ...);
int t_cb(int (*cb)(int, void *), int i, void *ud);
int64_t t_cb64(int64_t (*cb)(int64_t, float, double, uint8_t), int64_t a);
double t_cbd(double (*cb)(float, int8_t), float a);
void t_cbv(void (*cb)(const StrView *), StrView s);
extern int t_depth;
int t_unwind(int (*cb)(int), int n);
int t_cbbig(Big b, int (*cb)(void));
typedef struct { const char *s[4]; } Names;
typedef struct { const char *s[4]; int pad[200]; } BigNames;
int t_names(Names n, int (*cb)(void));
int t_bignames(BigNames n, int (*cb)(void));
int t_bigmany(Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, Big, int (*cb)(void));
void t_svcb(void (*cb)(int status, StrView *msg, void *ud));
void *t_getcmp(void);
void qsort(void *base, size_t n, size_t size, int (*cmp)(const int *, const int *));
int abs(int);
int abs_redir(int) asm("abs");
int t_wrong(double);
long double t_ld(long double);
]]
local C = ffi.C
local mode = os.getenv("FFI_MODE")  -- See run.sh.
local pass = 0
local function test(name, f)
  local ok, err = xpcall(f, debug.traceback)
  if not ok then print("FAIL " .. name .. ": " .. tostring(err)); FAILED = true else pass = pass + 1 end
end
local function errmsg(f, ...)
  local ok, e = pcall(f, ...)
  assert(not ok, "no error")
  return (tostring(e):gsub("^[^ ]*:%d+: ", ""))
end
local function eq(a, b) if a ~= b then error(("got %s, expected %s"):format(tostring(a), tostring(b)), 2) end end

-- Implicit callbacks are never freed. Without modules there are only 4 of them
-- per signature.
local function unwind(fn, n)
  local cb = ffi.cast("int (*)(int)", fn)
  local ok, r = pcall(C.t_unwind, cb, n)
  cb:free()
  if not ok then error(r, 0) end
  return r
end

test("int64", function()
  eq(C.t_i64(-9007199254740993LL, 2), -9007199254740995LL)
  eq(C.t_u64(), 0xfedcba9876543210ULL)
  eq(C.t_mix(1, -4611686018427387904LL, 0.5, 1e300, 7), true)
end)
test("float and double", function()
  eq(C.t_f(1.25), 2.5); eq(C.t_f(0.1), 0.20000000298023224)
  eq(C.t_d(1e300, 0), 1e300); eq(C.t_d(0.1, 0.5), 0.1 - 0.5)
  local nan = C.t_f(0/0); assert(nan ~= nan)
end)
test("small integers", function()
  eq(C.t_i8(-128), 127); eq(C.t_u16(65535), 0); eq(C.t_not(false), true); eq(C.t_not(true), false)
  eq(C.t_ptr(ffi.cast("void *", 0xfffffff0)), ffi.cast("void *", 0xfffffff0))
end)
test("struct by reference", function()
  local a = ffi.new("V2", 1, 2)
  local r = C.t_v2(a, 3)
  eq(r.x, 3); eq(r.y, 6); eq(a.x, 1)
  local r3 = C.t_c3(ffi.new("C3", { "abc" })); eq(ffi.string(r3.s, 3), "cba")
  local b, c = ffi.new("Big"), ffi.new("Big")
  for i = 0, 199 do b.a[i] = i; c.a[i] = 1 end
  eq(C.t_big(b, c, ffi.new("Empty"), 1000), 1000 + 19900 - 200); eq(b.a[5], 5)
end)
test("struct with one scalar", function()
  eq(C.t_future(ffi.new("Future", 5)).id, 0xfffffffffffffffaULL)
  eq(C.t_f1(ffi.new("F1", { { 0.5 } })).f[0], 1.5)
  eq(C.t_u(ffi.new("U", 41)).i, 42)
end)
test("complex", function()
  local r = C.t_cplx(ffi.new("double complex", 1, 2), ffi.new("float complex", 3, 4))
  eq(r.re, -5); eq(r.im, 10)
end)
test("varargs", function()
  local i, l = ffi.new("int", -5), -5000000000LL
  eq(C.t_va(""), true)
  eq(C.t_va("i", i), true)
  eq(C.t_va("ilidsdil", i, l, i, 0.25, "hey", 0.25, i, l), true)
  eq(C.t_va("vd", ffi.new("V2", 1, 2), 0.25), true)
  eq(C.t_va("d", ffi.new("float", 0.25)), true)
end)
test("vararg limit", function()
  local t = {} for i = 1, 60 do t[i] = 0.25 end
  eq(C.t_va(("d"):rep(60), unpack(t)), true)
  for i = 61, 70 do t[i] = 0.25 end
  eq(errmsg(C.t_va, "", unpack(t)), "NYI: cannot call this C function (yet)")
end)
test("callback arguments and results", function()
  eq(C.t_cb(function(i, p) assert(p == nil) return i * 2 end, 21, nil), 43)
  eq(C.t_cb64(function(a, f, d, b) eq(a, -5000000000LL); eq(f, 1.5); eq(d, -2.25); eq(b, 200) return a * 2 end, -5000000000LL), -9999999999LL)
  eq(C.t_cbd(function(f, i) return f + i end, 0.5), -5)
  local s = "text"; local got
  C.t_cbv(function(v) got = ffi.string(v.data, v.len) end, ffi.new("StrView", s, #s)); eq(got, s)
end)
test("callback receives a struct by value as pointer", function()
  local got
  C.t_svcb(function(st, msg, ud) got = st .. ffi.string(msg.data, msg.len) .. tonumber(ffi.cast("intptr_t", ud)) end)
  eq(got, "3hello8")
end)
test("callback with a struct by value is refused like on other targets", function()
  assert(errmsg(ffi.cast, "void (*)(V2)", function() end):find("cannot convert 'function' to 'void (*)(V2)'", 1, true) or
         errmsg(ffi.cast, "void (*)(V2)", function() end):find("cannot convert", 1, true))
end)
test("libc calls the callback", function()
  local a = ffi.new("int[6]", 5, 3, 9, -1, 4, 0)
  C.qsort(a, 6, 4, function(x, y) return x[0] - y[0] end)
  for i = 0, 4 do assert(a[i] <= a[i+1]) end
end)
test("nested callbacks", function()
  local cb; local function f(i, p) return i == 0 and 0 or C.t_cb(cb, i - 1, p) end
  cb = ffi.cast("int (*)(int, void *)", f)
  eq(C.t_cb(cb, 20, nil), 21); cb:free()
end)
test("function pointers", function()
  local cmp = ffi.cast("int (*)(const int *, const int *)", C.t_getcmp())
  eq(cmp(ffi.new("int[1]", 7), ffi.new("int[1]", 3)), 4)
  eq(ffi.cast("int (*)(int)", C.abs)(-3), 3); eq(C.abs_redir(-4), 4)
end)
test("callback free and set", function()
  local cb = ffi.cast("int (*)(int, void *)", function() return 1 end)
  eq(C.t_cb(cb, 0, nil), 2); cb:set(function() return 10 end); eq(C.t_cb(cb, 0, nil), 11)
  cb:free(); eq(errmsg(cb.free, cb), "bad callback")
  local before = ffi.cast("int (*)(int, void *)", function() return 1 end)
  local first = tostring(before); before:free()
  for i = 1, 50 do local c = ffi.cast("int (*)(int, void *)", function() return i end)
    eq(C.t_cb(c, 0, nil), i + 1); eq(tostring(c), first); c:free() end
end)
test("many callbacks", function()
  local t = {}
  local ok, err = pcall(function()
    for i = 1, 300 do t[i] = ffi.cast("int (*)(int, void *)", function(a) return a + i end) end
  end)
  if mode == "thunk" then assert(not ok and err:find("too many callbacks")) else assert(ok, err) end
  for i, cb in ipairs(t) do eq(C.t_cb(cb, 1000, nil), 1001 + i) end
  for i, cb in ipairs(t) do cb:free() end
end)
test("error through a C frame", function()
  for i = 1, 100 do
    C.t_depth = 0
    local e = {}
    local ok, err = pcall(unwind, function() error(e) end, 1)
    assert(not ok and err == e); eq(C.t_depth, 1)
  end
  C.t_depth = 0
  eq(unwind(function(n) return n + 1 end, 1), 2); eq(C.t_depth, 0)
end)
test("error caught inside of the callback", function()
  C.t_depth = 0
  eq(unwind(function(n) local ok, e = pcall(error, "x", 0); assert(not ok and e == "x") return n end, 5), 5)
  eq(C.t_depth, 0)
end)
test("error through several C frames and Lua frames", function()
  C.t_depth = 0
  local function rec(n) if n == 0 then error("deep", 0) end
    local ok, e = pcall(unwind, rec, n - 1); error(e .. n, 0) end
  local ok, e = pcall(unwind, function() unwind(function() unwind(function() error("three", 0) end, 0) return 0 end, 0) return 0 end, 0)
  eq(e, "three"); eq(C.t_depth, 3)
  if mode ~= "thunk" then ok, e = pcall(rec, 5); eq(e, "deep12345") end
end)
test("error in xpcall handler and traceback", function()
  local ok, e = xpcall(function() C.t_unwind(function() error("tb", 0) end, 0) end, debug.traceback)
  assert(not ok and e:find("^tb\nstack traceback:") and e:find("t_unwind"), e)
end)
test("runtime error and conversion error in a callback", function()
  assert(errmsg(unwind, function() local x = nil; return x.y end, 0):find("attempt to index"))
  eq(errmsg(unwind, function() return "nope" end, 0), "cannot convert 'string' to 'int'")
end)
test("error through a C frame in a coroutine", function()
  local co = coroutine.wrap(function() coroutine.yield(1); return select(2, pcall(unwind, function() error("co", 0) end, 0)) end)
  eq(co(), 1); eq(co(), "co")
  co = coroutine.create(function() unwind(function() error("dead", 0) end, 0) end)
  local ok, e = coroutine.resume(co); assert(not ok); eq(e, "dead")
  local ok, e = pcall(unwind, function() coroutine.yield() end, 0)
  assert(not ok and e:find("attempt to yield"))
end)
test("C stack is restored after errors", function()
  -- Every frame of t_big is 1.6 KB. 1 MB of stack would overflow.
  local b = ffi.new("Big")
  local cb = ffi.cast("int (*)(void)", function() error("x", 0) end)
  for i = 1, 3000 do pcall(C.t_cbbig, b, cb) end
  cb:free()
end)
test("copy of a struct argument survives the GC", function()
  local b = ffi.new("Big"); b.a[199] = 77
  eq(C.t_cbbig(b, function() b.a[199] = 0; for i = 1, 200 do local x = ffi.new("Big"); x.a[199] = 5 end
    collectgarbage() collectgarbage() for i = 1, 200 do local x = ffi.new("Big"); x.a[199] = 5 end return 1 end), 78)
end)
test("objects anchored by a table argument survive the GC", function()
  -- One struct fits into the C frame, the other one needs a cdata.
  local gc = ffi.cast("int (*)(void)", function()
    collectgarbage() collectgarbage()
    for i = 1, 5000 do local s = "x" .. i end
    return 1
  end)
  for i = 1, 10 do
    eq(C.t_names({ { "1x" .. i, "2y" .. i, "3z" .. i, "4w" .. i } }, gc), 1234)
    eq(C.t_bignames({ s = { "1x" .. i, "2y" .. i, "3z" .. i, "4w" .. i } }, gc), 1234)
  end
  gc:free()
end)
test("many struct arguments", function()
  local b, t = ffi.new("Big"), {}
  b.a[0] = 3
  for i = 1, 24 do t[i] = b end
  t[25] = ffi.cast("int (*)(void)", function() collectgarbage() return 1 end)
  eq(C.t_bigmany(unpack(t)), 72 + 1)
  t[25]:free()
end)
test("argument count", function()
  eq(errmsg(C.t_f), "wrong number of arguments for function call")
  eq(errmsg(C.t_f, 1, 2), "wrong number of arguments for function call")
  eq(errmsg(function() return C.t_ld end), "cannot resolve symbol 't_ld': undefined symbol")
end)
test("symbols", function()
  eq(errmsg(function() return C.nope end), "missing declaration for symbol 'nope'")
  eq(errmsg(function() return C.t_wrong end), "cannot resolve symbol 't_wrong': undefined symbol")
  eq(errmsg(ffi.load, "zzz"), "cannot load module 'zzz': not linked into this program")
  for _, n in ipairs { "test", "libtest.so", "/usr/lib/libtest.so.6", "test.dll", "C:\\x\\test.dll", "libtest.dylib" } do
    eq(ffi.load(n).t_f(1), 2) end
  eq(errmsg(function() return ffi.load("test").abs end), "cannot resolve symbol 'abs': undefined symbol")
end)
if mode ~= "thunk" then test("implicit callbacks", function()
  for i = 1, 100 do eq(C.t_unwind(function(n) return n + i end, 1), 1 + i) end
end) end
if FAILED then os.exit(1) end
print("cases: ok")

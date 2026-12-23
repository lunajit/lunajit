local moddir = os.getenv("UNWIND_MODDIR") or "."
local ffi = require("ffi")

local cblib = ffi.load(moddir .. "/cblib.so")
local cblibxx = ffi.load(moddir .. "/cblibxx.so")

ffi.cdef[[
typedef struct {
  int x;
  double y;
} CBStruct;
int call_int(int (*cb)(int), int x);
double call_double(double (*cb)(double), double x);
void *call_ptr(void *(*cb)(void *), void *p);
CBStruct *call_struct(CBStruct *(*cb)(CBStruct *), CBStruct *p);
void set_cb(int (*cb)(int));
int invoke_stored(int x);
int cpp_call_int(int (*cb)(int), int x);
double cpp_call_double(double (*cb)(double), double x);
void *cpp_call_ptr(void *(*cb)(void *), void *p);
CBStruct *cpp_call_struct(CBStruct *(*cb)(CBStruct *), CBStruct *p);
void cpp_set_cb(int (*cb)(int));
int cpp_invoke_stored(int x);
int cpp_call_dtor(int (*cb)(int), int x);
int cpp_call_catch(int (*cb)(int), int x);
int cpp_throw_int(int x);
]]

local function clean(v)
  local t = type(v)
  if t == "string" then
    return (v:gsub("0x[%x]+", "ADDR"))
  elseif t == "number" or t == "boolean" or t == "nil" then
    return tostring(v)
  else
    return t .. ":" .. tostring(v):gsub("0x[%x]+", "ADDR")
  end
end

local function pack(...)
  return {n = select("#", ...), ...}
end

local function show(tag, p)
  local out = {tag, tostring(p.n)}
  for i = 1, p.n do out[#out + 1] = clean(p[i]) end
  print(table.concat(out, "\t"))
end

-- int and double callbacks
local cb_int = ffi.cast("int (*)(int)", function(x) return x * 3 + 1 end)
print("cb_int_c", cblib.call_int(cb_int, 7))
print("cb_int_cpp", cblibxx.cpp_call_int(cb_int, 8))

local cb_double = ffi.cast("double (*)(double)", function(x)
  return x * 0.5 + 1.25
end)
print("cb_double_c", string.format("%.4f", cblib.call_double(cb_double, 3.5)))
print("cb_double_cpp", string.format("%.4f", cblibxx.cpp_call_double(cb_double, 4.5)))

-- pointer callbacks without printing raw pointer values
local buf = ffi.new("int[1]", 17)
local paddr = ffi.cast("void *", buf)
local cb_ptr = ffi.cast("void *(*)(void *)", function(p) return p end)
local rp = cblib.call_ptr(cb_ptr, paddr)
print("cb_ptr_same", clean(rp == paddr), "deref", ffi.cast("int *", rp)[0])
local cb_ptr_nil = ffi.cast("void *(*)(void *)", function(p) return nil end)
print("cb_ptr_nil", clean(cblib.call_ptr(cb_ptr_nil, paddr) == nil))
local rp_cpp = cblibxx.cpp_call_ptr(cb_ptr, paddr)
print("cb_ptr_cpp_same", clean(rp_cpp == paddr), "deref", ffi.cast("int *", rp_cpp)[0])

-- struct pointer callback
local cb_struct = ffi.cast("CBStruct *(*)(CBStruct *)", function(sp)
  sp.x = sp.x + 3
  sp.y = sp.y * 2.0
  return sp
end)
local s = ffi.new("CBStruct", {x = 5, y = 2.5})
local rs = cblib.call_struct(cb_struct, s)
print("cb_struct_c", clean(rs == s), rs.x, string.format("%.2f", rs.y))
local s2 = ffi.new("CBStruct", {x = 10, y = 1.5})
local rs2 = cblibxx.cpp_call_struct(cb_struct, s2)
print("cb_struct_cpp", clean(rs2 == s2), rs2.x, string.format("%.2f", rs2.y))

-- error inside callback caught inside the callback
local cb_inner_catch = ffi.cast("int (*)(int)", function(x)
  local ok, err = pcall(function()
    error("callback-inner-error", 0)
  end)
  print("cb_inner_pcall", clean(ok), clean(err))
  return x + 100
end)
print("cb_inner_result_c", cblib.call_int(cb_inner_catch, 5))
print("cb_inner_result_cpp", cblibxx.cpp_call_int(cb_inner_catch, 6))

-- error in callback caught outside, through C frames
local cb_throw = ffi.cast("int (*)(int)", function(x)
  error("callback-outer-error", 0)
end)
show("cb_outer_c", pack(pcall(function() return cblib.call_int(cb_throw, 1) end)))
show("cb_outer_cpp", pack(pcall(function() return cblibxx.cpp_call_int(cb_throw, 2) end)))

-- Lua errors and foreign C++ exceptions crossing a callback
io.stdout:setvbuf("no")
show("cb_dtor_lua_error", pack(pcall(cblibxx.cpp_call_dtor, cb_throw, 3)))
show("cb_catch_lua_error", pack(pcall(cblibxx.cpp_call_catch, cb_throw, 4)))
local cb_foreign = ffi.cast("int (*)(int)", function(x)
  return cblibxx.cpp_throw_int(x)
end)
show("cb_dtor_foreign", pack(pcall(cblibxx.cpp_call_dtor, cb_foreign, 5)))
show("cb_catch_foreign", pack(pcall(cblibxx.cpp_call_catch, cb_foreign, 6)))
local cb_inner_foreign = ffi.cast("int (*)(int)", function(x)
  print("cb_inner_foreign", pcall(cblibxx.cpp_throw_int, x))
  return x + 1
end)
show("cb_foreign_inside", pack(pcall(cblibxx.cpp_call_dtor, cb_inner_foreign, 7)))
print("cb_after_errors", cblib.call_int(cb_int, 7))

-- nested callbacks
local cb_nested_inner = ffi.cast("int (*)(int)", function(x) return x * 2 end)
local cb_nested_outer = ffi.cast("int (*)(int)", function(x)
  return cblib.call_int(cb_nested_inner, x + 1) + 10
end)
print("cb_nested_c", cblib.call_int(cb_nested_outer, 4))
local cb_nested_outer_cpp = ffi.cast("int (*)(int)", function(x)
  return cblibxx.cpp_call_int(cb_nested_inner, x + 2) + 20
end)
print("cb_nested_cpp", cblibxx.cpp_call_int(cb_nested_outer_cpp, 4))

-- yield attempt in a callback
local co_yield = coroutine.create(function()
  local ok, err = pcall(function()
    local cb_yield = ffi.cast("int (*)(int)", function(x)
      coroutine.yield("callback-yield")
      return x
    end)
    return cblib.call_int(cb_yield, 1)
  end)
  return ok, err
end)
show("cb_yield_resume", pack(coroutine.resume(co_yield)))
print("cb_yield_status", coroutine.status(co_yield))

-- callback freed and set again
local cb1 = ffi.cast("int (*)(int)", function(x) return x + 10 end)
cblib.set_cb(cb1)
print("stored_cb1_c", cblib.invoke_stored(5))
cb1:free()
collectgarbage("collect")
local cb2 = ffi.cast("int (*)(int)", function(x) return x + 20 end)
cblib.set_cb(cb2)
print("stored_cb2_c", cblib.invoke_stored(5))
cblibxx.cpp_set_cb(cb2)
print("stored_cb2_cpp", cblibxx.cpp_invoke_stored(6))
cblib.set_cb(nil)
cblibxx.cpp_set_cb(nil)
print("stored_cb_nil", cblib.invoke_stored(1), cblibxx.cpp_invoke_stored(1))
cb2:free()
collectgarbage("collect")

-- callback runs the GC while C still uses struct arguments
ffi.cdef[[
typedef struct CBBig { double a[5]; } CBBig;
typedef struct CBNames { const char *s[4]; } CBNames;
double call_big(CBBig s, void (*cb)(void), CBBig t);
CBBig call_bigret(CBBig s, void (*cb)(void), CBBig t);
int call_names(CBNames n, void (*cb)(void));
]]
do
  local keep = {}
  local cb_gc = ffi.cast("void (*)(void)", function()
    collectgarbage()
    collectgarbage()
    for i = 1, 2000 do
      keep[i] = ffi.new("CBBig", {{-1, -1, -1, -1, -1}})
      keep[-i] = "9" .. i
    end
  end)
  local s = ffi.new("CBBig", {{1, 2, 3, 4, 5}})
  local t = ffi.new("CBBig", {{6, 7, 8, 9, 10}})
  for i = 1, 10 do
    local r = cblib.call_bigret(s, cb_gc, t)
    print("cb_gc_struct", i, cblib.call_big(s, cb_gc, t),
	  r.a[0], r.a[1], r.a[2], r.a[3], r.a[4],
	  cblib.call_names({{"1x" .. i, "2y" .. i, "3z" .. i, "4w" .. i}}, cb_gc))
  end
  local args, params = {}, {}
  for i = 1, 24 do args[i], params[i] = s, "CBBig" end
  ffi.cdef("double call_bigmany(void (*cb)(void), " ..
	   table.concat(params, ", ") .. ");")
  print("cb_gc_many", pcall(cblib.call_bigmany, cb_gc, unpack(args)))
  cb_gc:free()
end

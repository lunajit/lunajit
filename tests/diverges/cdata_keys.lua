-- Pointers and vectors are table keys by value, aggregates by identity.
local ffi = require("ffi")

local failed = false
local function check(name, got, want)
  if got ~= want then
    failed = true
    print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want))
  else
    print("ok " .. name)
  end
end
local function count(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

ffi.cdef[[
typedef int32_t dk_v4i __attribute__((vector_size(16)));
typedef float dk_v4f __attribute__((vector_size(16)));
typedef double dk_v4d __attribute__((vector_size(32)));
typedef uint8_t dk_v2b __attribute__((vector_size(2)));
typedef struct { int x, y; } dk_point;
size_t strlen(const char *);
void *malloc(size_t);
void free(void *);
]]
local P = function(ct, a) return ffi.cast(ct, a) end

-- Pointers.
do
  local arr = ffi.new("int[10]")
  local t = {}
  t[arr + 3] = "three"
  check("pointer to the same address", t[arr + 3], "three")
  check("pointer of another type", t[P("char *", arr) + 12], "three")
  check("const pointer", t[P("const int *", arr + 3)], "three")
  check("other address", t[arr + 4], nil)
  t[P("char *", arr) + 12] = "again"
  check("one entry", count(t), 1)
  check("rawget", rawget(t, arr + 3), "again")
  rawset(t, arr + 3, "raw")
  check("rawset", t[arr + 3], "raw")
  check("next", (next(t)) == arr + 3, true)
  check("next at the end", (next(t, arr + 3)), nil)
  t[arr + 3] = nil
  check("removed", next(t), nil)
end
do
  local t = { [8] = "number", [P("void *", 8)] = "pointer", [8LL] = "integer" }
  check("a pointer is no number", t[P("int *", 8)], "pointer")
  check("a number is no pointer", t[8], "integer")
  check("two entries", count(t), 2)
  t[P("void *", 0)] = "null"
  check("NULL", t[P("int *", nil)], "null")
  check("NULL is not 0", t[0], nil)
  local ok, strlen = pcall(function() return ffi.C.strlen end)
  if ok then check("function", ({ [strlen] = 1 })[P("void *", strlen)], 1) end  -- No symbols on wasm32.
  check("lightuserdata is another type", ({ [io.stdout] = 1 })[P("void *", 8)], nil)
end
do  -- References to values.
  local arr = ffi.new("int *[2]", { P("int *", 16), P("int *", 32) })
  local t = { [P("int *&", arr)] = "ref" }
  check("reference to a pointer", t[P("void *", 16)], "ref")
  arr[0] = nil
  check("reference is copied", t[P("void *", 16)], "ref")
  check("type of the copy", tostring(ffi.typeof((next(t)))), "ctype<int *>")
end

-- Vectors.
do
  local t = {}
  t[ffi.new("dk_v4i", 1, 2, 3, 4)] = "i"
  t[ffi.new("dk_v4f", 1, 2, 3, 4)] = "f"
  t[ffi.new("dk_v4d", 1, 2, 3, 4)] = "d"
  t[ffi.new("dk_v2b", 1, 2)] = "b"
  check("vector", t[ffi.new("dk_v4i", 1, 2, 3, 4)], "i")
  check("other type", t[ffi.new("dk_v4f", 1, 2, 3, 4)], "f")
  check("32 bytes", t[ffi.new("dk_v4d", 1, 2, 3, 4)], "d")
  check("2 bytes", t[ffi.new("dk_v2b", 1, 2)], "b")
  check("other contents", t[ffi.new("dk_v4i", 1, 2, 3, 5)], nil)
  check("same contents, other type", ({ [ffi.new("dk_v4f")] = 1 })[ffi.new("dk_v4i")], nil)
  check("four entries", count(t), 4)
  local nan = ffi.new("dk_v4f", 0/0)
  t[nan] = "nan"
  check("NaN in a vector", t[ffi.new("dk_v4f", 0/0)], "nan")
  local a = ffi.new("dk_v4d[1]", { { 5, 6, 7, 8 } })
  t[P("dk_v4d &", a)] = "ref"
  a[0] = ffi.new("dk_v4d")
  check("reference to a vector", t[ffi.new("dk_v4d", 5, 6, 7, 8)], "ref")
end

-- Everything else.
do
  local t = {}
  local a, b = ffi.new("dk_point", 1, 2), ffi.new("dk_point", 1, 2)
  local x, y = ffi.new("int[2]"), ffi.new("int[2]")
  local c, d = ffi.new("complex", 1, 2), ffi.new("complex", 1, 2)
  local e, f = ffi.new("bool", true), ffi.new("bool", true)
  local i = ffi.typeof("int")
  t[a], t[x], t[c], t[e], t[i] = 1, 2, 3, 4, 5
  check("struct", t[a], 1)
  check("equal struct", t[b], nil)
  check("pointer to a struct", t[ffi.new("dk_point *", a)], nil)
  check("array", t[x], 2)
  check("equal array", t[y], nil)
  check("complex", t[c], 3)
  check("equal complex", t[d], nil)
  check("bool", t[e], 4)
  check("equal bool", t[f], nil)
  check("ctype", t[i], 5)
  check("no number", next({ [i] = 1 }), i)
end

-- Garbage collection.
do
  local arr = ffi.new("int[1000]")
  for _, mode in ipairs{ "", "k", "kv" } do
    local t = setmetatable({}, { __mode = mode })
    local pointers = mode == ""  -- Not by value in a table with weak keys.
    for i = 0, 999 do if pointers then t[arr + i] = i end end
    for i = 1, 100 do t[ffi.new("dk_v4i", i)] = i end
    for _ = 1, 3 do collectgarbage() end
    local good = true
    for i = 0, 999 do good = good and (not pointers or t[arr + i] == i) end
    for i = 1, 100 do good = good and t[ffi.new("dk_v4i", i)] == i end
    check("values stay in a table with mode '" .. mode .. "'", good and count(t), pointers and 1100 or 100)
  end
  local t = setmetatable({}, { __mode = "k" })
  local keep = ffi.new("dk_point")
  t[keep] = 1
  for i = 1, 100 do t[ffi.new("dk_point", i)] = i t[ffi.new("int[1]", i)] = i end
  for _ = 1, 2 do collectgarbage() end
  check("aggregates are weak keys", count(t), 1)
  check("live aggregate", t[keep], 1)
end

-- Pointers in a table with weak keys stand for the object, like in LuaJIT 2.1.
do
  local anchors = setmetatable({}, { __mode = "k" })
  local freed = 0
  local function anchor(p, n)
    anchors[p] = ffi.gc(ffi.new("int[1]", n), function() freed = freed + n end)
  end
  local p1, p2 = P("int *", 128), P("char *", 128)
  anchor(p1, 1) anchor(p2, 10)
  check("weak: one entry per object", count(anchors), 2)
  check("weak: same object", anchors[p1][0] * 100 + anchors[p2][0], 110)
  check("weak: other object, same address", anchors[P("int *", 128)], nil)
  p1 = nil
  collectgarbage() collectgarbage()
  check("weak: only the unused anchor is freed", freed, 1)
  check("weak: used anchor is kept", anchors[p2][0], 10)
  p2 = nil
  collectgarbage() collectgarbage()
  check("weak: all freed", freed, 11)
  check("weak: empty", next(anchors), nil)

  local t = {}
  local q = P("int *", 256)
  t[q] = 1
  setmetatable(t, { __mode = "k" })
  check("weak: metatable set later", t[q], 1)
  check("weak: metatable set later, other object", t[P("int *", 256)], nil)
  t[q] = 2
  check("weak: next finds the key", next(t, (next(t))), nil)
  check("weak: one entry", count(t), 1)
  local big = setmetatable({}, { __mode = "k" })
  local keep = {}
  for i = 1, 500 do keep[i] = P("int *", 4 * i) big[keep[i]] = i end
  collectgarbage()
  local good = count(big) == 500
  for i = 1, 500 do good = good and big[keep[i]] == i end
  for i = 1, 500 do big[keep[i]] = nil end
  check("weak: many pointers", good and next(big), nil)
end

-- Finalizers belong to the object, not to its value.
do
  local n = 0
  local p1 = ffi.gc(P("int *", 64), function() n = n + 1 end)
  local p2 = ffi.gc(P("int *", 64), function() n = n + 10 end)
  local p3 = P("int *", 64)
  ffi.gc(p3, nil)
  p1 = nil
  collectgarbage() collectgarbage()
  check("finalizer of one pointer", n, 1)
  ffi.gc(p2, nil)
  p2 = nil
  collectgarbage() collectgarbage()
  check("removed finalizer", n, 1)
  for i = 1, 300 do ffi.gc(P("int *", 64), function() n = n + 1 end) end
  collectgarbage() collectgarbage()
  check("many finalizers for one address", n, 301)
  -- A key with a finalizer is kept by the table.
  local t = {}
  t[ffi.gc(P("int *", 128), function() n = 0 end)] = "x"
  collectgarbage() collectgarbage()
  check("key with a finalizer", n, 301)
  check("found by address", t[P("int *", 128)], "x")
  t = nil
  collectgarbage() collectgarbage()
  check("finalized with the table", n, 0)
end

-- Many keys, with removals.
do
  local seed = 7
  local function R(n) seed = seed * 16807 % 2147483647 return seed % n end
  local t, m, good = {}, {}, true
  for i = 1, 20000 do
    local a = R(200)
    local k, name
    if a < 100 then k, name = P(R(2) == 0 and "int *" or "char *", a * 8), a
    else k, name = ffi.new("dk_v4i", a, 1, a), a end
    good = good and t[k] == m[name]
    if R(3) == 0 then t[k] = nil m[name] = nil else t[k] = i m[name] = i end
    if i % 2500 == 0 then collectgarbage() good = good and count(t) == count(m) end
  end
  check("model", good, true)
end

if failed then os.exit(1) end

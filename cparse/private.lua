-- What a program can see of the parser, for check.lua: check.lua <a> <b> private.lua
-- Nothing: hooks, finalizers, error handlers and coroutines work as if the FFI
-- library were plain C, and the cache for types never shows. With the argument
-- "short", leave out what takes too long with a full GC at every step.
local ffi = require("ffi")
local M = dofile((arg[0]:match("^(.*)/[^/]*$") or ".") .. "/emit.lua")
local short = arg[1] == "short"
local select, tostring, pcall, xpcall, error, assert = select, tostring, pcall, xpcall, error, assert
local concat, gsub = table.concat, string.gsub
local cdef, typeof, sizeof, new, cast = ffi.cdef, ffi.typeof, ffi.sizeof, ffi.new, ffi.cast
local function show(name, ...)
  local t = {}
  for i = 1, select("#", ...) do
    local v = select(i, ...)
    t[i] = gsub(tostring(v), "0x%x+", "ADDR")
    if type(v) == "cdata" then t[i] = t[i] .. " " .. tonumber(typeof(v)) end
  end
  M.emit(name, concat(t, "|"))
end
local function id(s, ...) return tonumber(typeof(s, ...)) end

-- Changed libraries, before the first use of the parser.
do
  local bad = function() error("called") end
  local saved, dsm, smt = {}, debug.setmetatable, debug.setmetatable
  for _, lib in ipairs{ "string", "table", "bit", "math", "coroutine" } do
    for k, v in pairs(_G[lib]) do saved[#saved + 1] = { _G[lib], k, v } end
  end
  for _, k in ipairs{ "tonumber", "type", "error", "select" } do saved[#saved + 1] = { _G, k, _G[k] } end
  for _, e in ipairs(saved) do e[1][e[2]] = bad end
  local mt = { __index = bad, __newindex = bad, __concat = bad, __call = bad, __eq = bad, __len = bad, __lt = bad, __unm = bad }
  local old = debug.getmetatable("")
  smt("", mt) smt(nil, mt) smt(0, mt) smt(bad, mt) smt(true, mt)
  local a, b = pcall(cdef, "enum { E1 = -7 / 2 + 07 * 0x10, E2 = sizeof(int[3]) }; struct s1 { int a:3, b:4; const char *p; };")
  local c, d = pcall(cdef, "\nstruct s2 { int x; } y; struct s1 { };")
  local e, f = pcall(typeof, "struct s1 (*)(int, struct s1 *)")
  dsm("", old) dsm(nil, nil) dsm(0, nil) dsm(bad, nil) dsm(true, nil)
  for _, e in ipairs(saved) do e[1][e[2]] = e[3] end
  show("changed libraries", a, b, c, d, e, f, ffi.C.E1, ffi.C.E2, sizeof("struct s1"))
  M.check("struct s1", false)
end

-- Every function which takes a type, twice because of the cache.
for _, s in ipairs{ "int", "struct s1", "struct s1 *", "struct s1 &", "char[?]", "int[4]", "struct { int a; double b; }", "enum { E3 }", "void", "void(int)",
    "struct nope", "$", "in", "", "int x", "union s1", "struct { char x; int a[?]; }", "const volatile int", "char[1e5]", "int[-1]", "\n\n@", "int /*" } do
  for i = 1, 2 do
    show("typeof " .. s, pcall(typeof, s))
    show("typeof with a parameter " .. s, pcall(typeof, s, 1))
    show("new " .. s, pcall(new, s))
    show("new with arguments " .. s, pcall(new, s, 2, 3))
    show("cast " .. s, pcall(cast, s, 5))
    show("cast without argument " .. s, pcall(cast, s))
    show("sizeof " .. s, pcall(sizeof, s))
    show("sizeof with a length " .. s, pcall(sizeof, s, 3))
    show("alignof " .. s, pcall(ffi.alignof, s))
    show("offsetof " .. s, pcall(ffi.offsetof, s, "a"))
    show("offsetof without argument " .. s, pcall(ffi.offsetof, s))
    show("istype " .. s, pcall(ffi.istype, s, 5LL))
    show("istype cdata " .. s, pcall(ffi.istype, s, new("int")))
    show("metatype " .. s, pcall(ffi.metatype, s, { __index = { v = 1 } }))
    show("cdef " .. s, pcall(cdef, s))
    show("sum", M.sum())
  end
end
for _, v in ipairs{ 1, true, {}, print, new("int"), typeof("int") } do
  show("cdef argument", pcall(cdef, v)) show("typeof argument", pcall(typeof, v)) show("typeof argument", pcall(typeof, v, 1))
end
show("no argument", pcall(cdef)) show("no argument", pcall(typeof)) show("no argument", pcall(new)) show("nil", pcall(typeof, nil))

-- What the cache must not remember.
show("empty struct", pcall(cdef, "struct c1;"), pcall(new, "struct c1 {}"), pcall(new, "struct c1 {}"), pcall(new, "struct c1 {}"))
cdef("struct c2; enum c3;")
show("incomplete", id("struct c2 *"), id("struct c2 *"), sizeof("char[__alignof__(struct c2)]"), sizeof("char[__alignof__(struct c2)]"), sizeof("struct c2"),
  pcall(new, "struct c2"))
cdef("struct c2 { double x; };")
show("complete", id("struct c2 *"), sizeof("char[__alignof__(struct c2)]"), sizeof("struct c2"), pcall(new, "struct c2"))
show("new types", id("struct { int a; }") == id("struct { int a; }"), id("int(*)(int)") == id("int(*)(int)"), id("void()") == id("void()"))
cdef("typedef int c4;")
show("typedef", typeof("c4 *"), typeof("c4 *"), typeof("char[sizeof(c4)]"))
cdef("typedef char c4;")
show("typedef again", typeof("c4 *"), typeof("char[sizeof(c4)]"))
cdef("typedef double $; struct $ { char a[33]; };", "c4", "c4")
show("typedef by parameter", typeof("c4 *"), typeof("c4 *"), typeof("char[sizeof(c4)]"), typeof("struct c4"))
show("parameters", typeof("$ *", typeof("int")), typeof("$ *", typeof("char")), pcall(typeof, "$ *"), typeof("int[$]", 3), typeof("int[$]", 4))
for i = 1, 3 do show("same string", id("int[" .. i .. "]"), id("int[1]"), id("int[3]")) end
for i = 1, 600 do typeof("char[" .. i .. "]") end
for i = 600, 1, -7 do show("many strings", sizeof("char[" .. i .. "]"), id("char[" .. i .. "]")) end

-- Errors: the position, the handler and what the handler does.
local function where() cdef("int x y") end
local function where2() return (new("int x y")) end
show("position", pcall(where)) show("position", pcall(where2)) show("tail call", pcall(function() return typeof("int x y") end))
show("traceback", xpcall(where, debug.traceback)) show("traceback", xpcall(cdef, debug.traceback, "\n+"))
show("traceback parameter", xpcall(typeof, debug.traceback, "$ $", 1, {}))
show("level", xpcall(where, function(m)
  local t = { m }
  for l = 1, 5 do
    local i = debug.getinfo(l, "nSl")
    if i then t[#t + 1] = concat({ tostring(i.name), i.namewhat, i.what, i.currentline }, ":") end
  end
  return concat(t, "\n")
end))
for i = 1, 2 do
  show("types in the handler", xpcall(cdef, function(m)
    local t = { m, tostring(typeof("struct h1")), id("struct h1"), id("int[771]"), id("int[771]"), id("int[772]") }
    cdef("struct h2 { int a; }; enum { H3 = 5 };")
    t[#t + 1] = sizeof("struct h2")
    t[#t + 1] = select(2, pcall(cdef, "@"))
    t[#t + 1] = id("struct h2 *")
    return concat(t, "|")
  end, "struct h1 { int a; }; typedef int h4; int[3];"))
  show("dropped", pcall(typeof, "struct h1"), pcall(typeof, "struct h2"), pcall(typeof, "struct h2 *"), id("int[773]"), id("int[771]"), id("int[772]"))
end
show("error in the handler", xpcall(cdef, function() error("x") end, "@"))
show("error in the handler", xpcall(cdef, function() cdef("@") end, "@"))
show("still works", typeof("int[774]"), pcall(cdef, "struct h1 { int b; };"), sizeof("struct h1"))
show("changes to old types stay", pcall(cdef, "struct o1; "), pcall(cdef, "struct o1 { int a; @ };"), pcall(cdef, "struct o1 { int a; };"))

-- Names which hide keywords, also in a new instance of the parser.
cdef("typedef $ $;", typeof("double"), "short")
show("hidden", typeof("short *"), pcall(typeof, "unsigned short *"))
for _ = 1, 3 do collectgarbage() end
show("hidden after GC", typeof("short *"), pcall(typeof, "unsigned short *"), pcall(cdef, "struct k1 { short a; int b; };"), sizeof("struct k1"))

-- Hooks.
for _, mask in ipairs{ "l", "c", "r", "crl", "" } do
  local log = {}
  local function hook(event, line)
    local i = debug.getinfo(2, "nSl")
    if #log < 500 then log[#log + 1] = event .. ":" .. tostring(line) .. ":" .. tostring(i and i.name) .. ":" .. tostring(i and i.what) end
    typeof("int *") sizeof("struct { int hook; }")
    pcall(cdef, "@")
  end
  debug.sethook(hook, mask, mask == "" and 3 or 0)
  local a = typeof("struct { int a, b, c; }")
  local b, c = pcall(cdef, "int a b;")
  cdef("struct hook_" .. mask .. " { int a[3]; };")
  local d = new("int[5]")
  local h, m, k = debug.gethook()
  debug.sethook()
  show("hook " .. mask, concat(log, "\n"), h == hook, m, k, a, b, c, d)
end
show("error in a hook", pcall(function()
  debug.sethook(function() debug.sethook() error("from a hook") end, "", 5)
  local a = 1 typeof("int[9]") cdef("struct hh { int a; };") a = 2 a = 3 typeof("int[8]")
end))

-- Coroutines.
for i = 1, 5 do
  local co = coroutine.create(function(s)
    cdef("struct co" .. i .. " { char a[" .. i .. "]; };")
    s = coroutine.yield(sizeof("struct co" .. i), typeof("struct co" .. i .. " *"))
    cdef(s)
  end)
  show("coroutine", coroutine.resume(co))
  show("coroutine error", coroutine.resume(co, "\n\nint int"))
  co = nil
  collectgarbage()
  show("after a coroutine", typeof("struct co" .. i .. "[2]"), sizeof("struct co" .. i))
end
show("wrap", pcall(coroutine.wrap(function() return cdef("@") end)))

-- Finalizers. When they run is not specified, so they only check what they see.
do
  local runs, wrong, stop = 0, nil, false
  local function expect(c, s) if not c then wrong = wrong or s end end
  local function gc()
    if stop then return end
    runs = runs + 1
    local n = "fin" .. runs
    expect(pcall(cdef, "struct " .. n .. " { int a[" .. runs % 100 + 1 .. "]; }; typedef struct " .. n .. " *" .. n .. "_t;"), "cdef")
    expect(sizeof("struct " .. n) == (runs % 100 + 1) * 4, "size")
    expect(select(2, pcall(cdef, "struct " .. n .. "_ { int a; } @")) == "'<identifier>' expected near '@'", "message")
    expect(not pcall(typeof, "struct " .. n .. "_"), "dropped")
    expect(sizeof(n .. "_t") == sizeof("void *"), "typedef")
    local p = newproxy(true)
    getmetatable(p).__gc = gc
  end
  gc()
  collectgarbage("setpause", 1) collectgarbage("setstepmul", 1000)
  for i = 1, short and 10 or 300 do
    local n = "main" .. i
    local t = {}
    for j = 1, 40 do t[j] = "int f" .. j .. ";" end
    cdef("struct " .. n .. " { " .. concat(t, " ") .. " }; typedef struct " .. n .. " " .. n .. "_t;")
    expect(not pcall(cdef, "struct " .. n .. "_ { " .. concat(t, " ") .. " } @"), "main error")
    expect(sizeof(n .. "_t") == 160 and ffi.offsetof("struct " .. n, "f40") == 156, "main size")
    expect(ffi.istype("struct " .. n .. " *", new(n .. "_t *")), "main type")
    expect(not pcall(typeof, "struct " .. n .. "_"), "main dropped")
    if i % 5 == 0 then collectgarbage() end
  end
  collectgarbage("setpause", 200) collectgarbage("setstepmul", 200)
  stop = true
  for i = 1, runs do
    expect(sizeof("struct fin" .. i) == (i % 100 + 1) * 4 and ffi.istype("struct fin" .. i .. " *", new("fin" .. i .. "_t")), "size at the end")
  end
  show("finalizers", runs > 1, wrong)
end

-- A stopped collector stays stopped.
collectgarbage("stop")
local n = collectgarbage("count")
for i = 1, 200 do typeof("int[" .. 5000 + i .. "]") pcall(cdef, "@") local t = {} end
show("stopped", collectgarbage("count") > n)
collectgarbage("restart")

-- The table is full.
if not short then
  local n = 0
  local ok, err
  repeat
    n = n + 1
    ok, err = pcall(cast, "int(*)(int, char)", nil)
  until not ok
  show("full", err)
  show("full", pcall(cdef, "struct full1 { int a; };"), pcall(typeof, "struct full1"), typeof("int"), typeof("c4 *"), pcall(typeof, "int[123456]"))
  show("full", xpcall(cdef, debug.traceback, "typedef int full2, full3, full4, full5, full6, full7, full8, full9;"))
end

-- Tests of the web host. The file "mode" selects one.
local ffi = require("ffi")
local web = require("web")
ffi.cdef[[
void qsort(void *base, size_t n, size_t size, int (*cmp)(const int *, const int *));
void emscripten_async_call(void (*f)(void *), void *arg, int ms);
]]
local C = ffi.C
local poll, now = web.poll, web.now
local running = true
local function draw() end

local function sort(cmp)
  local a = ffi.new("int[4]", 3, 1, 4, 2)
  C.qsort(a, 4, 4, cmp)
  return table.concat({ a[0], a[1], a[2], a[3] }, " ")
end
local function later(f, ms)
  C.emscripten_async_call(ffi.cast("void (*)(void *)", f), nil, ms)
end

local modes = {}

function modes.loop()
  local n, t = 0, now()
  while running do
    poll()
    draw()
    n = n + 1
    if n == 30 then running = false end
  end
  print("frames", n, now() - t > 200 and now() - t < 2000)
  -- These are no problem for yielding.
  print(pcall(function() poll() return "in pcall" end))
  for k in (function() poll() return "in iterator" end) do print(k) break end
  print(setmetatable({}, { __index = function(_, k) poll() return k end })["in metamethod"])
end

function modes.coroutine()
  local co = coroutine.wrap(function(a)
    local b = 0
    for i = 1, 5 do poll() b = b + i end
    local c = coroutine.yield(a + b)
    poll()
    return c
  end)
  print(co(10), co("end"))
end

function modes.cframes()
  local n = 0
  local function cmp(a, b) poll() n = n + 1 return a[0] - b[0] end
  print(sort(cmp), n > 3)
  local t = { 3, 1, 2 }
  table.sort(t, function(a, b) poll() return a < b end)
  print(table.concat(t, " "))
  print((("a b"):gsub("%w", function(s) poll() return s:upper() end)))
  print(pcall(sort, function(a, b) poll() error("caught", 0) end))
  poll()  -- Yielding still works.
  collectgarbage()
  -- Callbacks from the event loop, while C code is suspended.
  local calls = 0
  for i = 1, 5 do later(function()
    assert(coroutine.running())
    assert(sort(function(a, b) return b[0] - a[0] end) == "4 3 2 1")
    calls = calls + 1
    collectgarbage()
  end, i) end
  print(sort(function(a, b) poll() poll() return a[0] - b[0] end), calls)
end

function modes.nojspi()
  print(pcall(coroutine.wrap(function() poll() end)))
  print(pcall(sort, function() poll() return 0 end))
end

function modes.incallback()
  local r
  later(function() r = { pcall(poll) } end, 1)
  while not r do poll() end
  print(unpack(r))
end

function modes.files()
  for line in io.lines("lib/täxt file.txt") do print(line) end
  local m = require("lib")
  print(m.name, m.sub)
  print(require("some.quite.long.path.to.check.that.names.with.more.than.one.hundred.characters.are.split.into.a.prefix.and.a.name.mod"))
  local f = assert(io.open("out.txt", "w")) f:write("written") f:close()
  print(io.open("out.txt"):read("*a"), io.open("nothing.txt"))
  print(pcall(require, "nothing"))
  local big = {}
  for i = 1, 40 do big[i] = ("x"):rep(2^20) .. i end
  print(#table.concat(big))
end

function modes.input()
  print("size", web.size())
  while running do
    poll()
    for name, e in web.events() do
      if name:find("^key") then
	print(name, ffi.string(e.key), ffi.string(e.text), e.mods, e.repeated)
	if ffi.string(e.key) == "Escape" and name == "keyup" then running = false end
      elseif name:find("^pointer") then
	print(name, tonumber(e.device), e.x, e.y, e.button, e.buttons, e.mods)
      elseif name == "wheel" then print(name, e.x, e.y, e.dx, e.dy)
      elseif name == "resize" then print(name, e.x, e.y)
      else print(name) end
    end
  end
end

-- Run twice: the page is loaded again in between.
function modes.persistmany()
  local names = {}
  for i = 1, 50 do names[i] = "/data/many" .. i end
  names[51] = "/data/big"
  local count = 0
  for _, name in ipairs(names) do
    local f = io.open(name, "rb")
    if f then count = count + #f:read("*a") f:close() end
  end
  print(count)
  if count == 0 then
    for _, name in ipairs(names) do
      local f = assert(io.open(name, "wb"))
      f:write(("x"):rep(name == "/data/big" and 8000000 or 1)) f:close()
    end
  end
  print("end")
end
function modes.persist()
  local dir = os.getenv("HOME") .. "/some"
  local fp = io.open(dir .. "/file")
  if fp then
    print(("%q"):format(fp:read("*a")), os.rename(dir .. "/file", dir .. "/other"), io.open(dir .. "/file"))
  elseif io.open(dir .. "/other") then
    print("renamed")
  else
    ffi.cdef("int mkdir(const char *, unsigned);")
    print(dir, C.mkdir(dir, 511))
    fp = io.open(dir .. "/file", "wb")
    fp:write("kept\0", ("x"):rep(3))
    fp:close()
  end
end

function modes.audio()
  local audio = require("audio")
  while running do
    poll()
    for name, e in web.events() do
      if name == "pointerdown" then audio.play("sounds/blip.wav") print("played") end
    end
  end
end

local function level3() error("deep error") end
local function level2() level3() return 1 end
function modes.error() poll() level2() return 1 end
function modes.errorobject() error(setmetatable({}, { __tostring = function() return "as string" end })) end
function modes.errortable() error({}) end
function modes.errormodule() require("broken") end
function modes.errorsyntax() require("syntax") end
function modes.errorcallback()
  later(function() level2() return 1 end, 30)
  while true do poll() end
end
function modes.errorsuspended()
  later(function() level2() return 1 end, 30)
  print(pcall(sort, function() while true do poll() end end))
end
function modes.crash() poll() print(ffi.cast("int *", 0xfffffff0)[0]) end
function modes.crashcallback()
  later(function() print(ffi.cast("int *", 0xfffffff0)[0]) end, 1)
  while true do poll() end
end
function modes.exit() poll() print("exit") os.exit(0) end

modes[io.open("mode"):read("*l")]()
print("end")

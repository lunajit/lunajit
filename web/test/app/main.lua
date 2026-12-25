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

-- A second of numbers in many pieces, with a pause. The page checks what is heard.
function modes.stream()
  local RATE, TOTAL = 44100, 30000
  local stream = C.web_audio_open(RATE, 1)
  local data, written, frame, held = ffi.new("int16_t[?]", TOTAL), 0, 0, nil
  for i = 0, TOTAL - 1 do data[i] = i + 1 end
  print(stream > 0, C.web_audio_delay(stream))
  while written < TOTAL or C.web_audio_delay(stream) > 0 do
    local n = math.min(C.web_audio_avail(stream), TOTAL - written, 1000)
    if not held then C.web_audio_write(stream, data + written, n) written = written + n end
    poll()
    if written > 15000 then frame = frame + 1 end
    if frame == 1 then C.web_audio_pause(stream, 1) held = C.web_audio_delay(stream) end
    if frame == 10 then
      print("paused", held > 0, C.web_audio_delay(stream) == held)
      C.web_audio_pause(stream, 0)
      held = nil
    end
  end
  C.web_audio_write(stream, data, 1000)
  local before = C.web_audio_delay(stream)
  C.web_audio_flush(stream)
  print("flushed", before >= 1000, C.web_audio_delay(stream))
  C.web_audio_close(stream)
  print("played")
  -- Another one goes on in a page nobody sees, for as long as it is written to.
  stream = C.web_audio_open(RATE, 2)
  for i = 1, 200 do
    C.web_audio_write(stream, data, math.min(C.web_audio_avail(stream), RATE / 8))
    poll()
  end
  print("end")
end

-- Files which the user picks: a click picks a folder, one far to the right a file.
function modes.pick()
  local path = ffi.new("char[256]")
  while true do
    poll()
    for name, e in web.events() do
      if name == "pointerdown" then C.web_pick(e.x < 400 and 1 or 0, "text/*") end
      if name == "keydown" and e.key[0] == 69 then return end  -- Escape
    end
    local length = C.web_picked(path, 256)
    if length >= 0 and length > 0 then
      local dir = ffi.string(path, length)
      print("picked", dir, C.web_folder(dir))
      local fp = io.open(dir .. "/a/big.bin", "rb")
      if fp then
        local all = fp:read("*a")
        local sum = 0
        for i = 1, #all, 997 do sum = sum + all:byte(i) end
        fp:seek("set", 299990)
        print(#all, sum, #fp:read(100), fp:seek("end"))
        fp:close()
        print(io.open(dir .. "/a/new", "wb"))
        print(io.open(dir .. "/a/big.bin", "ab"))
        print(os.remove(dir .. "/a/big.bin"))
      else
        print(io.open(dir, "rb"):read("*a"))
      end
    end
  end
end
-- Another instance of the app: what it is sent comes back, also while the page is busy, and it plays sound.
local worker = [[
local ffi, web = require("ffi"), require("web")
local C, size = ffi.C, ffi.new("int[1]")
local function receive()
  while true do
    local data = C.web_receive(0, size)
    if data ~= nil then return ffi.string(data, size[0]) end
    C.web_sleep(-1)
    web.poll()
  end
end
local function send(s) C.web_send(0, s, #s) end
send(("%s %d %s"):format(package.path, C.web_isworker(), tostring(pcall(require, "lib"))))
local name = receive()
send(assert(io.open(name)):read("*a"))
send(receive():reverse())
local stream, data = C.web_audio_open(44100, 1), ffi.new("int16_t[22050]")
for i = 0, 22049 do data[i] = 9000 end
C.web_audio_write(stream, data, 22050)
send("delay " .. tostring(C.web_audio_delay(stream) > 20000 and C.web_audio_avail(stream) < 2000))
local before = web.now()
repeat C.web_sleep(20) web.poll() until C.web_audio_delay(stream) == 0 or web.now() - before > 5000
send("played " .. tostring(web.now() - before > 300 and web.now() - before < 3000))
if receive() == "fail" then error("on purpose") end
]]
function modes.worker()
  local size, id = ffi.new("int[1]"), C.web_worker(worker, #worker)
  print("a worker", id > 0, C.web_isworker())
  local function receive()
    while true do
      local data = C.web_receive(id, size)
      if data ~= nil then return ffi.string(data, size[0]) end
      if size[0] == -2 then return "ended" end
      poll()
    end
  end
  print(receive())
  local fp = assert(io.open("/data/given", "w"))
  fp:write("a file of the page") fp:close()
  print(C.web_worker_file(id, "/data/given"), C.web_worker_file(id, "/data/none"))
  C.web_send(id, "/data/given", 11)
  print(receive())
  C.web_send(id, "a\0bc", 4)
  print(("%q"):format(receive()))
  repeat poll() until web.events()  -- The browser wants a click before there is sound.
  print(receive(), (receive()))
  C.web_send(id, "fail", 4)
  print(receive())
  C.web_worker_end(id)
  print("end")
end
-- What the browser draws.
function modes.glyphs()
  ffi.cdef("void free(void *);")
  local g = ffi.new("WebGlyph")
  local function ink(text, size)
    C.web_glyph(text, size, 400, 0, g)
    local n, all = 0, 0
    for i = 0, g.width * g.height - 1 do
      local a = ffi.cast("uint8_t *", g.pixels)[g.isColour ~= 0 and i * 4 + 3 or i]
      if a > 128 then n = n + 1 end
    end
    all = g.width * g.height
    C.free(g.pixels)
    return n, all
  end
  local small, all = ink("H", 20)
  local large = ink("H", 40)
  print("ink", small > 20 and small < all, large > small * 2, g.advance > 10 and g.advance < 50, g.top < -20 and g.top > -45)
  print("a space", (ink(" ", 20)), g.width, g.advance > 0)
  print("end")
end
-- Many files without waiting for one, and then backwards: the start and the end of each, and all of some.
function modes.many()
  local path = ffi.new("char[256]")
  local length
  repeat
    poll()
    for name in web.events() do
      if name == "pointerdown" then C.web_pick(1, "") end
    end
    length = C.web_picked(path, 256)
  until length > 0
  local dir = ffi.string(path, length)
  local function read(name, at)
    local fp = assert(io.open(name, "rb"))
    local size = fp:seek("end")
    fp:seek("set", 0)
    local data = fp:read(100) or ""
    fp:seek("set", size - 100)
    data = data .. (fp:read(100) or "")
    if at % 50 == 7 then
      fp:seek("set", 0)
      data = data .. fp:read("*a")
    end
    fp:close()
    return data
  end
  for _, step in ipairs({ 1, -1 }) do
    local sum, got, left = 0, {}, 200
    while left > 0 do
      local asked = 0
      for at = step == 1 and 0 or 199, step == 1 and 199 or 0, step do
        local name = ("%s/%03d.bin"):format(dir, at)
        if not got[at] and asked < 32 then
          asked = asked + 1
          if C.web_loading(name) == 0 then
            C.web_later(name, 1)
            local data = read(name, at)
            if C.web_later(name, 0) == 0 then got[at] = data left = left - 1 end
          end
        end
      end
      poll()
    end
    for at = step == 1 and 0 or 199, step == 1 and 199 or 0, step do
      local data = got[at]
      for i = 1, #data do sum = (sum * 31 + data:byte(i)) % 1000003 end
    end
    print("sum", sum)
  end
  print("nothing to wait for", C.web_later("/data/none", 1), C.web_loading("/data/none"))
  print("end")
end
-- A folder of the last visit.
function modes.folder()
  local seen
  repeat
    poll()
    local state = C.web_folder("/files/kept")
    if state ~= seen then print("folder", state) seen = state end
  until state == 1
  print(io.open("/files/kept/a/b.txt"):read("*a"))
end

function modes.fetch()
  ffi.cdef("void *memcpy(void *, const void *, size_t);")
  local r = ffi.new("WebResponse")
  local function get(...)
    local id = C.web_fetch(...)
    while C.web_fetched(id, r) == 0 do poll() end
    print(r.status, r.body ~= nil and #ffi.string(r.body, r.size), r.headers ~= nil and ffi.string(r.headers):match("content%-type: [^\n]*"))
    local body = r.body ~= nil and ffi.string(r.body, r.size)
    C.web_fetch_end(id)
    return body
  end
  print(get("GET", "app.bundle", "", nil, 0, 0):sub(1, 5))
  print(get("POST", "echo", "X-Some: thing\nbroken\n: no", "a\0b", 3, 0))
  get("GET", "nothing", "", nil, 0, 0)
  get("GET", "http://127.0.0.1:1/", "", nil, 0, 0)
  get("GET", "slow", "", nil, 0, 200)
  C.web_fetch_end(C.web_fetch("GET", "slow", "", nil, 0, 0))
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

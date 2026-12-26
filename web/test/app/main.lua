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

-- Another instance of the app: what it is sent comes back, also while the page is busy.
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
send(("%s %d %s %s"):format(package.path, C.web_isworker(), tostring(pcall(require, "lib")),
  tostring(web.window.document == nil and web.define("Math.max", { "int", "int" }, "int")(2, 7) == 7 and web.window.Promise:resolve(true):await())))
local name = receive()
send(assert(io.open(name)):read("*a"))
send(receive():reverse())
web.define("(s) => host.page('(signal, s) => { document.title = s; }', [s])", { "string" }, "void")("from a worker")
send("title")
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
  receive()
  print("the title is", web.window.document.title)
  C.web_send(id, "fail", 4)
  print(receive())
  C.web_worker_end(id)
  print("end")
end
-- Any JavaScript, looked up when it is used and declared before.
function modes.js()
  local window = web.window
  local eval = window.Function("s", "return (0, eval)(s)")
  print("values", eval("1.5"), eval("'tëxt 日本 \\0 😀'") == "tëxt 日本 \0 😀", eval("true"), eval("null"), eval("undefined"), eval("2n ** 40n"))
  print("long", #eval("'x'.repeat(100000)"), eval("(s) => s.length")(("ä"):rep(5000)))
  local object = eval("({ n: 1, list: [10, 20, 30], add(x) { return this.n + x; }, ['']: 'none' })")
  print("objects", object.n, object.list[0], #object.list, object[""], object.missing, object.list == object.list, object == window)
  object.n, object["key"] = 5, "set"
  print("methods", object:add(1), object.add(2), (object.add(object.n)), object.key)
  print("tables", window.JSON.stringify({ a = { 1, 2, { b = true } } }), window.JSON.stringify({}), window.JSON.stringify({ "x" }))
  print("new", web.new(window.Date, 0):toISOString(), tostring(web.new(window.URL, "https://a.b/c?d").pathname))
  local seen = {}
  object.list:forEach(function(x, i) seen[#seen + 1] = x + i end)
  print("callbacks", table.concat(seen, " "), object.list:map(function(x) return x * 2 end)[2], eval("(f) => f('a', null, [1])[0]")(function(a, b, c) assert(a == "a" and b == nil) return c end))
  local same = eval("(a, b) => a === b")
  local f = function() end
  local bad = web.define("(x) => { throw Error('declared'); }", { "int" }, "int")
  print("one function", same(f, f), same(f, function() end))
  print("errors", select(2, pcall(function() return object.missing.x end)), select(2, pcall(eval, "null.x")))
  local function here() local x = 1; object.nothing() end
  print("where", (select(2, pcall(here))), (select(2, pcall(function() object.list.length = -1 end))), (select(2, pcall(function() local x = bad(1) end))))
  print("thrown", pcall(eval("(f) => f()"), function() error("in Lua", 0) end))
  print("caught", eval("(f) => { try { f(); } catch (e) { return e.message.split('\\n')[0]; } }")(function() error("in Lua", 0) end))
  print("nested", eval("(f, n) => f(f, n)")(function(f, n) return n == 0 and "end" or eval("(f, n) => f(f, n)")(f, n - 1) end, 20))
  print("no such thing", (select(2, pcall(function() object.x = coroutine.create(print) end)):gsub("^.-: ", "")))

  print("define", web.define("(a, b) => a + b", { "int", "int" }, "int")(2, 3), web.define("Math.max", { "double", "double" }, "double")(1.5, 0.5),
    web.define("(a, b) => a + b.length", { "string", "string" }, "string")("日本", "abc"), web.define("(s) => s", { "string" }, "string")(nil),
    web.define("(x) => !x", { "bool" }, "bool")(false), web.define("(x) => x * 2n", { "int64" }, "int64")(2LL ^ 40), web.define("() => 3e9", {}, "uint")(),
    web.define("(x) => x / 2", { "float" }, "float")(5), web.define("() => {}", {}, "void")())
  local join, length = web.define(".concat", { "object" }, "object"), web.define("(a) => a.length", { "object" }, "int")
  print("define: objects", length(join(object.list, object.list)), length({ 1, 2 }), web.define("(o) => o", { "object" }, "object")(nil))
  local fill = web.define("(p, n) => { memory.u8.fill(7, p, p + n); return memory.string(p, 0) + memory.i32[p >> 2]; }", { "pointer", "int" }, "string")
  print("define: memory", fill(ffi.new("int[4]"), 16))
  print("define: callback", web.define("(f, x) => f(x) + 1", { "function", "double" }, "double")(function(x) return x * 10 end, 2))
  local broken = web.define("(x) => x.y.z", { "object" }, "int")
  print("define: errors", (select(2, pcall(broken, object)):gsub("^.-: ", "", 1)), (select(2, pcall(web.define, "nothing.here", {}, "int")):gsub("^.-: ", "", 1)), (select(2, pcall(web.define, "(", {}, "int")):match("SyntaxError")))
  print("after an error", web.define("() => 1", {}, "int")())

  print("await", eval("new Promise((r) => setTimeout(() => r('later'), 20))"):await(), pcall(function() return eval("Promise.reject(Error('no'))"):await() end))
  local count = 0
  local id = window.setInterval(function() count = count + 1 end, 1)
  repeat web.poll() until count > 3
  window.clearInterval(id)
  -- Objects are given back.
  local most = 0
  for i = 1, 200000 do most = math.max(most, object.list.ref) end
  print("given back", most < 100000)
  print("end")
end
-- How long calls take, in nanoseconds: predefined functions against the same ones declared in Lua.
function modes.jsbench()
  local function time(name, f)
    local n, best = 1000, math.huge
    repeat
      local t = web.now() f(n) t = web.now() - t
      if t < 20 then n = n * 4 end
    until t >= 20
    for _ = 1, 7 do local t = web.now() f(n) best = math.min(best, web.now() - t) end
    print(("%-42s %8.0f"):format(name, best / n * 1e6))
    poll()
  end
  local now, delay = web.define("performance.now", {}, "double"), web.define("(id) => { const s = (globalThis.streams ??= new Map()).get(id); return s ? 1 : 0; }", { "int" }, "int")
  time("empty loop", function(n) for i = 1, n do end end)
  time("a C function, no JavaScript", function(n) for i = 1, n do C.web_width() end end)
  time("define:     number(int)", function(n) for i = 1, n do delay(0) end end)
  time("predefined: performance.now", function(n) for i = 1, n do C.web_now() end end)
  time("define:     performance.now", function(n) for i = 1, n do now() end end)
  local title = web.define("(s) => { document.title = s; }", { "string" }, "void")
  time("define:     document.title = string", function(n) for i = 1, n do title("a title of a page") end end)
  local upper = web.define(".toUpperCase", {}, "string")
  local object = web.window.Object("text")
  time("define:     string method(object)", function(n) for i = 1, n do upper(object) end end)
  local performance = web.window.performance
  time("dynamic:    performance:now()", function(n) for i = 1, n do performance:now() end end)
  local clock = performance.now
  time("dynamic:    now()", function(n) for i = 1, n do clock() end end)
  time("dynamic:    window.innerWidth", function(n) for i = 1, n do local _ = web.window.innerWidth end end)
  print("end")
end
-- Many files without waiting for one, and then backwards: the start and the end of each, and all of some.
function modes.many()
  local dir = "/files/many"
  local picked = web.define([[() => {
    const input = document.createElement("input"), state = { done: false };
    input.type = "file"; input.multiple = true; input.hidden = true;
    input.onchange = () => { host.mount("/files/many", [...input.files].map((file) => [file.name, file])); state.done = true; };
    document.body.append(input);
    addEventListener("click", () => input.click());
    return state;
  }]], {}, "object")()
  print("ready")
  repeat poll() until picked.done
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
-- A hidden page has frames for as long as someone wants them.
function modes.awake()
  local awake = web.define("(() => { const s = { on: false }; host.awake(() => s.on); return s; })", {}, "object")()
  local hide = web.window.Function([[
    Object.defineProperty(document, "hidden", { get: () => true });
    window.requestAnimationFrame = () => 0;
    document.dispatchEvent(new Event("visibilitychange"));]])
  local frames = 0
  awake.on = true
  local after = web.define("(f, ms) => { setTimeout(() => f(), ms); }", { "function", "int" }, "void")
  hide()
  for i = 1, 5 do poll() frames = frames + 1 end
  after(function() awake.on = false after(function() print("frames", frames < 60) print("end") end, 1000) end, 200)
  while true do poll() frames = frames + 1 end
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

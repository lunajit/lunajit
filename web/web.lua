-- Host functions for web apps: main loop, input, time.
local ffi = require("ffi")
ffi.cdef[[@CDEF@]]
local C = ffi.C
local running, isyieldable, yield = coroutine.running, coroutine.isyieldable, coroutine.yield
local app = running()

-- What the luajit program has, too. Many programs use these without a check.
jit.opt = jit.opt or { start = function() end }
package.loaded["jit.opt"] = jit.opt
arg = arg or { [0] = "main.lua" }

local web = {}

--- Wait for the next frame. The browser only draws and reacts in between.
function web.poll()
  if isyieldable() and running() == app then
    yield()
  else  -- Inside of another coroutine or below a C function.
    local err = C.web_wait()
    if err == 1 then
      error("poll() needs a browser with JSPI inside of a coroutine or a C function", 2)
    elseif err == 2 then
      error("poll() cannot wait in a callback from the event loop", 2)
    end
  end
end

local names = { [0] = "resize", "pointerdown", "pointermove", "pointerup",
  "pointercancel", "wheel", "keydown", "keyup", "focus", "blur", "show", "hide", "pointerleave",
  "pointermotion" }

local function nextevent(e)
  if C.web_event(e) ~= 0 then return names[e.type], e end
end

--- Iterate over the new events: for name, e in web.events() do ... end
-- The next iteration reuses e, which is a WebEvent.
local event = ffi.new("WebEvent")
function web.events()
  return nextevent, event
end

--- Size of the canvas in pixels, and pixels per CSS pixel.
function web.size()
  return C.web_width(), C.web_height(), C.web_scale()
end

--- Time in milliseconds.
function web.now()
  return C.web_now()
end

-- Any JavaScript ------------------------------------------------------------------
-- An object of the page is a WebObject, with the number that library_web.js has it under. A function
-- also has the object it was read from, so that it can be called without it.
-- It is set up when a program first uses it.

local function setup()
ffi.cdef("typedef struct WebObject { int32_t ref, owner; } WebObject;")
local GET, SET, CALL, NEW, TEXT, SAME, MAKE = 0, 1, 2, 3, 4, 5, 6
local NIL, BOOLEAN, NUMBER, STRING, OBJECT, FUNCTION, INT64, LUA = 0, 1, 2, 3, 4, 5, 6, 7
local type, select, istype, tostring, tonumber = type, select, ffi.istype, tostring, tonumber
local int64, uint64 = ffi.typeof("int64_t"), ffi.typeof("uint64_t")
local newvalues = ffi.typeof("WebValue[?]")
local Object, dispatch, await

local names = setmetatable({}, { __index = function(names, name)
  local id = C.web_name(name, #name)
  names[name] = id
  return id
end })

-- Lua functions which the page has, by the number it knows them by.
local functions, ids, nextid = {}, setmetatable({}, { __mode = "k" }), 0

local toobject

-- Writes a Lua value. What it returns has to be kept until the call is over.
local function write(value, x)
  local kind = type(x)
  if kind == "number" then
    value.type, value.number = NUMBER, x
  elseif kind == "string" then
    value.type, value.ref, value.number = STRING, ffi.cast("intptr_t", ffi.cast("const char *", x)), #x
  elseif kind == "nil" then
    value.type = NIL
  elseif kind == "boolean" then
    value.type, value.ref = BOOLEAN, x and 1 or 0
  elseif kind == "cdata" and istype(Object, x) then
    value.type, value.ref = OBJECT, x.ref
  elseif kind == "function" then
    local id = ids[x]
    if not id then
      nextid = nextid + 1
      id = nextid
      ids[x] = id
    end
    functions[id] = x
    value.type, value.ref, value.number = LUA, id, dispatch
  elseif kind == "table" then
    local object = toobject(x)
    value.type, value.ref = OBJECT, object.ref
    return object
  elseif kind == "cdata" and (istype(int64, x) or istype(uint64, x)) then
    value.type, value.integer = INT64, x
  elseif kind == "cdata" and tonumber(x) then
    value.type, value.number = NUMBER, tonumber(x)
  else
    error("JavaScript has nothing like this " .. (kind == "cdata" and tostring(ffi.typeof(x)) or kind), 0)
  end
end

local function read(value)
  local kind = value.type
  if kind == NUMBER then return value.number
  elseif kind == NIL then return nil
  elseif kind == OBJECT then return Object(value.ref, 0)
  elseif kind == FUNCTION then return Object(value.ref, value.number)
  elseif kind == STRING then return ffi.string(ffi.cast("const char *", value.ref), value.number)
  elseif kind == BOOLEAN then return value.ref ~= 0
  else return value.integer end
end

-- Values of calls. A function that is called may call others, so each depth has its own.
local pool, depth = {}, 0

local function finish(failed, value, level)
  depth = depth - 1
  if failed ~= 0 then error(read(value), level) end
  return read(value)
end

-- The level is the one of the program for a function which run() is the last call of.
local function run(what, ref, owner, level, ...)
  local count = select("#", ...)
  depth = depth + 1
  local values = pool[depth]
  if not values or values.size < count then
    values = { size = count + 6, [0] = newvalues(count + 7) }
    pool[depth] = values
  end
  local array, kept = values[0], nil
  for i = 1, count do
    local ok, object = pcall(write, array[i], (select(i, ...)))
    if not ok then depth = depth - 1 error(object, level) end
    if object then kept = kept or {} kept[i] = object end
  end
  return finish(C.web_do(what, ref, owner, array + 1, count, array), array[0], level)
end

local function get(object, key)
  if type(key) == "string" then
    if key == "await" then return await end
    depth = depth + 1
    local values = pool[depth]
    if not values then values = { size = 6, [0] = newvalues(7) } pool[depth] = values end
    return finish(C.web_do(GET, object.ref, names[key], nil, 0, values[0]), values[0][0], 2)
  end
  return run(GET, object.ref, -1, 2, key)
end

ffi.metatype("WebObject", {
  __index = get,
  __newindex = function(object, key, x) run(SET, object.ref, -1, 3, key, x) end,
  __call = function(object, ...) return run(CALL, object.ref, object.owner, 2, ...) end,
  __len = function(object) return get(object, "length") end,
  __tostring = function(object) return run(TEXT, object.ref, 0, 2) end,
  __eq = function(a, b)
    return istype(Object, a) and istype(Object, b) and run(SAME, a.ref, b.ref, 2)
  end,
  __gc = function(object)
    C.web_drop(object.ref)
    C.web_drop(object.owner)
  end,
})
Object = ffi.typeof("WebObject")

function toobject(t)
  local object = run(MAKE, 0, #t > 0 and 1 or 0, 3)
  for key, x in pairs(t) do
    -- The first of a list is 0 there.
    if type(key) == "number" and #t > 0 then key = key - 1 end
    run(SET, object.ref, -1, 3, key, x)
  end
  return object
end

-- What the page calls for every Lua function. It cannot go on with an error of Lua, so that is an answer.
local function called(id, values, count)
  if id == 0 then  -- An error of a function made by define(), whose caller is above both of these.
    error(ffi.string(ffi.cast("const char *", values), count), 3)
  end
  if count < 0 then
    functions[id] = nil
    return 0
  end
  local args = {}
  for i = 1, count do args[i] = read(values[i - 1]) end
  local ok, result = xpcall(functions[id], debug.traceback, unpack(args, 1, count))
  local written, object = pcall(write, values[0], result)
  if not written then ok, result = false, object end
  if not ok then result = tostring(result) write(values[0], result) end
  -- The page reads it when this has returned. Nothing collects it until then.
  functions[0] = object or result
  return ok and 0 or 1
end
local callback = ffi.cast("int32_t (*)(int32_t, WebValue *, int32_t)", called)
dispatch = tonumber(ffi.cast("intptr_t", callback))
web.closing = newproxy(true)
getmetatable(web.closing).__gc = function() C.web_closed(dispatch) end

--- What a page has: document, navigator, and every class and function of the browser. In a worker it is
--- what that has.
web.window = run(MAKE + 1, 0, 0, 1)

--- An object of a class: web.new(web.window.AudioContext, { sampleRate = 48000 })
function web.new(class, ...)
  if not istype(Object, class) then error("bad argument #1 to 'new' (a class of the page expected)", 2) end
  return run(NEW, class.ref, 0, 2, ...)
end

-- Kinds: the C type, and how library_web.js calls it.
local kinds = {
  void = { "void", "v" }, bool = { "bool", "b" }, int = { "int32_t", "i" }, uint = { "uint32_t", "u" },
  int64 = { "int64_t", "l" }, float = { "float", "f" }, double = { "double", "d" },
  string = { "const char *, int32_t", "s" }, object = { "int32_t", "o" }, pointer = { "const void *", "u" },
}
kinds["function"] = kinds.object

local length = ffi.new("int32_t[1]")
local tolua = web.window.Function("f", "return f")
local function refof(x)
  if x == nil then return 0 end
  if type(x) == "function" or type(x) == "table" then x = tolua(x) end
  return x.ref, x
end

local makers = {}

--- A function of the page as one of C, for one which is called often. The source is what to call:
---   web.define("performance.now", {}, "double")
---   web.define(".getContext", { "string" }, "object")  -- a method, which takes the object first
---   web.define("(a, b) => a + b", { "int", "int" }, "int")
--- JavaScript also finds `memory` there: u8, i16, i32, f32 and f64 are arrays of all memory, string(p, n)
--- reads a string, put(s, p) writes one and alloc(size) is new memory for C.free(). And `host`:
---   host.isWorker
---   host.page(source, args, transfer)  runs a function on the page, also from a worker. It is made once from
---     its source, and gets a signal which is aborted when that worker ends, and the arguments.
---   host.awake(f)  frames go on in a page nobody sees while f() is true.
---   host.mount(path, files)  lets Lua read File objects, a list of [name, file], below a path.
function web.define(source, params, returns)
  local letters, ctypes = "", {}
  if source:sub(1, 1) == "." then letters, ctypes[1] = "o", "int32_t" end
  for i, name in ipairs(params) do
    local kind = kinds[name]
    if not kind or name == "void" then error("a function cannot take '" .. tostring(name) .. "'", 2) end
    letters, ctypes[#ctypes + 1] = letters .. kind[2], kind[1]
  end
  local result = kinds[returns]
  if not result then error("a function cannot return '" .. tostring(returns) .. "'", 2) end
  letters = letters .. result[2]
  local index = C.web_define(source, #source, letters, #letters, length, dispatch)
  local fn = ffi.cast((returns == "string" and "const char *" or result[1]) .. " (*)(" .. table.concat(ctypes, ", ") .. ")", index)
  if not letters:find("[os]") then return fn end

  -- Written out, so that a call has a fixed list of arguments and does only what these need.
  local make = makers[letters]
  if not make then
    local names, values, before = {}, {}, {}
    for i = 1, #letters - 1 do
      local letter, a = letters:sub(i, i), "a" .. i
      names[i], values[#values + 1] = a, a
      if letter == "s" then
        values[#values + 1] = a .. " and #" .. a .. " or 0"
      elseif letter == "o" then
        values[#values] = "r" .. i
        before[#before + 1] = ("local r%d, k%d = refof(%s)"):format(i, i, a)
      end
    end
    local answer = ({
      o = "local x = fn(%s) if x ~= 0 then return Object(x, 0) end return nil",
      s = "local x = fn(%s) if x ~= nil then return text(x, length[0]) end return nil",
    })[result[2]] or "return fn(%s)"
    make = assert(loadstring(("local fn, length, refof, Object, text = ... return function(%s) %s %s end"):format(
      table.concat(names, ", "), table.concat(before, " "), answer:format(table.concat(values, ", "))), "=web.define"))
    makers[letters] = make
  end
  return make(fn, length, refof, Object, ffi.string)
end

local settle
-- promise:await() waits for a promise, and returns what it comes to. Like poll(), it lets go of the page
-- meanwhile. Every object has it, as anything can stand for a promise.
function await(promise)
  settle = settle or web.window.Function("p", "const s = { done: 0 }; Promise.resolve(p).then((x) => { s.value = x; s.done = 1; },"
    .. " (e) => { s.value = e; s.done = 2; }); return s;")
  local settled = settle(promise)
  while settled.done == 0 do web.poll() end
  if settled.done == 2 then error(tostring(settled.value), 2) end
  return settled.value
end
end

local lazy = { window = true, new = true, define = true }
setmetatable(web, { __index = function(_, name)
  if not lazy[name] then return end
  setmetatable(web, nil)
  setup()
  return web[name]
end })

return web

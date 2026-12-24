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

return web

-- Tests of packages which use the browser. The file "mode" selects one.
local ffi = require("ffi")
local web = require("web")
local C = ffi.C
local poll = web.poll
local modes = {}
ffi.cdef("void free(void *);")

-- A second of numbers in many pieces, with a pause. The page checks what is heard.
function modes.stream()
  local output = require("treble.raw.web")
  local RATE, TOTAL = 44100, 30000
  local stream = assert(output.open(RATE, 1))
  local data, written, frame, isPaused, held = ffi.new("int16_t[?]", TOTAL), 0, 0, false, nil
  for i = 0, TOTAL - 1 do data[i] = i + 1 end
  print("open", stream:delay())
  while written < TOTAL or stream:delay() > 0 do
    local n = math.min(stream:avail(), TOTAL - written, 1000)
    if not isPaused then stream:write(data + written, n) written = written + n end
    poll()
    if frame > 0 or written - stream:delay() > 2000 then frame = frame + 1 end
    if frame == 1 then stream:setPaused(true) isPaused = true end
    if frame == 10 then held = stream:delay() end
    if frame == 20 then
      print("paused", held > 0, stream:delay() == held)
      stream:setPaused(false)
      isPaused = false
    end
  end
  for _ = 1, 10 do poll() end  -- The last of it is only an estimate.
  stream:write(data, 1000)
  local before = stream:delay()
  stream:flush()
  print("flushed", before >= 1000, stream:delay())
  stream:close()
  print("played")
  -- Another one goes on in a page nobody sees, for as long as it is written to.
  stream = assert(output.open(RATE, 2))
  for i = 1, 200 do
    stream:write(data, math.min(stream:avail(), RATE / 8))
    poll()
  end
  return
end

-- Sound of a worker, which the page never hears of.
local worker = [[
local ffi, web = require("ffi"), require("web")
local C = ffi.C
local function send(s) C.web_send(0, s, #s) end
local stream, data = assert(require("treble.raw.web").open(44100, 1)), ffi.new("int16_t[22050]")
for i = 0, 22049 do data[i] = 9000 end
stream:write(data, 22050)
send("delay\t" .. tostring(stream:delay() > 20000 and stream:avail() < 2000))
local before
repeat
  C.web_sleep(20) web.poll()
  if not before and stream:delay() < 22050 then before = web.now() end
until stream:delay() == 0
send("played\t" .. tostring(web.now() - before > 300 and web.now() - before < 3000))
]]
function modes.worker()
  local size, id = ffi.new("int[1]"), C.web_worker(worker, #worker)
  repeat
    local data = C.web_receive(id, size)
    if data ~= nil then print(ffi.string(data, size[0])) end
    poll()
  until size[0] == -2
end

-- What the browser draws.
function modes.glyphs()
  local face = require("wonderland.font.browser").face(400)
  local function ink(text, size)
    local ink = face:ink(text:byte(), size / 0.7)
    local n = 0
    for i = 0, ink.width * ink.height - 1 do
      if ink.pixels[ink.colour and i * 4 + 3 or i] > 128 then n = n + 1 end
    end
    face:freeInk(ink)
    return n, ink
  end
  local small, one = ink("H", 20)
  local large, two = ink("H", 40)
  local advance = face:advance(72, 40 / 0.7)
  print("ink", small > 20 and small < one.width * one.height, large > small * 2, advance > 10 and advance < 50, two.top < -20 and two.top > -45)
  local n, space = ink(" ", 20)
  print("a space", n, space.width, face:advance(32, 20) > 0)
end

-- Files which the user picks: a click picks a folder, one far to the right a file. That one waits.
function modes.pick()
  local files = require("winit-web.files")
  local isOpen = false
  print("ready")
  while true do
    poll()
    local paths
    for name, e in web.events() do
      if name == "pointerdown" and e.x < 400 then
        files.pick({ directory = true })
        isOpen = true
      elseif name == "pointerdown" then
        paths = files.FileDialog.open(nil, { filters = { { name = "Text", extensions = { "txt" } } } })
        break
      end
    end
    if isOpen then
      paths = files.picked()
      isOpen = paths == nil
    end
    if paths then
      local dir = paths[1]
      print("picked", dir, files.folder(dir))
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
        print((io.open(dir, "rb"):read("*a")))
      end
    end
  end
end

-- A click saves a file, one far to the right opens a tab.
function modes.save()
  local files = require("winit-web.files")
  print("ready")
  while true do
    poll()
    for name, e in web.events() do
      if name == "pointerdown" and e.x < 400 then files.save("a name.bin", "a\0b") end
      if name == "pointerdown" and e.x > 400 then files.open("/nothing?a=1") return end
    end
  end
end

-- A folder of the last visit.
function modes.folder()
  local files = require("winit-web.files")
  local seen
  repeat
    poll()
    local state = files.folder("/files/kept")
    if state ~= seen then print("folder", state) seen = state end
  until state == "here"
  print((io.open("/files/kept/a/b.txt"):read("*a")))
end

function modes.fetch()
  local curl = require("curl-sys.web")
  local r = assert(curl.get("app.bundle"))
  print(r.status, r.contentType, #r.body > 1000, r.effectiveUrl:find("app.bundle", 1, true) ~= nil, r.totalTime > 0)
  r = assert(curl.post("echo", "a\0b", { headers = { ["X-Some"] = "thing", ["bad name"] = "x", ["User-Agent"] = "none" } }))
  print(r.status, r.contentType, r.body)
  r = assert(curl.request({ url = "nothing" }))
  print(r.status, #r.body)
  local none, err = curl.get("http://127.0.0.1:1/")
  print("no network", none == nil and #err > 0)
  print("slow", select(2, curl.get("slow", { timeout = 0.2 })))
  local ok = curl.download("app.bundle", "/data/bundle")
  local file = io.open("/data/bundle", "rb")
  print("download", ok, #file:read("*a") == #curl.get("app.bundle").body)
  file:close()
  local batch = curl.batch()
  batch:add("nothing", { path = "/data/x" })
  batch:runAll()
  print("status of a download", batch.order[1].httpStatus)
  print("aborted", select(2, curl.get("slow", { progress = function() return true end })))
  local done = 0
  batch = curl.batch({ progress = function(n) done = n end })
  batch:add("app.bundle") batch:add("echo", { body = "x" })
  local results = batch:runAll()
  batch:close()
  print("batch", done, results[1].ok, results[2].body == "78undefined")
end

local file = assert(io.open("mode"))
local mode = file:read("*a")
file:close()
modes[mode]()
print("end")

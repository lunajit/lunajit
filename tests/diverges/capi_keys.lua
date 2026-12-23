-- Table keys by value through the Lua/C API.
local ffi = require("ffi")
package.cpath = os.getenv("DIVERGES_MODDIR") .. "/?.so"
local capi = require("capi")

local failed = false
local function check(name, got, want)
  if got ~= want then
    failed = true
    print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want))
  else
    print("ok " .. name)
  end
end

local big = 9007199254740993LL
local p = function() return ffi.cast("char *", 24) end
for _, set in ipairs{ "settable", "rawset" } do
  for _, get in ipairs{ "gettable", "rawget" } do
    local t, name = {}, set .. "/" .. get .. " "
    capi[set](t, 5LL, "five")
    capi[set](t, big, "big")
    capi[set](t, p(), "pointer")
    check(name .. "number", capi[get](t, 5ULL), "five")
    check(name .. "plain number", t[5], "five")
    check(name .. "integer", capi[get](t, big + 0ULL), "big")
    check(name .. "pointer", capi[get](t, p()), "pointer")
    check(name .. "missing", capi[get](t, 6LL), nil)
    check(name .. "rawgeti", capi.rawgeti(t, 5), "five")
    local n, k = 0, nil
    repeat
      k = capi.next(t, k)
      if k ~= nil then n = n + 1 end
      if type(k) == "number" then k = k + 0LL end
    until k == nil
    check(name .. "next", n, 3)
  end
end

local got
local t = setmetatable({}, { __index = function(_, k) got = k return "mm" end, __newindex = function(_, k, v) got = v .. type(k) end })
check("__index", capi.gettable(t, 7LL), "mm")
check("key for __index", got, 7)
capi.settable(t, 7ULL, "v")
check("key for __newindex", got, "vnumber")
local ok, err = pcall(capi.next, {}, 7LL)
check("invalid key", not ok and err:find("invalid key to 'next'", 1, true) ~= nil, true)

if failed then os.exit(1) end

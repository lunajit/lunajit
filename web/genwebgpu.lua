-- Make the webgpu module from the preprocessed and the original webgpu.h.
-- Usage: luajit genwebgpu.lua <preprocessed> <webgpu.h> <out.lua> [app.lua ...]
-- With app files only the declarations which they need are kept.
local function slurp(name) local f = assert(io.open(name, "rb")); local s = f:read("*a"); f:close(); return s end
local src, header, out = slurp(arg[1]), slurp(arg[2]), arg[3]

-- Changes for LuaJIT ----------------------------------------------------------

src = src:gsub("\n#[^\n]*", ""):gsub("%s+", " ")
-- 64 bit constants cannot be declared. They become Lua numbers.
local flags = {}
src = src:gsub("static const (%w+) ([%w_]+) = (0x%x+);", function(t, name, v)
  flags[name] = true
  flags[#flags+1] = { name = name, type = t, value = tonumber(v) }
  return ""
end)
-- Callbacks cannot have struct arguments. On wasm32 it's a pointer anyway.
src = src:gsub("typedef %w+ %(%*WGPU%w+%)%b()", function(s)
  return (s:gsub("WGPUStringView (%w+)", "WGPUStringView const * %1"))
end)

src = src:gsub(" +", " ")

-- Split into declarations -------------------------------------------------------

local decls, byname = {}, {}
local function add(name, d) byname[name] = byname[name] or {}; table.insert(byname[name], d) end
do
  local p = 1
  while true do
    local b, e = p, nil
    while true do  -- Find the ; outside of braces.
      local q = src:find("[;{]", b)
      if not q then break end
      if src:sub(q, q) == ";" then e = q; break end
      b = select(2, src:find("%b{}", q)) + 1
    end
    if not e then break end
    local s = src:sub(p, e):gsub("^ ", "")
    if s:find("WGPU") or s:find("wgpu") then
      local d = { s = s }
      decls[#decls+1] = d
      if s:find("^struct [%w_]+;") then add(s:match("^struct ([%w_]+)"), d)
      elseif s:find("^typedef enum") then
	for name in s:match("%b{}"):gmatch("([%w_]+) =") do add(name, d) end
	add(s:match("(%w+) ?;$"), d)
      elseif s:find("^typedef") and s:find("%(%*") then add(s:match("%(%*(%w+)%)"), d)
      elseif s:find("^typedef") then
	add(s:match("(%w+) ?;$"), d)
      else add(assert(s:match("(%w+) ?%("), s), d) end
    end
    p = e + 1
  end
end

-- Defaults which are not zero, from the *_INIT macros -----------------------------

local consts = {}
for name, v in header:gmatch("#define (WGPU_[%w_]+) %(([%w_%(%)]+)%)") do
  consts[name] = ({ UINT32_MAX = "0xffffffff", SIZE_MAX = "0xffffffff", NAN = "0/0",
    UINT64_MAX = "0xffffffffffffffffULL" })[v] or v:match("UINT32_C%((%d+)%)")
end
local inits, initname = {}, {}
for macro, t, body in header:gmatch("#define (WGPU_[%w_]+_INIT) _wgpu_MAKE_INIT_STRUCT%((%w+), (%b{})%)") do
  local list = {}
  -- The only nested initializer is the one for the chain. It has the type.
  local stype = body:match("%.sType=%*/(WGPUSType_%w+)")
  if stype then list[1] = { "chain.sType", stype } end
  local depth0 = body:sub(2, -2):gsub("_wgpu_MAKE_INIT_STRUCT(%b())", "0")
  for field, v in depth0:gmatch("/%*%.(%w+)=%*/([^\n]-) _wgpu_COMMA") do list[#list+1] = { field, v } end
  inits[t] = list
  initname[macro] = t
end
local function value(v)
  if v == "NULL" or v:find("ZERO_INIT") or v:find("^0[%.xf0]*$") then return end
  if v == "WGPU_FALSE" then return end
  if consts[v] then return consts[v] end
  if v:find("^%-?[%d%.]+f?$") then return (v:gsub("f$", "")) end
  if v:find("^0x%x+$") then return v end
  if v:find("^WGPU%w+_%w+$") then return (flags[v] and "M." or "C.") .. v, v end
end

-- Select ---------------------------------------------------------------------------

local used = {}
local function use(name)
  if used[name] then return end
  used[name] = true
  for _, d in ipairs(byname[name] or {}) do
    if not d.used then
      d.used = true
      for id in d.s:gmatch("[%a_][%w_]*") do if id ~= name then use(id) end end
    end
  end
  for _, f in ipairs(inits[name] or {}) do
    if initname[f[2]] then use(initname[f[2]]) end
    local _, enum = value(f[2])
    if enum then use(enum) end
  end
end
if arg[4] then
  for i = 4, #arg do for id in slurp(arg[i]):gmatch("[Ww][Gg][Pp][Uu][%w_]+") do use(id) end end
else
  for name in pairs(byname) do use(name) end
end

-- Output ---------------------------------------------------------------------------

local o = {}
local function put(...) o[#o+1] = string.format(...) end
put("-- Generated from webgpu.h by genwebgpu.lua.")
put('local ffi = require("ffi")\nffi.cdef[[')
for _, d in ipairs(decls) do if d.used then o[#o+1] = d.s end end
put("]]\nlocal C = ffi.C\nlocal M = {")
for _, f in ipairs(flags) do if not arg[4] or used[f.name] then put("  %s = %d,", f.name, f.value) end end
local names = {}
for name in pairs(consts) do names[#names+1] = name end
table.sort(names)
for _, name in ipairs(names) do put("  %s = %s,", name, consts[name]) end
put("}\n\n-- Defaults which are not zero.\nlocal defaults = {")
names = {}
for name in pairs(inits) do if used[name] and byname[name] then names[#names+1] = name end end
table.sort(names)
local function assigns(t, prefix, r)
  for _, f in ipairs(inits[t] or {}) do
    local v = value(f[2])
    if v then r[#r+1] = prefix .. f[1] .. " = " .. v
    elseif initname[f[2]] then assigns(initname[f[2]], prefix .. f[1] .. ".", r) end
  end
  return r
end
for _, name in ipairs(names) do
  local r = assigns(name, "o.", {})
  if #r > 0 then put("  %s = function(o) %s end,", name, table.concat(r, "; ")) end
end
put([[
}

--- Create a struct with the defaults of the C header and set some fields.
-- Strings are accepted for a WGPUStringView. The caller must keep everything
-- alive which is only referenced by a pointer.
function M.new(name, fields)
  local o = ffi.new(name)
  local f = defaults[name]
  if f then f(o) end
  if fields then
    for k, v in pairs(fields) do
      if type(v) == "string" then v = M.str(v) end
      o[k] = v
    end
  end
  return o
end

--- Make a WGPUStringView. The caller must keep the Lua string alive.
function M.str(s)
  return ffi.new("WGPUStringView", s, #s)
end

return M]])
local fp = assert(io.open(out, "wb"))
fp:write(table.concat(o, "\n"), "\n")
fp:close()

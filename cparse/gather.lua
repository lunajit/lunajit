-- Collect C declarations for corpus.lua:
--   luajit gather.lua lua < list of Lua files > out.lua
--   luajit gather.lua c   < list of preprocessed C files > out.lua
-- Lua files: string literals passed to ffi.cdef and to functions that take a C
-- type. C files: the whole file, then each top level declaration by itself.
local TYPEARG = {}
for name in ("typeof new cast metatype sizeof alignof offsetof istype"):gmatch("%S+") do TYPEARG[name] = true end

local function lua_file(text, emit)
  local pos, prev, prev2 = 1, nil, nil
  while pos <= #text do
    local c = text:sub(pos, pos)
    local lit, e
    if text:find("^%s", pos) then
      pos = text:find("%S", pos) or #text + 1
    elseif text:find("^%-%-%[=*%[", pos) then
      local eq = text:match("^%-%-%[(=*)%[", pos)
      local _, x = text:find("]" .. eq .. "]", pos, true)
      pos = (x or #text) + 1
    elseif text:find("^%-%-", pos) then
      pos = text:find("\n", pos, true) or #text + 1
    else
      if text:find("^%[=*%[", pos) then
        local eq = text:match("^%[(=*)%[", pos)
        _, e = text:find("]" .. eq .. "]", pos, true)
        e = e or #text
      elseif c == '"' or c == "'" then
        e = pos + 1
        while e <= #text and text:sub(e, e) ~= c do
          e = e + (text:sub(e, e) == "\\" and 2 or 1)
        end
      end
      if e then
        local fn = loadstring("return " .. text:sub(pos, e))
        if fn then
          if prev == "cdef" or prev == "(" and prev2 == "cdef" then emit(true, fn())
          elseif TYPEARG[prev] or prev == "(" and TYPEARG[prev2] then emit(false, fn()) end
        end
        prev2, prev = prev, "<string>"
        pos = e + 1
      else
        local w = text:match("^[%w_]+", pos) or c
        prev2, prev = prev, w
        pos = pos + #w
      end
    end
  end
end

local function c_file(text, emit)
  emit(true, text)
  local from, level = 1, 0
  local plain = text:gsub("#[^\n]*", "")
  for p, c in plain:gmatch("()([{};])") do
    if c == "{" then level = level + 1
    elseif c == "}" then level = level - 1 end
    -- A function body ends without ";", but the next declaration takes it along.
    if level == 0 and c == ";" then
      emit(true, plain:sub(from, p))
      from = p + 1
    end
  end
end

local scan = arg[1] == "c" and c_file or lua_file
io.write("return {\n")
for name in io.lines() do
  local f = io.open(name, "rb")
  local text = f and f:read("*a") or ""
  if f then f:close() end
  local n = 0
  scan(text, function(multi, s)
    if n == 0 then io.write(("{ name = %q,\n"):format(name)) end
    n = n + 1
    io.write(("  { %s, %q },\n"):format(tostring(multi), (s:gsub("\r", "\r"))))
  end)
  if n > 0 then io.write("},\n") end
end
io.write("}\n")

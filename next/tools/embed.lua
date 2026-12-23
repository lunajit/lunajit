-- Embed Lua code as compressed bytecode in a C header. Used by the build.lua files.
local dir = arg[0]:match("^(.*)/[^/]*$") or "."
local pack = dofile(dir .. "/../image/pack.lua")
local embed = {}

function embed.read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

-- Compile text and write it to path as the array name. from: where it is from.
function embed.write(path, name, from, text)
  local dump = string.dump(assert(loadstring(text, "=" .. name)), "sd")
  local bc = pack(dump)
  local t = {
    "/* This is a generated file. DO NOT EDIT! See build.lua in " .. from .. ". */\n",
    "#define " .. name .. "_size\t" .. #dump .. "  /* Unpacked. */\n",
    "static const uint8_t " .. name .. "[" .. #bc .. "] = {",
  }
  for i = 1, #bc, 24 do
    t[#t + 1] = table.concat({ bc:byte(i, i + 23) }, ",") .. ","
  end
  t[#t + 1] = "0};\n"
  local n = #t
  t[n - 1] = t[n - 1]:sub(1, -2)
  t[n] = "};\n"
  local f = assert(io.open(path, "wb"))
  f:write(table.concat(t, "\n"))
  f:close()
end

return embed

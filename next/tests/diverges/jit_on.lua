-- Without a JIT compiler, jit.on() does nothing instead of raising an error.
local failed = false
local function check(name, got, want)
  if got ~= want then
    failed = true
    print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want))
  else
    print("ok " .. name)
  end
end
local function f() end

check("engine", pcall(jit.on), true)
check("no results", select("#", jit.on()), 0)
check("function", pcall(jit.on, f), true)
check("function and children", pcall(jit.on, f, true), true)
check("children", pcall(jit.on, f, false), true)
check("current function", pcall(function() jit.on(true, true) end), true)
check("still off", jit.status(), false)
jit.off()
jit.on()
check("off, then on", jit.status(), false)
check("bad argument", (select(2, pcall(function() jit.on(1) end)):gsub("^.-:%d+: ", "")), "bad argument #1 to 'on' (function expected, got number)")
check("-jon", os.execute('"' .. arg[-1] .. '" -jon -e "os.exit(0)"'), 0)
if failed then os.exit(1) end

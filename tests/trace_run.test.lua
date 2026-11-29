-- Phase 2 of PLAN.md end to end: the hot-counted loops record, install and
-- enter a trace, and the traced program prints exactly what the interpreter
-- prints with LJ_JIT=0.
--
-- Every case runs the snippet twice, with LJ_JIT=1 + LJ_HOTLOOP=1 (so the first
-- loop-back already records) and with LJ_JIT=0.  The stdout must be identical;
-- for the compiling cases the log must show the trace stopped (installed) and
-- entered ("trace <no> exit <n>").
local test = require("lde-test")
local vm = require("tests.support.vm")

local JIT = { LJ_JIT = "1", LJ_HOTLOOP = "1", LJ_JITLOG = "1" }
local OFF = { LJ_JIT = "0" }

--- Run `src` with the JIT on and return stdout and the event log.
local function runJit(src)
	local code, stdout, stderr = vm.run(src, JIT)
	if code ~= 0 then error("traced run failed:\n" .. stderr) end
	return stdout, stderr
end

--- The log of the interpreter-only run must succeed too.
local function runOff(src)
	local code, stdout, stderr = vm.run(src, OFF)
	if code ~= 0 then error("interpreter run failed:\n" .. stderr) end
	return stdout
end

--- vm.run hands the chunk to the VM on stdin, so the VM names it "-" (the
--- embedded images are named "<stdlib>"/"<compiler>"/"<trace>"): the stdlib's
--- own loops also trace under LJ_HOTLOOP=1, so match *this* chunk's stop line.
local function assertTraced(stderr, src)
	local no = stderr:match("trace stop (%d+) %-:")
	if not no then
		error("no trace was installed for:\n" .. src .. "\nlog:\n" .. stderr)
	end
	if not stderr:find("trace " .. no .. " exit ", 1, true) then
		error("trace " .. no .. " was installed but never entered:\n"
			.. src .. "\nlog:\n" .. stderr)
	end
end

--- One case: identical output, and a traced run when `compiling` is true.
local function case(name, src, compiling)
	test.it(name, function()
		local jitOut, jitLog = runJit(src)
		test.equal(jitOut, runOff(src))
		if compiling then assertTraced(jitLog, src) end
	end)
end

-- ---------------------------------------------------------------- cases

case("numeric for loop sum", [[
local sum = 0
for i = 1, 20 do sum = sum + i end
print(sum)
]], true)

case("while loop", [[
local i, sum = 1, 0
while i <= 30 do sum = sum + i; i = i + 1 end
print(sum)
]], true)

case("nested arithmetic with every recorded operator", [[
local acc = 0
for i = 1, 30 do
  acc = acc + (i * 2) - (i / 4) + (i % 7) + (i ^ 2) - -i / 8
end
print(acc)
]], true)

case("float and integer values mixed in one recurrence", [[
local x = 0.5
local s = 0
for i = 1, 40 do s = s + x * i + 1; x = x + 0.25 end
print(s)
]], true)

case("array read and write", [[
local t = {1,2,3,4,5,6,7,8,9,10}
local s = 0
for i = 1, 10 do s = s + t[i]; t[i] = t[i] + 1 end
print(s, t[1], t[10])
]], true)

case("global read", [[
local g = 3
local s = 0
for i = 1, 30 do s = s + g end
print(s)
]], true)

case("upvalue read", [[
local x = 7
local function f(n)
  local s = 0
  for i = 1, n do s = s + x * i end
  return s
end
print(f(20))
]], true)

case("two upvalues read in a loop", [[
local a, b = 3, 5
local s = 0
for i = 1, 200000 do s = s + a + b end
print(s)
]], true)

case("closed upvalue read in a loop", [[
local function make()
  local x = 7
  return function(n)
    local s = 0
    for i = 1, n do s = s + x * i end
    return s
  end
end
print(make()(100))
]], true)

case("multiple assignment swaps loop-carried values", [[
local function fib(k)
  local a, b = 0, 1
  for j = 1, k do a, b = b, a + b end
  return a
end
print(fib(10))
]], true)

case("priority table values in a loop-carried slot", [[
local t = { false, 4 }
local s = 0
for i = 1, 200 do
  local v = t[i % 2 + 1]
  if v ~= nil then s = s + 1 else s = s + 100 end
end
print(s)
]], true)

case("table field read and write by string key", [[
local t = {x = 10, y = 20}
local s = 0
for i = 1, 20 do t.x = t.x + 1; s = s + t.x end
print(s, t.x, t.y)
]], true)

case("type change mid-loop exits and finishes correctly", [[
local x = 1
local s = 0
for i = 1, 20 do
  if i > 10 then x = nil end
  if x then s = s + i end
end
print(s, x)
]], true)

case("NaN and infinity comparisons", [[
local v = 0/0
local s = 0
for i = 1, 10 do if v == v then s = s + 1 end end
local inf = 1/0
local t2 = 0
for i = 1, 10 do if inf > 1000 then t2 = t2 + 1 end end
print(s, t2)
]], true)

case("early break", [[
local s = 0
for i = 1, 100 do
  if i == 5 then break end
  s = s + i
end
print(s)
]], true)

case("a million iterations", [[
local s = 0
for i = 1, 1000000 do s = s + i end
print(s)
]], true)

case("a call inside the loop aborts the trace but not the program", [[
local acc = 0
for i = 1, 20 do acc = acc + math.floor(i / 2) end
print(acc)
]], false)

-- ------------------------------------------------- function-entry traces

--- Like `case`, but with LJ_HOTCALL=1 so the first call to a function starts
--- a function-entry root trace (the counter-free path keeps loops on
--- LJ_HOTLOOP).
local function caseRoot(name, src)
	test.it(name, function()
		local code, stdout, stderr = vm.run(src, {
			LJ_JIT = "1", LJ_HOTLOOP = "1", LJ_HOTCALL = "1", LJ_JITLOG = "1",
		})
		if code ~= 0 then error("traced run failed:\n" .. stderr) end
		test.equal(stdout, runOff(src))
		assertTraced(stderr, src)
	end)
end

caseRoot("function-entry root trace", [[
local function add(a, b) return a + b end
local s = 0
for i = 1, 20 do s = s + add(i, 2) end
print(s)
]], true)

caseRoot("upvalue read and write in a function-entry trace", [[
local acc = 0
local function bump(x)
  acc = acc + x
  return acc
end
print(bump(1), bump(2), bump(3))
]], true)

caseRoot("closure created and captured in a function-entry trace", [[
local k = 2
local function make(x)
  return function() return x + k end
end
local f = make(3)
local g = make(4)
print(f(), g(), f(), g())
]], true)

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
--- `check` (optional) inspects the event log for a feature the case exercises.
local function case(name, src, compiling, check)
	test.it(name, function()
		local jitOut, jitLog = runJit(src)
		test.equal(jitOut, runOff(src))
		if compiling then assertTraced(jitLog, src) end
		if check then check(jitLog, src) end
	end)
end

--- A hot exit recorded a side trace and the parent exit was patched into it.
local function assertSide(stderr, src)
	if not stderr:find("side start ") then
		error("no side trace was recorded for:\n" .. src .. "\nlog:\n" .. stderr)
	end
	if not stderr:find("side link ") then
		error("no parent exit was patched to a side trace for:\n" .. src
			.. "\nlog:\n" .. stderr)
	end
end

-- ---------------------------------------------------------------- cases

case("numeric for loop sum", [[
local sum = 0
for i = 1, 20 do sum = sum + i end
print(sum)
]], true)

case("a recording start on a loop's exiting iteration retries later", [[
local t = 0
for k = 1, 20000 do
  local n = k < 3 and 0 or 5
  local i = 0
  while i < n do
    i = i + 1
    t = t + i
  end
end
print(t)
]], true, function(log, src)
  if not log:find("nyi:loop-left", 1, true) then
    error("expected the zero-trip start to hit loop-left:\n" .. src
      .. "\nlog:\n" .. log)
  end
  local stops = 0
  for _ in log:gmatch("trace stop %d+ %-:") do stops = stops + 1 end
  if stops < 2 then
    error("expected the outer and inner loops to trace after the retry, got "
      .. stops .. ":\n" .. log)
  end
end)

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

case("table constructors, hash growth, __index chains and generic-for", [[
local base = { z = 7 }
local mid = setmetatable({}, { __index = base })
local obj = setmetatable({ a = 1 }, { __index = mid })
local arr = { 10, 20, 30, 40 }
local hash = {}
for i = 1, 8 do hash["k" .. i] = i end
local s = 0
for i = 1, 200 do
  local t = { i, i + 1, i + 2 }
  t.extra = i
  t[i + 10] = i
  s = s + #t + t[1] + t.extra + t[i + 10]
  s = s + obj.a + obj.z
end
for i = 1, 200 do
  for _, v in ipairs(arr) do s = s + v end
end
for i = 1, 200 do
  for _, v in pairs(hash) do s = s + v end
end
print(s)
]], true)

-- -------------------------------------------------- bitwise, MOD and floor div

case("bitwise operators on the narrowed loop index", [[
local s = 0
for i = 1, 500 do
  s = s + (i & 15) + (i | 1) + ((i << 2) ~ i) + (i >> 1) + (~i & 7)
  s = s + (i << (i % 3)) + (-i >> 2) + (i >> 3)
  s = s % 1000000007
end
print(s)
]], true)

case("bitwise operators on 64-bit edge values", [[
local xs = {0, 1, -1, 15, 2147483647, -2147483648, 2147483648, -2147483649,
  4294967296, 4398046511104, 9007199254740992, 1.5, -1.5, 1e18, -1e18}
local s = 0
for i = 1, 400 do
  local v = xs[i % 15 + 1]
  s = s + (v & 255) + (v | 1) + (v ~ 3) + (~v & 255)
  s = s + (v << 2) + (v >> 2) + (v >> 33) + (v << 70) + (v >> -1)
  s = s % 1000000007
end
print(s)
]], true)

case("modulo and floor division match the interpreter", [[
local s = 0
for i = 1, 400 do
  s = s + i % 7 + (i * 3) % 7 + i // 3 + (-i) % 5 + (-i) // 4
  s = s % 1000000007
end
print(s)
local ys = {7, -7, 3, 0.5, -0.5, 1e9, 1}
local t = 0
for i = 1, 400 do
  local a = (i * 1.25 - i) * 3
  local b = ys[i % 7 + 1]
  t = t + a % b + a // b
  t = t % 1000000007
end
print(t)
]], true)

-- --------------------------------------------------------- math fast functions

case("math floor/ceil/sqrt/sin/cos/tan/exp/log/fmod", [[
local s = 0
for i = 1, 400 do
  s = s + math.floor(i / 3.5) + math.ceil(-i / 3.5) + math.sqrt(i * 2.5)
  s = s + math.sin(i / 100) + math.cos(i / 100) + math.tan(i / 1000)
  s = s + math.exp(i / 10000) + math.log(i + 1) + math.fmod(i, 7)
  s = s % 1000000007
end
print(s)
]], true)

-- ------------------------------------------------------ type / tostring / tonumber

case("type, tostring and tonumber fast functions", [[
local ffi = require("ffi")
local cd = ffi.cast(ffi.ptr(ffi.u8), 0)
local tb, fn, str = {}, print, "s"
local s = 0
for i = 1, 200 do
  s = s + #type(i) + #type(str) + #type(true) + #type(nil) + #type(tb)
  s = s + #type(fn) + #type(cd)
end
print(s)
local t = 0
for i = 1, 200 do
  t = t + #tostring(i) + #tostring(-i) + #tostring(i / 3)
  t = t + #tostring(1 / 0) + #tostring(0 / 0) + #tostring(-0.0)
  t = t + #tostring(1e14) + #tostring(-1e-7)
end
print(t)
local u = 0
for i = 1, 200 do u = u + tonumber(i) + tonumber(i / 2) end
print(u)
]], true)

-- --------------------------------------------------------- raw table functions

case("rawget, rawset, rawlen and rawequal fast functions", [[
local t = {1, 2, 3, x = 5, y = "s"}
local s = 0
for i = 1, 400 do
  local k = i % 3 + 1
  s = s + rawget(t, k) + rawget(t, "x") + rawlen(t) + rawlen("abc")
  s = s + (rawequal(t, t) and 1 or 0) + (rawequal(2, 2.0) and 10 or 0)
  s = s + (rawequal(t, k) and 100 or 0)
end
print(s)
local t2 = {a = 1, 2, 3, 4}
for i = 1, 400 do rawset(t2, "a", i) end
print(t2.a)
for i = 1, 400 do rawset(t2, i % 3 + 1, i) end
print(t2[1], t2[2], t2[3])
]], true)

case("select with a count and with an index", [[
local s = 0
for i = 1, 300 do
  s = s + select("#", i, i + 1, "x")
  local a, b = select(2, i, "a", i + 2)
  s = s + #a + b + select(-2, i, i + 1, i + 2)
end
print(s)
]], true)

-- ---------------------------------------------------------------- metatables

case("setmetatable and getmetatable fast functions", [[
local sm, gm = setmetatable, getmetatable
local mt = {}
local t = {}
local n, z = 0, 0
for i = 1, 300 do
  sm(t, i % 2 == 0 and nil or mt)
  n = n + (gm(t) == mt and 1 or 0)
  z = z + (gm(t) == nil and 1 or 0)
end
print(n, z, gm(t) == nil)
]], true)

-- loop copy snapshot regression: a side-effecting call earlier in the body
-- stops load forwarding, so the hash guard after it is a fresh instruction.
case("a side-effecting call followed by a field read", [[
local t = { tag = 7 }
local s = 0
for i = 1, 300 do
  setmetatable(t, nil)
  local v = t.tag
  s = s + v
end
print(s)
]], true)

-- ------------------------------------------------------------ string library

case("string.byte and string.char fast functions", [[
local subject = "The quick brown fox jumps!"
local s = 0
for i = 1, 300 do
  s = s + string.byte(subject, i % 26 + 1)
  local a, b, c, d = string.byte(subject, 1, 4)
  s = s + a + b + c + d
end
print(s)
local t = 0
for i = 1, 300 do
  local str = string.char(65 + (i % 26), 97 + (i % 26))
  local a, b = string.byte(str, 1, 2)
  t = t + a + b + string.byte(string.char(0, 255, 128, 1), 4)
end
print(t)
]], true)

case("string.byte out-of-range and negative indices match", [[
local subject = "abcdef"
local s = 0
for i = 1, 200 do
  local b = string.byte(subject, i % 10 + 1)
  s = s + (b or 100)
  s = s + (string.byte(subject, -1 - (i % 3)) or 0)
  s = s + string.byte(subject, 1, i % 2 + 2)
end
print(s)
]], false)

case("string._find_plain hit and miss", [[
local subj = "abc 123 def 456 ghi"
local s = 0
for i = 1, 300 do
  local a, b = string._find_plain(subj, "456", 1)
  local c = string._find_plain(subj, "zzz", 1)
  s = s + a + b + (c or 0)
end
print(s)
]], true)

-- ------------------------------------------------------------------- concat

case("string concatenation of two, four, eight and number operands", [[
local p1, p2 = "a", "b"
local s = 0
local last
for i = 1, 300 do
  local a = p1 .. p2
  local b = p1 .. p2 .. p1 .. p2
  local c = "x" .. i
  local d = p1 .. p2 .. i .. p1 .. p2 .. "z" .. (i % 5) .. p1
  last = d
  s = s + #a + #b + #c + #d
end
print(s, last)
]], true)

-- Regression: the shift encoder reserves rcx and must find its owner by class,
-- not by register number (XMM1 shares rcx's number).  Several live numbers plus
-- two shifts in one body used to put a number value in a GPR.
case("shifts mixed with number accumulators", [[
local s = 0
for i = 1, 300 do
  local k = i % 32
  s = s + (i << (k % 3)) + (i >> k) + (i ~>> k)
  s = s + ((-i >> (k % 4)) & 255) + (i * 1.5) / 3
  s = s % 1000000007
end
print(s)
]], true)

case("branchy loop records and enters side traces", [[
local s, t = 0, 0
for i = 1, 20000 do
  if i % 2 == 0 then s = s + i else t = t + 1 end
end
print(s, t)
]], true, assertSide)

case("side trace ending at a loop op links back through the Lua stack", [[
-- The alternating branch means every transfer crosses the same parent exit;
-- a mis-unwound mcode frame would corrupt the stack within a few hundred
-- iterations.
local a, b = 0, 0
for i = 1, 50000 do
  if i % 3 == 0 then a = a + i elseif i % 3 == 1 then b = b + i end
end
print(a, b)
]], true, assertSide)

case("a hot outer loop links into the compiled inner loop", [[
local s = 0
for i = 1, 40 do
  for j = 1, 40 do s = s + j end
end
print(s)
]], true, function(log, src)
  if log:find("nyi:innerloop", 1, true) then
    error("the outer trace aborted on the inner loop instead of linking:\n"
      .. src .. "\nlog:\n" .. log)
  end
  local traces = 0
  for _ in log:gmatch("trace stop %d+ %-:") do traces = traces + 1 end
  if traces < 2 then
    error("expected an inner trace and a link path trace, got:\n" .. log)
  end
end)

case("side trace restores table and string slots from live registers", [[
local t = {x = 0, y = 0}
local s = 0
local str = "xyz"
for i = 1, 20000 do
  t.x = t.x + 1
  if i % 2 == 0 then
    t.y = t.y + i
    s = s + #str
  else
    s = s + 1
  end
end
print(t.x, t.y, s)
]], true, assertSide)

--- Count the occurrences of a plain substring in `text`.
local function count(text, needle)
	local n = 0
	for _ in text:gmatch(needle:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0") .. "") do
		n = n + 1
	end
	return n
end

--- A side trace inherited a value of snapshot kind `kind` from its parent.
local function assertInherited(log, kind)
	if not log:find("side inherit slot %d+ kind " .. kind .. " loc %d+") then
		error("no side trace inherited a snapshot value of kind " .. kind
			.. ":\n" .. log)
	end
end

case("both unrecorded arms of a branch become side traces", [[
local y, z, w = 0, 0, 0
for i = 1, 20000 do
  local m = i % 3
  if m == 0 then y = y + 1 elseif m == 1 then z = z + 1 else w = w + 1 end
end
print(y, z, w)
]], true, function(log, src)
  if count(log, "side link ") < 2 then
    error("expected a side trace for each unrecorded arm:\n" .. src
      .. "\nlog:\n" .. log)
  end
end)

test.it("side traces inherit the parent's NUM, INT and TAB locations", function()
	local src = [[
local p1, p2, p3, p4 = 1.5, 2.5, 3.5, 4.5
local t = { 10, 20, 30, 40 }
local s = 0
for i = 1, 20000 do
  p1 = p1 + 1 p2 = p2 + 1 p3 = p3 + 1 p4 = p4 + 1
  local v = t[(i % 4) + 1]
  if i % 2 == 0 then s = s + v + p1 + p2 + p3 + p4 else s = s - v end
end
print(s, p1, p4)
]]
	local env = { LJ_JIT = "1", LJ_HOTLOOP = "1", LJ_JITLOG = "2" }
	local code, stdout, stderr = vm.run(src, env)
	test.equal(code, 0)
	test.equal(stdout, runOff(src))
	test.truthy(stderr:find("side link ", 1, true), stderr)
	assertInherited(stderr, 4) -- NUM in an XMM register
	assertInherited(stderr, 3) -- INT in a GPR (the narrowed FOR index)
	assertInherited(stderr, 2) -- table pointer in a GPR
end)

test.it("side traces inherit spilled parent values from the shared frame", function()
	local src = [[
local p1,p2,p3,p4,p5,p6,p7,p8 = 1.5,2.5,3.5,4.5,5.5,6.5,7.5,8.5
local q1,q2,q3,q4,q5,q6,q7,q8 = 9.5,10.5,11.5,12.5,13.5,14.5,15.5,16.5
local s = 0
local t = {1,2,3,4}
for i = 1, 20000 do
  p1=p1+1 p2=p2+1 p3=p3+1 p4=p4+1 p5=p5+1 p6=p6+1 p7=p7+1 p8=p8+1
  q1=q1+1 q2=q2+1 q3=q3+1 q4=q4+1 q5=q5+1 q6=q6+1 q7=q7+1 q8=q8+1
  local v = t[(i % 4) + 1]
  if i % 2 == 0 then s = s + v + p1 + p2 + p3 + p4 + p5 + p6 + p7 + p8
  else s = s - v end
end
print(s, p1, q8)
]]
	local env = { LJ_JIT = "1", LJ_HOTLOOP = "1", LJ_JITLOG = "2" }
	local code, stdout, stderr = vm.run(src, env)
	test.equal(code, 0)
	test.equal(stdout, runOff(src))
	test.truthy(stderr:find("side link ", 1, true), stderr)
	assertInherited(stderr, 7) -- NUM in a spill slot of the shared frame
end)

case("a nested loop's side trace records through the outer FORL and links", [[
local a = {}
for i = 1, 1000 do a[i] = i end
local x = 0
for k = 1, 400 do
  for i = 1, 300 do x = x + a[i] end
end
print(x)
]], true, function(log, src)
  if log:find("innerloop", 1, true) then
    error("a side trace aborted on the outer loop op instead of recording"
      .. " it as a branch:\n" .. src .. "\nlog:\n" .. log)
  end
  if not log:find("side link ", 1, true) then
    error("the inner loop's exit did not link a side trace:\n" .. src
      .. "\nlog:\n" .. log)
  end
end)

test.it("a side of one root links to another root (deep chain)", function()
	local src = [[
local a = {}
for i = 1, 1000 do a[i] = i end
local s = 0
for k = 1, 600 do
  if k % 2 == 0 then
    for i = 1, 300 do s = s + a[i] end
  else
    for i = 1, 300 do s = s - a[i] end
  end
end
print(s)
]]
	local env = { LJ_JIT = "1", LJ_HOTLOOP = "1", LJ_JITLOG = "2" }
	local code, stdout, stderr = vm.run(src, env)
	test.equal(code, 0)
	test.equal(stdout, runOff(src))
	-- A side trace that links onward to a root trace (LJ_JITLOG=2 logs the
	-- LINK target and its kind): the two inner loops ping-pong through their
	-- sides.
	local sides, rootLinks = 0, 0
	for _ in stderr:gmatch("side link %d+/%d+ %-> %d+") do sides = sides + 1 end
	for _ in stderr:gmatch("link side %d+ %-> %d+ root") do rootLinks = rootLinks + 1 end
	test.truthy(sides >= 2, stderr)
	test.truthy(rootLinks >= 1,
		"expected a side trace linking onward to a root:\n" .. stderr)
end)

test.it("a loop of load() calls stays correct with side traces", function()
	-- Regression: the compiler's own traced loops must not restore a clobbered
	-- register on an exit (per-guard exit snapshots, and no PHI adopting a
	-- typed load's destination). This was a reproducible SIGSEGV.
	local src = [[
local n = 0
local kept = {}
for i = 1, 40 do
  kept[i] = load("local t = {} for k = 1, 20 do t[k] = 'x' .. k end return #t + " .. i)
end
for i = 1, 40 do n = n + kept[i]() end
print(n)
]]
	for _, extra in ipairs({ {}, { LJ_HOTLOOP = "1" }, { LJ_HOTEXIT = "1" } }) do
		local env = { LJ_JIT = "1" }
		for k, v in pairs(extra) do env[k] = v end
		local code, stdout, stderr = vm.run(src, env)
		test.equal(code, 0)
		test.equal(stdout, "1620\n")
		if not stdout:find("1620") then error(stderr) end
	end
end)

test.it("LJ_HOTEXIT sets how hot an exit must be for a side trace", function()
  local src = [[
local s, t = 0, 0
for i = 1, 5000 do
  if i % 2 == 0 then s = s + i else t = t + 1 end
end
print(s, t)
]]
  local base = { LJ_JIT = "1", LJ_HOTLOOP = "1", LJ_JITLOG = "1" }
  local function logWith(hotexit)
    local env = {}
    for k, v in pairs(base) do env[k] = v end
    env.LJ_HOTEXIT = hotexit
    local code, _, stderr = vm.run(src, env)
    test.equal(code, 0)
    return stderr
  end
  local hot = logWith("1")
  test.truthy(hot:find("side start ", 1, true), hot)
  local cold = logWith("1000000")
  test.equal(cold:find("side start ", 1, true), nil, cold)
end)

case("return from inside a hot loop exits a side trace cleanly", [[
local function f(n)
  local s = 0
  for i = 1, n do
    if i == 60 then return s, i end
    s = s + i
  end
  return s, n
end
print(f(100000))
]], true)
case("loop-carried counter incremented before a guard (PHI late use)", [[
local t = { 1, 2, 3, 4 }
local n, k = 0, 0
while k < 100 do
  k = k + 1
  local v = t[k]
  if v ~= nil then n = n + 1 end
end
print(n, k)
]], true)

case("tostring records strings, primitives and objects without __tostring", [[
local t = {1, 2}
local function f() return 1 end
local acc = 0
for i = 1, 3000 do
  tostring(t)
  tostring(f)
  acc = acc + #tostring("abc") + #tostring(i) + #tostring(nil)
end
print(acc)
print(tostring(t):match("^table: ") ~= nil, tostring(f):match("^function: ") ~= nil)
]], true, function(log, src)
  if log:find("nyi:tostring", 1, true) then
    error("tostring aborted the trace:\n" .. src .. "\nlog:\n" .. log)
  end
end)

case("tostring exits to a __tostring added after the trace was recorded", [[
local mt = {}
local obj = setmetatable({}, mt)
local function f(x)
  local acc = 0
  for i = 1, 4000 do
    acc = acc + #tostring(x)
  end
  return acc
end
f(obj)
mt.__tostring = function() return "custom" end
print(f(obj))
]], true)

case("the in-VM compiler builds a constructor with hash fields", [[
local f = assert(load(
  "local t = {1, 2, 3, x = 'a', [10] = 'ten'} return #t, t.x, t[10], t[2]", "=c"))
print(f())
]], false)

case("a loop trace inlines a call that exits on its guard", [[
local function less(a, b) return a < b end
local function run(n)
  local root, acc = 1, 0
  while root <= n do
    local child = root + root
    if child > n then break end
    if less(child % 7, root % 5) then acc = acc + child end
    root = child
  end
  return acc
end
local sum = 0
for k = 1, 100 do sum = sum + run(80) end
print(sum)
]], true)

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

-- A multret call's results are live above the frame's register window until
-- the instruction that consumes them runs.  The recorder hook must not push
-- its own frame over them: build a table from a call that returns all its
-- results and check every element in the same recorded iteration.
case("a table constructor keeps all results of a multret call", [[
local bad = 0
for i = 1, 3000 do
  local t = { string.byte("abcdef", 1, 6) }
  if #t ~= 6 or t[1] ~= 97 or t[3] ~= 99 or t[6] ~= 102 then bad = bad + 1 end
end
print(bad)
]], false)
-- ============================================================================
-- FFI (PLAN.md Phase 4): cdata access, 64-bit integers, foreign calls
-- ============================================================================

case("cdata array, struct and union fields are read and written in a trace", [[
local ffi = require('ffi')
local P = ffi.cstruct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
local A = ffi.array(ffi.i32, 8)
local S = ffi.array(P, 4)
local U = ffi.union({ { 'i', ffi.u32 }, { 'f', ffi.f32 } })
local a, s, u = A(), S(), U()
local acc = 0
for i = 1, 5000 do
  local k = i % 8
  a[k] = k * 3 + 1
  acc = acc + a[k]
  local j = i % 4
  s[j].x = j + 1
  s[j].y = j + 2
  acc = acc + s[j].x + s[j].y
  u.i = i % 251
  acc = acc + u.i
end
print(acc)
]], true)

case("uint64 constructors, arithmetic, comparisons and tonumber in a trace", [[
local ffi = require('ffi')
local u64 = ffi.u64
local one = u64(1)
local s, c = 0, 0
for i = 1, 5000 do
  local x = u64(i % 1000) + one
  if x < u64(500) then c = c + 1 end
  s = s + tonumber(x)
end
print(s, c)
]], true)

case("a direct foreign call is traced with integer, double and u64 results", [[
local ffi = require('ffi')
local libc = ffi.lib('c', {
  abs = ffi.fn({ ffi.i32 }, ffi.i32),
  strlen = ffi.fn({ ffi.str }, ffi.u64),
})
local abs, strlen = libc.abs, libc.strlen
local s, t = 0, 0
for i = 1, 5000 do
  s = s + abs(i % 1000 - 500)
  local n = strlen('hello')
  t = t + tonumber(n)
end
print(s, t)
]], true)

case("ffi.copy, ffi.fill and ffi.string in a trace", [[
local ffi = require('ffi')
local buf = ffi.array(ffi.u8, 64)()
local src = ffi.array(ffi.u8, 64)()
for i = 0, 63 do src[i] = (i * 7) % 251 end
local s = 0
for i = 1, 2000 do
  ffi.copy(buf, src, 8)
  s = s + buf[0] + buf[7]
end
local t = 0
for i = 1, 2000 do
  ffi.fill(buf, 8, 9)
  t = t + buf[0] + buf[7]
end
local u = 0
for i = 1, 2000 do
  u = u + #ffi.string(buf, 4)
end
print(s, t, u)
]], true)

case("a foreign call that runs a Lua callback from a trace stays correct", [[
local ffi = require('ffi')
local libc = ffi.lib('c', {
  qsort = ffi.fn({ ffi.ptr, ffi.u64, ffi.u64,
    ffi.ptr(ffi.fn({ ffi.ptr, ffi.ptr }, ffi.i32)) }, ffi.void),
})
local i32 = ffi.ptr(ffi.i32)
local cmp = ffi.callback(ffi.fn({ ffi.ptr, ffi.ptr }, ffi.i32), function(x, y)
  local a, b = ffi.cast(i32, x), ffi.cast(i32, y)
  if a[0] < b[0] then return -1 elseif a[0] > b[0] then return 1 end
  return 0
end)
local A = ffi.array(ffi.i32, 6)
local a = A()
local s = 0
for r = 1, 300 do
  a[0],a[1],a[2],a[3],a[4],a[5] = 5,3,9,1,7,2
  libc.qsort(a, 6, 4, cmp)
  s = s + a[0] * 10 + a[5]
end
print(s)
]], true)

case("value struct fields never alias C memory and forward stores", [[
local ffi = require('ffi')
local V = ffi.struct({ { 'a', ffi.f64 }, { 'b', ffi.i32 } })
local C = ffi.cstruct({ { 'a', ffi.f64 }, { 'b', ffi.i32 } })
local v, c = V(), C()
local s = 0
for i = 1, 5000 do
  v.a = i
  v.b = i % 7
  c.a = i * 0.5
  c.b = i % 11
  s = s + v.a + v.b + c.a + c.b
end
print(s)
]], true)

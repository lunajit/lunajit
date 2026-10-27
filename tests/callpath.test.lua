-- Regression tests for the inline call/return path (vm/interp.c, vm/call.c).
--
-- The interpreter keeps a Lua-to-Lua call's caller state in a CallState slot and
-- resumes the caller from L_RET instead of recursing through run(), so these
-- tests pin the invariants that path depends on:
--
--   * the caller's register base and stack top are restored (R == stack[frame],
--     stackTop == the callee's frame base) after every return, however deep;
--   * the result count is clamped to the call's `want`, padded with nil, and
--     forwarded whole by a tail return;
--   * varargs, open upvalues and pcall/traceback frames survive an inline call;
--   * the native fast path writes results into the caller's slots, and still
--     falls back to call() when the frame has no room for the full native
--     result contract;
--   * the JIT probe is skipped only while the JIT is off.
--
-- It also covers the interpreter superinstructions CALLG, CALL1 and
-- GETUPVFIELD, whose numbers vm/bytecode.h pins with _Static_assert.  They are
-- built here as raw protos, so the handlers are exercised independently of the
-- compiler pass that emits them (and of the JIT, which may not know them yet).

local test    = require("lde-test")
local Proto   = require("lj.compiler.opcode")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return number code, string stdout, string stderr
local function run(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if not code then error("failed to spawn " .. VM .. ": " .. tostring(stderr)) end
	return code, stdout or "", stderr or ""
end

---@param src string
---@return string
local function out(src)
	local code, stdout, stderr = run(src)
	if code ~= 0 then error(stderr) end
	return (stdout:gsub("\n$", ""))
end

--- The program's first return value, coerced back into a Lua value.
---@param src string
---@return any
local function eval(src)
	local s = out(src)
	if s == "" or s == "nil" then return nil end
	if s == "true" then return true end
	if s == "false" then return false end
	return tonumber(s) or s
end

--- stderr of a program that is expected to fail at runtime.
---@param src string
---@return string
local function runtimeError(src)
	local code, _, stderr = run(src)
	if code == 0 then error("expected a runtime error, but the program succeeded") end
	return stderr
end

-- ============================================================================
-- frame restoration
-- ============================================================================

test.it("interleaved recursive calls keep every frame distinct", function()
	-- Two recursive calls with unrelated work between them: if the caller's
	-- register base or stack top came back wrong, the second call would write
	-- over the first call's result or this frame's locals.
	test.equal(eval([[
local function f(n)
	if n == 0 then return 0 end
	local a = f(n - 1)
	local s = "x" .. n
	local b = f(n - 1)
	if #s ~= 1 + #tostring(n) then return -1 end
	return a + b + 1
end
return f(10)]]), 1023)
end)

test.it("a call inside a deep frame sees its own locals afterwards", function()
	-- The recursion bottoms out at depth 64, so the register file is rebuilt
	-- many times over; each frame checks its own local after the call returns.
	test.equal(eval([[
local function down(n, acc)
	if n == 0 then return acc end
	local here = n
	local inner = down(n - 1, acc + 1000)
	if here ~= n then return -1 end
	return inner
end
return down(64, 0) - 64000]]), 0)
end)

test.it("a frame calls again after returning to it", function()
	-- The caller keeps calling after each return: its registers, globals slot
	-- and vararg pointer must still be live.
	test.equal(eval([[
local function id(...) return ... end
local function sum(n, ...)
	local total = 0
	for i = 1, n do
		local v = id(...)
		total = total + v
	end
	return total
end
local s = 0
for i = 1, 20 do s = s + sum(i, 10, 20, 30) end
return s - 2100]]), 0)
end)

-- ============================================================================
-- results
-- ============================================================================

test.it("one result into an expression", function()
	test.equal(eval([[
local function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end
return fib(15)]]), 610)
end)

test.it("fixed result counts are clamped and padded", function()
	test.equal(out([[
local function three() return 1, 2, 3 end
local function none() end
local a, b = three()
local c, d, e, f = none()
print(a, b, c, d, e, f)
print(three(), 9)]]), "1\t2\tnil\tnil\tnil\tnil\n1\t9")
end)

test.it("a dynamic result count sets the frame top", function()
	test.equal(eval([[
local function three() return 1, 2, 3 end
local function count(...) return select("#", ...) end
return count(three())]]), 3)
end)

test.it("a tail return forwards every result", function()
	test.equal(eval([[
local function three() return 1, 2, 3 end
local function forward() return three() end
local function forward2() return forward() end
local a, b, c = forward2()
return a * 100 + b * 10 + c]]), 123)
end)

test.it("results land at the call's register, not the frame base", function()
	-- retOff: the callee's results go to R[a] of the caller, with the caller's
	-- other registers untouched on both sides.
	test.equal(out([[
local function two() return 10, 20 end
local before, after = "B", "A"
local x, y = two()
print(before, x, y, after)]]), "B\t10\t20\tA")
end)

-- ============================================================================
-- varargs and upvalues
-- ============================================================================

test.it("varargs cross an inline call unchanged", function()
	test.equal(out([[
local function pack(...) return select("#", ...), ... end
local function wrap(...)
	local n, first = pack(...)
	return n, first, select(3, ...)
end
print(wrap("a", "b", "c", "d"))
print(wrap())
print(pack(nil, nil))]]), "4\ta\tc\td\n0\tnil\n2\tnil\tnil")
end)

test.it("extra arguments stay reachable in the caller", function()
	-- Arguments past the callee's parameters live in the caller's frame, which
	-- outlives the call.
	test.equal(eval([[
local function firstOne(a) return a end
local function f(...) return firstOne(...) end
return f(7, 8, 9)]]), 7)
end)

test.it("upvalues close when the inline frame returns", function()
	test.equal(eval([[
local fns = {}
local function make()
	local n = 0
	fns[#fns + 1] = function() n = n + 1; return n end
	return 0
end
for i = 1, 3 do make() end
return fns[1]() + fns[1]() * 10 + fns[2]() * 100]]), 121)
end)

test.it("an upvalue shared by two closures survives the frame", function()
	test.equal(eval([[
local function make()
	local n = 0
	local function inc() n = n + 1 end
	local function get() return n end
	inc(); inc()
	return get
end
local get = make()
get()
return get()]]), 2)
end)

-- ============================================================================
-- errors, pcall and the traceback chain
-- ============================================================================

test.it("pcall catches an error from a nested inline call", function()
	test.equal(out([[
local function leaf() error("kaput") end
local function mid() leaf() end
local function top() mid() end
print(pcall(top))
print("still running")]]), "false\tkaput\nstill running")
end)

test.it("an error unwinds the inline frames and keeps the VM usable", function()
	test.equal(eval([[
local function bad(n) if n > 2 then error("deep") end return bad(n + 1) end
local ok = pcall(bad, 0)
local function good(n) if n == 0 then return 0 end return 1 + good(n - 1) end
return (ok and 0 or 1) * 100 + good(10)]]), 110)
end)

test.it("the traceback walks every inline frame", function()
	local err = runtimeError([[
local function leaf() error("kaput") end
local function mid() leaf() end
local function top() mid() end
top()]])
	test.includes(err, "kaput")
	test.includes(err, "stack traceback:")
	-- top, mid, leaf and the main chunk each push a record.
	local frames = select(2, err:gsub(" at ", ""))
	test.equal(frames, 4)
end)

test.it("nested pcall frames do not exhaust the C stack", function()
	-- Each pcall re-enters run(), whose inline-frame slots live outside the C
	-- stack; with them on it, every level cost ~490 KB and 200 levels trapped.
	test.equal(eval([[
local function nest(n)
	if n == 0 then return 0 end
	local ok, r = pcall(nest, n - 1)
	if not ok then error(r) end
	return r + 1
end
return nest(200)]]), 200)
end)

test.it("pcall restores the frame chain it captured", function()
	test.equal(eval([[
local function inner() error("x") end
local function outer()
	local ok = pcall(inner)
	local ok2 = pcall(inner)
	return ok, ok2
end
local a, b = outer()
return (a == false and b == false) and 1 or 2]]), 1)
end)

-- ============================================================================
-- calls that are not plain Lua-to-Lua
-- ============================================================================

test.it("a native call at the top of the frame uses the generic path", function()
	-- The fast path needs a + NRET <= REGS room.  With 200 locals live, the
	-- call's result register is past that, so call() must produce the same
	-- answer through its own result buffer.
	local decls = {}
	for i = 1, 200 do decls[i] = "local v" .. i .. " = " .. i end
	test.equal(eval(table.concat(decls, "\n") .. [[
local ok = string.upper("ab")
return v200 + #ok]]), 202)
end)

test.it("method calls, __index chains and call results chain", function()
	test.equal(out([[
local Point = {}
Point.__index = Point
function Point.new(x, y) return setmetatable({ x = x, y = y }, Point) end
function Point:add(o) return Point.new(self.x + o.x, self.y + o.y) end
function Point:dot(o) return self.x * o.x + self.y * o.y end
local p, q = Point.new(1, 2), Point.new(3, 4)
print(p:add(q):dot(q))
print(Point.new(p:dot(q), 0).x)]]), "36\n11")
end)

test.it("a Lua __call handler receives the receiver", function()
	test.equal(eval([[
local obj = setmetatable({}, { __call = function(self, a, b) return a + b end })
return obj(2, 3)]]), 5)
end)

test.it("a generic for with a Lua iterator passes state and control", function()
	test.equal(eval([[
local function iter(state, control)
	control = control + 1
	if control > state then return nil end
	return control, control * control
end
local sum = 0
for i, sq in iter, 4, 0 do sum = sum + i + sq end
return sum]]), 40)
end)

test.it("a generic for iterator that errors unwinds cleanly", function()
	test.equal(out([[
local function iter(state, control)
	if control >= 2 then error("iter fail") end
	return control + 1
end
local ok, err = pcall(function()
	local n = 0
	for i in iter, 0, 0 do n = n + 1 end
	return n
end)
print(ok, err)]]), "false\titer fail")
end)

-- ============================================================================
-- the JIT-off probe guard
-- ============================================================================

test.it("calls agree with the JIT off and on", function()
	-- vm/interp.c skips the whole compiled-code probe while jitEnabled is 0;
	-- toggling it must not change results.
	test.equal(eval([[
local function f(n) if n < 2 then return n end return f(n - 1) + f(n - 2) end
local a = f(12)
if jit and jit.off then jit.off() end
local b = f(12)
if jit and jit.on then jit.on() end
local c = f(12)
return a == b and b == c and a or -1]]), 144)
end)

-- ============================================================================
-- interpreter superinstructions
-- ============================================================================

-- Opcode numbers pinned by vm/bytecode.h's _Static_assert; the Lua opcode
-- tables in src/compiler/opcodes.lua do not carry them yet, which is why these
-- tests build protos by hand.
local Op = Proto.Op
-- The three superinstruction numbers are pinned by vm/bytecode.h's
-- _Static_assert and are not in the Lua opcode table yet, so they are spelled
-- out here; every other opcode comes from Op.
local CALLG, CALL1, GETUPVFIELD = 57, 58, 59

--- A proto from raw ops, so one superinstruction can be exercised on its own.
---@param ops table[]  { op, a, b, c } in order
---@param constants? any[]  K[1..]
---@param opts? { numRegs?: number, numParams?: number, numVararg?: boolean, upvalues?: number[] }
local function chunk(ops, constants, opts)
	opts = opts or {}
	local proto = setmetatable({
		numParams = opts.numParams or 0,
		hasVararg = opts.numVararg or false,
		numRegs = opts.numRegs or 8,
		upvalues = opts.upvalues or {},
		constants = constants or {},
		ops = ops,
		opCount = #ops,
		lines = {},
		cols = {},
	}, Proto)
	for i = 1, #ops do
		proto.lines[i] = 1
		proto.cols[i] = 1
	end
	return proto
end

---@param proto lj.Proto
---@return number code, string stdout, string stderr
local function runProto(proto)
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if not code then error("failed to spawn " .. VM .. ": " .. tostring(stderr)) end
	return code, stdout or "", stderr or ""
end

---@param proto lj.Proto
---@return string
local function protoOut(proto)
	local code, stdout, stderr = runProto(proto)
	if code ~= 0 then error(stderr) end
	return (stdout:gsub("\n$", ""))
end

---@param proto lj.Proto
---@return string
local function protoError(proto)
	local code, _, stderr = runProto(proto)
	if code == 0 then error("expected a runtime error, but the program succeeded") end
	return stderr
end

test.it("GETUPVFIELD reads a field of the captured table", function()
	-- `local t = { x = 42 }; local function f() return t.x end`
	local inner = chunk({
		{ Op.GETUPVFIELD, 1, 1, 1 },   -- R1 = upvalue[1][K[1]]
		{ Op.RET, 1, 2, 0 },           -- return R1
	}, { "x" }, { numRegs = 2, upvalues = { 1 } })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = {}
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 42
		{ Op.SETFIELD, 1, 2, 2 },      -- R1[K[2]] = R2
		{ Op.CLOSURE, 3, 3, 0 },       -- R3 = closure(K[3])
		{ Op.CALL, 3, 1, 2 },          -- R3 = R3()
		{ Op.RET, 3, 2, 0 },
	}, { 42, "x", inner }, { numRegs = 4 })
	test.equal(protoOut(proto), "42")
end)

test.it("GETUPVFIELD falls back to __index on the captured table", function()
	-- The captured value is an instance whose metatable answers the lookup, so
	-- the fused load must take the same tableIndex path GETFIELD does.
	local inner = chunk({
		{ Op.GETUPVFIELD, 1, 1, 1 },   -- R1 = upvalue[1][K[1]]
		{ Op.RET, 1, 2, 0 },
	}, { "answer" }, { numRegs = 2, upvalues = { 1 } })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = {} (the instance)
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = {} (the __index table)
		{ Op.LOADK, 3, 1, 0 },         -- R3 = 42
		{ Op.SETFIELD, 2, 3, 2 },      -- R2[K[2] = "answer"] = R3
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = {} (the metatable)
		{ Op.SETFIELD, 4, 2, 3 },      -- R4[K[3] = "__index"] = R2
		{ Op.GETFIELD, 5, 0, 4 },      -- R5 = _G[K[4] = "setmetatable"]
		{ Op.MOVE, 6, 1, 0 },
		{ Op.MOVE, 7, 4, 0 },
		{ Op.CALL, 5, 3, 1 },          -- setmetatable(R1, R4)
		{ Op.CLOSURE, 5, 6, 0 },       -- R5 = closure(K[6])
		{ Op.MOVE, 6, 5, 0 },          -- R6 = the closure, called from R5's slot? no
		{ Op.CALL, 5, 1, 2 },          -- R5 = R5()
		{ Op.RET, 5, 2, 0 },
	}, { 42, "answer", "__index", "setmetatable", 0, inner }, { numRegs = 8 })
	test.equal(protoOut(proto), "42")
end)

test.it("GETUPVFIELD reports a non-table upvalue", function()
	local inner = chunk({
		{ Op.GETUPVFIELD, 1, 1, 1 },   -- R1 = upvalue[1][K[1]]
		{ Op.RET, 1, 2, 0 },
	}, { "x" }, { numRegs = 2, upvalues = { 1 } })
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 42, so the captured value is a number
		{ Op.CLOSURE, 2, 2, 0 },       -- captures R1
		{ Op.CALL, 2, 1, 2 },
		{ Op.RET, 2, 2, 0 },
	}, { 42, inner }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to index a non-table value")
end)

test.it("CALL1 copies one argument into a native call", function()
	local proto = chunk({
		{ Op.LOADK, 3, 1, 0 },         -- R3 = 42
		{ Op.GETFIELD, 1, 0, 2 },      -- R1 = _G[K[2] = "tostring"]
		{ Op.CALL1, 1, 3, 2 },         -- R2 = R3; R1 = R1(R2)
		{ Op.RET, 1, 2, 0 },
	}, { 42, "tostring" }, { numRegs = 4 })
	test.equal(protoOut(proto), "42")
end)

test.it("CALL1 calls a Lua closure with one argument", function()
	local id = chunk({ { Op.RET, 1, 2, 0 } }, {}, { numParams = 1, numRegs = 2 })
	local proto = chunk({
		{ Op.LOADK, 3, 1, 0 },         -- R3 = 7
		{ Op.CLOSURE, 1, 2, 0 },       -- R1 = closure(K[2])
		{ Op.CALL1, 1, 3, 2 },         -- R2 = R3; R1 = R1(R2)
		{ Op.RET, 1, 2, 0 },
	}, { 7, id }, { numRegs = 4 })
	test.equal(protoOut(proto), "7")
end)

test.it("CALLG loads the callee from the globals table", function()
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 42, the call's single argument
		{ Op.CALLG, 1, 2, 0x22 },      -- R1 = _G[K[2]]; R1 = R1(R2), 1 result
		{ Op.RET, 1, 2, 0 },
	}, { 42, "tostring" }, { numRegs = 4 })
	test.equal(protoOut(proto), "42")
end)

test.it("CALLG passes the dynamic result count through", function()
	local three = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.LOADK, 2, 2, 0 },
		{ Op.LOADK, 3, 3, 0 },
		{ Op.RET, 1, 4, 0 },           -- three results
	}, { 1, 2, 3 }, { numRegs = 4 })
	local count = chunk({
		{ Op.VARARG, 3, 0, 0 },        -- R3.. = ..., top = 3 + n
		{ Op.GETFIELD, 1, 0, 1 },      -- R1 = _G["select"]
		{ Op.LOADK, 2, 2, 0 },         -- R2 = "#"
		{ Op.CALL, 1, 0, 2 },          -- R1 = select("#", R3..top-1)
		{ Op.RET, 1, 2, 0 },
	}, { "select", "#" }, { numRegs = 4, numVararg = true })
	local proto = chunk({
		{ Op.CLOSURE, 1, 1, 0 },       -- R1 = closure(K[1] = three)
		{ Op.SETFIELD, 0, 1, 2 },      -- _G[K[2] = "three"] = R1
		{ Op.CLOSURE, 1, 3, 0 },       -- R1 = closure(K[3] = count)
		{ Op.SETFIELD, 0, 1, 4 },      -- _G[K[4] = "count"] = R1
		{ Op.CALLG, 2, 2, 0x01 },      -- R2.. = three(), every result, top = 5
		{ Op.GETFIELD, 1, 0, 4 },      -- R1 = _G["count"]
		{ Op.CALL, 1, 0, 2 },          -- R1 = count(R2, R3, R4) = 3
		{ Op.RET, 1, 2, 0 },
	}, { three, "three", count, "count" }, { numRegs = 8 })
	test.equal(protoOut(proto), "3")
end)

test.it("CALLG follows a metatable on the globals table", function()
	local fortyTwo = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 42 }, { numRegs = 2 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = {} (the __index table)
		{ Op.CLOSURE, 2, 1, 0 },       -- R2 = closure(K[1])
		{ Op.SETFIELD, 1, 2, 2 },      -- R1[K[2] = "answer"] = R2
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = {} (the metatable)
		{ Op.SETFIELD, 3, 1, 3 },      -- R3[K[3] = "__index"] = R1
		{ Op.GETFIELD, 4, 0, 4 },      -- R4 = _G["setmetatable"]
		{ Op.MOVE, 5, 0, 0 },          -- R5 = _G
		{ Op.MOVE, 6, 3, 0 },          -- R6 = R3
		{ Op.CALL, 4, 3, 1 },          -- setmetatable(_G, R3), no results
		{ Op.CALLG, 7, 5, 0x21 },      -- R7 = _G[K[5] = "answer"](); 1 result
		{ Op.RET, 7, 2, 0 },
	}, { fortyTwo, "answer", "__index", "setmetatable", "answer" }, { numRegs = 8 })
	test.equal(protoOut(proto), "42")
end)

test.it("CALLG reports a missing global as a non-function call", function()
	local proto = chunk({
		{ Op.CALLG, 1, 1, 0x21 },
		{ Op.RET, 1, 2, 0 },
	}, { "no_such_global_function" }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to call a non-function value")
end)

test.it("a superinstruction works as a jump target", function()
	-- `local t = {x = 42}; for i = 1, 3 do local v = t.x end`: GETUPVFIELD is
	-- the loop head, so the back edge lands inside its handler.
	local inner = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 0 (K[1])
		{ Op.GETUPVFIELD, 2, 1, 2 },   -- (target) R2 = upvalue[1][K[2]]
		{ Op.ADDK, 1, 1, 3 },          -- R1 = R1 + 1
		{ Op.LTK, 4, 1, 4 },           -- R4 = R1 < 3
		{ Op.JT, 4, -4, 0 },           -- while R4: back to the GETUPVFIELD
		{ Op.RET, 2, 2, 0 },
	}, { 0, "x", 1, 3 }, { numRegs = 5, upvalues = { 1 } })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = {}
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 42
		{ Op.SETFIELD, 1, 2, 2 },      -- R1[K[2] = "x"] = R2
		{ Op.CLOSURE, 3, 3, 0 },       -- R3 = closure(K[3])
		{ Op.CALL, 3, 1, 2 },          -- R3 = R3()
		{ Op.RET, 3, 2, 0 },
	}, { 42, "x", inner, 0 }, { numRegs = 4 })
	test.equal(protoOut(proto), "42")
end)

test.it("a forward branch can enter a superinstruction", function()
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 42
		{ Op.JMP, 0, 1, 0 },           -- skip the dead RET, land on the CALLG
		{ Op.RET, 2, 2, 0 },
		{ CALLG, 1, 2, 0x22 },         -- (target) R1 = _G[K[2]]; R1 = R1(R2)
		{ Op.RET, 1, 2, 0 },
	}, { 42, "tostring" }, { numRegs = 4 })
	test.equal(protoOut(proto), "42")
end)

-- ----------------------------------------------------------------------------
-- second wave: CALLG1, CALLU, CALLU1SUB, SELFCALL1
--
-- The two four-field forms pack their extra operands into c as two nibbles
-- (low = first, high = second), so only values in 1..15 are fused.
-- ----------------------------------------------------------------------------

test.it("CALLG1 loads the callee and copies one argument", function()
	local proto = chunk({
		{ Op.LOADK, 4, 1, 0 },         -- R4 = 42, the argument source
		{ Op.CALLG1, 1, 2, 4 },        -- R1 = _G[K[2]]; R2 = R4; R1 = R1(R2)
		{ Op.RET, 1, 2, 0 },
	}, { 42, "tostring" }, { numRegs = 5 })
	test.equal(protoOut(proto), "42")
end)

test.it("CALLG1 calls a closure stored in the globals table", function()
	local add1 = chunk({
		{ Op.ADDK, 1, 1, 1 },          -- R1 = R1 + 1
		{ Op.RET, 1, 2, 0 },
	}, { 1 }, { numParams = 1, numRegs = 2 })
	local proto = chunk({
		{ Op.LOADK, 4, 1, 0 },         -- R4 = 41
		{ Op.CLOSURE, 1, 2, 0 },       -- R1 = closure(K[2])
		{ Op.SETFIELD, 0, 1, 3 },      -- _G[K[3]] = R1
		{ Op.CALLG1, 1, 3, 4 },        -- R1 = _G["add1"]; R2 = R4; R1 = R1(R2)
		{ Op.RET, 1, 2, 0 },
	}, { 41, add1, "add1" }, { numRegs = 5 })
	test.equal(protoOut(proto), "42")
end)

test.it("CALLU calls an upvalue with the packed argument count", function()
	local add1 = chunk({
		{ Op.ADDK, 1, 1, 1 },
		{ Op.RET, 1, 2, 0 },
	}, { 1 }, { numParams = 1, numRegs = 2 })
	local caller = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 41
		{ Op.CALLU, 1, 1, 0x22 },      -- R1 = upvalue[1](R2), one result
		{ Op.RET, 1, 2, 0 },
	}, { 41 }, { numRegs = 3, upvalues = { 2 } })
	local proto = chunk({
		{ Op.CLOSURE, 2, 1, 0 },       -- R2 = add1, captured as upvalue 1
		{ Op.CLOSURE, 1, 2, 0 },       -- R1 = the caller
		{ Op.CALL, 1, 1, 2 },          -- R1 = caller()
		{ Op.RET, 1, 2, 0 },
	}, { add1, caller }, { numRegs = 4 })
	test.equal(protoOut(proto), "42")
end)

test.it("CALLU passes every result through a zero result nibble", function()
	-- shape 0x01 is "0 arguments, every result".  The frame top is what a
	-- following dynamic call reads, so counting the arguments the callee's
	-- results become proves both the count and `top` were right.
	local three = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.LOADK, 2, 2, 0 },
		{ Op.LOADK, 3, 3, 0 },
		{ Op.RET, 1, 4, 0 },
	}, { 1, 2, 3 }, { numRegs = 4 })
	local caller = chunk({
		{ Op.GETFIELD, 1, 0, 1 },      -- R1 = _G[K[1] = "select"]
		{ Op.LOADK, 2, 2, 0 },         -- R2 = "#"
		{ Op.CALLU, 3, 1, 0x01 },      -- R3.. = upvalue[1](), every result
		{ Op.CALL, 1, 0, 2 },          -- R1 = select("#", R3..top-1) = 3
		{ Op.RET, 1, 2, 0 },
	}, { "select", "#" }, { numRegs = 8, upvalues = { 2 } })
	local proto = chunk({
		{ Op.CLOSURE, 2, 1, 0 },       -- R2 = three, captured as upvalue 1
		{ Op.CLOSURE, 1, 2, 0 },       -- R1 = caller
		{ Op.CALL, 1, 1, 2 },          -- R1 = caller()
		{ Op.RET, 1, 2, 0 },
	}, { three, caller }, { numRegs = 4 })
	-- select("#", r1, r2, r3) is 3: a call that dropped a result would say 2.
	test.equal(protoOut(proto), "3")
end)

test.it("CALLU1SUB subtracts a constant and calls the upvalue", function()
	local inc = chunk({
		{ Op.ADDK, 1, 1, 1 },          -- R1 = R1 + 1
		{ Op.RET, 1, 2, 0 },
	}, { 1 }, { numParams = 1, numRegs = 2 })
	local caller = chunk({
		{ Op.LOADK, 3, 1, 0 },         -- R3 = 10
		{ Op.CALLU1SUB, 1, 1, 3 + 2 * 16 },   -- R2 = R3 - K[2]; R1 = upvalue[1](R2)
		{ Op.RET, 1, 2, 0 },
	}, { 10, 1 }, { numRegs = 4, upvalues = { 2 } })
	local proto = chunk({
		{ Op.CLOSURE, 2, 1, 0 },       -- R2 = inc, captured as upvalue 1
		{ Op.CLOSURE, 1, 2, 0 },       -- R1 = caller
		{ Op.CALL, 1, 1, 2 },
		{ Op.RET, 1, 2, 0 },
	}, { inc, caller }, { numRegs = 4 })
	test.equal(protoOut(proto), "10")
end)

test.it("CALLU1SUB takes the __sub metamethod for a non-number source", function()
	local id = chunk({ { Op.RET, 1, 2, 0 } }, {}, { numParams = 1, numRegs = 2 })
	local minus = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 100 (what __sub returns)
		{ Op.RET, 1, 2, 0 },
	}, { 100 }, { numParams = 2, numRegs = 3 })
	-- local t = setmetatable({}, { __sub = function() return 100 end })
	-- call(id, t - 5) via CALLU1SUB
	local caller = chunk({
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = {}
		{ Op.CLOSURE, 5, 1, 0 },       -- R5 = minus
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = {}
		{ Op.SETFIELD, 4, 5, 2 },      -- R4[K[2] = "__sub"] = R5
		{ Op.GETFIELD, 6, 0, 4 },      -- R6 = _G[K[4] = "setmetatable"]
		{ Op.MOVE, 7, 3, 0 },
		{ Op.MOVE, 8, 4, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(R3, R4)
		{ Op.CALLU1SUB, 1, 1, 3 + 2 * 16 },   -- R2 = R3 - K[2]; R1 = upvalue[1](R2)
		{ Op.RET, 1, 2, 0 },
	}, { minus, "__sub", 5, "setmetatable" }, { numRegs = 9, upvalues = { 9 } })
	local proto = chunk({
		{ Op.CLOSURE, 9, 1, 0 },       -- R9 = id, captured as upvalue 1
		{ Op.CLOSURE, 1, 2, 0 },       -- R1 = caller
		{ Op.CALL, 1, 1, 2 },
		{ Op.RET, 1, 2, 0 },
	}, { id, caller }, { numRegs = 10 })
	test.equal(protoOut(proto), "100")
end)

test.it("CALLU1SUB reports a non-numeric source like SUBK", function()
	local id = chunk({ { Op.RET, 1, 2, 0 } }, {}, { numParams = 1, numRegs = 2 })
	local caller = chunk({
		{ Op.LOADK, 3, 1, 0 },         -- R3 = "no" (a string, no metamethod)
		{ Op.CALLU1SUB, 1, 1, 3 + 2 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { "no", 1 }, { numRegs = 4, upvalues = { 2 } })
	local proto = chunk({
		{ Op.CLOSURE, 2, 1, 0 },
		{ Op.CLOSURE, 1, 2, 0 },
		{ Op.CALL, 1, 1, 2 },
		{ Op.RET, 1, 2, 0 },
	}, { id, caller }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to perform arithmetic on a non-number")
end)

test.it("SELFCALL1 calls a method with the receiver and one argument", function()
	-- local obj = { v = 41, get = function(self, d) return self.v + d end }
	-- return obj:get(1)
	local get = chunk({
		{ Op.GETFIELD, 3, 1, 1 },      -- R3 = R1[K[1] = "v"]
		{ Op.ADD, 3, 3, 2 },           -- R3 = R3 + R2
		{ Op.RET, 3, 2, 0 },
	}, { "v" }, { numParams = 2, numRegs = 4 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 4 },        -- R1 = {}
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 41
		{ Op.SETFIELD, 1, 2, 2 },      -- R1[K[2] = "v"] = R2
		{ Op.CLOSURE, 2, 3, 0 },       -- R2 = get
		{ Op.SETFIELD, 1, 2, 4 },      -- R1[K[4] = "get"] = R2
		{ Op.LOADK, 3, 5, 0 },         -- R3 = 1, the argument source
		{ Op.SELFCALL1, 4, 1, 4 + 3 * 16 },   -- R4 = R1["get"]; R5 = R1; R6 = R3
		{ Op.RET, 4, 2, 0 },
	}, { 41, "v", get, "get", 1 }, { numRegs = 7 })
	test.equal(protoOut(proto), "42")
end)

test.it("SELFCALL1 finds the method through __index", function()
	local get = chunk({
		{ Op.GETFIELD, 3, 1, 1 },      -- R3 = R1[K[1] = "x"]
		{ Op.ADD, 3, 3, 2 },           -- R3 = R3 + R2
		{ Op.RET, 3, 2, 0 },
	}, { "x" }, { numParams = 2, numRegs = 4 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = instance
		{ Op.LOADK, 7, 6, 0 },         -- R7 = 41
		{ Op.SETFIELD, 1, 7, 5 },      -- instance[K[5] = "x"] = 41
		{ Op.NEWTAB, 2, 0, 4 },        -- R2 = class
		{ Op.CLOSURE, 3, 1, 0 },       -- R3 = get
		{ Op.SETFIELD, 2, 3, 2 },      -- class[K[2] = "get"] = R3
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = metatable
		{ Op.SETFIELD, 3, 2, 3 },      -- mt[K[3] = "__index"] = class
		{ Op.GETFIELD, 4, 0, 4 },      -- R4 = _G["setmetatable"]
		{ Op.MOVE, 5, 1, 0 },
		{ Op.MOVE, 6, 3, 0 },
		{ Op.CALL, 4, 3, 1 },          -- setmetatable(instance, mt)
		{ Op.LOADK, 3, 7, 0 },         -- R3 = 1, the argument source
		{ Op.SELFCALL1, 4, 1, 2 + 3 * 16 },   -- method K[2] = "get", arg R3
		{ Op.RET, 4, 2, 0 },
	}, { get, "get", "__index", "setmetatable", "x", 41, 1 }, { numRegs = 8 })
	test.equal(protoOut(proto), "42")
end)

test.it("SELFCALL1 reports a non-table receiver", function()
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 42
		{ Op.LOADK, 3, 2, 0 },         -- R3 = 0
		{ Op.SELFCALL1, 4, 1, 3 + 3 * 16 },   -- R1[K[3] = "m"] ...
		{ Op.RET, 4, 2, 0 },
	}, { 42, 0, "m" }, { numRegs = 7 })
	test.includes(protoError(proto), "attempt to index a non-table value")
end)

test.it("a second-wave superinstruction works as a jump target", function()
	-- for i = 0, 2 do s = tostring(i) end: CALLG1 is the loop head, so the
	-- back edge enters its handler.
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 0
		{ Op.CALLG1, 3, 2, 1 },        -- (target) R3 = _G["tostring"]; R4 = R1
		{ Op.ADDK, 1, 1, 3 },          -- R1 = R1 + 1
		{ Op.LTK, 5, 1, 4 },           -- R5 = R1 < 3
		{ Op.JT, 5, -4, 0 },           -- while R5: back to the CALLG1
		{ Op.RET, 3, 2, 0 },
	}, { 0, "tostring", 1, 3 }, { numRegs = 6 })
	test.equal(protoOut(proto), "2")
end)

-- ----------------------------------------------------------------------------
-- third wave: MODKADDK, MULKMODK, EQKJF
-- ----------------------------------------------------------------------------

test.it("MODKADDK folds a modulo and an add", function()
	-- R1 = (R1 % 3) + 10
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 7
		{ Op.MODKADDK, 1, 1, 2 + 3 * 16 },  -- K[2] = 3 (mod), K[3] = 10 (add)
		{ Op.RET, 1, 2, 0 },
	}, { 7, 3, 10 }, { numRegs = 3 })
	test.equal(protoOut(proto), "11")
end)

test.it("MODKADDK coerces a numeric string like MODK", function()
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = "7"
		{ Op.MODKADDK, 1, 1, 2 + 3 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { "7", 3, 10 }, { numRegs = 3 })
	test.equal(protoOut(proto), "11")
end)

test.it("MODKADDK takes __mod for the first step", function()
	-- local t = setmetatable({}, { __mod = function() return 22 end })
	-- return (t % 3) + 10
	local mod = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 22 }, { numParams = 2, numRegs = 3 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = the operand table
		{ Op.CLOSURE, 4, 1, 0 },       -- R4 = __mod function
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = the metatable
		{ Op.SETFIELD, 3, 4, 2 },      -- R3[K[2] = "__mod"] = R4
		{ Op.GETFIELD, 5, 0, 3 },      -- R5 = _G[K[3] = "setmetatable"]
		{ Op.MOVE, 6, 1, 0 },
		{ Op.MOVE, 7, 3, 0 },
		{ Op.CALL, 5, 3, 1 },          -- setmetatable(R1, R3)
		{ Op.MODKADDK, 2, 1, 4 + 5 * 16 },   -- R2 = (R1 % K[4]) + K[5]
		{ Op.RET, 2, 2, 0 },
	}, { mod, "__mod", "setmetatable", 3, 10 }, { numRegs = 8 })
	test.equal(protoOut(proto), "32")
end)

test.it("MODKADDK takes __add when the remainder is a table", function()
	-- local b = setmetatable({}, { __add = function() return 55 end })
	-- local a = setmetatable({}, { __mod = function() return b end })
	-- return (a % 3) + 10
	local mod = chunk({
		{ Op.GETUPV, 1, 1, 0 },        -- R1 = upvalue 1 (b)
		{ Op.RET, 1, 2, 0 },
	}, {}, { numRegs = 2, upvalues = { 2 } })
	local add = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 55
		{ Op.RET, 1, 2, 0 },
	}, { 55 }, { numParams = 2, numRegs = 2 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = a
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = b
		{ Op.CLOSURE, 4, 4, 0 },       -- R4 = __add function (captures nothing)
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = mt for b
		{ Op.SETFIELD, 3, 4, 5 },      -- R3[K[5] = "__add"] = R4
		{ Op.GETFIELD, 4, 0, 1 },      -- R4 = _G["setmetatable"]
		{ Op.MOVE, 5, 2, 0 },
		{ Op.MOVE, 6, 3, 0 },
		{ Op.CALL, 4, 3, 1 },          -- setmetatable(b, mt)
		{ Op.CLOSURE, 4, 2, 0 },       -- R4 = __mod function (captures R2 = b)
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = mt for a
		{ Op.SETFIELD, 3, 4, 3 },      -- R3[K[3] = "__mod"] = R4
		{ Op.GETFIELD, 4, 0, 1 },      -- R4 = _G["setmetatable"]
		{ Op.MOVE, 5, 1, 0 },
		{ Op.MOVE, 6, 3, 0 },
		{ Op.CALL, 4, 3, 1 },          -- setmetatable(a, mt)
		{ Op.MODKADDK, 7, 1, 6 + 7 * 16 },   -- R7 = (a % K[6]) + K[7]
		{ Op.RET, 7, 2, 0 },
	}, { "setmetatable", mod, "__mod", add, "__add", 3, 10 }, { numRegs = 8 })
	test.equal(protoOut(proto), "55")
end)

test.it("MODKADDK reports a non-numeric operand", function()
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = {} with no __mod
		{ Op.MODKADDK, 2, 1, 2 + 3 * 16 },
		{ Op.RET, 2, 2, 0 },
	}, { 0, 3, 10 }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to perform arithmetic on a non-number")
end)

test.it("MULKMODK folds a multiply and a modulo", function()
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 5
		{ Op.MULKMODK, 1, 1, 2 + 3 * 16 },  -- (R1 * K[2]) % K[3] = 15 % 7
		{ Op.RET, 1, 2, 0 },
	}, { 5, 3, 7 }, { numRegs = 3 })
	test.equal(protoOut(proto), "1")
end)

test.it("MULKMODK takes __mul for the first step", function()
	local mul = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 15 }, { numParams = 2, numRegs = 3 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },
		{ Op.CLOSURE, 4, 1, 0 },
		{ Op.NEWTAB, 3, 0, 2 },
		{ Op.SETFIELD, 3, 4, 2 },      -- R3["__mul"] = R4
		{ Op.GETFIELD, 5, 0, 3 },      -- R5 = setmetatable
		{ Op.MOVE, 6, 1, 0 },
		{ Op.MOVE, 7, 3, 0 },
		{ Op.CALL, 5, 3, 1 },
		{ Op.MULKMODK, 2, 1, 4 + 5 * 16 },   -- (t * K[4]) % K[5]
		{ Op.RET, 2, 2, 0 },
	}, { mul, "__mul", "setmetatable", 3, 7 }, { numRegs = 8 })
	test.equal(protoOut(proto), "1")
end)

test.it("EQKJF writes the boolean and falls through when equal", function()
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 7
		{ Op.EQKJF, 1, 2, 1 },         -- R1 = R1 == K[2]; false would skip the next
		{ Op.LOADK, 3, 3, 0 },         -- reached only when equal
		{ Op.RET, 1, 2, 0 },
	}, { 7, 7, 1 }, { numRegs = 4 })
	test.equal(protoOut(proto), "true")
end)

test.it("EQKJF jumps when the comparison is false", function()
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 7
		{ Op.EQKJF, 1, 2, 1 },         -- 7 == 8 is false: skip the next op
		{ Op.LOADK, 1, 3, 0 },         -- dead when the jump is taken
		{ Op.RET, 1, 2, 0 },
	}, { 7, 8, 99 }, { numRegs = 4 })
	test.equal(protoOut(proto), "false")
end)

test.it("EQKJF compares strings by identity and never coerces", function()
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = "ab"
		{ Op.EQKJF, 1, 2, 1 },         -- same interned string: equal
		{ Op.RET, 1, 2, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { "ab", "ab" }, { numRegs = 3 })
	test.equal(protoOut(proto), "true")
	-- "7" == 7 is false in Lua: no string/number coercion for equality.
	local proto2 = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = "7"
		{ Op.EQKJF, 1, 2, 1 },
		{ Op.RET, 1, 2, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { "7", 7 }, { numRegs = 3 })
	test.equal(protoOut(proto2), "false")
end)

test.it("EQKJF compares a table against a constant without __eq", function()
	-- Lua only reaches __eq when both sides are tables, and a constant never is
	-- one, so the metamethod must not run: make it raise if it ever does.
	local boom = chunk({
		{ Op.GETFIELD, 1, 0, 1 },      -- R1 = _G["error"]
		{ Op.LOADK, 2, 2, 0 },
		{ Op.CALL, 1, 2, 1 },
		{ Op.RET, 1, 2, 0 },
	}, { "error", "eq must not run" }, { numParams = 2, numRegs = 4 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = the table
		{ Op.CLOSURE, 4, 1, 0 },       -- R4 = the __eq that raises
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = mt
		{ Op.SETFIELD, 3, 4, 2 },      -- R3[K[2] = "__eq"] = R4
		{ Op.GETFIELD, 4, 0, 3 },      -- R4 = setmetatable
		{ Op.MOVE, 5, 1, 0 },
		{ Op.MOVE, 6, 3, 0 },
		{ Op.CALL, 4, 3, 1 },          -- setmetatable(R1, R3)
		{ Op.EQKJF, 1, 4, 1 },         -- R1 = (R1 == K[4] = 0)
		{ Op.RET, 1, 2, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { boom, "__eq", "setmetatable", 0 }, { numRegs = 8 })
	test.equal(protoOut(proto), "false")
end)

test.it("MODKADDK works as a jump target", function()
	-- for i = 1, 3 do v = (v % 3) + 1 end
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 0, the value
		{ Op.LOADK, 2, 2, 0 },         -- R2 = 0, the counter
		{ Op.MODKADDK, 1, 1, 3 + 4 * 16 },   -- (target) R1 = (R1 % K[3]) + K[4]
		{ Op.ADDK, 2, 2, 5 },          -- counter = counter + 1
		{ Op.LTK, 6, 2, 6 },           -- R6 = counter < 3
		{ Op.JT, 6, -4, 0 },           -- back to the MODKADDK
		{ Op.RET, 1, 2, 0 },
	}, { 0, 0, 3, 1, 1, 3 }, { numRegs = 7 })
	test.equal(protoOut(proto), "3")
end)

-- ----------------------------------------------------------------------------
-- CALLG1's type() fast path
-- ----------------------------------------------------------------------------

test.it("CALLG1 answers type() without a call", function()
	-- The global is the registered native, so the handler answers directly.
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7
		{ Op.CALLG1, 1, 2, 2 },        -- R1 = _G[K[2] = "type"]; R2 = R2; 1/1
		{ Op.RET, 1, 2, 0 },
	}, { 7, "type" }, { numRegs = 4 })
	test.equal(protoOut(proto), "number")
end)

test.it("CALLG1 answers type() for every value kind", function()
	for _, case in ipairs({
		{ "1", "number" }, { "\"s\"", "string" }, { "nil", "nil" },
		{ "true", "boolean" }, { "{}", "table" }, { "print", "function" },
	}) do
		local src = "local v = " .. case[1] .. "\nreturn type(v)"
		test.equal(out(src), case[2], case[1])
	end
end)

test.it("a rebound type is still called through CALLG1", function()
	-- _G.type is replaced by a Lua function; the fast path must not fire.
	local fake = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = "custom"
		{ Op.RET, 1, 2, 0 },
	}, { "custom" }, { numParams = 1, numRegs = 2 })
	local proto = chunk({
		{ Op.CLOSURE, 3, 1, 0 },       -- R3 = the replacement
		{ Op.SETFIELD, 0, 3, 2 },      -- _G[K[2] = "type"] = R3
		{ Op.LOADK, 2, 3, 0 },         -- R2 = 7
		{ Op.CALLG1, 1, 2, 2 },        -- R1 = _G["type"](R2) -- the fake runs
		{ Op.RET, 1, 2, 0 },
	}, { fake, "type", 7 }, { numRegs = 4 })
	test.equal(protoOut(proto), "custom")
end)

test.it("a wrapped type still runs the wrapper", function()
	-- _G.type is a Closure that forwards to the real type(); the CALLG1 site
	-- must call it, so the wrapper's extra behaviour is visible.
	local wrap = chunk({
		{ Op.MOVE, 2, 1, 0 },          -- R2 = the argument, out of R1's way
		{ Op.GETUPV, 1, 1, 0 },        -- R1 = upvalue 1 (the real type)
		{ Op.CALL, 1, 2, 2 },          -- R1 = type(R2)
		{ Op.GETUPV, 2, 2, 0 },        -- R2 = upvalue 2 ("wrapped:")
		{ Op.CONCAT, 3, 2, 1 },        -- R3 = "wrapped:" .. R1
		{ Op.RET, 3, 2, 0 },
	}, { "wrapped:" }, { numParams = 1, numRegs = 4, upvalues = { 3, 4 } })
	local proto = chunk({
		{ Op.GETFIELD, 3, 0, 1 },      -- R3 = _G[K[1] = "type"], the real one
		{ Op.LOADK, 4, 2, 0 },         -- R4 = K[2] = "wrapped:"
		{ Op.CLOSURE, 5, 3, 0 },       -- R5 = the wrapper (K[3]), captures R3/R4
		{ Op.SETFIELD, 0, 5, 4 },      -- _G[K[4] = "type"] = R5
		{ Op.LOADK, 2, 5, 0 },         -- R2 = K[5] = 7
		{ Op.CALLG1, 1, 4, 2 },        -- R1 = _G["type"](R2) -> the wrapper
		{ Op.RET, 1, 2, 0 },
	}, { "type", "wrapped:", wrap, "type", 7 }, { numRegs = 6 })
	test.equal(protoOut(proto), "wrapped:number")
end)

test.it("CALLG1 with a rebound native calls it", function()
	-- _G.type = tostring: a different native, so the call happens normally.
	local proto = chunk({
		{ Op.GETFIELD, 3, 0, 1 },      -- R3 = tostring
		{ Op.SETFIELD, 0, 3, 2 },      -- _G["type"] = tostring
		{ Op.LOADK, 2, 3, 0 },         -- R2 = 42
		{ Op.CALLG1, 1, 2, 2 },        -- R1 = _G["type"](R2) = tostring(42)
		{ Op.RET, 1, 2, 0 },
	}, { "tostring", "type", 42 }, { numRegs = 4 })
	test.equal(protoOut(proto), "42")
end)

test.it("CALLG1 reports a rebound non-function type", function()
	local proto = chunk({
		{ Op.LOADK, 3, 1, 0 },         -- R3 = 42
		{ Op.SETFIELD, 0, 3, 2 },      -- _G["type"] = 42
		{ Op.LOADK, 2, 3, 0 },
		{ Op.CALLG1, 1, 2, 2 },        -- R1 = _G["type"](R2)
		{ Op.RET, 1, 2, 0 },
	}, { 42, "type", 7 }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to call a non-function value")
end)

-- ----------------------------------------------------------------------------
-- ADDLOOP: `s = s + i` as the numeric-for body, fused with the back edge
-- ----------------------------------------------------------------------------

--- `local s = 0; for i = from, to, step do s = s + i end; return s` as raw ops:
--- R1 = sum, R2 = counter, R3 = limit, R4 = step, ADDLOOP at op 6.
---@param from number
---@param to number
---@param step number
---@return lj.Proto
local function addLoop(from, to, step)
	return chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 0
		{ Op.LOADK, 2, 2, 0 },         -- R2 = from
		{ Op.LOADK, 3, 3, 0 },         -- R3 = to
		{ Op.LOADK, 4, 4, 0 },         -- R4 = step
		{ Op.FPREP, 2, 1, 0 },         -- if the range is empty, skip the body
		{ Op.ADDLOOP, 1, 2, -1 },      -- R1 = R1 + R2; control at R2..R4; back to itself
		{ Op.RET, 1, 2, 0 },
	}, { 0, from, to, step }, { numRegs = 5 })
end

test.it("ADDLOOP accumulates a numeric for body", function()
	test.equal(protoOut(addLoop(1, 3, 1)), "6")     -- 1+2+3
end)

test.it("ADDLOOP handles a positive step", function()
	test.equal(protoOut(addLoop(1, 7, 3)), "12")    -- 1+4+7
end)

test.it("ADDLOOP handles a negative step", function()
	test.equal(protoOut(addLoop(5, 1, -1)), "15")   -- 5+4+3+2+1
	test.equal(protoOut(addLoop(9, 3, -3)), "18")   -- 9+6+3
end)

test.it("ADDLOOP runs zero iterations for an empty range", function()
	test.equal(protoOut(addLoop(1, 0, 1)), "0")
	test.equal(protoOut(addLoop(1, 5, -1)), "0")
end)

test.it("ADDLOOP takes the arithmetic metamethod", function()
	-- R1 starts as a table whose __add returns 7, so the first iteration goes
	-- through the metamethod and the loop then keeps adding numerically.
	local add = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 7 }, { numParams = 2, numRegs = 2 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = the accumulator table
		{ Op.CLOSURE, 6, 1, 0 },       -- R6 = __add
		{ Op.NEWTAB, 5, 0, 2 },        -- R5 = mt
		{ Op.SETFIELD, 5, 6, 2 },      -- R5[K[2] = "__add"] = R6
		{ Op.GETFIELD, 6, 0, 3 },      -- R6 = _G["setmetatable"]
		{ Op.MOVE, 7, 1, 0 },
		{ Op.MOVE, 8, 5, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(R1, R5)
		{ Op.LOADK, 2, 4, 0 },         -- R2 = 1
		{ Op.LOADK, 3, 5, 0 },         -- R3 = 2
		{ Op.LOADK, 4, 6, 0 },         -- R4 = 1
		{ Op.FPREP, 2, 1, 0 },
		{ Op.ADDLOOP, 1, 2, -1 },
		{ Op.RET, 1, 2, 0 },
	}, { add, "__add", "setmetatable", 1, 2, 1 }, { numRegs = 9 })
	-- iteration 1: __add -> 7, counter 1 -> 2; iteration 2: 7 + 2 = 9, exit.
	test.equal(protoOut(proto), "9")
end)

test.it("ADDLOOP reports a non-numeric accumulator without a metamethod", function()
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = {} with no __add
		{ Op.LOADK, 2, 1, 0 },
		{ Op.LOADK, 3, 2, 0 },
		{ Op.LOADK, 4, 3, 0 },
		{ Op.FPREP, 2, 1, 0 },
		{ Op.ADDLOOP, 1, 2, -1 },
		{ Op.RET, 1, 2, 0 },
	}, { 1, 3, 1 }, { numRegs = 5 })
	test.includes(protoError(proto), "attempt to perform arithmetic on a non-number")
end)

test.it("ADDLOOP stays correct once the loop is hot", function()
	-- 300 iterations cross the region-compile threshold, so the back edge runs
	-- the region dispatch (and whatever the JIT makes of ADDLOOP) and still
	-- completes with the interpreter's answer.
	local sum = 0
	for i = 1, 300 do sum = sum + i end
	test.equal(protoOut(addLoop(1, 300, 1)), tostring(sum))
end)

-- ----------------------------------------------------------------------------
-- TYPEEQ: `type(v) == K[k]` with the branch, and its cached global `type`
-- ----------------------------------------------------------------------------

--- `local v = <value>; if type(v) == K[k] then return 111 else return false end`
--- as raw ops: returns 111 when the comparison holds, otherwise the bool.
---@param valueOps table[]  ops that place the value in R2
---@param kname number      constant index of the compared type name
---@param constants any[]
local function typeEqChunk(valueOps, kname, constants)
	local ops = { { Op.LOADK, 2, 1, 0 } }   -- R2 = K[1], the value under test
	for _, op in ipairs(valueOps) do ops[#ops + 1] = op end
	ops[#ops + 1] = { Op.TYPEEQ, 1, 2, kname + 1 * 16 }  -- false skips one op
	ops[#ops + 1] = { Op.LOADK, 1, 3, 0 }                -- reached when it matched
	ops[#ops + 1] = { Op.RET, 1, 2, 0 }
	return chunk(ops, constants, { numRegs = 4 })
end

test.it("TYPEEQ matches every native type name", function()
	-- Each case loads the value from K[idx] (0 is nil) and compares against K[2].
	local cases = {
		{ 1, "number", 1 }, { "s", "string", 1 }, { nil, "nil", 0 },
		{ true, "boolean", 1 }, { false, "boolean", 1 },
	}
	for _, case in ipairs(cases) do
		local proto = chunk({
			{ Op.LOADK, 2, case[3], 0 },
			{ Op.TYPEEQ, 1, 2, 2 + 1 * 16 },
			{ Op.LOADK, 1, 3, 0 },     -- reached only when the name matched
			{ Op.RET, 1, 2, 0 },
		}, { case[1] or false, case[2], 111 }, { numRegs = 4 })
		test.equal(protoOut(proto), "111", tostring(case[1]))
	end
end)

test.it("TYPEEQ falls through when the name does not match", function()
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7
		{ Op.TYPEEQ, 1, 2, 3 + 1 * 16 },   -- compared with K[3] = "string"
		{ Op.LOADK, 1, 2, 0 },         -- skipped
		{ Op.RET, 1, 2, 0 },
	}, { 7, 111, "string" }, { numRegs = 4 })
	test.equal(protoOut(proto), "false")
end)

test.it("TYPEEQ compares tables and functions too", function()
	local fn = chunk({ { Op.RET, 0, 1, 0 } }, {}, { numRegs = 2 })
	local tableCase = chunk({
		{ Op.NEWTAB, 2, 0, 1 },        -- R2 = {}
		{ Op.TYPEEQ, 1, 2, 1 + 1 * 16 },   -- K[1] = "table"
		{ Op.LOADK, 1, 2, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { "table", 111 }, { numRegs = 4 })
	test.equal(protoOut(tableCase), "111")
	local fnCase = chunk({
		{ Op.CLOSURE, 2, 1, 0 },
		{ Op.TYPEEQ, 1, 2, 2 + 1 * 16 },   -- K[2] = "function"
		{ Op.LOADK, 1, 3, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { fn, "function", 111 }, { numRegs = 4 })
	test.equal(protoOut(fnCase), "111")
end)

test.it("TYPEEQ calls a rebound Lua type", function()
	-- _G.type = function() return "custom" end; the comparison then sees it.
	local fake = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { "custom" }, { numParams = 1, numRegs = 2 })
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7
		{ Op.CLOSURE, 3, 2, 0 },       -- R3 = the fake type
		{ Op.SETFIELD, 0, 3, 3 },      -- _G[K[3] = "type"] = R3
		{ Op.TYPEEQ, 1, 2, 4 + 1 * 16 },   -- K[4] = "custom"
		{ Op.LOADK, 1, 5, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 7, fake, "type", "custom", 111 }, { numRegs = 5 })
	test.equal(protoOut(proto), "111")
end)

test.it("TYPEEQ calls a rebound native type", function()
	-- _G.type = tostring: type(7) becomes "7", which matches K[4].
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7
		{ Op.GETFIELD, 3, 0, 2 },      -- R3 = tostring
		{ Op.SETFIELD, 0, 3, 3 },      -- _G["type"] = tostring
		{ Op.TYPEEQ, 1, 2, 4 + 1 * 16 },   -- K[4] = "7"
		{ Op.LOADK, 1, 5, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 7, "tostring", "type", "7", 111 }, { numRegs = 5 })
	test.equal(protoOut(proto), "111")
end)

test.it("TYPEEQ drops its cache when the global is rebound", function()
	-- A TYPEEQ first warms the cache with the registered native; the rebind then
	-- has to be seen (globalsVersion), so the second comparison uses the fake.
	local fake = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { "custom" }, { numParams = 1, numRegs = 2 })
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7
		{ Op.TYPEEQ, 3, 2, 2 + 1 * 16 },   -- warms the cache: "number"
		{ Op.CLOSURE, 4, 3, 0 },       -- R4 = the fake
		{ Op.SETFIELD, 0, 4, 4 },      -- _G["type"] = the fake
		{ Op.TYPEEQ, 5, 2, 5 + 1 * 16 },   -- K[5] = "custom": only true if seen
		{ Op.LOADK, 1, 6, 0 },         -- 111 when the second comparison matched
		{ Op.RET, 1, 2, 0 },
	}, { 7, "number", fake, "type", "custom", 111 }, { numRegs = 6 })
	test.equal(protoOut(proto), "111")
end)

test.it("TYPEEQ drops its cache when rawset rebinds the global", function()
	local fake = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { "custom" }, { numParams = 1, numRegs = 2 })
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7
		{ Op.TYPEEQ, 3, 2, 2 + 1 * 16 },   -- warms the cache
		{ Op.CLOSURE, 4, 3, 0 },       -- R4 = the fake
		{ Op.GETFIELD, 5, 0, 5 },      -- R5 = K[5] = "rawset" 
		{ Op.MOVE, 6, 0, 0 },          -- R6 = _G
		{ Op.LOADK, 7, 4, 0 },         -- R7 = K[4] = "type"
		{ Op.MOVE, 8, 4, 0 },          -- R8 = the fake (third argument)
		{ Op.CALL, 5, 4, 1 },          -- rawset(_G, "type", fake)
		{ Op.TYPEEQ, 1, 2, 6 + 1 * 16 },   -- K[6] = "custom"
		{ Op.LOADK, 1, 7, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 7, "number", fake, "type", "rawset", "custom", 111 }, { numRegs = 9 })
	test.equal(protoOut(proto), "111")
end)

test.it("TYPEEQ follows an __index type on the globals table", function()
	-- _G.type = nil, then setmetatable(_G, { __index = { type = fake } }): the
	-- resolution must go through the metatable and call the fake.
	local fake = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { "custom" }, { numParams = 1, numRegs = 2 })
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7
		{ Op.LOADK, 9, 0, 0 },         -- R9 = nil (K[0])
		{ Op.SETFIELD, 0, 9, 4 },      -- _G[K[4] = "type"] = nil
		{ Op.CLOSURE, 4, 3, 0 },       -- R4 = the fake
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = the __index table
		{ Op.SETFIELD, 3, 4, 4 },      -- R3["type"] = fake
		{ Op.NEWTAB, 5, 0, 2 },        -- R5 = the metatable
		{ Op.SETFIELD, 5, 3, 5 },      -- R5["__index"] = R3
		{ Op.GETFIELD, 6, 0, 6 },      -- R6 = setmetatable
		{ Op.MOVE, 7, 0, 0 },          -- R7 = _G
		{ Op.MOVE, 8, 5, 0 },          -- R8 = the metatable
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(_G, R5)
		{ Op.TYPEEQ, 1, 2, 7 + 1 * 16 },   -- K[7] = "custom"
		{ Op.LOADK, 1, 8, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 7, "number", fake, "type", "__index", "setmetatable", "custom", 111 },
		{ numRegs = 10 })
	test.equal(protoOut(proto), "111")
end)

test.it("TYPEEQ reports a removed global type", function()
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7
		{ Op.SETFIELD, 0, 2, 2 },      -- _G[K[2] = "type"] = R2 = 7 (not a function)
		{ Op.TYPEEQ, 1, 2, 3 + 0 * 16 },   -- false lands on the RET (in range)
		{ Op.RET, 1, 2, 0 },
	}, { 7, "type", "number" }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to call a non-function value")
end)

test.it("TYPEEQ works as a jump target", function()
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7
		{ Op.JMP, 0, 1, 0 },           -- forward, landing on the TYPEEQ
		{ Op.RET, 1, 2, 0 },           -- dead
		{ Op.TYPEEQ, 1, 2, 2 + 1 * 16 },   -- (target) "number": matches
		{ Op.LOADK, 1, 3, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 7, "number", 111 }, { numRegs = 4 })
	test.equal(protoOut(proto), "111")
end)

-- ----------------------------------------------------------------------------
-- TABADD: `s = s + t[i]` in one op, and LTKJF / LEKJF for a dead comparison
-- ----------------------------------------------------------------------------

test.it("TABADD adds an array element", function()
	local proto = chunk({
		{ Op.LOADK, 4, 1, 0 },         -- R4 = 10
		{ Op.LOADK, 5, 2, 0 },         -- R5 = 20
		{ Op.NEWTAB, 2, 2, 0 },        -- R2 = {}
		{ Op.SETLISTK, 2, 4, 2 },      -- R2[1..2] = R4, R5
		{ Op.LOADK, 1, 3, 0 },         -- R1 = 0
		{ Op.LOADK, 3, 4, 0 },         -- R3 = 1
		{ Op.TABADD, 1, 2, 3 },        -- R1 = R1 + R2[R3] = 10
		{ Op.LOADK, 3, 5, 0 },         -- R3 = 2
		{ Op.TABADD, 1, 2, 3 },        -- R1 = 10 + 20
		{ Op.RET, 1, 2, 0 },
	}, { 10, 20, 0, 1, 2 }, { numRegs = 6 })
	test.equal(protoOut(proto), "30")
end)

test.it("TABADD adds a hash element", function()
	local proto = chunk({
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = {}
		{ Op.LOADK, 3, 1, 0 },         -- R3 = "x"
		{ Op.LOADK, 4, 2, 0 },         -- R4 = 5
		{ Op.SETTAB, 2, 3, 4 },        -- R2[R3] = 5
		{ Op.LOADK, 1, 3, 0 },         -- R1 = 1
		{ Op.TABADD, 1, 2, 3 },        -- R1 = 1 + 5
		{ Op.RET, 1, 2, 0 },
	}, { "x", 5, 1 }, { numRegs = 5 })
	test.equal(protoOut(proto), "6")
end)

test.it("TABADD takes __index for the lookup", function()
	local proto = chunk({
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = the instance
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = the __index table
		{ Op.LOADK, 3, 2, 0 },         -- R3 = K[2] = "v"
		{ Op.LOADK, 5, 3, 0 },         -- R5 = K[3] = 41
		{ Op.SETTAB, 4, 3, 5 },        -- R4["v"] = 41
		{ Op.NEWTAB, 5, 0, 2 },        -- R5 = the metatable
		{ Op.SETFIELD, 5, 4, 4 },      -- R5[K[4] = "__index"] = R4
		{ Op.GETFIELD, 6, 0, 5 },      -- R6 = _G[K[5] = "setmetatable"]
		{ Op.MOVE, 7, 2, 0 },
		{ Op.MOVE, 8, 5, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(R2, R5)
		{ Op.LOADK, 1, 6, 0 },         -- R1 = K[6] = 1
		{ Op.TABADD, 1, 2, 3 },        -- R1 = 1 + (R2[R3] via __index)
		{ Op.RET, 1, 2, 0 },
	}, { 0, "v", 41, "__index", "setmetatable", 1 }, { numRegs = 9 })
	test.equal(protoOut(proto), "42")
end)

test.it("TABADD takes __add on the accumulator", function()
	local add = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 100 }, { numParams = 2, numRegs = 2 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = the accumulator table
		{ Op.CLOSURE, 4, 1, 0 },       -- R4 = __add
		{ Op.NEWTAB, 3, 0, 2 },
		{ Op.SETFIELD, 3, 4, 2 },      -- mt["__add"] = R4
		{ Op.GETFIELD, 5, 0, 3 },      -- R5 = setmetatable
		{ Op.MOVE, 6, 1, 0 },
		{ Op.MOVE, 7, 3, 0 },
		{ Op.CALL, 5, 3, 1 },
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = { k = 1 }
		{ Op.LOADK, 3, 4, 0 },         -- R3 = "k"
		{ Op.LOADK, 4, 5, 0 },         -- R4 = 1
		{ Op.SETTAB, 2, 3, 4 },
		{ Op.TABADD, 1, 2, 3 },        -- R1 = R1 + R2["k"] via __add
		{ Op.RET, 1, 2, 0 },
	}, { add, "__add", "setmetatable", "k", 1 }, { numRegs = 8 })
	test.equal(protoOut(proto), "100")
end)

test.it("TABADD reports a missing key as an arithmetic error", function()
	local proto = chunk({
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = {}
		{ Op.LOADK, 3, 1, 0 },         -- R3 = "nope"
		{ Op.LOADK, 1, 2, 0 },         -- R1 = 1
		{ Op.TABADD, 1, 2, 3 },        -- 1 + nil
		{ Op.RET, 1, 2, 0 },
	}, { "nope", 1 }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to perform arithmetic on a non-number")
end)

test.it("TABADD reports the index error before any arithmetic", function()
	-- R2 is a number, so the lookup must fail first even though R1 is a table
	-- that would raise an arithmetic error later.
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = {} (no __add)
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 7, not a table
		{ Op.LOADK, 3, 2, 0 },         -- R3 = 1
		{ Op.TABADD, 1, 2, 3 },
		{ Op.RET, 1, 2, 0 },
	}, { 7, 1 }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to index a non-table value")
end)

test.it("TABADD works as a back-edge target", function()
	-- local v = {1,2,3}; local s = 0; for i = 1, 3 do s = s + v[i] end
	-- FPREP/FFLOOP own the counter, so the body only indexes with it.
	local proto = chunk({
		{ Op.LOADK, 4, 1, 0 },
		{ Op.LOADK, 5, 2, 0 },
		{ Op.LOADK, 6, 3, 0 },
		{ Op.NEWTAB, 2, 3, 0 },        -- R2 = {1,2,3}
		{ Op.SETLISTK, 2, 4, 3 },
		{ Op.LOADK, 1, 4, 0 },         -- R1 = 0 (sum)
		{ Op.LOADK, 7, 1, 0 },         -- R7 = 1 (counter)
		{ Op.LOADK, 8, 3, 0 },         -- R8 = 3 (limit)
		{ Op.LOADK, 9, 1, 0 },         -- R9 = 1 (step)
		{ Op.FPREP, 7, 1, 0 },
		{ Op.TABADD, 1, 2, 7 },        -- (target) R1 = R1 + R2[R7]
		{ Op.FFLOOP, 7, -2, 0 },       -- back to the TABADD
		{ Op.RET, 1, 2, 0 },
	}, { 1, 2, 3, 0 }, { numRegs = 10 })
	test.equal(protoOut(proto), "6")
end)

test.it("LTKJF branches on a number comparison and writes nothing", function()
	-- `if not (R1 < K[2]) then skip the marker end`: false jumps.
	local function case(value, name, want)
		local proto = chunk({
			{ Op.LOADK, 1, 1, 0 },     -- R1 = value
			{ Op.LTKJF, 1, 2, 1 },     -- if not (R1 < K[2]) skip one instruction
			{ Op.LOADK, 2, 3, 0 },     -- marker: K[3] = 111
			{ Op.RET, 2, 2, 0 },       -- returns the marker or... R2 is unset when skipped
		}, { value, name, 111 }, { numRegs = 3 })
		return protoOut(proto)
	end
	test.equal(case(5, 10), "111")              -- 5 < 10: falls through
	test.equal(case(50, 10), "nil")             -- 50 < 10 is false: skipped
end)

test.it("LTKJF does not overwrite its operand", function()
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 5
		{ Op.LTKJF, 1, 2, 1 },         -- 5 < 10: no jump, R1 must stay 5
		{ Op.RET, 1, 2, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 5, 10 }, { numRegs = 3 })
	test.equal(protoOut(proto), "5")
end)

test.it("LTKJF compares strings", function()
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = "abc"
		{ Op.LTKJF, 1, 2, 1 },         -- "abc" < "abd"
		{ Op.LOADK, 2, 3, 0 },
		{ Op.RET, 2, 2, 0 },
	}, { "abc", "abd", 111 }, { numRegs = 3 })
	test.equal(protoOut(proto), "111")
end)

test.it("LTKJF takes the __lt metamethod", function()
	local lt = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { true }, { numParams = 2, numRegs = 2 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = the table
		{ Op.CLOSURE, 4, 1, 0 },       -- R4 = __lt
		{ Op.NEWTAB, 3, 0, 2 },
		{ Op.SETFIELD, 3, 4, 2 },      -- mt["__lt"] = R4
		{ Op.GETFIELD, 5, 0, 3 },      -- R5 = setmetatable
		{ Op.MOVE, 6, 1, 0 },
		{ Op.MOVE, 7, 3, 0 },
		{ Op.CALL, 5, 3, 1 },
		{ Op.LTKJF, 1, 4, 1 },         -- if not (t < K[4] = 5) skip
		{ Op.LOADK, 2, 5, 0 },
		{ Op.RET, 2, 2, 0 },
	}, { lt, "__lt", "setmetatable", 5, 111 }, { numRegs = 8 })
	test.equal(protoOut(proto), "111")
end)

test.it("LEKJF branches on <= including equality", function()
	local function case(value, limit)
		local proto = chunk({
			{ Op.LOADK, 1, 1, 0 },
			{ Op.LEKJF, 1, 2, 1 },
			{ Op.LOADK, 2, 3, 0 },
			{ Op.RET, 2, 2, 0 },
		}, { value, limit, 111 }, { numRegs = 3 })
		return protoOut(proto)
	end
	test.equal(case(5, 5), "111")    -- equal counts as <=
	test.equal(case(6, 5), "nil")    -- 6 <= 5 is false: skipped
	test.equal(case(4, 5), "111")
end)

test.it("LEKJF works as a back-edge target", function()
	-- local i = 0; while i <= 2 do i = i + 1 end  (LEKJF as the loop test)
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 0
		{ Op.LEKJF, 1, 2, 2 },         -- (head) if not (R1 <= 2) skip body+jump
		{ Op.ADDK, 1, 1, 3 },          -- R1 = R1 + 1
		{ Op.JMP, 0, -3, 0 },          -- back to the LEKJF
		{ Op.RET, 1, 2, 0 },
	}, { 0, 2, 1 }, { numRegs = 3 })
	test.equal(protoOut(proto), "3")
end)

-- ----------------------------------------------------------------------------
-- MULSETTAB: `t[i] = i * k` in one op
-- ----------------------------------------------------------------------------

test.it("MULSETTAB fills an array with scaled keys", function()
	-- for i = 1, 3 do t[i] = i * 2 end; return t[1] + t[2] + t[3]
	local proto = chunk({
		{ Op.NEWTAB, 1, 3, 0 },        -- R1 = the table
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 1 (key)
		{ Op.MULSETTAB, 1, 2, 2 },     -- R1[R2] = R2 * K[2] = 2
		{ Op.LOADK, 2, 2, 0 },         -- R2 = 2
		{ Op.MULSETTAB, 1, 2, 2 },     -- R1[2] = 4
		{ Op.LOADK, 2, 3, 0 },         -- R2 = 3
		{ Op.MULSETTAB, 1, 2, 2 },     -- R1[3] = 6
		{ Op.LOADK, 3, 1, 0 },
		{ Op.GETTAB, 4, 1, 3 },        -- R4 = R1[1]
		{ Op.LOADK, 3, 2, 0 },
		{ Op.GETTAB, 5, 1, 3 },        -- R5 = R1[2]
		{ Op.ADD, 4, 4, 5 },
		{ Op.LOADK, 3, 3, 0 },
		{ Op.GETTAB, 5, 1, 3 },        -- R5 = R1[3]
		{ Op.ADD, 4, 4, 5 },
		{ Op.RET, 4, 2, 0 },
	}, { 1, 2, 3 }, { numRegs = 6 })
	test.equal(protoOut(proto), "12")
end)

test.it("MULSETTAB takes __mul for the value", function()
	-- t[k] = k * 3 with k a table whose __mul returns 77
	local mul = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 77 }, { numParams = 2, numRegs = 2 })
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = the target table
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = the key/value table
		{ Op.CLOSURE, 4, 1, 0 },       -- R4 = __mul
		{ Op.NEWTAB, 3, 0, 2 },
		{ Op.SETFIELD, 3, 4, 2 },      -- mt["__mul"] = R4
		{ Op.GETFIELD, 5, 0, 3 },      -- R5 = setmetatable
		{ Op.MOVE, 6, 2, 0 },
		{ Op.MOVE, 7, 3, 0 },
		{ Op.CALL, 5, 3, 1 },          -- setmetatable(R2, mt)
		{ Op.MULSETTAB, 1, 2, 4 },     -- R1[R2] = R2 * K[4] = 77 via __mul
		{ Op.GETTAB, 3, 1, 2 },        -- R3 = R1[R2]
		{ Op.RET, 3, 2, 0 },
	}, { mul, "__mul", "setmetatable", 3 }, { numRegs = 8 })
	test.equal(protoOut(proto), "77")
end)

test.it("MULSETTAB honors __newindex", function()
	-- The store must go through the target's __newindex, with the multiplied
	-- value as the third argument.
	-- newindex calls the handler as (table, key, value), so the log table goes
	-- to R4 to stay out of the parameters' way.
	local handler = chunk({
		{ Op.GETUPV, 4, 1, 0 },        -- R4 = the captured log table
		{ Op.SETTAB, 4, 2, 3 },        -- log[key] = value
		{ Op.RET, 0, 1, 0 },
	}, {}, { numParams = 3, numRegs = 5, upvalues = { 3 } })
	local proto = chunk({
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = the log table (captured)
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = the target table
		{ Op.CLOSURE, 5, 1, 0 },       -- R5 = the __newindex handler
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = the metatable
		{ Op.SETFIELD, 4, 5, 2 },      -- mt["__newindex"] = R5
		{ Op.GETFIELD, 6, 0, 3 },      -- R6 = setmetatable
		{ Op.MOVE, 7, 1, 0 },
		{ Op.MOVE, 8, 4, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(R1, mt)
		{ Op.LOADK, 2, 4, 0 },         -- R2 = K[4] = 5 (the key)
		{ Op.MULSETTAB, 1, 2, 5 },     -- R1[5] = 5 * K[5] = 15, via __newindex
		{ Op.LOADK, 4, 4, 0 },         -- R4 = 5
		{ Op.GETTAB, 9, 3, 4 },        -- R9 = log[5]
		{ Op.RET, 9, 2, 0 },
	}, { handler, "__newindex", "setmetatable", 5, 3 }, { numRegs = 10 })
	test.equal(protoOut(proto), "15")
end)

test.it("MULSETTAB reports a non-table target", function()
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 7, not a table
		{ Op.LOADK, 2, 2, 0 },         -- R2 = 3
		{ Op.MULSETTAB, 1, 2, 2 },     -- R1[R2] = R2 * K[2]
		{ Op.RET, 1, 2, 0 },
	}, { 7, 3 }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to index a non-table value")
end)

test.it("MULSETTAB multiplies before it stores", function()
	-- Both sides would fail; the arithmetic error must come first, so a
	-- non-numeric key raises the MUL error even though R1 is not a table.
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- R1 = 7 (not a table)
		{ Op.LOADK, 2, 2, 0 },         -- R2 = "x" (not a number)
		{ Op.MULSETTAB, 1, 2, 3 },     -- "x" * K[3]
		{ Op.RET, 1, 2, 0 },
	}, { 7, "x", 3 }, { numRegs = 4 })
	test.includes(protoError(proto), "attempt to perform arithmetic on a non-number")
end)

test.it("MULSETTAB works as a back-edge target", function()
	-- for i = 1, 3 do t[i] = i * 2 end; return t[3]
	local proto = chunk({
		{ Op.NEWTAB, 1, 3, 0 },        -- R1 = the table
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 1 (the loop counter, also the key)
		{ Op.LOADK, 3, 2, 0 },         -- R3 = 3 (limit)
		{ Op.LOADK, 4, 1, 0 },         -- R4 = 1 (step)
		{ Op.FPREP, 2, 1, 0 },
		{ Op.MULSETTAB, 1, 2, 3 },     -- (target) R1[R2] = R2 * K[3] = R2 * 2
		{ Op.FFLOOP, 2, -2, 0 },       -- back to the MULSETTAB
		{ Op.LOADK, 3, 2, 0 },
		{ Op.GETTAB, 4, 1, 3 },        -- R4 = R1[3]
		{ Op.RET, 4, 2, 0 },
	}, { 1, 3, 2 }, { numRegs = 6 })
	test.equal(protoOut(proto), "6")
end)

-- ----------------------------------------------------------------------------
-- GETFIELD2: two constant-key reads in one op, in order
-- ----------------------------------------------------------------------------

test.it("GETFIELD2 reads the same field from two tables", function()
	-- R1 = a.x, R2 = b.x; c = (K index << 4) | second table register.
	local proto = chunk({
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = a
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = b
		{ Op.LOADK, 5, 2, 0 },         -- R5 = 3
		{ Op.SETFIELD, 3, 5, 1 },      -- a[K[1] = "x"] = 3
		{ Op.LOADK, 5, 3, 0 },         -- R5 = 4
		{ Op.SETFIELD, 4, 5, 1 },      -- b.x = 4
		{ Op.GETFIELD2, 1, 3, 4 + 1 * 16 },   -- R1 = a.x, R2 = b.x
		{ Op.ADD, 1, 1, 2 },
		{ Op.RET, 1, 2, 0 },
	}, { "x", 3, 4 }, { numRegs = 6 })
	test.equal(protoOut(proto), "7")
end)

test.it("GETFIELD2 takes __index for a missing first field", function()
	local index = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 10 }, { numParams = 2, numRegs = 2 })
	local proto = chunk({
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = a (no own x)
		{ Op.CLOSURE, 5, 1, 0 },       -- R5 = __index, returns 10
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = a's metatable
		{ Op.SETFIELD, 4, 5, 2 },      -- mt[K[2] = "__index"] = R5
		{ Op.GETFIELD, 6, 0, 3 },      -- R6 = _G[K[3] = "setmetatable"]
		{ Op.MOVE, 7, 3, 0 },
		{ Op.MOVE, 8, 4, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(a, mt)
		{ Op.NEWTAB, 5, 0, 2 },        -- R5 = b
		{ Op.LOADK, 6, 6, 0 },         -- R6 = 4
		{ Op.SETFIELD, 5, 6, 4 },      -- b[K[4] = "x"] = 4
		{ Op.GETFIELD2, 1, 3, 5 + 4 * 16 },   -- R1 = a.x (__index), R2 = b.x
		{ Op.ADD, 1, 1, 2 },
		{ Op.RET, 1, 2, 0 },
	}, { index, "__index", "setmetatable", "x", 0, 4 }, { numRegs = 9 })
	test.equal(protoOut(proto), "14")
end)

test.it("GETFIELD2 takes __index for a missing second field", function()
	local index = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 20 }, { numParams = 2, numRegs = 2 })
	local proto = chunk({
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = a
		{ Op.LOADK, 5, 6, 0 },         -- R5 = K[6] = 3
		{ Op.SETFIELD, 3, 5, 2 },      -- a[K[2] = "x"] = 3
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = b (no own x)
		{ Op.CLOSURE, 6, 1, 0 },       -- R6 = __index, returns 20
		{ Op.NEWTAB, 5, 0, 2 },        -- R5 = b's metatable
		{ Op.SETFIELD, 5, 6, 3 },      -- mt[K[3] = "__index"] = R6
		{ Op.GETFIELD, 7, 0, 4 },      -- R7 = setmetatable
		{ Op.MOVE, 8, 4, 0 },
		{ Op.MOVE, 9, 5, 0 },
		{ Op.CALL, 7, 3, 1 },          -- setmetatable(b, mt)
		{ Op.GETFIELD2, 1, 3, 4 + 2 * 16 },   -- R1 = a.x, R2 = b.x (__index)
		{ Op.ADD, 1, 1, 2 },
		{ Op.RET, 1, 2, 0 },
	}, { index, "x", "__index", "setmetatable", 0, 3 }, { numRegs = 10 })
	test.equal(protoOut(proto), "23")
end)

test.it("GETFIELD2 reports the first lookup's error", function()
	-- R3 is a number and R4 a table: the first lookup must raise.
	local proto = chunk({
		{ Op.LOADK, 3, 2, 0 },         -- R3 = 7
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = {}
		{ Op.GETFIELD2, 1, 3, 4 + 1 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { "x", 0, 7 }, { numRegs = 6 })
	test.includes(protoError(proto), "attempt to index a non-table value")
end)

test.it("GETFIELD2 works as a back-edge target", function()
	-- local a, b = {x = 1}, {x = 2}; local s = 0
	-- for i = 1, 3 do s = s + a.x + b.x end  ->  3 * 3 = 9
	local proto = chunk({
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = a
		{ Op.LOADK, 5, 2, 0 },         -- R5 = K[2] = 1
		{ Op.SETFIELD, 3, 5, 1 },      -- a[K[1] = "x"] = 1
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = b
		{ Op.LOADK, 5, 3, 0 },         -- R5 = K[3] = 2
		{ Op.SETFIELD, 4, 5, 1 },      -- b["x"] = 2
		{ Op.LOADK, 1, 5, 0 },         -- R1 = K[5] = 0 (sum)
		{ Op.LOADK, 6, 2, 0 },         -- R6 = 1 (counter)
		{ Op.LOADK, 7, 4, 0 },         -- R7 = K[4] = 3 (limit)
		{ Op.LOADK, 8, 2, 0 },         -- R8 = 1 (step)
		{ Op.FPREP, 6, 1, 0 },
		{ Op.GETFIELD2, 9, 3, 4 + 1 * 16 },   -- (target) R9 = a.x, R10 = b.x
		{ Op.ADD, 9, 9, 10 },
		{ Op.ADD, 1, 1, 9 },
		{ Op.FFLOOP, 6, -4, 0 },       -- back to the GETFIELD2
		{ Op.RET, 1, 2, 0 },
	}, { "x", 1, 2, 3, 0 }, { numRegs = 11 })
	test.equal(protoOut(proto), "9")
end)

-- ----------------------------------------------------------------------------
-- Loop-body fusions: MULSETTABLOOP, TABADDLOOP, MULKMODADDLOOP
-- Offsets are packed biased by 8, so `off` decodes as (nibble - 8); the tests
-- use -1 (back to the fused op), which packs as 7.
-- ----------------------------------------------------------------------------

test.it("MULSETTABLOOP fills a table in the loop body", function()
	-- local t = {}; for i = 1, 3 do t[i] = i * 2 end; return t[1]+t[2]+t[3]
	-- K: 1 counter-init, 2 mul, 3 limit, 1 step.
	local proto = chunk({
		{ Op.NEWTAB, 1, 3, 0 },        -- R1 = t
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 1 (counter, key, loop base)
		{ Op.LOADK, 3, 3, 0 },         -- R3 = 3 (limit)
		{ Op.LOADK, 4, 4, 0 },         -- R4 = 1 (step)
		{ Op.FPREP, 2, 1, 0 },
		{ Op.MULSETTABLOOP, 1, 2, 2 + 7 * 16 },   -- t[R2] = R2 * K[2]
		{ Op.LOADK, 6, 1, 0 },         -- R6 = 1
		{ Op.GETTAB, 5, 1, 6 },        -- t[1]
		{ Op.LOADK, 6, 2, 0 },         -- R6 = 2
		{ Op.GETTAB, 7, 1, 6 },        -- t[2]
		{ Op.ADD, 5, 5, 7 },
		{ Op.LOADK, 6, 3, 0 },         -- R6 = 3
		{ Op.GETTAB, 7, 1, 6 },        -- t[3]
		{ Op.ADD, 5, 5, 7 },
		{ Op.RET, 5, 2, 0 },
	}, { 1, 2, 3, 1 }, { numRegs = 8 })
	test.equal(protoOut(proto), "12")
end)

test.it("MULSETTABLOOP runs no iterations for an empty range", function()
	-- K: 1 counter-init/step, 0 limit, 2 mul.
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 0 },        -- R1 = t
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 1 (counter)
		{ Op.LOADK, 3, 2, 0 },         -- R3 = 0 (limit: empty)
		{ Op.LOADK, 4, 1, 0 },         -- R4 = 1 (step)
		{ Op.FPREP, 2, 1, 0 },
		{ Op.MULSETTABLOOP, 1, 2, 3 + 7 * 16 },
		{ Op.LEN, 5, 1, 0 },           -- R5 = #t
		{ Op.RET, 5, 2, 0 },
	}, { 1, 0, 2 }, { numRegs = 6 })
	test.equal(protoOut(proto), "0")
end)

test.it("MULSETTABLOOP honors __newindex on the target", function()
	-- t has a __newindex that logs into another table.
	local handler = chunk({
		{ Op.GETUPV, 4, 1, 0 },        -- R4 = log
		{ Op.SETTAB, 4, 2, 3 },        -- log[key] = value
		{ Op.RET, 0, 1, 0 },
	}, {}, { numParams = 3, numRegs = 5, upvalues = { 2 } })
	-- K: handler, "__newindex", "setmetatable", 1 counter, 3 limit, 2 mul.
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = t
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = log (captured by the handler)
		{ Op.CLOSURE, 5, 1, 0 },       -- R5 = __newindex
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = metatable
		{ Op.SETFIELD, 4, 5, 2 },      -- mt[K[2] = "__newindex"] = R5
		{ Op.GETFIELD, 6, 0, 3 },      -- R6 = _G[K[3] = "setmetatable"]
		{ Op.MOVE, 7, 1, 0 },
		{ Op.MOVE, 8, 4, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(t, mt)
		{ Op.LOADK, 3, 4, 0 },         -- R3 = 1 (counter, loop base b)
		{ Op.LOADK, 4, 5, 0 },         -- R4 = 3 (limit, R[b+1])
		{ Op.LOADK, 5, 4, 0 },         -- R5 = 1 (step, R[b+2])
		{ Op.FPREP, 3, 1, 0 },
		{ Op.MULSETTABLOOP, 1, 3, 6 + 7 * 16 },  -- t[i] = i * K[6] = 2
		{ Op.LOADK, 6, 5, 0 },         -- R6 = 3, the last key written
		{ Op.GETTAB, 7, 2, 6 },        -- R7 = log[3]
		{ Op.RET, 7, 2, 0 },
	}, { handler, "__newindex", "setmetatable", 1, 3, 2 }, { numRegs = 9 })
	test.equal(protoOut(proto), "6")
end)

test.it("TABADDLOOP adds table elements in the loop body", function()
	-- local v = {1,2,3}; local s = 0; for i = 1, 3 do s = s + v[i] end
	-- K: 1,2,3 values; 0 sum; 3 limit; 1 counter and step.
	local proto = chunk({
		{ Op.LOADK, 6, 1, 0 },
		{ Op.LOADK, 7, 2, 0 },
		{ Op.LOADK, 8, 3, 0 },
		{ Op.NEWTAB, 5, 3, 0 },        -- R5 = v
		{ Op.SETLISTK, 5, 6, 3 },      -- v[1..3] = 1,2,3
		{ Op.LOADK, 1, 4, 0 },         -- R1 = 0 (sum)
		{ Op.LOADK, 2, 6, 0 },         -- R2 = 1 (counter, base a+1)
		{ Op.LOADK, 3, 5, 0 },         -- R3 = 3 (limit)
		{ Op.LOADK, 4, 6, 0 },         -- R4 = 1 (step)
		{ Op.FPREP, 2, 1, 0 },
		{ Op.TABADDLOOP, 1, 5, 2 + 7 * 16 },   -- R1 += R5[R2]
		{ Op.RET, 1, 2, 0 },
	}, { 1, 2, 3, 0, 3, 1 }, { numRegs = 9 })
	test.equal(protoOut(proto), "6")
end)

test.it("TABADDLOOP handles a negative step", function()
	-- for i = 3, 1, -1 do s = s + v[i] end, so the same 6.
	-- K: 1,2,3 values; 0 sum; 3 limit; 1 limit-low; -1 step.
	local proto = chunk({
		{ Op.LOADK, 6, 1, 0 },
		{ Op.LOADK, 7, 2, 0 },
		{ Op.LOADK, 8, 3, 0 },
		{ Op.NEWTAB, 5, 3, 0 },
		{ Op.SETLISTK, 5, 6, 3 },
		{ Op.LOADK, 1, 4, 0 },         -- sum = 0
		{ Op.LOADK, 2, 5, 0 },         -- counter = 3
		{ Op.LOADK, 3, 6, 0 },         -- limit = 1
		{ Op.LOADK, 4, 7, 0 },         -- step = -1
		{ Op.FPREP, 2, 1, 0 },
		{ Op.TABADDLOOP, 1, 5, 2 + 7 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { 1, 2, 3, 0, 3, 1, -1 }, { numRegs = 9 })
	test.equal(protoOut(proto), "6")
end)

test.it("TABADDLOOP takes __index for the element", function()
	local index = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 10 }, { numParams = 2, numRegs = 2 })
	-- K: index, "__index", 2 limit, "setmetatable", 0 sum, 1 counter/step.
	local proto = chunk({
		{ Op.NEWTAB, 5, 0, 2 },        -- R5 = v (no own elements)
		{ Op.CLOSURE, 6, 1, 0 },       -- R6 = __index returning 10
		{ Op.NEWTAB, 7, 0, 2 },        -- R7 = metatable
		{ Op.SETFIELD, 7, 6, 2 },      -- mt[K[2] = "__index"] = R6
		{ Op.GETFIELD, 6, 0, 4 },      -- R6 = _G[K[4] = "setmetatable"]
		{ Op.MOVE, 8, 7, 0 },          -- second argument first: R8 = mt
		{ Op.MOVE, 7, 5, 0 },          -- first argument: R7 = v
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(v, mt)
		{ Op.LOADK, 1, 5, 0 },         -- sum = 0
		{ Op.LOADK, 2, 6, 0 },         -- counter = 1
		{ Op.LOADK, 3, 3, 0 },         -- limit = 2
		{ Op.LOADK, 4, 6, 0 },         -- step = 1
		{ Op.FPREP, 2, 1, 0 },
		{ Op.TABADDLOOP, 1, 5, 2 + 7 * 16 },   -- s += v[i] = 10 each
		{ Op.RET, 1, 2, 0 },
	}, { index, "__index", 2, "setmetatable", 0, 1 }, { numRegs = 10 })
	test.equal(protoOut(proto), "20")
end)

test.it("TABADDLOOP takes __add on the accumulator", function()
	local add = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 100 }, { numParams = 2, numRegs = 2 })
	-- K: add fn, 1 value/limit/counter/step, 100, "__add", "setmetatable", 0 sum.
	local proto = chunk({
		{ Op.LOADK, 6, 2, 0 },         -- R6 = 1
		{ Op.NEWTAB, 5, 1, 0 },        -- R5 = v = {1}
		{ Op.SETLISTK, 5, 6, 1 },
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = the sum table
		{ Op.CLOSURE, 7, 1, 0 },       -- R7 = __add returning 100
		{ Op.NEWTAB, 6, 0, 2 },        -- R6 = metatable
		{ Op.SETFIELD, 6, 7, 4 },      -- mt[K[4] = "__add"] = R7
		{ Op.GETFIELD, 7, 0, 5 },      -- R7 = _G[K[5] = "setmetatable"]
		{ Op.MOVE, 8, 1, 0 },
		{ Op.MOVE, 9, 6, 0 },
		{ Op.CALL, 7, 3, 1 },          -- setmetatable(sum, mt)
		{ Op.LOADK, 2, 2, 0 },         -- counter = 1
		{ Op.LOADK, 3, 2, 0 },         -- limit = 1
		{ Op.LOADK, 4, 2, 0 },         -- step = 1
		{ Op.FPREP, 2, 1, 0 },
		{ Op.TABADDLOOP, 1, 5, 2 + 7 * 16 },   -- sum = sum + v[1] via __add
		{ Op.RET, 1, 2, 0 },
	}, { add, 1, 1, "__add", "setmetatable", 0 }, { numRegs = 10 })
	test.equal(protoOut(proto), "100")
end)

test.it("TABADDLOOP reports a non-table source", function()
	-- K: 7 (the source register), 0 sum, 1 counter/limit/step.
	local proto = chunk({
		{ Op.LOADK, 5, 1, 0 },         -- R5 = 7, not a table
		{ Op.LOADK, 1, 2, 0 },         -- sum = 0
		{ Op.LOADK, 2, 3, 0 },         -- counter = 1
		{ Op.LOADK, 3, 3, 0 },         -- limit = 1
		{ Op.LOADK, 4, 3, 0 },         -- step = 1
		{ Op.FPREP, 2, 1, 0 },
		{ Op.TABADDLOOP, 1, 5, 2 + 7 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { 7, 0, 1 }, { numRegs = 6 })
	test.includes(protoError(proto), "attempt to index a non-table value")
end)

test.it("MULKMODADDLOOP sums a scaled modulo in the loop body", function()
	-- local s = 0; for i = 1, 3 do s = s + (i * 3) % 7 end  ->  3+6+2 = 11
	-- a = sum(1) | ((off+8) << 4); b = src(2) | (k1 << 4); c = k2.
	-- K: 0 sum, 1 counter, 3 limit, 1 step, 3 mul, 7 mod.
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- sum = 0
		{ Op.LOADK, 2, 2, 0 },         -- counter = 1
		{ Op.LOADK, 3, 3, 0 },         -- limit = 3
		{ Op.LOADK, 4, 4, 0 },         -- step = 1
		{ Op.FPREP, 2, 1, 0 },
		{ Op.MULKMODADDLOOP, 1 + 7 * 16, 2 + 5 * 16, 6 },
		{ Op.RET, 1, 2, 0 },
	}, { 0, 1, 3, 1, 3, 7 }, { numRegs = 5 })
	test.equal(protoOut(proto), "11")
end)

test.it("MULKMODADDLOOP runs no iterations for an empty range", function()
	-- K: 0 sum, 1 counter, 0 limit, 1 step, 3 mul, 7 mod.
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- sum = 0
		{ Op.LOADK, 2, 2, 0 },         -- counter = 1
		{ Op.LOADK, 3, 3, 0 },         -- limit = 0 (empty: 1 > 0)
		{ Op.LOADK, 4, 4, 0 },         -- step = 1
		{ Op.FPREP, 2, 1, 0 },
		{ Op.MULKMODADDLOOP, 1 + 7 * 16, 2 + 5 * 16, 6 },
		{ Op.RET, 1, 2, 0 },
	}, { 0, 1, 0, 1, 3, 7 }, { numRegs = 5 })
	test.equal(protoOut(proto), "0")
end)

test.it("MULKMODADDLOOP takes __add on the accumulator", function()
	local add = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 55 }, { numParams = 2, numRegs = 2 })
	-- K: add fn, 1 counter, "__add", "setmetatable", 3 mul, 7 mod (K[2] = 1 and
	-- K[3] = "__add"); the limit and step reuse K[2].
	local proto = chunk({
		{ Op.NEWTAB, 1, 0, 2 },        -- R1 = the sum table
		{ Op.CLOSURE, 5, 1, 0 },       -- R5 = __add returning 55
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = metatable
		{ Op.SETFIELD, 4, 5, 3 },      -- mt[K[3] = "__add"] = R5
		{ Op.GETFIELD, 5, 0, 4 },      -- R5 = _G[K[4] = "setmetatable"]
		{ Op.MOVE, 6, 1, 0 },
		{ Op.MOVE, 7, 4, 0 },
		{ Op.CALL, 5, 3, 1 },          -- setmetatable(sum, mt)
		{ Op.LOADK, 2, 2, 0 },         -- counter = 1
		{ Op.LOADK, 3, 2, 0 },         -- limit = 1
		{ Op.LOADK, 4, 2, 0 },         -- step = 1
		{ Op.FPREP, 2, 1, 0 },
		{ Op.MULKMODADDLOOP, 1 + 7 * 16, 2 + 5 * 16, 6 },
		{ Op.RET, 1, 2, 0 },
	}, { add, 1, "__add", "setmetatable", 3, 7 }, { numRegs = 8 })
	test.equal(protoOut(proto), "55")
end)

test.it("MULKMODADDLOOP coerces a numeric string through the fallback", function()
	-- The body's operands are the loop counter (always a number after FPREP) and
	-- two constants, so the reachable mixed case is a numeric *string* constant:
	-- (1..3) * "3" % 7 -> 3 + 6 + 2 = 11 through arithKStep's coerce path.
	-- K: 0 sum, 1 counter, 3 limit, 1 step, "3" mul, 7 mod.
	local proto = chunk({
		{ Op.LOADK, 1, 1, 0 },         -- sum = 0
		{ Op.LOADK, 2, 2, 0 },         -- counter = 1
		{ Op.LOADK, 3, 3, 0 },         -- limit = 3
		{ Op.LOADK, 4, 4, 0 },         -- step = 1
		{ Op.FPREP, 2, 1, 0 },
		{ Op.MULKMODADDLOOP, 1 + 7 * 16, 2 + 5 * 16, 6 },
		{ Op.RET, 1, 2, 0 },
	}, { 0, 1, 3, 1, "3", 7 }, { numRegs = 5 })
	test.equal(protoOut(proto), "11")
end)

test.it("MULKMODK coerces a numeric string through the fallback", function()
	-- Same shape without the loop: MULKMODK a,b,c with R2 = "5".
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = "5"
		{ Op.MULKMODK, 1, 2, 2 + 3 * 16 },   -- (R2 * K[2]) % K[3] = 15 % 7
		{ Op.RET, 1, 2, 0 },
	}, { "5", 3, 7 }, { numRegs = 3 })
	test.equal(protoOut(proto), "1")
end)

-- ----------------------------------------------------------------------------
-- UPVADD, FIELDADD, FIELDMUL
-- ----------------------------------------------------------------------------

test.it("UPVADD adds to an upvalue and writes it back", function()
	-- local n = 10; local function bump() n = n + 1 end; bump(); return n
	local bump = chunk({
		{ Op.UPVADD, 1, 1, 1 },        -- R1 = upvalue[1] + K[1]; upvalue[1] = R1
		{ Op.RET, 0, 1, 0 },
	}, { 1 }, { numRegs = 2, upvalues = { 2 } })
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 10, captured as upvalue 1
		{ Op.CLOSURE, 1, 2, 0 },       -- R1 = bump
		{ Op.CALL, 1, 1, 1 },          -- bump()
		{ Op.MOVE, 3, 2, 0 },          -- R3 = the outer register (same cell)
		{ Op.RET, 3, 2, 0 },
	}, { 10, bump }, { numRegs = 4 })
	test.equal(protoOut(proto), "11")
end)

test.it("UPVADD's write is seen by another closure over the same upvalue", function()
	local bump = chunk({
		{ Op.UPVADD, 1, 1, 1 },
		{ Op.RET, 0, 1, 0 },
	}, { 5 }, { numRegs = 2, upvalues = { 2 } })
	local get = chunk({
		{ Op.GETUPV, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, {}, { numRegs = 2, upvalues = { 2 } })
	local proto = chunk({
		{ Op.LOADK, 2, 1, 0 },         -- R2 = 100
		{ Op.CLOSURE, 1, 2, 0 },       -- bump
		{ Op.CLOSURE, 3, 3, 0 },       -- get (same upvalue cell)
		{ Op.CALL, 1, 1, 1 },          -- bump()
		{ Op.MOVE, 4, 3, 0 },          -- R4 = get (the callee has to follow its slot)
		{ Op.CALL, 4, 1, 2 },          -- R4 = get()
		{ Op.RET, 4, 2, 0 },
	}, { 100, bump, get }, { numRegs = 5 })
	test.equal(protoOut(proto), "105")
end)

test.it("UPVADD takes __add on the upvalue", function()
	local add = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 7 }, { numParams = 2, numRegs = 2 })
	local bump = chunk({
		{ Op.UPVADD, 1, 1, 1 },        -- upvalue[1] is a table with __add
		{ Op.RET, 0, 1, 0 },
	}, { 1 }, { numRegs = 2, upvalues = { 2 } })
	local proto = chunk({
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = the table captured as upvalue 1
		{ Op.CLOSURE, 5, 1, 0 },       -- R5 = __add returning 7
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = metatable
		{ Op.SETFIELD, 4, 5, 2 },      -- mt[K[2] = "__add"] = R5
		{ Op.GETFIELD, 6, 0, 3 },      -- R6 = _G[K[3] = "setmetatable"]
		{ Op.MOVE, 7, 2, 0 },
		{ Op.MOVE, 8, 4, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(R2, mt)
		{ Op.CLOSURE, 1, 4, 0 },       -- R1 = bump (captures R2)
		{ Op.CALL, 1, 1, 1 },          -- bump()
		{ Op.MOVE, 3, 2, 0 },          -- R3 = the upvalue cell
		{ Op.RET, 3, 2, 0 },
	}, { add, "__add", "setmetatable", bump }, { numRegs = 9 })
	test.equal(protoOut(proto), "7")
end)

test.it("FIELDADD adds two tables' fields", function()
	-- R1 = a.x + b.x
	local proto = chunk({
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = a
		{ Op.LOADK, 5, 2, 0 },         -- R5 = 3
		{ Op.SETFIELD, 2, 5, 1 },      -- a[K[1] = "x"] = 3
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = b
		{ Op.LOADK, 5, 3, 0 },         -- R5 = 4
		{ Op.SETFIELD, 3, 5, 1 },      -- b.x = 4
		{ Op.FIELDADD, 1, 2, 3 + 1 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { "x", 3, 4 }, { numRegs = 6 })
	test.equal(protoOut(proto), "7")
end)

test.it("FIELDMUL multiplies two tables' fields", function()
	local proto = chunk({
		{ Op.NEWTAB, 2, 0, 2 },
		{ Op.LOADK, 5, 2, 0 },         -- 3
		{ Op.SETFIELD, 2, 5, 1 },
		{ Op.NEWTAB, 3, 0, 2 },
		{ Op.LOADK, 5, 3, 0 },         -- 4
		{ Op.SETFIELD, 3, 5, 1 },
		{ Op.FIELDMUL, 1, 2, 3 + 1 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { "x", 3, 4 }, { numRegs = 6 })
	test.equal(protoOut(proto), "12")
end)

test.it("FIELDADD reads an inherited first field through __index", function()
	-- a = setmetatable({}, { __index = { x = 10 } }); b = { x = 4 }
	local proto = chunk({
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = a
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = the __index table
		{ Op.LOADK, 5, 2, 0 },         -- R5 = 10
		{ Op.SETFIELD, 4, 5, 1 },      -- idx.x = 10
		{ Op.NEWTAB, 5, 0, 2 },        -- R5 = metatable
		{ Op.SETFIELD, 5, 4, 3 },      -- mt[K[3] = "__index"] = idx
		{ Op.GETFIELD, 6, 0, 4 },      -- R6 = _G[K[4] = "setmetatable"]
		{ Op.MOVE, 7, 2, 0 },
		{ Op.MOVE, 8, 5, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(a, mt)
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = b
		{ Op.LOADK, 5, 5, 0 },         -- R5 = 4
		{ Op.SETFIELD, 3, 5, 1 },      -- b.x = 4
		{ Op.FIELDADD, 1, 2, 3 + 1 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { "x", 10, "__index", "setmetatable", 4 }, { numRegs = 9 })
	test.equal(protoOut(proto), "14")
end)

test.it("FIELDMUL takes __mul for a field value", function()
	-- a.x is a table whose __mul returns 42; b.x = 5.
	-- K: mul fn, "x", "__mul", "setmetatable", 5.
	local mul = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 42 }, { numParams = 2, numRegs = 2 })
	local proto = chunk({
		{ Op.NEWTAB, 2, 0, 2 },        -- R2 = a
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = a.x (the operand table)
		{ Op.CLOSURE, 6, 1, 0 },       -- R6 = __mul
		{ Op.NEWTAB, 5, 0, 2 },        -- R5 = metatable
		{ Op.SETFIELD, 5, 6, 3 },      -- mt[K[3] = "__mul"] = R6
		{ Op.GETFIELD, 6, 0, 4 },      -- R6 = _G[K[4] = "setmetatable"]
		{ Op.MOVE, 7, 4, 0 },
		{ Op.MOVE, 8, 5, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(a.x, mt)
		{ Op.SETFIELD, 2, 4, 2 },      -- a[K[2] = "x"] = R4
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = b
		{ Op.LOADK, 5, 5, 0 },         -- R5 = 5
		{ Op.SETFIELD, 3, 5, 2 },      -- b.x = 5
		{ Op.FIELDMUL, 1, 2, 3 + 2 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { mul, "x", "__mul", "setmetatable", 5 }, { numRegs = 9 })
	test.equal(protoOut(proto), "42")
end)

test.it("FIELDADD reports the first lookup's error", function()
	-- R2 is a number, R3 a table: the first read must raise.
	local proto = chunk({
		{ Op.LOADK, 2, 2, 0 },         -- R2 = 7
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = {}
		{ Op.FIELDADD, 1, 2, 3 + 1 * 16 },
		{ Op.RET, 1, 2, 0 },
	}, { "x", 0, 7 }, { numRegs = 6 })
	test.includes(protoError(proto), "attempt to index a non-table value")
end)

-- ----------------------------------------------------------------------------
-- CALL0: a zero-argument call whose callee is copied into the call's base
-- ----------------------------------------------------------------------------

test.it("CALL0 calls a closure with no arguments", function()
	-- R2 = a closure returning 42; CALL0 1 2 2  ->  R1 = R2(); R1 = 42
	local f = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 42 }, { numRegs = 2 })
	local proto = chunk({
		{ Op.CLOSURE, 2, 1, 0 },       -- R2 = the closure
		{ Op.CALL0, 1, 2, 2 },         -- R1 = R2(), one result
		{ Op.RET, 1, 2, 0 },
	}, { f }, { numRegs = 4 })
	test.equal(protoOut(proto), "42")
end)

test.it("CALL0 passes the result count through", function()
	-- Two results, then a zero-result call whose function is a native.
	local two = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.LOADK, 2, 2, 0 },
		{ Op.RET, 1, 3, 0 },
	}, { 7, 8 }, { numRegs = 3 })
	local proto = chunk({
		{ Op.CLOSURE, 2, 1, 0 },       -- R2 = two
		{ Op.CALL0, 1, 2, 3 },         -- R1, R2 = two()
		{ Op.ADD, 1, 1, 2 },           -- 7 + 8
		{ Op.GETFIELD, 3, 0, 2 },      -- R3 = tostring
		{ Op.CALL0, 3, 3, 1 },         -- tostring(R3) with no results
		{ Op.RET, 1, 2, 0 },
	}, { two, "tostring" }, { numRegs = 5 })
	test.equal(protoOut(proto), "15")
end)

test.it("CALL0 leaves the source register alone", function()
	local f = chunk({ { Op.RET, 0, 1, 0 } }, {}, { numRegs = 2 })
	local proto = chunk({
		{ Op.CLOSURE, 2, 1, 0 },       -- R2 = f
		{ Op.CALL0, 1, 2, 2 },         -- R1 = R2() (0 results returns nil)
		{ Op.RET, 2, 2, 0 },           -- return R2 itself: it is still the function
	}, { f }, { numRegs = 4 })
	local out = protoOut(proto)
	test.includes(out, "function")
end)

test.it("CALL0 works as a jump target", function()
	local f = chunk({
		{ Op.LOADK, 1, 1, 0 },
		{ Op.RET, 1, 2, 0 },
	}, { 9 }, { numRegs = 2 })
	local proto = chunk({
		{ Op.CLOSURE, 2, 1, 0 },       -- R2 = f
		{ Op.JMP, 0, 1, 0 },           -- land on the CALL0
		{ Op.RET, 2, 2, 0 },           -- dead
		{ Op.CALL0, 1, 2, 2 },         -- (target) R1 = R2()
		{ Op.RET, 1, 2, 0 },
	}, { f }, { numRegs = 4 })
	test.equal(protoOut(proto), "9")
end)

test.it("MULSETTAB leaves a nil array slot to __newindex", function()
	-- t = {1, nil, 3} with a logging __newindex: writing t[2] must reach the
	-- metamethod, not the handler's direct array store.  This is the boundary
	-- of that store: the slot exists in the array part but holds nil.
	local handler = chunk({
		{ Op.GETUPV, 4, 1, 0 },        -- R4 = the captured log table
		{ Op.SETTAB, 4, 2, 3 },        -- log[key] = value
		{ Op.RET, 0, 1, 0 },
	}, {}, { numParams = 3, numRegs = 5, upvalues = { 3 } })
	local proto = chunk({
		{ Op.NEWTAB, 3, 0, 2 },        -- R3 = the log table (captured)
		{ Op.NEWTAB, 1, 3, 0 },        -- R1 = t
		{ Op.LOADK, 5, 4, 0 },         -- 1
		{ Op.LOADK, 6, 5, 0 },         -- 2
		{ Op.LOADK, 7, 6, 0 },         -- 3
		{ Op.SETLISTK, 1, 5, 3 },      -- t[1..3] = 1,2,3
		{ Op.LOADK, 5, 0, 0 },         -- R5 = nil (LOADK 0 is the nil load)
		{ Op.LOADK, 6, 7, 0 },         -- R6 = 2 (the key)
		{ Op.SETTAB, 1, 6, 5 },        -- t[2] = nil (a hole; alen stays 3)
		{ Op.CLOSURE, 5, 1, 0 },       -- R5 = the __newindex handler
		{ Op.NEWTAB, 4, 0, 2 },        -- R4 = the metatable
		{ Op.SETFIELD, 4, 5, 2 },      -- mt["__newindex"] = R5
		{ Op.GETFIELD, 6, 0, 3 },      -- R6 = setmetatable
		{ Op.MOVE, 7, 1, 0 },
		{ Op.MOVE, 8, 4, 0 },
		{ Op.CALL, 6, 3, 1 },          -- setmetatable(t, mt)
		{ Op.LOADK, 6, 7, 0 },         -- R6 = 2 again (the call clobbered it)
		{ Op.MULSETTAB, 1, 6, 8 },     -- t[2] = 2 * K[8] = 10, via __newindex
		{ Op.GETTAB, 9, 3, 6 },        -- R9 = log[2]
		{ Op.RET, 9, 2, 0 },
	}, { handler, "__newindex", "setmetatable", 1, 2, 3, 2, 5 }, { numRegs = 10 })
	test.equal(protoOut(proto), "10")
end)

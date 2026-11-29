-- Phase 3 loop optimizations, checked at the IR level: the recorder's linear
-- one-iteration model plus loop.lua's copy-substitution, narrow.lua's FOR
-- integer specialization and mem.lua's load forwarding/CSE.
--
-- The end-to-end shape is read from LJ_JITLOG=2 dumps (the same text
-- `-jdump` prints): a sum loop keeps only the INT index add, the NUM add, the
-- limit compare and the PHIs after LOOP; an array loop hoists the asize/arr
-- loads and the bounds proof out of the body; a load after a store to the
-- same key is forwarded; and a mid-loop type change exits correctly.
--
-- The forwarding rules are also exercised directly on hand-built IR.
local test = require("lde-test")
local vm = require("tests.support.vm")
local IR = require("lj.trace.ir")
local fold = require("lj.trace.opt.fold")

local T, OP = IR.T, IR.OP
local GUARD = IR.GUARD

local JIT = { LJ_JIT = "1", LJ_HOTLOOP = "1", LJ_JITLOG = "2" }
local OFF = { LJ_JIT = "0" }

--- All IR dumps of a traced run, newest last.
local function dumps(src)
	local code, _, err = vm.run(src, JIT)
	test.equal(code, 0, "traced run failed:\n" .. err)
	local list = {}
	for body in err:gmatch("%-%-%-%- TRACE IR\n(.-)\n%-%-%-%- TRACE ") do
		list[#list + 1] = body
	end
	return list, err
end

--- Parse one dump into { ref, type, op, operands } records.
local function parse(body)
	local ins = {}
	for line in body:gmatch("[^\n]+") do
		local ref, mark, typ, op, rest =
			line:match("^(%d+) ([> ])%s+(%S+)%s+(%S+)%s*(.*)$")
		if ref then
			ins[#ins + 1] = {
				ref = tonumber(ref), guard = mark == ">", type = typ,
				op = op, operands = rest,
			}
		end
	end
	return ins
end

--- Split a parsed dump at LOOP into the pre-roll and the loop body.
local function split(ins)
	local pre, body = {}, {}
	local after = false
	for _, i in ipairs(ins) do
		if i.op == "LOOP" then
			after = true
		elseif after then
			body[#body + 1] = i
		else
			pre[#pre + 1] = i
		end
	end
	return pre, body
end

local function count(list, op)
	local n = 0
	for _, i in ipairs(list) do
		if i.op == op then n = n + 1 end
	end
	return n
end

local function ops(list)
	local set = {}
	for _, i in ipairs(list) do set[i.op] = (set[i.op] or 0) + 1 end
	return set
end

local function findDump(list, pred)
	for _, b in ipairs(list) do
		local pre, body = split(parse(b))
		if pred(pre, body) then return pre, body end
	end
	return nil
end

local COMPARE = {
	LT = true, GE = true, LE = true, GT = true, ULT = true, UGE = true,
	ULE = true, UGT = true, EQ = true, NE = true, ABC = true,
}

local function countCompares(body)
	local n = 0
	for _, i in ipairs(body) do
		if COMPARE[i.op] then n = n + 1 end
	end
	return n
end

-- ------------------------------------------------------------ sum loop

test.it("sum loop body after LOOP is the index add, NUM add, compare, PHIs", function()
	local list = dumps([[
local s = 0
for i = 1, 1000000 do s = s + i end
print(s)
]])
	-- The narrowed trace has an ADDOV for the FOR index.
	local pre, body = findDump(list, function(_, b) return count(b, "ADDOV") == 1 end)
	test.truthy(pre, "no narrowed sum trace in the log")
	local set = ops(body)
	test.equal(set.ADD, 1)
	test.equal(set.ADDOV, 1)
	test.equal(set.LE, 1)
	test.equal(set.PHI, 2)
	test.equal(set.CONV, 1)
	test.equal(set.SLOAD, nil)
	test.equal(set.FLOAD, nil)
	test.equal(set.GT, nil)
	test.equal(set.GE, nil)
	test.equal(countCompares(body), 1)
	-- The index add is INT (the ADDOV) and the recurrence is NUM.
	local addov
	for _, i in ipairs(body) do
		if i.op == "ADDOV" then addov = i end
	end
	test.truthy(addov.type:find("int"))
	for _, i in ipairs(body) do
		if i.op == "ADD" then test.truthy(i.type:find("num")) end
	end
end)

test.it("the dump marks guards only in the > column", function()
	local list = dumps([[
local s = 0
for i = 1, 1000000 do s = s + i end
print(s)
]])
	local raw
	for _, b in ipairs(list) do
		local ins = parse(b)
		local _, bdy = split(ins)
		if count(bdy, "ADDOV") == 1 and count(ins, "SLOAD") >= 4 then
			raw = ins
		end
	end
	test.truthy(raw, "no narrowed sum trace in the log")
	for _, i in ipairs(raw) do
		if i.op == "SLOAD" or i.op == "ADDOV" or i.op == "LE"
			or i.op == "GT" or i.op == "GE" then
			test.truthy(i.guard, i.op .. " is a guard")
		elseif i.op == "ADD" or i.op == "CONV" or i.op == "PHI"
			or i.op == "LOOP" then
			test.falsy(i.guard, i.op .. " is not a guard")
		end
	end
end)

-- ---------------------------------------------------------- array loop

test.it("array loop hoists asize/arr loads and the bounds proof", function()
	local list = dumps([[
local a = {1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16}
local s = 0
for i = 1, 16 do s = s + a[i] end
print(s)
]])
	local pre, body = findDump(list, function(_, b) return count(b, "ALOAD") == 1 end)
	test.truthy(pre, "no array trace in the log")
	-- The shape loads and the range proof are in the pre-roll.
	local shape = 0
	for _, i in ipairs(pre) do
		if i.op == "FLOAD" and (i.operands:find("+2") or i.operands:find("+1")) then
			shape = shape + 1
		end
	end
	test.truthy(shape >= 2, "asize and arr FLOADs are recorded")
	test.equal(count(pre, "UGE"), 1)
	-- The body has the per-iteration load and the index compare only.
	test.equal(count(body, "FLOAD"), 0)
	test.equal(count(body, "UGE"), 0)
	test.equal(count(body, "ALOAD"), 1)
	test.equal(count(body, "AREF"), 1)
	test.equal(count(body, "LE"), 1)
	test.equal(countCompares(body), 1)
	test.equal(count(body, "PHI"), 3)
end)

-- --------------------------------------------------------- forwarding

test.it("a load after a store to the same key is forwarded", function()
	local list = dumps([[
local t = {x = 0}
local s = 0
for i = 1, 100 do t.x = t.x + 1; s = s + t.x end
print(s, t.x)
]])
	local pre, body = findDump(list, function(_, b) return count(b, "HSTORE") >= 1 end)
	test.truthy(pre, "no table-field trace in the log")
	test.truthy(count(pre, "HLOAD") >= 1, "the pre-roll loads the field")
	test.equal(count(body, "HLOAD"), 0)
	-- The recurrence must still be computed in the body and stored.
	test.truthy(count(body, "ADD") >= 1)
end)

-- -------------------------------------------------------- type change

test.it("a type change mid-loop exits and finishes correctly", function()
	local src = [[
local x = 1
local s = 0
for i = 1, 20 do
  if i > 10 then x = nil end
  if x then s = s + i end
end
print(s, x)
]]
	local code, jitOut, log = vm.run(src, JIT)
	test.equal(code, 0)
	local _, offOut = vm.run(src, OFF)
	test.equal(jitOut, offOut)
	test.truthy(log:find("trace stop", 1, true) or log:find("trace abort", 1, true),
		"the loop traced or aborted, never misbehaved")
	if log:find("trace stop", 1, true) then
		test.truthy(log:find("exit", 1, true), "the changed value exits the trace")
	end
end)

test.it("a FOR index integer overflow exits to the interpreter", function()
	local src = [[
local s = 0
for i = 2147483600, 2147483647, 10 do s = s + 1 end
print(s)
]]
	local code, jitOut, log = vm.run(src, JIT)
	test.equal(code, 0)
	local _, offOut = vm.run(src, OFF)
	test.equal(jitOut, offOut)
	test.equal((jitOut:gsub("\n$", "")), "5")
	test.truthy(log:find("trace stop", 1, true), "the narrowed loop traced")
	test.truthy(log:find("exit", 1, true), "the overflowing ADDOV exits")
end)

-- ------------------------------------------------------ mem.lua direct

--- A tiny trace over an array pointer: AREF from a KPTR base and KINT index.
local function arrayIR(J)
	local arr = J:kptr(0x1000)
	local ar = fold(J, OP.AREF, T.PTR, arr, J:kint(1))
	return arr, ar
end

test.it("mem forwards an ALOAD from a matching ASTORE", function()
	local J = IR.new()
	local _, ar = arrayIR(J)
	local v = J:knum(42)
	fold(J, OP.ASTORE, T.NIL, ar, v)
	local load = fold(J, OP.ALOAD, T.NUM + GUARD, ar, 0)
	test.equal(load, v)
end)

test.it("mem forwards an HLOAD from a matching HSTORE", function()
	local J = IR.new()
	local tab = J:kgc({}, T.TAB)
	local node = fold(J, OP.HREFK, T.PTR, tab, J:kslot(J:knum(1), 0))
	local v = J:knum(7)
	fold(J, OP.HSTORE, T.NIL, node, v)
	test.equal(fold(J, OP.HLOAD, T.NUM + GUARD, node, 0), v)
end)

test.it("mem does not forward across a different index or a call", function()
	local J = IR.new()
	local arr, ar = arrayIR(J)
	local v = J:knum(42)
	fold(J, OP.ASTORE, T.NIL, ar, v)
	local other = fold(J, OP.AREF, T.PTR, arr, J:kint(2))
	local load = fold(J, OP.ALOAD, T.NUM + GUARD, other, 0)
	test.notEqual(load, v)
	fold(J, OP.CALLS, T.NIL, arr, 0)
	local load2 = fold(J, OP.ALOAD, T.NUM + GUARD, ar, 0)
	test.notEqual(load2, v)
end)

test.it("mem CSEs table shape loads and stops at a shape change", function()
	local J = IR.new()
	local tab = J:kgc({}, T.TAB)
	local f1 = fold(J, OP.FLOAD, T.INT, tab, 2) -- Table.asize
	local f2 = fold(J, OP.FLOAD, T.INT, tab, 2)
	test.equal(f2, f1)
	fold(J, OP.TNEW, T.TAB, 0, 0)
	local f3 = fold(J, OP.FLOAD, T.INT, tab, 2)
	test.notEqual(f3, f1)
end)

return nil

-- jit.analysis.calls — the per-compile call-chain pass: foreign-call
-- resolution, inline plans, the type()/EQ fusion and the chain-skip sets.
-- Extracted verbatim from codegen.lua (UNITS.md U18).

local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local reflect = require("lj.jit.reflect")
local resolveGlobal = reflect.resolveGlobal
local ffunPlan = reflect.ffunPlan
local ffunPlanAt = reflect.ffunPlanAt
local resolveUpvalueCallee = reflect.resolveUpvalueCallee
local resolveUpvalueFFun = reflect.resolveUpvalueFFun
local resolveUpvalueField = reflect.resolveUpvalueField
local traceCall = reflect.traceCall
local bakedFns = reflect.bakedFns
local pinAt = reflect.pinAt
local liveMethod, valuePtr = reflect.liveMethod, reflect.valuePtr
local peek4, peekPtr = reflect.peek4, reflect.peekPtr
local objectValueU64 = reflect.objectValueU64
local objectValueAt = reflect.objectValueAt
local F_DOUBLE, F_F32 = reflect.F_DOUBLE, reflect.F_F32
local ffi = require("ffi")

local onLj = type(ffi) == "table" and type(ffi.lib) == "function"
local rawType = type
local typeStringsCache

-- LJ_NODEVIRT=1 refuses every method devirtualization: the bisection knob for
-- the SELF+CALL direct call (see analysis/calls.lua's devirtualize).
local noDevirt = os.getenv("LJ_NODEVIRT") ~= nil
-- LJ_NODEVIRT2=1 refuses only the upvalue-resolved shape (GETUPV; GETFIELD;
-- CALL), so the J3b direct constructor/method call can be bisected apart from
-- J6's SELF+CALL one.
local noDevirt2 = os.getenv("LJ_NODEVIRT2") ~= nil
local devirtDebug = os.getenv("LJ_DEVIRT_DBG") ~= nil

-- LJ_NOMETAFAST=1 refuses the setmetatable intrinsic (see metafast below).
local noMetaFast = os.getenv("LJ_NOMETAFAST") ~= nil
-- [fn] = its boxed Value when the function behaves like nativeSetmetatable,
-- false otherwise.  Process-lifetime: it also roots every native baked into
-- machine code.
local metaFastCache = {}

--- The seven live type-name strings, read once from the VM's own `type`.
local function typeStrings()
	if typeStringsCache then return typeStringsCache end
	if not onLj then return nil end
	local tf = resolveGlobal("type")
	if type(tf) ~= "function" then return nil end
	local function s(v)
		local u = objectValueU64(v)
		return ffi.string(ffi.cast(ffi.ptr(ffi.u8), ffi.addr(u) + 32), 8)
	end
	local t = {}
	t[0] = s(tf(nil))
	t[1] = s(tf(0))
	t[2] = s(tf(true))
	t[3] = s(tf(""))
	t[4] = s(tf({}))
	t[5] = s(tf(function() end))
	t[6] = s(tf(ffi.cast(ffi.u8, 0)))
	typeStringsCache = t
	return t
end

local M = {}
M.typeStrings = typeStrings

local TYPE_NAMES = { number = true, ["nil"] = true, boolean = true,
	string = true, table = true, ["function"] = true, cdata = true }

---@param plan table
function M.analyze(plan)
	local ops, strs, consts = plan.ops, plan.strs, plan.consts
	local first, last = plan.first, plan.last
	local closure, rt = plan.closure, plan.rt
	local canFFI = rt and type(ffi) == "table" and type(ffi.addr) == "function"
	local typeEq = {}
	local inlineInfo, typeInfo, chainSkip = {}, {}, {}
	if canFFI then
		for i = first, last do
			if ops[i][1] == Op.CALL then
				local t = traceCall(ops, strs, consts, i)
				if t then
					local fn, plan, callee, pinAddr
					if t.lib == "_G" then
						fn = resolveGlobal(t.name)
						plan = fn and ffunPlan(fn)
						callee = fn and objectValueU64(fn)
					elseif t.upv then
						local addr = closure and resolveUpvalueCallee(closure, t.upv, consts[t.keyIdx])
						if addr then
							plan = ffunPlanAt(addr)
							callee = objectValueAt(addr)
							pinAddr = addr
							if jit and jit._dbg then
								io.stderr:write("  resolved pc=", i, " fnaddr=", tostring(ffi.u64(addr)), " nargs=", plan and plan.nargs, "\n")
							end
						end
					elseif t.upvdirect then
						local addr = closure and resolveUpvalueFFun(closure, t.upvdirect)
						if addr then
							plan = ffunPlanAt(addr)
							callee = objectValueAt(addr)
							pinAddr = addr
						end
					else
						local lib = resolveGlobal(t.lib)
						fn = type(lib) == "table" and lib[t.name] or nil
						plan = fn and ffunPlan(fn)
						callee = fn and objectValueU64(fn)
					end
					if fn == rawType then
						if ops[i][3] == 2 and ops[i][4] <= 2 then
							for _, p in ipairs(t.skip) do chainSkip[p] = true end
							typeInfo[i] = true
							local dst = ops[i][2]
							-- The comparison constant form: EQK folds the
							-- string away, so only the CALL and the EQK remain.
							local eqk = ops[i + 1]
							if eqk and i + 1 <= last and eqk[1] == Op.EQK
							   and eqk[3] == dst and strs[eqk[4]]
							   and TYPE_NAMES[strs[eqk[4]]] then
								typeEq[i + 1] = { reg = dst, name = strs[eqk[4]] }
								chainSkip[i] = true
							else
								local lk, eq = ops[i + 1], ops[i + 2]
								if lk and eq and i + 2 <= last and lk[1] == Op.LOADK
								   and eq[1] == Op.EQ and strs[lk[3]] and TYPE_NAMES[strs[lk[3]]]
								   and ((eq[3] == dst and eq[4] == lk[2])
								        or (eq[4] == dst and eq[3] == lk[2])) then
									typeEq[i + 2] = { reg = dst, name = strs[lk[3]] }
									chainSkip[i] = true
									chainSkip[i + 1] = true
								end
							end
						end
					elseif plan and plan.nargs == ops[i][3] - 1 and ops[i][4] <= 2 and plan.nargs <= 14 then
						local ni, ns = 0, 0
						for _, ty in ipairs(plan.args) do
							if ty == F_DOUBLE or ty == F_F32 then ns = ns + 1 else ni = ni + 1 end
						end
						if ni <= 6 and ns <= 8 then
							local guard = t.upvdirect ~= nil and not t.hops
							if not guard then
								for _, p in ipairs(t.skip) do chainSkip[p] = true end
							end
							-- Pin the FFun: the emitted code holds its raw
							-- address and boxed Value, and the GC does not
							-- trace either.  A global-resolved callee is
							-- pinned by its Lua value (bakedFns); an
							-- upvalue-resolved one has no such value, so the
							-- VM roots it by address for the process lifetime
							-- (reflect.pinAt).  Both guards and the unguarded
							-- forms bake the callee, so both are pinned.
							if fn then bakedFns[fn] = true end
							if pinAddr and pinAt then pinAt(pinAddr) end
							local gv, cv
							if guard then gv = callee else cv = callee end
							inlineInfo[i] = {
								plan = plan, store = ops[i][4] == 2 or ops[i][4] == 0,
								guardv = gv, callee = cv,
							}
						end
					end
				end
			end
		end
	end

	plan.typeEq, plan.typeInfo = typeEq, typeInfo
	plan.inlineInfo, plan.chainSkip = inlineInfo, chainSkip
end

-- ============================================================================
-- J6 / J3b: method devirtualization (SELF + CALL, and GETUPV; GETFIELD; CALL).
--
-- A hot loop's `p:add(q)` is SELF `a, b, K` followed by CALL `a, b+1, 2`.  The
-- SELF has just resolved the method and stored the receiver at a+1, so the
-- CALL's callee value is the only thing the generic jitRtCall needs to look
-- up -- and it looks it up on every iteration, through the C helper, only to
-- find the same closure.
--
-- This pass bakes that closure: the method is resolved through the receiver
-- the live interpreter frame (J1) holds at compile time, and the emitted call
-- re-checks the closure value it is actually handed.  That check is the whole
-- proof -- the receiver may change between iterations, a different closure may
-- be resolved, a metatable may be swapped; a mismatch simply takes the generic
-- path.  Nothing about the receiver is baked, so nothing about it needs a
-- guard.
--
-- Requires the region's SELF and that the callee's proto already has compiled
-- code (a direct call can only run code that exists), and pins the closure:
-- the machine code holds its raw address, which the collector does not trace.
--
-- A whole-function compile has no SELF and no live frame to reflect.  There
-- the same win comes from the shape a method body compiles to, `GETUPV Point;
-- GETFIELD new; CALL` (J3b): the closure the code was compiled from carries
-- the table in its upvalues, so the field can be resolved from the closure
-- alone.  The emitted guard is again the callee's Proto, which makes the
-- resolution a hint and the guard the proof.  LJ_NODEVIRT2=1 refuses only this
-- second shape, so the two can be bisected apart.
-- ============================================================================
---@param plan table
function M.devirtualize(plan)
	if noDevirt then return end
	local region, rt, live = plan.region, plan.rt, plan.live
	if not rt or not pinAt then return end
	local mmname = rt.mmname
	local ops, strs, consts = plan.ops, plan.strs, plan.consts
	local first, last = plan.first, plan.last
	local writeBase, writeCount = plan.writeBase, plan.writeCount
	local inlineInfo = plan.inlineInfo
	local closure = plan.closure
	local devirt2 = not noDevirt2 and closure ~= nil
	-- The SELF shape reflects the live interpreter frame; the upvalue shape
	-- needs only the closure the code is compiled from.
	if not (region and live and mmname) and not devirt2 then return end
	local numUpvals = plan.proto.numUpvals or 0
	local info = {}

	--- The pc of the last op before `i` whose write span covers register `r`.
	---@return number?
	local function lastWrite(i, r)
		for j = i - 1, first, -1 do
			local wb, wc = writeBase[j], writeCount[j]
			if wc and wc ~= 0 and (wc < 0 or (r >= wb and r < wb + wc)) then
				return j
			end
		end
		return nil
	end

	-- The guard is the callee's Proto, not its closure: every closure of a
	-- proto shares the compiled code, and a call through any of them is the
	-- same call once the runtime closure is the one passed for upvalues.  It
	-- also keeps a resolution made against an earlier frame harmless -- a
	-- different callee simply never matches.  The proto address is baked into
	-- machine code and nothing else roots it, so the pin is mandatory; a
	-- failed pin (foreign/stale address) means no devirtualization, never a
	-- fatal error.
	local function bake(i, proto, nargs, want, tail)
		if not proto or ffi.cast(ffi.u64, proto) == 0 or not pinAt(proto) then
			return
		end
		local d = { proto = proto, nargs = nargs, want = want }
		if tail then d.tail = true end
		info[i] = d
		-- emitCall marshals the arguments into the frame's call-arguments
		-- area; frame.compute sizes it from this.  A zero-argument call still
		-- needs the area to exist, because the emitter always forms its base.
		local need = nargs > 0 and nargs or 1
		if need > plan.maxCallArgs then plan.maxCallArgs = need end
		if devirtDebug then
			io.stderr:write("devirt pc=", i, tail and " tail" or "",
				" nargs=", nargs, " proto=", tostring(proto), "\n")
		end
	end

	for i = first, last do
		local ins = ops[i]
		-- One result, a self argument, and no other specialization claiming
		-- the site (the inlined foreign call wins where both could apply).
		if region and live and mmname and ins[1] == Op.CALL and ins[4] == 2
		   and ins[3] >= 2 and not inlineInfo[i] then
			local a, b = ins[2], ins[3]
			-- The callee register must have been written last by a SELF that
			-- targeted it; anything else means the closure is not a method
			-- lookup, or something rewrote it in between.
			local s
			for j = i - 1, first, -1 do
				local wb, wc = writeBase[j], writeCount[j]
				if wc and wc ~= 0 and (wc < 0 or (a >= wb and a < wb + wc)) then
					local o = ops[j]
					if wc > 0 and o[1] == Op.SELF and o[2] == a then s = j end
					break
				end
			end
			if s then
				local selfIns = ops[s]
				local keyIdx, recv = selfIns[4], selfIns[3]
				local keyBytes = keyIdx >= 1 and keyIdx <= #consts and consts[keyIdx]
				if type(keyBytes) == "string" and strs[keyIdx]
				   and type(recv) == "number" and recv >= 0 then
					local callee = liveMethod(live.regs, live.nregs, recv, keyBytes, mmname)
					local proto = callee and reflect.peekPtr(valuePtr(callee), 16)
					bake(i, proto, b - 1, 1)
				end
			end
		end
		-- J3b: a method reached through the compiled closure's upvalues.  A
		-- whole-function compile of `function Point:add(o) return
		-- Point.new(...) end` is `GETUPV Point; GETFIELD new; CALL`, with no
		-- SELF and no live frame to reflect, so the closure the code was
		-- compiled from is the only frame-free source: its upvalue is the
		-- table, the constant key is the field, and the Proto the field holds
		-- is the resolution.  As above, the emitted guard is the callee's own
		-- Proto, so a rebound upvalue or field simply fails the guard.
		if devirt2 and ins[1] == Op.CALL and ins[3] > 0 and not inlineInfo[i]
		   and not info[i] then
			local a, b, c = ins[2], ins[3], ins[4]
			-- One result (c==2), or the dynamic-result call a tail return
			-- compiles to: `CALL a,b,0; RET a,0` returns exactly the callee's
			-- results, so the emitted direct call forwards this frame's own
			-- result slot and nres instead of marshalling them back.
			local tail = false
			if c == 0 then
				local nx = i + 1 <= last and ops[i + 1]
				tail = nx ~= nil and nx[1] == Op.RET and nx[2] == a and nx[3] == 0
			end
			if c == 2 or tail then
				local g = lastWrite(i, a)
				local field = g and ops[g]
				if field and field[1] == Op.GETFIELD and field[2] == a then
					local keyIdx, src = field[4], field[3]
					local keyBytes = keyIdx >= 1 and keyIdx <= #consts and consts[keyIdx]
					local u = type(src) == "number" and src >= 0 and lastWrite(g, src)
					local up = u and ops[u]
					if type(keyBytes) == "string" and strs[keyIdx]
					   and up and up[1] == Op.GETUPV and up[2] == src
					   and type(up[3]) == "number" and up[3] >= 1
					   and up[3] <= numUpvals then
						local callee = resolveUpvalueField(closure, up[3], keyBytes)
						-- Only a Lua closure has a Proto to guard on; the
						-- resolution is a compile-time hint, the emitted guard
						-- on the callee's Proto is the proof.
						local proto = callee and reflect.peekPtr(valuePtr(callee), 16)
						bake(i, proto, b - 1, tail and -1 or 1, tail)
					end
				end
			end
		end
	end
	plan.devirtInfo = info
end

-- ============================================================================
-- J4b: the setmetatable intrinsic.
--
-- `function Point.new(x, y) return setmetatable({x = x, y = y}, Point) end`
-- is the constructor shape every object-oriented benchmark carries, and in
-- compiled code its one remaining C round trip is the CALL to the
-- `setmetatable` native: jitRtCall's marshalling, the generic dispatch and
-- the native's own prologue, for a call whose whole body is two checks and a
-- pointer store.
--
-- The site is recognised the same way an inline foreign call is: traceCall
-- proves the callee register was just fetched from the globals table by a
-- constant name.  That op stays emitted, so the guard below -- the callee
-- register equals the native Value resolved at compile time -- is what proves
-- the call means setmetatable.  A rebound global, a different native, any
-- other answer fails the guard and takes the generic jitRtCall path, which
-- also owns every error: a non-table first argument, a frozen table, and a
-- metatable that is neither a table nor nil all jump to `slow`, so the
-- native's messages are unchanged.
--
-- The store itself is exactly nativeSetmetatable's body (vm/libs.c): a table
-- with TB_FROZEN clear gets its `meta` field set to the second argument's
-- table pointer, or to NULL for nil, and the call returns the first argument.
-- __newindex is not consulted (setmetatable is raw), so a direct store cannot
-- change the meaning; the table keeps whatever identity it had, so
-- getmetatable still returns this exact metatable.
--
-- The compile-time probe is the safety net for a global that is not the
-- builtin: the resolved function must store the metatable in the table's
-- `meta` field and return the table, and must detach on nil.  Only a native
-- is probed at all -- the compiler must never run a user function it does
-- not own, and a Lua closure under the name is refused outright -- and one
-- substituted native (rawset for setmetatable, say) fails the probe.  The
-- `metaFastCache` table doubles as the strong root for the boxed Value baked
-- into the machine code (the Jit struct does not trace it) and as the
-- memo -- the probe runs once per function object, not per compile.
-- ============================================================================

--- The boxed Value of `fn` when it behaves like nativeSetmetatable, else nil.
---@param fn function
---@return any?
local function metaFastCallee(fn)
	local hit = metaFastCache[fn]
	if hit ~= nil then return hit or nil end
	metaFastCache[fn] = false
	if not onLj then return nil end
	local value = objectValueU64(fn)
	-- Object kinds, in vm/value.h's O_* order: O_STR 0, O_TAB 1, O_CLO 2,
	-- O_NAT 3.  Only a native can be the builtin.
	if peek4(valuePtr(value), 0) % 256 ~= 3 then return nil end
	local ok = pcall(function()
		local t, mt = {}, {}
		if fn(t, mt) ~= t then error("setmetatable: unexpected result") end
		local tp = valuePtr(objectValueU64(t))
		local mp = peekPtr(tp, 112)          -- Table.meta
		if ffi.cast(ffi.u64, mp) == 0 then error("setmetatable: no stored metatable") end
		if ffi.cast(ffi.u64, mp) ~= ffi.cast(ffi.u64, valuePtr(objectValueU64(mt))) then
			error("setmetatable: stored a different metatable")
		end
		if fn(t, nil) ~= t then error("setmetatable: unexpected detach result") end
		if ffi.cast(ffi.u64, peekPtr(tp, 112)) ~= 0 then
			error("setmetatable: nil did not detach")
		end
	end)
	if not ok then return nil end
	metaFastCache[fn] = value
	return value
end

---@param plan table
function M.metafast(plan)
	if noMetaFast or not plan.rt then return end
	local ops, strs, consts = plan.ops, plan.strs, plan.consts
	local first, last = plan.first, plan.last
	local inlineInfo, typeInfo, chainSkip = plan.inlineInfo, plan.typeInfo, plan.chainSkip
	local info = {}
	for i = first, last do
		local ins = ops[i]
		-- One wanted result at most, the callee plus two arguments, and no
		-- other specialization claiming the site.
		if ins[1] == Op.CALL and ins[3] == 3 and ins[4] <= 2
		   and not chainSkip[i] and not inlineInfo[i] and not typeInfo[i] then
			local t = traceCall(ops, strs, consts, i)
			if t and t.lib == "_G" and t.name == "setmetatable" then
				local fn = resolveGlobal("setmetatable")
				local value = fn ~= nil and metaFastCallee(fn) or nil
				if value then info[i] = { callee = value } end
			end
		end
	end
	plan.metaFast = info
end

M.metaFastCallee = metaFastCallee

return M

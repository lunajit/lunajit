-- Typed speculation and forward dataflow.
--
-- Pass 1 inserts the guards the baseline feedback asks for: a load whose hint
-- saw exactly one type gets a GNUM/GSTR/GTAB after it, and an arithmetic op
-- whose hint never took the non-number slow path gets GNUM/GNUM2 on its
-- register operands.  Pass 2 runs a must-analysis over an 8-bit type-mask
-- lattice (join = OR, top = ANY) so lower.lua can specialize ops that are
-- numeric/table on every path.  Registers captured by a nested closure are
-- killed at every op that can call Lua code: the callee can write them
-- through the upvalue, so a fact derived before the call is not a fact after.
---
---@module "lj.opt.types"

local D = require("lj.opt.decode")

local M = {}

local T_NIL, T_BOOL, T_NUM = D.T_NIL, D.T_BOOL, D.T_NUM
local T_STR, T_TAB, T_FUN, T_CD = D.T_STR, D.T_TAB, D.T_FUN, D.T_CD
local ANY = 0xFF

local GUARD = { [T_NUM] = "GNUM", [T_TAB] = "GTAB" }

--- Compare ops lower.lua can turn into F-compares once both operands are
--- numbers.  VV forms guard `a` and `d`; K forms only `a` (the K side is a
--- number by construction), and ISEQK/ISNEK only when their K is a number.
local CMP_VV = { ISLT = true, ISGE = true, ISLE = true, ISGT = true, ISEQV = true, ISNEV = true }
local CMP_K = { ISLTK = true, ISGEK = true, ISLEK = true, ISGTK = true }
local CMP_SPEC = {}
for name in pairs(CMP_VV) do CMP_SPEC[name] = true end
for name in pairs(CMP_K) do CMP_SPEC[name] = true end
CMP_SPEC.ISEQK, CMP_SPEC.ISNEK = true, true

--- Baseline ops that lower.lua can turn into unchecked F-ops.
M.ARITH_F = {
	ADDVV = "FADD", SUBVV = "FSUB", MULVV = "FMUL", DIVVV = "FDIV",
	MODVV = "FMOD", POWVV = "FPOW",
	ADDVK = "FADDK", SUBVK = "FSUBK", MULVK = "FMULK", DIVVK = "FDIVK",
	MODVK = "FMODK", SUBKV = "FSUBKV", DIVKV = "FDIVKV",
}

local ARITH = {
	ADDVV = true, SUBVV = true, MULVV = true, DIVVV = true, MODVV = true,
	POWVV = true, IDIVVV = true,
	ADDVK = true, SUBVK = true, MULVK = true, DIVVK = true, MODVK = true,
	POWVK = true, IDIVVK = true, SUBKV = true, DIVKV = true,
}

local BIT = {
	BANDVV = true, BORVV = true, BXORVV = true, SHLVV = true, SHRVV = true, SARVV = true,
	BANDVK = true, BORVK = true, BXORVK = true, SHLVK = true, SHRVK = true, SARVK = true,
}

local CMP = {
	ISLT = true, ISGE = true, ISLE = true, ISGT = true, ISEQV = true, ISNEV = true,
	ISEQK = true, ISNEK = true, ISEQP = true, ISNEP = true,
	ISLTK = true, ISGEK = true, ISLEK = true, ISGTK = true,
	IST = true, ISF = true, ISTC = true, ISFC = true,
}

--- Ops that may invoke a metatable or a Lua closure (and so may write any
--- captured register of this frame through an upvalue).
local MAYCALL = {}
for name in pairs(ARITH) do MAYCALL[name] = true end
for name in pairs(BIT) do MAYCALL[name] = true end
for name in pairs(CMP) do MAYCALL[name] = true end
for _, name in ipairs({
	"UNM", "LEN", "CAT", "TGETV", "TGETS", "TGETI", "TSETV", "TSETS", "TSETI",
	"SELF", "GGET", "GSET", "CALL", "CALLT", "ITERC", "ITERN", "ITERI",
}) do MAYCALL[name] = true end

local function loadMask(o)
	if o.unsafeHint then return ANY end
	return D.loadType(o) or ANY
end

local function copy(pre, fs)
	local out = {}
	for r = 0, fs - 1 do out[r] = pre[r] end
	return out
end

local function newIns(name, bpc)
	return { name = name, spec = D.BYNAME[name], bpc = bpc, pc = bpc, hint = 0 }
end

local function constMask(v)
	if v == nil then return T_NIL end
	local t = type(v)
	if t == "boolean" then return T_BOOL end
	if t == "number" then return T_NUM end
	if t == "string" then return T_STR end
	return ANY
end

--- Splices the load-hint guards (after the load): a single-bit hint is a
--- speculation only worth relying on with an explicit check.
function M.insertHintGuards(d)
	local list = {}
	for i = 1, d.ncode do
		local o = d.ins[i]
		list[#list + 1] = o
		local t = D.loadType(o)
		local guard = t and GUARD[t]
		if guard then
			if o.bpc + 1 < d.ncode then
				local g = newIns(guard, o.bpc + 1)
				g.a = o.a
				g.role, g.op = "hint", o
				list[#list + 1] = g
				o.hintGuard = g
			else
				o.unsafeHint = true
			end
		end
	end
	list[#list + 1] = d.END
	d.ins = list
end

local function writesReg(o, r)
	if not o.writes then return false end
	for _, w in ipairs(o.writes) do
		if w[1] == r then return true end
	end
	return false
end

local function isBlockEnd(o)
	return o.spec.flags.term or o.spec.flags.pairjmp
		or (o.spec.c == "jmp" and o.name ~= "LOOP")
end

--- Guards the arithmetic feedback asks for, placed where their check is
--- cheapest: immediately after the defining instruction when it is in the same
--- basic block (so the check still dominates every use), otherwise before the
--- arithmetic op.  A register the analysis already proves numeric needs none.
function M.insertSpecGuards(d)
	local list = d.ins
	local n = #list - 1
	local index = {}
	for i = 1, n do index[list[i]] = i end
	local leader = { [1] = true }
	for i = 1, n do
		local t = list[i].target
		if t and t ~= d.END and index[t] then leader[index[t]] = true end
	end

	local reqs = {} -- insertion position (1-based old index) -> { bpc, regs }
	local blockStart = 1
	for i = 1, n do
		local o = list[i]
		if i > 1 and (leader[i] or isBlockEnd(list[i - 1])) then blockStart = i end
		local regs
		if M.ARITH_F[o.name] and o.hint & D.HNONNUM == 0 then
			regs = {}
			if o.spec.b == "reg" then regs[#regs + 1] = o.b end
			if o.spec.c == "reg" and o.c ~= o.b then regs[#regs + 1] = o.c end
		elseif CMP_SPEC[o.name] and o.hint & D.HNONNUM == 0 then
			if CMP_VV[o.name] then
				regs = { o.a, o.d }
			elseif CMP_K[o.name] then
				regs = { o.a }
			elseif type(D.const(d, o.d)) == "number" then
				regs = { o.a }
			end
		end
		if regs and o.pre then
			for _, r in ipairs(regs) do
				if o.pre[r] ~= T_NUM then
					local pos, def = i, nil
					for j = i - 1, blockStart, -1 do
						if writesReg(list[j], r) then def = j break end
					end
					if def then
						-- Never split a compare from its JMP.
						if not list[def].spec.flags.pairjmp then pos = def + 1 end
					end
					local e = reqs[pos]
					if not e then
						e = { bpc = (def and pos == def + 1) and (list[def].bpc + 1) or o.bpc, regs = {} }
						reqs[pos] = e
					end
					e.regs[r] = true
				end
			end
		end
	end

	local out = {}
	for i = 1, n + 1 do
		local e = reqs[i]
		if e then
			local regs = {}
			for r in pairs(e.regs) do regs[#regs + 1] = r end
			table.sort(regs)
			local j = 1
			while j <= #regs do
				local g
				if j + 2 <= #regs then
					g = newIns("GNUM2", e.bpc)
					g.a, g.b, g.c = regs[j], regs[j + 1], regs[j + 2]
					j = j + 3
				elseif j + 1 <= #regs then
					g = newIns("GNUM2", e.bpc)
					g.a, g.b, g.c = regs[j], regs[j + 1], regs[j + 1]
					j = j + 2
				else
					g = newIns("GNUM", e.bpc)
					g.a = regs[j]
					j = j + 1
				end
				g.role = "num"
				out[#out + 1] = g
			end
		end
		if i <= n then out[#out + 1] = list[i] end
	end
	out[#out + 1] = d.END
	d.ins = out
end

--- Successors and the per-edge out state.  `pre` is the in state; returns a
--- list of {to = instruction, state = masks} and the writes performed by the
--- instruction (per the primary/body edge, for hoist's write scan).
local function transfer(d, o, pre, nxt, idx)
	local fs = d.proto.framesize
	local out = copy(pre, fs)
	local writes = {}
	local name = o.name
	local function W(r, m)
		if r and r >= 0 and r < fs then out[r] = m; writes[#writes + 1] = { r, m } end
	end

	if name == "MOV" then W(o.a, pre[o.d])
	elseif name == "KGET" then W(o.a, constMask(D.const(d, o.d)))
	elseif name == "KSHORT" then W(o.a, T_NUM)
	elseif name == "KPRI" then W(o.a, o.d == 0 and T_NIL or T_BOOL)
	elseif name == "KNIL" then for r = o.a, o.d do W(r, T_NIL) end
	elseif name == "NOT" then W(o.a, T_BOOL)
	elseif name == "UNM" then W(o.a, pre[o.d] == T_NUM and T_NUM or ANY)
	elseif name == "LEN" then W(o.a, ANY)
	elseif name == "BNOT" then W(o.a, pre[o.d] == T_NUM and T_NUM or ANY)
	elseif ARITH[name] then
		if o.speculate then W(o.a, T_NUM)
		elseif o.spec.c == "kn" or o.spec.b == "kn" then
			local r = o.spec.b == "reg" and o.b or o.c
			W(o.a, pre[r] == T_NUM and T_NUM or ANY)
		else
			W(o.a, pre[o.b] == T_NUM and pre[o.c] == T_NUM and T_NUM or ANY)
		end
	elseif BIT[name] then
		-- bitResult returns a cdata when either operand is one, a number only
		-- when both are numbers (the K operand of a VK form is always a number).
		local ok
		if o.spec.c == "kn" then ok = pre[o.b] == T_NUM
		elseif o.spec.b == "reg" then ok = pre[o.b] == T_NUM and pre[o.c] == T_NUM
		else ok = pre[o.c] == T_NUM end
		W(o.a, ok and T_NUM or ANY)
	elseif name == "CAT" then W(o.a, ANY)
	elseif name == "TNEW" then W(o.a, T_TAB)
	elseif name == "UGET" then W(o.a, loadMask(o))
	elseif name == "SELF" then
		W(o.a, loadMask(o))
		W(o.a + 1, pre[o.b])
	elseif name == "FNEW" then W(o.a, T_FUN)
	elseif name == "VARG" then
		if o.b == 2 then W(o.a, loadMask(o))
		elseif o.b == 0 then for r = o.a, fs - 1 do W(r, ANY) end
		else for r = o.a, o.a + o.b - 2 do W(r, ANY) end end
	elseif name == "VARGT" then W(o.a, T_TAB)
	elseif name == "CALL" then
		if o.c == 2 then W(o.a, loadMask(o))
		elseif o.c == 0 then for r = o.a, fs - 1 do W(r, ANY) end
		else for r = o.a, o.a + o.c - 2 do W(r, ANY) end end
	elseif name == "TGETV" or name == "TGETS" or name == "TGETI" or name == "GGET" then
		W(o.a, loadMask(o))
	elseif name == "ISTC" or name == "ISFC" then W(o.a, pre[o.d])
	elseif name == "ITERC" then
		for r = o.a, o.a + (o.b > 0 and o.b - 2 or 0) do W(r, ANY) end
	elseif name == "ITERN" then
		W(o.a, ANY); W(o.a + 1, ANY); W(o.a - 1, T_NUM)
	elseif name == "ITERI" then
		W(o.a, T_NUM); W(o.a + 1, ANY); W(o.a - 1, T_NUM)
	elseif name == "GNUM" then out[o.a] = T_NUM
	elseif name == "GNUM2" then out[o.a], out[o.b], out[o.c] = T_NUM, T_NUM, T_NUM
	elseif name == "GSTR" then out[o.a] = T_STR
	elseif name == "GTAB" or name == "GNOMT" then out[o.a] = T_TAB
	elseif name == "GFUN" then out[o.a] = T_FUN
	elseif name == "GVAL" then out[o.a] = constMask(o.xkValue)
	elseif name == "GCT" then out[o.a] = T_CD
	end

	-- A call can write any captured slot through an upvalue.
	if MAYCALL[name] and next(d.captured) then
		for r, v in pairs(d.captured) do
			if type(r) == "number" and v then out[r] = ANY end
		end
	end

	local succs = {}
	local function edge(to, st) if to and to.name ~= "END" then succs[#succs + 1] = { to = to, state = st } end end

	if name == "JMP" or name == "ISNEXT" then
		edge(o.target, out)
	elseif name == "RET" or name == "RET0" or name == "RET1" or name == "CALLT" then
		-- no successor
	elseif name == "FORI" then
		for r = o.a, o.a + 3 do out[r] = T_NUM; writes[#writes + 1] = { r, T_NUM } end
		edge(nxt, out)
		local exit = copy(pre, fs)
		exit[o.a], exit[o.a + 1], exit[o.a + 2] = T_NUM, T_NUM, T_NUM
		edge(o.target, exit)
	elseif name == "FORL" then
		out[o.a] = T_NUM
		out[o.a + 3] = T_NUM
		writes[#writes + 1] = { o.a, T_NUM }
		writes[#writes + 1] = { o.a + 3, T_NUM }
		edge(o.target, out)
		local exit = copy(pre, fs)
		exit[o.a] = T_NUM
		edge(nxt, exit)
	elseif name == "ITERL" then
		out[o.a - 1] = ANY
		writes[#writes + 1] = { o.a - 1, ANY }
		edge(o.target, out)
		edge(nxt, copy(pre, fs))
	elseif o.spec.flags.pairjmp then
		-- The compare enters its JMP or skips it; the JMP word itself never
		-- runs after a compare, so both edges leave the compare directly.
		edge(o.target, out)
		edge(idx[o] and idx[o] + 2 and d.byIndex[idx[o] + 2], out)
	else
		edge(nxt, out)
	end
	return succs, writes
end

--- Runs the dataflow to a fixed point and attaches each instruction's in
--- state and writes.  Returns false (plus a reason) if no instruction is
--- reachable at all.
function M.analyze(d)
	local list = d.ins
	local count = #list - 1 -- exclude END
	d.byIndex = list
	local idx, nxt = {}, {}
	for i = 1, count do
		local o = list[i]
		idx[o] = i
		nxt[o] = list[i + 1]
	end
	local fs = d.proto.framesize
	local entry = {}
	for r = 0, fs - 1 do entry[r] = ANY end

	local states, queue, queued = {}, {}, {}
	local function enqueue(o, st)
		local cur = states[o]
		if not cur then
			states[o] = st
			if not queued[o] then queued[o] = true; queue[#queue + 1] = o end
			return
		end
		local changed = false
		for r = 0, fs - 1 do
			local v = cur[r] | st[r]
			if v ~= cur[r] then cur[r] = v; changed = true end
		end
		if changed and not queued[o] then queued[o] = true; queue[#queue + 1] = o end
	end

	enqueue(list[1], entry)
	while #queue > 0 do
		local o = queue[#queue]
		queue[#queue] = nil
		queued[o] = nil
		local succs = transfer(d, o, states[o], nxt[o], idx)
		for _, e in ipairs(succs) do enqueue(e.to, e.state) end
	end

	for i = 1, count do
		local o = list[i]
		local pre = states[o]
		if pre then
			o.pre = pre
			o.writes = select(2, transfer(d, o, pre, nxt[o], idx))
		end
	end
end

--- Arithmetic ops whose hint never saw a non-number will be guarded (their
--- register operands are checked before the op), so their result is numeric
--- even before the guards are placed.  Marking that up front keeps later
--- analysis from asking for guards on an earlier result of the same chain.
local function markSpeculate(d)
	for i = 1, d.ncode do
		local o = d.ins[i]
		if M.ARITH_F[o.name] and o.hint & D.HNONNUM == 0 then o.speculate = true end
	end
end

function M.run(d)
	markSpeculate(d)
	M.insertHintGuards(d)
	M.analyze(d)
	M.insertSpecGuards(d)
	M.analyze(d)
end

return M

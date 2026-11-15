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

--- Syntactic "does u write R[r]" for the pre-dataflow hint scan.
local function writesIs(o, r)
	local spec = o.spec
	if spec.a == "dst" and o.a == r then return true end
	if o.name == "KNIL" and r >= o.a and r <= o.d then return true end
	if spec.a == "base" then
		if o.name == "CALL" or o.name == "ITERC" or o.name == "ITERN" or o.name == "ITERI" then
			return r >= o.a and (o.c == 0 or r <= o.a + o.c - 2)
		elseif o.name == "VARG" then
			return r >= o.a and (o.b == 0 or r <= o.a + o.b - 2)
		elseif o.name == "SELF" then
			return r == o.a + 1
		end
	end
	return false
end

--- A same-block forward scan: does any instruction before the register is
--- rewritten use it in a position lower.lua would specialize?  A hint guard
--- is only worth a dispatched check when it enables such a use; otherwise the
--- load's mask is marked unsafe and the fact is not trusted at all.
local function isBlockEnd(o)
	return o.spec.flags.term or o.spec.flags.pairjmp
		or (o.spec.c == "jmp" and o.name ~= "LOOP")
end

local function hintNeeded(list, i, n, leader, r, kind)
	for j = i + 1, n do
		if leader[j] then return false end
		local u = list[j]
		local spec = u.spec
		local relevant = false
		if kind == T_NUM then
			if spec.b == "reg" and u.b == r and ARITH[u.name] then
				relevant = u.hint & D.HNONNUM == 0
			elseif spec.c == "reg" and u.c == r and ARITH[u.name] then
				relevant = u.hint & D.HNONNUM == 0
			elseif CMP_VV[u.name] and (u.a == r or u.d == r) then
				relevant = u.hint & D.HNONNUM == 0
			elseif (CMP_K[u.name] or u.name == "ISEQK" or u.name == "ISNEK") and u.a == r then
				relevant = u.hint & D.HNONNUM == 0
			elseif (u.name == "TGETV" or u.name == "TSETV") and u.c == r then
				relevant = true
			end
		else
			relevant = spec.b == "reg" and u.b == r and (u.name == "TGETS" or u.name == "TSETS"
				or u.name == "TGETV" or u.name == "TSETV" or u.name == "SELF")
		end
		if relevant then return true end
		if writesIs(u, r) then return false end
		if isBlockEnd(u) then return false end
	end
	return false
end

--- Whether the baseline instruction at 1-based index `i` is inside a natural
--- loop (indices over the pre-guard list).
local function insideLoop(d, index, i)
	for _, L in ipairs(d.loops) do
		local s = index[L.bodyStart] or index[L.header]
		local e
		if L.kind == "loop" then e = index[L.endIns] and (index[L.endIns] - 1) or 0
		else e = index[L.latch] end
		if s and e and i >= s and i <= e then return true end
	end
	return false
end

--- Splices the load-hint guards (after the load) when the hinted type is
--- actually consumed by a specializable op in the same basic block.
function M.insertHintGuards(d)
	local list, n = d.ins, d.ncode
	local index, leader = {}, { [1] = true }
	for i = 1, n do index[list[i]] = i end
	for i = 1, n do
		local t = list[i].target
		if t and t.bpc < n then leader[index[t]] = true end
		if i < n and isBlockEnd(list[i]) then leader[i + 1] = true end
	end
	local out = {}
	for i = 1, n do
		local o = list[i]
		out[#out + 1] = o
		local t = D.loadType(o)
		local guard = t and GUARD[t]
		if guard then
			if o.bpc + 1 < d.ncode and not insideLoop(d, index, i)
				and hintNeeded(list, i, n, leader, o.a, t) then
				local g = newIns(guard, o.bpc + 1)
				g.a = o.a
				g.role, g.op = "hint", o
				out[#out + 1] = g
				o.hintGuard = g
			else
				o.unsafeHint = true
			end
		end
	end
	out[#out + 1] = d.END
	d.ins = out
end

local function writesReg(o, r)
	if not o.writes then return false end
	for _, w in ipairs(o.writes) do
		if w[1] == r then return true end
	end
	return false
end

--- Loop ranges over the current list (for the hoistability filter below).
local function loopRanges(d, list, index, n)
	local out = {}
	for _, L in ipairs(d.loops) do
		local s = index[L.bodyStart] or index[L.header]
		local e
		if L.kind == "loop" then e = (index[L.endIns] or (n + 1)) - 1
		else e = index[L.latch] end
		if s and e and e >= s then
			out[#out + 1] = { start = s, endIns = e, bodyStart = L.bodyStart }
		end
	end
	return out
end

--- Whether a guard on `r` would be hoisted out of `loop` by hoist.lua: the
--- loop never writes it with another type, and if it does write it, the entry
--- state already proves the type.  A guard that cannot hoist costs a dispatch
--- per iteration, which measures worse than the baseline op it would replace.
local function hoistable(list, r, loop)
	local wrote = false
	for i = loop.start, loop.endIns do
		local o = list[i]
		if o.writes then
			for _, w in ipairs(o.writes) do
				if w[1] == r then
					if w[2] ~= T_NUM then return false end
					wrote = true
				end
			end
		end
	end
	if not wrote then return true end
	local pre = loop.bodyStart.pre
	return pre ~= nil and pre[r] == T_NUM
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

	local loops = loopRanges(d, list, index, n)
	local function inLoop(i)
		local best
		for _, L in ipairs(loops) do
			if i >= L.start and i <= L.endIns and (not best or L.start > best.start) then best = L end
		end
		return best
	end
	local reqs = {} -- insertion position (1-based old index) -> { bpc, regs }
	local added = 0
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
					local L = inLoop(i)
					if not L or not hoistable(list, r, L) then goto continue end
					local pos, def = i, nil
					for j = i - 1, blockStart, -1 do
						if writesReg(list[j], r) then def = j break end
					end
					local bpc = o.bpc
					if def then
						-- Never split a compare from its JMP.
						if not list[def].spec.flags.pairjmp then
							pos, bpc = def + 1, list[def].bpc + 1
						end
					elseif blockStart > 1 or i > 1 then
						-- No definition in the block: one guard after the block's
						-- first instruction dominates every use in it, so uses
						-- share the check.  Skip blocks that start on a compare
						-- or terminator (the guard could split a pair or be
						-- unreachable).
						local first = list[blockStart]
						if not (first.spec.flags.pairjmp or first.spec.flags.term) and blockStart < i then
							pos, bpc = blockStart + 1, first.bpc + 1
						end
					end
					local e = reqs[pos]
					if not e then
						e = { bpc = bpc, regs = {} }
						reqs[pos] = e
					end
					if not e.regs[r] then e.regs[r] = true; added = added + 1 end
				end
				::continue::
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
	return added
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

function M.run(d)
	M.insertHintGuards(d)
	M.analyze(d)
	-- A guard makes its operands numeric, so results of an early arithmetic op
	-- can enable later ones.  Two rounds are enough (the fact set only grows);
	-- the loop guard is belt and braces.
	for _ = 1, 3 do
		M.analyze(d)
		if M.insertSpecGuards(d) == 0 then break end
	end
end

return M

-- Loop optimization: copy-substitution unrolling as lj_opt_loop.c.
--
-- The recorder records exactly one iteration of the loop body, linearly, from
-- the loop's body start up to (and including) the loop op's semantics.  This
-- module then:
--
--   1. emits LOOP, separating the pre-roll (the recorded iteration, which
--      executes once on trace entry and carries all the invariant work) from
--      the loop body;
--   2. walks every pre-roll instruction in order and re-emits it through
--      fold() with its operands replaced by subst[].  An SLOAD in the copy is
--      replaced by the ref the slot holds at the end of the recorded
--      iteration (from the final slot state): that is the loop-carried value.
--      Pure invariant work CSEs back to the pre-roll ref and disappears from
--      the body; that is the invariant hoisting;
--   3. copies the snapshots of guards that landed in the body (guards that
--      folded away or CSE'd to the pre-roll cannot fail later and need none),
--      substituting their slot refs and adding the loop-carried slots the
--      recorded snapshot did not mention yet (an exit at an early guard must
--      restore the previous iteration's values);
--   4. emits one PHI(left = pre-roll ref, right = substituted ref) after the
--      body for every ref whose substitution differs and that the body uses
--      (or that a copied snapshot restores);
--   5. rewrites the body's uses of those refs to the PHI: the backend gives a
--      PHI the register of its right operand and copies the left operand at
--      the LOOP, so a use inside the body must name the PHI, not the pre-roll
--      instruction (the backend does not rename PHI operands itself).
--
-- A guard that folds to FAIL, or a loop-carried slot whose recorded final ref
-- has a different type from the entry SLOAD's guard, aborts the trace with
-- 'loop:unstable' (the interpreter keeps running the loop).

local IR = require("lj.trace.ir")
local fold = require("lj.trace.opt.fold")

local T, OP = IR.T, IR.OP
local REF_BIAS, GUARD = IR.REF_BIAS, IR.GUARD

local M = {}

local function basetype(t) return t % 32 end
local function isguard(t) return t % 0x100 >= GUARD end
local function isinst(x) return type(x) == "number" and x >= REF_BIAS end

--- Apply the substitution table to one operand.
local function sub(subst, x)
	if isinst(x) then
		local r = subst[x]
		if r ~= nil then return r end
	end
	return x
end

--- Rewrite a post-substitution ref to its PHI when it has one.
local function resolve(phis, x)
	if isinst(x) and phis[x] then return phis[x] end
	return x
end

--- Copy one recorded snapshot: substitute the refs it names and add the
--- loop-carried slots it does not name yet.  `want` collects PHI candidates.
--- Returns the new snapshot number, or nil + reason on type instability.
local function copySnap(J, st, os, loopRef, subst, phis, want, gpos)
	local final, written = st.slots, st.written
	local entries, seen = {}, {}
	local function add(slot, ref)
		entries[#entries + 1] = { slot, ref }
		seen[slot] = true
	end
	for _, e in ipairs(os.entries) do
		local slot, r = e[1], e[2]
		local nr
		if isinst(r) and r < loopRef and J.op[r] == OP.SLOAD
			and J.a[r] == slot then
			-- A slot read but not written before this guard: its value is the
			-- one carried into the iteration (the SLOAD's final slot ref).
			local f = final[slot]
			if f == nil then return nil, "loop:unstable" end
			if basetype(J.t[f]) ~= basetype(J.t[r]) then
				return nil, "loop:unstable"
			end
			if isinst(f) and subst[f] ~= f then
				want(f)
				nr = phis[f] or f
			else
				nr = f
			end
		elseif isinst(r) and r < loopRef then
			-- Position-derived like lj_opt_loop's loop_subst_snap: a re-emitted
			-- pre-roll instruction is defined at the same place in the body, so
			-- its copy is the value this guard sees.  Only a copy that would be
			-- defined after the guard (reordering) falls back to the carried
			-- PHI.
			local s = subst[r]
			if isinst(s) and gpos and s > gpos then
				nr = resolve(phis, r)
			else
				nr = resolve(phis, s or r)
			end
		else
			nr = r
		end
		add(slot, nr)
	end
	-- Slots written later in the body (not mentioned by the recorded
	-- snapshot) still hold their previous-iteration value at this guard.
	for slot in pairs(written) do
		if not seen[slot] and final[slot] ~= nil then
			local f = final[slot]
			local nr
			if isinst(f) and subst[f] and subst[f] ~= f then
				want(f)
				nr = phis[f] or f
			else
				nr = f
			end
			add(slot, nr)
		end
	end
	table.sort(entries, function(a, b) return a[1] < b[1] end)
	local sn = J:snapshot(os.pc, entries, os.frames)
	return sn
end

--- Run the loop optimization on a fully recorded iteration.
--- st = { slots = {[slot]=ref}, written = {[slot]=true},
---        hoist = {[ref]=true} } (see record.lua).
--- Returns true, or nil + reason ("loop:unstable").
function M.run(J, st)
	local loopRef = J:emit(OP.LOOP, T.NIL, 0, 0)
	local final, written, hoist = st.slots, st.written, st.hoist or {}
	local subst, snaps = {}, {}

	-- 1. Copy-substitute the recorded iteration.
	for ins = REF_BIAS, loopRef - 1 do
		local op, t = J.op[ins], J.t[ins]
		if hoist[ins] then
			-- An entry guard whose property holds for every iteration (the
			-- FOR range proof).  It is checked once, on trace entry.
			subst[ins] = ins
		elseif op == OP.SLOAD then
			local key = J.a[ins]
			local f = final[key]
			if f == nil then return nil, "loop:unstable" end
			if basetype(J.t[f]) ~= basetype(t) then
				return nil, "loop:unstable"
			end
			subst[ins] = f
		elseif op == OP.PHI or op == OP.LOOP then
			return nil, "loop:unstable"
		else
			local a, b = sub(subst, J.a[ins]), sub(subst, J.b[ins])
			local r
			if op == OP.CALLN and not (J.keep and J.keep[ins])
				and a == J.a[ins] and b == J.b[ins] then
				-- Pure helper with invariant arguments: keep the pre-roll ref.
				r = ins
			else
				r = fold(J, op, t, a, b)
				if r == fold.FAIL then return nil, "loop:unstable" end
				if r == fold.DROP then
					r = nil
				elseif r >= REF_BIAS and r ~= ins then
					if J.helper[ins] then J.helper[r] = J.helper[ins] end
					if J.keep and J.keep[ins] then J.keep[r] = true end
					-- Per-op FFI metadata lives outside the IR arrays: the C
					-- width/sign of an XLOAD/XSTORE, the byte scale of an
					-- AREF, a CALLXS signature and a value-struct construct.
					if J.xkind and J.xkind[ins] then J.xkind[r] = J.xkind[ins] end
					if J.xoff and J.xoff[ins] then J.xoff[r] = J.xoff[ins] end
					if J.ascale and J.ascale[ins] then J.ascale[r] = J.ascale[ins] end
					if J.xcall and J.xcall[ins] then J.xcall[r] = J.xcall[ins] end
					if J.xnew and J.xnew[ins] then J.xnew[r] = J.xnew[ins] end
					if J.vbase and J.vbase[J.a[ins]] and isinst(a) then
						J.vbase[a] = true
					end
				end
			end
			subst[ins] = r or ins
			-- Copy the snapshot of every re-emitted instruction that has one,
			-- not only those whose type carries the GUARD bit: HREFK is emitted
			-- with a snapshot while its type stays T.PTR, and the backend needs
			-- that snapshot for the copied guard as well.  J.snap is set only at
			-- recorder exit points, so this cannot copy a snapshot onto a
			-- non-guard instruction that has none.
			if r and r > loopRef and J.snap[ins] then
				snaps[#snaps + 1] = { orig = J.snap[ins], ref = r }
			end
		end
	end

	-- 2. Collect PHI candidates: every loop-carried slot, and every pre-roll
	-- ref a copied instruction still uses.
	local phis, wantSet, cand = {}, {}, {}
	local function want(r)
		if isinst(r) and subst[r] ~= nil and subst[r] ~= r
			and not wantSet[r] then
			wantSet[r] = true
			cand[#cand + 1] = r
		end
	end
	for slot in pairs(written) do
		local f = final[slot]
		if isinst(f) and subst[f] ~= nil and subst[f] ~= f then want(f) end
	end
	for r = loopRef + 1, J.nins - 1 do
		if J.op[r] ~= OP.PHI then
			want(J.a[r])
			want(J.b[r])
		end
	end
	-- A fallback snapshot entry can name a written slot's final ref even when
	-- no copied instruction uses it.
	for _, p in ipairs(snaps) do
		local os = J.snaps[p.orig]
		for _, e in ipairs(os.entries) do
			if isinst(e[2]) and e[2] < loopRef then
				local f = final[e[1]]
				if f and isinst(f) and subst[f] ~= f then want(f) end
			end
		end
	end
	table.sort(cand)
	for _, lref in ipairs(cand) do
		local phiRef = J:emit(OP.PHI, basetype(J.t[lref]), lref, subst[lref])
		phis[lref] = phiRef
	end

	-- 3. Resolve PHI back edges that name another loop-carried pre-roll ref.
	for _, lref in ipairs(cand) do
		local pr = phis[lref]
		local b = J.b[pr]
		if isinst(b) and b < loopRef and phis[b] then J.b[pr] = phis[b] end
	end

	-- 4. Rewrite the body's uses of pre-roll refs to their PHIs.
	for r = loopRef + 1, J.nins - 1 do
		if J.op[r] ~= OP.PHI then
			J.a[r] = resolve(phis, J.a[r])
			J.b[r] = resolve(phis, J.b[r])
		end
	end

	-- 5. Copy the guarded snapshots (after the PHIs exist).
	for _, p in ipairs(snaps) do
		local sn, why = copySnap(J, st, J.snaps[p.orig], loopRef, subst,
			phis, want, p.ref)
		if not sn then return nil, why end
		J.snap[p.ref] = sn
	end
	return true
end

return M

-- Memory optimization: load forwarding and load CSE for ALOAD/HLOAD/ULOAD/
-- FLOAD, the restricted port of lj_opt_mem.c described in PLAN.md.
--
-- A load walks back over the instruction stream to find the nearest store to
-- the same memory.  Same address/field -> the stored value is forwarded (and
-- the load's type guard becomes unnecessary, because the stored value's type
-- is checked first).  A provably different array slot or hash node is skipped;
-- anything that might alias stops the walk.  A previous load of the same
-- memory can be reused when no store/call intervenes -- this is what hoists
-- the invariant table-shape loads (asize/arr/node/hmask) and the guards built
-- on them out of a loop body.
--
-- The walk deliberately crosses LOOP when called from the copied loop body:
-- a store in the pre-roll (the previous iteration) dominates the back edge,
-- so forwarding its value into the body is valid.  Side-effecting calls stop
-- every kind of load; TNEW/TDUP/NEWREF stop FLOAD (they can change a table's
-- shape).  TBAR only touches the GC remembered set, not the data.
--
-- fold.lua calls M.fwd for every op whose MODE has the "load" flag.  Returns
-- an existing ref to reuse, or nil to emit the load.

local IR = require("lj.trace.ir")

local T, OP = IR.T, IR.OP
local REF_BIAS = IR.REF_BIAS

local M = {}

local function basetype(t) return t % 32 end
local function isinst(J, x) return type(x) == "number" and x >= REF_BIAS end

-- Opcodes that can write memory or change a table's shape/layout.  A load
-- must not be moved across them.
-- NEWREF reallocates a table's node array, so a pointer taken before it (an
-- HREF/HREFK node) is stale: no load may be forwarded across it.
local CALL_STOP = { [OP.CALLS] = true, [OP.CALLXS] = true,
	[OP.NEWREF] = true }
local SHAPE_STOP = {
	[OP.CALLS] = true, [OP.CALLXS] = true, [OP.TNEW] = true,
	[OP.TDUP] = true, [OP.NEWREF] = true,
}
-- FLOAD field ids (must match asm.FIELD): arr/asize/node/hmask are the table
-- shape fields; the rest (meta, uv, len, hash, clouv) never change by stores.
local SHAPE_FIELD = { [1] = true, [2] = true, [3] = true, [4] = true,
	[10] = true }

--- Are address refs `x` and `y` provably different memory?
local function differ(J, x, y)
	if x == y then return false end
	if not (isinst(J, x) and isinst(J, y)) then return false end
	local ox, oy = J.op[x], J.op[y]
	if ox == OP.AREF and oy == OP.AREF then
		if J.a[x] == J.a[y] and J:isconst(J.b[x]) and J:isconst(J.b[y]) then
			return J.kvals[J.b[x]] ~= J.kvals[J.b[y]]
		end
	elseif ox == OP.HREFK and oy == OP.HREFK then
		return J.a[x] ~= J.a[y] or J.b[x] ~= J.b[y]
	end
	return false
end

--- The value a store writes, if it is compatible with a load of type `want`.
local function storeValue(J, ref, want)
	local v = J.b[ref]
	if type(v) ~= "number" then return nil end
	if basetype(J.t[v]) ~= want then return nil end
	return v
end

-- Walk back over instructions from `top` (the ref before the new instruction)
-- to REF_BIAS.  `match` handles the store and load of the same memory; it
-- returns nil to continue, a ref to forward, or false to stop.
local function walk(J, top, match)
	for ref = top, REF_BIAS, -1 do
		local r = match(ref)
		if r ~= nil then
			if r == false then return nil end
			return r
		end
	end
	return nil
end

--- ALOAD: a is the element address (an AREF result), b is unused (0).
local function fwdAload(J, want, a, b)
	local top = J.nins - 1
	return walk(J, top, function(ref)
		local o = J.op[ref]
		if o == OP.ALOAD then
			if J.a[ref] == a and J.b[ref] == b then
				if basetype(J.t[ref]) == want then return ref end
				return false
			end
		elseif o == OP.ASTORE then
			if J.a[ref] == a then
				return storeValue(J, ref, want) or false
			end
			if not differ(J, J.a[ref], a) then return false end
		elseif CALL_STOP[o] then
			return false
		end
		return nil
	end)
end

--- HLOAD: a is the node value address (HREFK result), b unused (0).
local function fwdHload(J, want, a, b)
	local top = J.nins - 1
	return walk(J, top, function(ref)
		local o = J.op[ref]
		if o == OP.HLOAD then
			if J.a[ref] == a and J.b[ref] == b then
				if basetype(J.t[ref]) == want then return ref end
				return false
			end
		elseif o == OP.HSTORE then
			if J.a[ref] == a then
				return storeValue(J, ref, want) or false
			end
			if not differ(J, J.a[ref], a) then return false end
		elseif CALL_STOP[o] then
			return false
		end
		return nil
	end)
end

--- ULOAD: a is the upvalue Value address (UREFO/UREFC result).
local function fwdUload(J, want, a)
	local top = J.nins - 1
	return walk(J, top, function(ref)
		local o = J.op[ref]
		if o == OP.ULOAD then
			if J.a[ref] == a then
				if basetype(J.t[ref]) == want then return ref end
				return false
			end
		elseif o == OP.USTORE then
			-- Only a store to the very same upvalue can alias.
			if J.a[ref] == a then
				return storeValue(J, ref, want) or false
			end
			return false
		elseif CALL_STOP[o] then
			return false
		end
		return nil
	end)
end

--- FLOAD: a is the object and b the field id.
local function fwdFload(J, want, a, b)
	local shape = SHAPE_FIELD[b]
	local top = J.nins - 1
	return walk(J, top, function(ref)
		local o = J.op[ref]
		if o == OP.FLOAD then
			if J.a[ref] == a and J.b[ref] == b then
				if basetype(J.t[ref]) == want then return ref end
				return false
			end
		elseif o == OP.FSTORE then
			-- A field store invalidates the cached load; its value layout is
			-- not used by the recorder, so stop rather than forward.
			if J.a[ref] == a then return false end
		elseif SHAPE_STOP[o] then
			if shape or CALL_STOP[o] then return false end
		end
		return nil
	end)
end

--- A cdata raw load: XLOAD at base `a` plus the literal offset `b`.
-- Two accesses through a value struct never alias C memory (PLAN.md §FFI):
-- a VSTRUCT base's bytes have no C address, so a store through one cannot be
-- observed by any other base, and vice versa.  Two different VSTRUCT base refs
-- are different objects.  For an ordinary cdata base only the same ref can
-- alias, and then the constant byte ranges decide.
local function xrange(J, ref)
	local k = J.xkind and J.xkind[ref]
	local size = k and k.sz
	if not size then
		if k and k.fp then size = k.fp == "f32" and 4 or 8
		else size = 1 end
	end
	return (J.xoff and J.xoff[ref]) or 0, size
end

local function xalias(J, storeBase, loadBase)
	if storeBase == loadBase then return true end
	if J.vbase and (J.vbase[storeBase] or J.vbase[loadBase]) then return false end
	return true
end

local function fwdXload(J, want, a, b)
	local top = J.nins - 1
	-- The recorder sets J.xnext around the fold, so the new load's C width is
	-- known here (two NUM loads of f32 and f64 differ in size).
	local nk = J.xnext
	local sz = 8
	if nk then
		sz = nk.sz or (nk.fp and (nk.fp == "f32" and 4 or 8)) or 1
	end
	local function rangeOf(ref)
		return xrange(J, ref)
	end
	return walk(J, top, function(ref)
		local o = J.op[ref]
		if o == OP.XLOAD then
			local oa = J.a[ref]
			if oa == a then
				local ooff = J.xoff and J.xoff[ref] or J.b[ref]
				local _, osz = rangeOf(ref)
				if ooff == b and osz == sz then
					if basetype(J.t[ref]) == want then return ref end
					return false
				end
				if ooff + osz <= b or b + sz <= ooff then
					-- Disjoint constant ranges do not alias.
				else
					return false
				end
			elseif not xalias(J, oa, a) then
				-- No alias (a value struct vs. anything else).
			else
				return false
			end
		elseif o == OP.XSTORE then
			local oa = J.a[ref]
			if oa == a then
				local ooff, osz = rangeOf(ref)
				if ooff == b and osz == sz then
					return storeValue(J, ref, want) or false
				end
				if ooff + osz <= b or b + sz <= ooff then
					-- Disjoint.
				else
					return false
				end
			elseif not xalias(J, oa, a) then
				-- A value-struct store never aliases this load.
			else
				return false
			end
		elseif CALL_STOP[o] then
			return false
		end
		return nil
	end)
end

--- Forward or common a load.  Returns an existing ref or nil.
function M.fwd(J, op, t, a, b)
	local want = basetype(t)
	if op == OP.XLOAD then
		return fwdXload(J, want, a, b)
	end
	if op == OP.ALOAD then
		return fwdAload(J, want, a, b)
	elseif op == OP.HLOAD then
		return fwdHload(J, want, a, b)
	elseif op == OP.ULOAD then
		return fwdUload(J, want, a)
	elseif op == OP.FLOAD then
		return fwdFload(J, want, a, b)
	end
	return nil
end

return M

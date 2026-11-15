-- Decoding hot baseline bytecode into instruction objects for the RBO pipeline.
--
-- Every instruction is a table with the operand fields of src/ops.lua, its
-- baseline pc (`bpc`, the map entry it starts with), the raw hint word and,
-- for jump-mode ops, an object reference `target` instead of a pc so that the
-- later passes can insert and delete instructions without patching offsets.
-- The list ends in an `END` sentinel that stands for the one-past-the-end pc.
---
---@module "lj.opt.decode"

local ops = require("lj.ops")

local M = {}

--- Opcode specs by 0-based number and by name.
local SPEC, BYNAME = {}, {}
for i, op in ipairs(ops) do
	local spec = {
		idx = i - 1, name = op.name, ad = op.d ~= nil,
		a = op.a, b = op.b, c = op.c or op.d,
		flags = op.flags or {},
	}
	SPEC[i - 1] = spec
	BYNAME[op.name] = spec
end

M.SPEC, M.BYNAME = SPEC, BYNAME
M.HNONNUM = 0x80000000
M.HPAYLOAD = 0xFFFFFF

--- Load ops whose fixed-1 result hint is trustworthy per src/ops.lua.
local HINTED_LOADS = {
	TGETV = true, TGETS = true, TGETI = true, GGET = true, UGET = true, SELF = true,
}

--- Single-bit type-mask values (src/ops.lua: T_NIL=1 ... T_CD=128).
M.T_NIL, M.T_BOOL, M.T_NUM = 1, 2, 4
M.T_STR, M.T_TAB, M.T_FUN = 8, 16, 32
M.T_NAT, M.T_CD = 64, 128

--- The guard that checks a register for each type the optimizer speculates.
M.GUARD_NAME = { [M.T_NUM] = "GNUM", [M.T_TAB] = "GTAB" }
M.GUARD_MASK = { GNUM = M.T_NUM, GNUM2 = M.T_NUM, GSTR = M.T_STR, GTAB = M.T_TAB }

--- Op classes shared by types.lua, hoist.lua and lower.lua.
M.ARITH = {
	ADDVV = true, SUBVV = true, MULVV = true, DIVVV = true, MODVV = true,
	POWVV = true, IDIVVV = true,
	ADDVK = true, SUBVK = true, MULVK = true, DIVVK = true, MODVK = true,
	POWVK = true, IDIVVK = true, SUBKV = true, DIVKV = true,
}
M.BIT = {
	BANDVV = true, BORVV = true, BXORVV = true, SHLVV = true, SHRVV = true, SARVV = true,
	BANDVK = true, BORVK = true, BXORVK = true, SHLVK = true, SHRVK = true, SARVK = true,
}
M.CMP = {
	ISLT = true, ISGE = true, ISLE = true, ISGT = true, ISEQV = true, ISNEV = true,
	ISEQK = true, ISNEK = true, ISEQP = true, ISNEP = true,
	ISLTK = true, ISGEK = true, ISLEK = true, ISGTK = true,
	IST = true, ISF = true, ISTC = true, ISFC = true,
}

--- The comparisons between two numbers: the ones lower.lua can turn into
--- F-compares.  Their hint never took the non-number path, so both sides
--- (the K side excepted) can be speculated NUM.
M.CMP_NUM = {
	ISLT = true, ISGE = true, ISLE = true, ISGT = true, ISEQV = true, ISNEV = true,
	ISEQK = true, ISNEK = true,
	ISLTK = true, ISGEK = true, ISLEK = true, ISGTK = true,
}

--- The single type bit in a hint's high byte, or nil when it is ambiguous.
---@param hint integer
function M.hintType(hint)
	local m = (hint >> 24) & 0xFF
	if m ~= 0 and m & (m - 1) == 0 then return m end
end

--- Decodes `fn` through the vm API.  Raises a descriptive error on a shape
--- the optimizer does not handle; init.lua turns that into a clean failure.
---@param vm table
---@param fn function
function M.decode(vm, fn)
	local pinfo = vm.proto(fn)
	if type(pinfo) ~= "table" then error("vm.proto returned no proto") end
	local ncode = pinfo.ncode
	local code = vm.code(fn)
	local hints = vm.hints(fn)
	if type(code) ~= "table" or #code ~= ncode then error("vm.code shape") end
	local k = vm.k(fn) or {}
	local cfb = vm.cfb(fn) or {}

	local ins, byPc = {}, {}
	local function newIns(name, bpc)
		local o = { name = name, spec = BYNAME[name], bpc = bpc, pc = bpc }
		if not o.spec then error("unknown opcode " .. tostring(name)) end
		return o
	end

	for i = 1, ncode do
		local w = code[i]
		local spec = SPEC[w & 0xFF]
		if not spec then error("bad opcode " .. tostring(w & 0xFF)) end
		local o = newIns(spec.name, i - 1)
		o.a = (w >> 8) & 0xFF
		o.hint = hints[i] or 0
		if spec.ad then
			o.d = (w >> 16) & 0xFFFF
		else
			o.b = (w >> 16) & 0xFF
			o.c = (w >> 24) & 0xFF
		end
		ins[i] = o
		byPc[i - 1] = o
	end

	-- Resolve jump targets to instruction objects (END for ncode + 1).
	local END = { name = "END", spec = { idx = -1, ad = true }, bpc = ncode, pc = ncode }
	for i, o in ipairs(ins) do
		if o.spec.c == "jmp" then
			local ti = i + 1 + (o.d - 0x8000)
			if ti < 1 or ti > ncode + 1 then error("jump out of range at pc " .. (i - 1)) end
			o.target = ti == ncode + 1 and END or ins[ti]
		end
	end
	ins[ncode + 1] = END

	local d = {
		vm = vm, fn = fn, proto = pinfo, ncode = ncode,
		code = code, hints = hints, k = k, cfb = cfb, cfbCount = #cfb,
		ins = ins, END = END,
	}

	-- Registers captured by directly nested closures: a callee writing such
	-- an upvalue mutates this frame's slot, so type facts for it die at any
	-- call-capable op (see types.lua) and guards on it are never hoisted.
	d.captured = M.capturedRegs(vm, pinfo, ins, ncode)
	d.hasFnew = d.captured.any

	d.blocks = M.blocks(ins, ncode)
	d.loops = M.loops(ins, ncode, byPc)
	return d
end

--- The set of this frame's registers captured by a direct nested proto.
--- Falls back to "all registers" when FNEW exists but nested protos cannot be
--- inspected, which disables the unsound speculations rather than miscompile.
function M.capturedRegs(vm, pinfo, ins, ncode)
	local set, any = {}, false
	local nested = pinfo.nested
	if type(nested) == "table" then
		for _, np in ipairs(nested) do
			local ok, ni = pcall(vm.proto, np)
			if ok and type(ni) == "table" and type(ni.uvdesc) == "table" then
				for _, desc in ipairs(ni.uvdesc) do
					if desc >= 0 then set[desc] = true end
				end
			end
		end
	end
	for i = 1, ncode do
		if ins[i].name == "FNEW" then any = true break end
	end
	if any and next(set) == nil then
		for r = 0, pinfo.framesize - 1 do set[r] = true end
	end
	set.any = any
	return set
end

--- Basic blocks: start indices in `ins`, split at jump targets and after
--- terminators, compares and two-way loop ops.  `endIns` is inclusive.
function M.blocks(ins, ncode)
	local index = {}
	for i = 1, ncode do index[ins[i]] = i end
	local leader = { [1] = true }
	for i = 1, ncode do
		local t = ins[i].target
		if t and t.bpc < ncode then leader[index[t]] = true end
		local p = ins[i]
		if i < ncode then
			local ends = p.spec.flags.term or p.spec.flags.pairjmp
				or (p.spec.c == "jmp" and p.name ~= "LOOP")
			if ends then leader[i + 1] = true end
		end
	end
	local starts = {}
	for i = 1, ncode do if leader[i] then starts[#starts + 1] = i end end
	local blocks = {}
	for b = 1, #starts do
		blocks[b] = { start = starts[b], endIns = (starts[b + 1] or ncode + 1) - 1 }
		blocks[b].first, blocks[b].last = ins[blocks[b].start], ins[blocks[b].endIns]
	end
	return blocks
end

--- Natural loops from FORL/ITERL back-edges and LOOP headers.
--- `header` is the instruction jumped back to (the LOOP op for while/repeat),
--- `bodyStart` the first body instruction, `endIns` the first instruction
--- after the loop (exclusive), and `latch` the back-edge instruction.
function M.loops(ins, ncode, byPc)
	local index = {}
	for i = 1, ncode do index[ins[i]] = i end
	local loops = {}
	for i = 1, ncode do
		local o = ins[i]
		if o.name == "FORL" or o.name == "ITERL" then
			local t = o.target
			if t and t.bpc < i - 1 and index[t] then
				loops[#loops + 1] = {
					kind = o.name == "FORL" and "for" or "iter",
					header = t, bodyStart = t, latch = o,
					latchIndex = i, endIns = ins[i + 1],
				}
			end
		elseif o.name == "LOOP" then
			local e = o.target
			if e and index[e] and index[e] > i then
				loops[#loops + 1] = {
					kind = "loop", header = o, bodyStart = ins[i + 1],
					latch = ins[index[e] - 1], endIns = e, latchIndex = index[e] - 1,
				}
			end
		end
	end
	return loops
end

--- The constant at K index `i` (K[0] is the implicit nil).
function M.const(d, i)
	if i == 0 then return nil end
	return d.k[i]
end

--- The call-site feedback value for `ins` (nil when absent/polymorphic).
function M.cfbOf(d, ins)
	local ci = ins.hint & M.HPAYLOAD
	if ci < d.cfbCount then return d.cfb[ci + 1] end
end

--- Hint type of a load-like instruction, only when it is trustworthy.
function M.loadType(ins)
	if HINTED_LOADS[ins.name] then return M.hintType(ins.hint) end
	if ins.name == "VARG" and ins.b == 2 then return M.hintType(ins.hint) end
	if ins.name == "CALL" and ins.c == 2 then return M.hintType(ins.hint) end
end

return M

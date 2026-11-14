-- Encoding, map/XK/OSR construction and install.
--
-- `map[i]` is the baseline pc whose pre-state equals the i-th RBO word's
-- pre-state (payload words repeat their owner's entry).  `osr` pairs a
-- baseline loop-body-start pc with the first RBO word whose map is that pc,
-- which is the preheader when hoist.lua created one.  A cheap self-check runs
-- on every install while the tier is in development; it fails the optimization
-- (never the VM) through a raised error.
---
---@module "lj.opt.emit"

local D = require("lj.opt.decode")

local M = {}

-- Ops whose following word is a payload, not an instruction.
local WIDE = { GCALL = true, TGETH2 = true }

local function encode(o, pos, nwords)
	local spec = o.spec
	local w = spec.idx
	if spec.ad then
		local d = o.d or 0
		if spec.c == "jmp" then
			local target = o.target
			local tpos = target == nil and nwords + 1
				or (target.name == "END" and nwords + 1 or pos[target])
			if not tpos then
				error(("emit: unresolved jump target %s from %s"):format(
					tostring(target and target.name), o.name))
			end
			d = tpos - pos[o] - 1 + 0x8000
			if d < 0 or d > 0xFFFF then error("emit: jump out of range") end
		end
		w = w + (o.a or 0) * 256 + d * 65536
	else
		w = w + (o.a or 0) * 256 + (o.b or 0) * 65536 + (o.c or 0) * 16777216
	end
	return w
end

--- Builds code/map/osr/xk and installs.  Returns true, or false, err.
function M.run(d)
	local list = d.ins
	local n = #list - 1

	-- Assign XK indices to GVAL/GFUN/GCT constants.
	local xk, xkMap = {}, {}
	local function xkIndex(v)
		local i = xkMap[v]
		if not i then i = #xk + 1; xk[i], xkMap[v] = v, i end
		return i
	end
	for i = 1, n do
		local o = list[i]
		if o.xkValue ~= nil and (o.name == "GVAL" or o.name == "GFUN" or o.name == "GCT") then
			o.d = xkIndex(o.xkValue)
		end
	end

	-- Word positions (1-based, payload words included).
	local pos = {}
	local nwords = 0
	for i = 1, n do
		local o = list[i]
		pos[o] = nwords + 1
		nwords = nwords + (WIDE[o.name] and 2 or 1)
	end

	local code, map = {}, {}
	for i = 1, n do
		local o = list[i]
		local p = pos[o]
		code[p] = encode(o, pos, nwords)
		map[p] = o.bpc
		if WIDE[o.name] then
			local payload = o.payload or 0
			if payload < 1 or payload > d.proto.nk then
				error("emit: bad " .. o.name .. " payload")
			end
			code[p + 1] = payload
			map[p + 1] = o.bpc
		end
	end
	code[nwords + 1] = nil

	-- Self-check: map monotonicity and range, jump targets, pairjmp pairing.
	for i = 2, nwords do
		if map[i] < map[i - 1] then
			error(("selfcheck: map decreases at %d (%d -> %d)"):format(i, map[i - 1], map[i]))
		end
	end
	for i = 1, nwords do
		if map[i] < 0 or map[i] >= d.ncode then error("selfcheck: map out of range") end
	end
	local lastMapSeen
	for i = 1, n do
		local o = list[i]
		local p = pos[o]
		if map[p] ~= o.bpc then error("selfcheck: guard map") end
		if o.spec.c == "jmp" then
			local t = o.target
			local tpos = (t == nil or t.name == "END") and nwords + 1 or pos[t]
			if not tpos or tpos < 1 or tpos > nwords + 1 then error("selfcheck: jump target") end
		end
		if o.role == "hint" then
			local prev = list[i - 1]
			if prev ~= o.op or o.bpc ~= prev.bpc + 1 then
				error("selfcheck: hint guard map")
			end
		elseif o.role == "spec" then
			local nx = list[i + 1]
			if nx ~= o.op or nx.bpc ~= o.bpc then error("selfcheck: spec guard map") end
		elseif o.role == "pre" then
			if o.bpc ~= o.key then error("selfcheck: preheader map") end
		elseif o.role == "fun" then
			local nx = list[i + 1]
			if not nx or nx.name ~= "CALLL" or nx.bpc ~= o.bpc then
				error("selfcheck: GFUN/CALLL map")
			end
		end
		if o.spec.flags.pairjmp then
			local nxt = list[i + 1]
			if not nxt or nxt.name ~= "JMP" then error("selfcheck: pairjmp successor") end
		end
	end
	if xk[1] ~= nil and d.proto.nk >= 0 then
		for i = 1, n do
			local o = list[i]
			if o.name == "GFUN" and (o.d == nil or o.d < 1 or o.d > #xk) then
				error("selfcheck: GFUN xk")
			end
		end
	end

	-- OSR enters at the first RBO word whose map is `key`: for FORL/ITERL that
	-- is the loop-body start (so every guard hoisted or emitted before the body
	-- runs), for LOOP the header pc (whose pre-state equals the body start's,
	-- and whose map also carries the preheader guards).
	local osr = {}
	for _, e in ipairs(d.osr or {}) do
		local found
		for p = 1, nwords do
			if map[p] == e.key then found = p - 1; break end
		end
		if not found then error("emit: no osr entry for pc " .. tostring(e.base)) end
		osr[#osr + 1] = e.base
		osr[#osr + 1] = found
	end
	-- Ascending by base pc; duplicate bases collapse.
	local pairs = {}
	for i = 1, #osr, 2 do pairs[#pairs + 1] = { osr[i], osr[i + 1] } end
	table.sort(pairs, function(x, y) return x[1] < y[1] end)
	osr = {}
	for i, p in ipairs(pairs) do
		if i == 1 or pairs[i - 1][1] ~= p[1] then
			osr[#osr + 1] = p[1]
			osr[#osr + 1] = p[2]
		end
	end

	local ok, err = d.vm.install(d.fn, code, map, nil, xk, d.proto.framesize, osr)
	if ok ~= true then return false, err or "install rejected" end
	return true
end

return M

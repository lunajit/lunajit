
local bit = require("bit")
local noSelfCall = os.getenv("LJ_NOSELFCALL") ~= nil
local asm = require("lj.asm")
local opcode = require("lj.jit.opcode")
local Op, NAMES, DST = opcode.Op, opcode.NAMES, opcode.DST
local reflect = require("lj.jit.reflect")
local ptrU64 = reflect.ptrU64
local objectValueU64 = reflect.objectValueU64
local objectValueAt = reflect.objectValueAt
local resolveGlobal = reflect.resolveGlobal
local ffunPlan = reflect.ffunPlan
local ffunPlanAt = reflect.ffunPlanAt
local resolveUpvalueCallee = reflect.resolveUpvalueCallee
local resolveUpvalueFFun = reflect.resolveUpvalueFFun
local traceCall = reflect.traceCall
local bakedFns = reflect.bakedFns
local F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR =
	reflect.F_VOID, reflect.F_BOOL, reflect.F_INT, reflect.F_I64, reflect.F_U64,
	reflect.F_F32, reflect.F_DOUBLE, reflect.F_STR, reflect.F_PTR
local ffi = require("ffi")

local ceil = math.ceil

local rax, rcx, rdx, rsi, rdi, rsp, rbp, r10, r11, rbx, r12, r13, r14, r15 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rsp, asm.rbp, asm.r10, asm.r11,
      asm.rbx, asm.r12, asm.r13, asm.r14, asm.r15
local xmm0, xmm1, xmm2, xmm3 = asm.rax, asm.rcx, asm.rdx, asm.rbx
local XMM = { [0] = asm.rax, asm.rcx, asm.rdx, asm.rbx, asm.rsp, asm.rbp, asm.rsi, asm.rdi }

local QNAN = 0x7FFC * 2 ^ 48   -- the NaN-box tag: (v & QNAN) == QNAN means "not a number"
local SIGN = 2 ^ 63            -- the sign bit, flipped by UNM

local SAVED = 40               -- rbx, r12, r13, r14, r15

local SUPPORTED = {
	[Op.MOVE] = true, [Op.LOADK] = true,
	[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
	[Op.IDIV] = true, [Op.MOD] = true, [Op.POW] = true,
	[Op.ADDK] = true, [Op.SUBK] = true, [Op.MULK] = true, [Op.MODK] = true,
	[Op.BAND] = true, [Op.BOR] = true, [Op.BXOR] = true, [Op.BNOT] = true,
	[Op.SHL] = true, [Op.SHR] = true, [Op.SAR] = true,
	[Op.UNM] = true, [Op.NOT] = true, [Op.EQ] = true, [Op.LT] = true, [Op.LE] = true,
	[Op.JMP] = true, [Op.JF] = true, [Op.FPREP] = true, [Op.FLOOP] = true,
	[Op.FFLOOP] = true,
	[Op.VARARG] = true, [Op.RET] = true,
}

local RT_OPS = {
	[Op.GETTAB] = true, [Op.SETTAB] = true,
	[Op.GETFIELD] = true, [Op.SETFIELD] = true, [Op.SELF] = true,
	[Op.NEWTAB] = true, [Op.CONCAT] = true, [Op.LEN] = true,
}

local onLj = type(ffi) == "table" and type(ffi.lib) == "function"

local rawType = type
local typeStringsCache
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

local function keyHash(s)
	local h = 2166136261
	for i = 1, #s do
		local x = bit.bxor(h, s:byte(i))
		local hi, lo = math.floor(x / 65536), x % 65536
		h = (((hi * 16777619) % 65536) * 65536 + lo * 16777619) % 4294967296
	end
	return h
end

local nativeRt
local runtimeHelpers
local function runtime()
	if runtimeHelpers ~= nil then return runtimeHelpers or nil end
	if not onLj or type(nativeRt) ~= "function" then runtimeHelpers = false return nil end
	local t = nativeRt()
	runtimeHelpers = {
		gettab = ptrU64(t.gettab), settab = ptrU64(t.settab),
		newtab = ptrU64(t.newtab), concat = ptrU64(t.concat),
		len = ptrU64(t.len), pow = ptrU64(t.pow),
		globals = ptrU64(t.globals), str = ptrU64(t.str),
		mmname = ptrU64(t.mmname),
		profenabled = ptrU64(t.profenabled),
		call = ptrU64(t.call), vararg = ptrU64(t.vararg),
		vpack = ptrU64(t.vpack), setlist = ptrU64(t.setlist),
		setlistk = ptrU64(t.setlistk),
		newrec = ptrU64(t.newrec),
		closure = ptrU64(t.closure), close = ptrU64(t.close),
		ptrbox = ptrU64(t.ptrbox), strbox = ptrU64(t.strbox),
	}
	return runtimeHelpers
end

local BINARY = { [Op.ADD] = "addsd", [Op.SUB] = "subsd", [Op.MUL] = "mulsd", [Op.DIV] = "divsd" }

local BITALU = { [Op.BAND] = "band", [Op.BOR] = "bor", [Op.BXOR] = "bxor" }
local BITSH = { [Op.SHL] = "shl", [Op.SHR] = "shr", [Op.SAR] = "sar" }

local NUMERIC_RESULT = {}
do
	for _, t in ipairs({ BINARY, BITALU, BITSH }) do
		for op in pairs(t) do NUMERIC_RESULT[op] = true end
	end
	for _, op in ipairs({ Op.IDIV, Op.MOD, Op.POW, Op.ADDK, Op.SUBK, Op.MULK, Op.MODK,
	                      Op.UNM, Op.BNOT }) do
		NUMERIC_RESULT[op] = true
	end
end

local NUMERIC_RET = { [F_DOUBLE] = true, [F_F32] = true, [F_INT] = true,
                      [F_I64] = true, [F_U64] = true }

local OPAQUE = {}
for _, op in ipairs({ Op.GETTAB, Op.SETTAB, Op.GETFIELD, Op.SETFIELD,
                      Op.LEN, Op.CONCAT, Op.SETLIST, Op.VARARG,
                      Op.CLOSURE, Op.SETUPV, Op.CLOSE }) do
	OPAQUE[op] = true
end

local function slot(r) return -(SAVED + 8 * (r + 1)) end

local function compileProto(proto, region, closure)
	local ops, strs, consts = proto.ops, proto.strs, proto.consts
	local nops = #ops
	local first, last = 1, nops
	if region then first, last = region.lo, region.hi end

	local rt = runtime()
	local usesRt = false

	-- Reading an upvalue walks closure -> upvals -> Upval -> slot -> value, and
	-- only the last load can change, so the chain is worth caching for a
	-- function big enough to read its upvalues several times per call. The fill
	-- costs five instructions per upvalue per call, so a small hot function
	-- (fib is 14 ops) is faster without it.
	local cacheUpvalueSlots = not os.getenv("LJ_NOUPVCACHE") and nops >= 25

	local canFFI = rt and type(ffi) == "table" and type(ffi.addr) == "function"
	local typeEq = {}
	local TYPE_NAMES = { number = true, ["nil"] = true, boolean = true,
		string = true, table = true, ["function"] = true, cdata = true }
	local inlineInfo, typeInfo, chainSkip = {}, {}, {}
	if canFFI then
		for i = first, last do
			if ops[i][1] == Op.CALL then
				local t = traceCall(ops, strs, consts, i)
				if t then
					local fn, plan, callee
					if t.lib == "_G" then
						fn = resolveGlobal(t.name)
						plan = fn and ffunPlan(fn)
						callee = fn and objectValueU64(fn)
					elseif t.upv then
						local addr = closure and resolveUpvalueCallee(closure, t.upv, consts[t.keyIdx])
						if addr then
							plan = ffunPlanAt(addr)
							callee = objectValueAt(addr)
							if jit and jit._dbg then
								io.stderr:write("  resolved pc=", i, " fnaddr=", tostring(ffi.u64(addr)), " nargs=", plan and plan.nargs, "\n")
							end
						end
					elseif t.upvdirect then
						local addr = closure and resolveUpvalueFFun(closure, t.upvdirect)
						if addr then
							plan = ffunPlanAt(addr)
							callee = objectValueAt(addr)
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
							local lk, eq = ops[i + 1], ops[i + 2]
							local dst = ops[i][2]
							if lk and eq and i + 2 <= last and lk[1] == Op.LOADK
							   and eq[1] == Op.EQ and strs[lk[3]] and TYPE_NAMES[strs[lk[3]]]
							   and ((eq[3] == dst and eq[4] == lk[2])
							        or (eq[4] == dst and eq[3] == lk[2])) then
								typeEq[i + 2] = { reg = dst, name = strs[lk[3]] }
								chainSkip[i] = true
								chainSkip[i + 1] = true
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
							if fn then bakedFns[fn] = true end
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
	local loopRegs = false
	local setupvUnsafe = false
	for j = 1, nops do
		if ops[j][1] == Op.CLOSURE then setupvUnsafe = true break end
	end
	local chainStore = {}

	if region then
		loopRegs = true
		for j = first + 1, last - 1 do
			local o = ops[j][1]
			if o == Op.CALL or o == Op.CONCAT or o == Op.LEN or o == Op.SETLIST
			   or o == Op.SETLISTK or o == Op.CLOSURE or o == Op.VARARG
			   or o == Op.FPREP or o == Op.FLOOP or o == Op.FFLOOP
			   or RT_OPS[o] or inlineInfo[j] then
				loopRegs = false
				break
			end
		end
	end

	local tyVal = next(typeInfo) and typeStrings() or nil
	local strOff = {}
	do
		local off = #consts * 8 + (tyVal and 7 * 8 or 0)
		for i = 1, #consts do
			if not consts[i] and strs[i] then
				strOff[i] = off
				off = off + #strs[i]
			end
		end
	end

	local maxReg = 0
	local function touch(r) if r > maxReg then maxReg = r end end
	if not region then for p = 1, proto.numParams do touch(p) end end
	local targets = {}
	local needsTop = false          -- a runtime slot holds the frame top
	local needsCls = proto.numUpvals > 0   -- upvalue ops need the closure (r8)
	local hasClosure = false        -- CLOSURE ops: an open-upvalue list lives in the frame
	local needsScratch = false      -- an inlined call marshals integer-class arguments
	local maxCallArgs = 0           -- widest inlinable JIT-to-JIT call in range
	local readsGlobals = false      -- slot 0 (the globals table) is read
	for i = first, last do
		if typeEq[i] then touch(typeEq[i].reg + 1) end
		if chainSkip[i] then goto continue end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if (op == Op.GETTAB or op == Op.GETFIELD or op == Op.SELF) and b == 0 then
			readsGlobals = true
		end
		if (op == Op.SETTAB or op == Op.SETFIELD) and a == 0 then readsGlobals = true end
		if op == Op.CALL then
			if inlineInfo[i] then
				touch(a)
				for r = a + 1, a + inlineInfo[i].plan.nargs do touch(r) end
				for _, ty in ipairs(inlineInfo[i].plan.args) do
					if ty ~= F_DOUBLE and ty ~= F_F32 then needsScratch = true end
				end
			else
				if not rt then error("jit: unsupported op CALL", 0) end
				if region and (b == 0 or c == 0) then
					error("jit: dynamic CALL inside a hot loop is not supported", 0)
				end
				usesRt = true
				touch(a)
				if b > 0 then
					for r = a + 1, a + b - 1 do touch(r) end
					if c == 2 and not region and b - 1 > maxCallArgs then
						maxCallArgs = b - 1
					end
				else
					needsTop = true   -- arguments run up to the frame top
				end
				if c > 0 then
					for r = a, a + c - 2 do touch(r) end
				else
					needsTop = true   -- the results become the frame top
				end
			end
		elseif op == Op.SETLISTK then
			if not rt then error("jit: unsupported op SETLISTK", 0) end
			usesRt = true
			touch(a)
			for r = b, b + c - 1 do touch(r) end
		elseif op == Op.NEWREC then
			if not rt then error("jit: unsupported op NEWREC", 0) end
			usesRt = true
			touch(a)
			touch(a + 1)
			for r = a + 2, a + 1 + b do touch(r) end
		elseif RT_OPS[op] then
			if not rt then error("jit: unsupported op " .. NAMES[op], 0) end
			usesRt = true
			touch(a)
			if op == Op.SELF then touch(a + 1) end
			if op ~= Op.NEWTAB then touch(b) end          -- LEN reads only b
			if op ~= Op.NEWTAB and op ~= Op.LEN then touch(c) end
		elseif op == Op.CLOSURE then
			if not rt then error("jit: unsupported op CLOSURE", 0) end
			if region then error("jit: CLOSURE inside a hot loop is not supported", 0) end
			if not (b >= 1 and b <= #consts and consts[b] and not strs[b]) then
				error("jit: CLOSURE needs a live chunk (jit.compile of source with nested functions is not supported)", 0)
			end
			usesRt = true
			hasClosure = true
			needsCls = true
			touch(a)
		elseif op == Op.GETUPV then
			needsCls = true
			touch(a)
		elseif op == Op.SETUPV then
			if region and setupvUnsafe then
				error("jit: SETUPV inside a hot loop is not supported", 0)
			end
			needsCls = true
			touch(b)
		elseif op == Op.CLOSE then
			if not rt then error("jit: unsupported op CLOSE", 0) end
			if region then error("jit: CLOSE inside a hot loop is not supported", 0) end
		elseif op == Op.SETLIST then
			if not rt then error("jit: unsupported op SETLIST", 0) end
			if region then error("jit: SETLIST inside a hot loop is not supported", 0) end
			usesRt = true
			needsTop = true
			touch(a) touch(b) touch(c)
		elseif not SUPPORTED[op] then
			error("jit: unsupported op " .. (NAMES[op] or tostring(op)), 0)
		elseif op == Op.VARARG then
			if region then error("jit: varargs inside a hot loop are not supported", 0) end
			if b < 2 then
				if not rt then error("jit: dynamic varargs are not supported", 0) end
				usesRt = true
				if b == 0 then needsTop = true end
				touch(a)
			else
				for r = a, a + b - 2 do touch(r) end
			end
		elseif op == Op.RET then
			if region then error("jit: returns inside a hot loop are not supported", 0) end
			if b == 0 then
				needsTop = true
			else
				for r = a, a + b - 2 do touch(r) end
			end
		elseif op == Op.LOADK then
			if b >= 1 and b <= #consts and not consts[b] and not (rt and strs[b]) then
				error("jit: only number, boolean, nil and string constants are supported", 0)
			end
			touch(a)
		elseif op == Op.JMP then
			targets[i + 1 + b] = true
		elseif op == Op.JF then
			touch(a)
			targets[i + 1 + b] = true
		elseif op == Op.FPREP or op == Op.FLOOP or op == Op.FFLOOP then
			touch(a) touch(a + 1) touch(a + 2)
			targets[i + 1 + b] = true
		elseif op == Op.NOT or op == Op.BNOT then
			touch(a) touch(b)
		elseif op == Op.POW then
			if not rt then error("jit: unsupported op POW", 0) end
			touch(a) touch(b) touch(c)
		elseif op == Op.IDIV or op == Op.MOD or BITALU[op] or BITSH[op] then
			touch(a) touch(b) touch(c)
		elseif op == Op.EQ or op == Op.LT or op == Op.LE then
			touch(a) touch(b) touch(c)
		else
			touch(a) touch(b)
			if BINARY[op] then touch(c) end
		end
		::continue::
	end
	for t in pairs(targets) do
		if region then
			if t < first or t > last + 1 then error("jit: jump target out of range", 0) end
		elseif t < 1 or t > nops then
			error("jit: jump target out of range", 0)
		end
	end
	local function targetLabel(t)
		if region and t == last + 1 then return "rexit" end
		return "pc" .. t
	end

	if proto.cmpfuse then
		for i = 1, #proto.cmpfuse do chainSkip[proto.cmpfuse[i]] = true end
	end
	if proto.cmpfuseB then
		for i = 1, #proto.cmpfuseB do
			chainSkip[proto.cmpfuseB[i]] = true
			chainStore[proto.cmpfuseB[i]] = true
		end
	end

	local usesFor = false
	for j = first, last do
		local k = ops[j] and ops[j][1]
		if k == Op.FPREP or k == Op.FLOOP or k == Op.FFLOOP then usesFor = true break end
	end

	local frameReg = needsTop and 255 or maxReg
	local extra = 0
	local function extraSlot()
		extra = extra + 1
		return -(SAVED + 8 * (frameReg + 1 + extra))
	end
	local topOff = needsTop and extraSlot() or nil
	local nresOff = needsTop and extraSlot() or nil
	local clsOff = needsCls and extraSlot() or nil
	if clsOff and cacheUpvalueSlots then extra = extra + proto.numUpvals end
	local openOff = hasClosure and extraSlot() or nil
	local scrOff = needsScratch and extraSlot() or nil
	local zeroOff = usesFor and extraSlot() or nil
	if needsScratch then extra = extra + 5 end   -- 6 u64 at scrOff - 8*j
	local callArgsBase = nil
	if maxCallArgs > 0 then
		extra = extra + maxCallArgs
		callArgsBase = -(SAVED + 8 * (frameReg + 1 + extra))
	end

	local m = asm.new()
	local raw = (frameReg + 1) * 8 + extra * 8
	local frame = ceil((SAVED + raw + 8) / 16) * 16 - 8   -- ≡ 8 (mod 16)
	m:label("entry")
	m:push(rbp)
	m:mov(rbp, rsp)
	m:push(rbx)
	m:push(r12)
	m:push(r13)
	m:push(r14)
	m:push(r15)
	m:sub(rsp, frame)
	m:mov(rbx, rdx)      -- result slot
	m:mov(r12, rcx)      -- constant Values
	m:mov(r13, rdi)      -- argument Values (region: the register array)
	m:mov(r14, rsi)      -- nargs
	m:mov(r15, QNAN)     -- the NaN-box tag, for every number guard
	if zeroOff then
		m:bxor(rax, rax)
		m:cvtsi2sd(xmm0, rax)
		m:storesd(rbp, zeroOff, xmm0)
	end
	if topOff then
		m:bxor(rax, rax)
		m:store(rbp, topOff, rax)     -- the frame top starts at 0
		m:store(rbp, nresOff, asm.r9) -- for truncating dynamic returns
	end
	if clsOff then m:store(rbp, clsOff, asm.r8) end   -- the compiled-from closure
	if clsOff and cacheUpvalueSlots then
		for k = 1, proto.numUpvals do
			m:load(rax, rbp, clsOff)
			m:load(rax, rax, 24)          -- cl->upvals
			m:load(rax, rax, 8 * (k - 1)) -- the Upval
			m:load(rax, rax, 16)          -- u->slot
			m:store(rbp, clsOff - 8 * k, rax)
		end
	end
	if openOff then
		m:bxor(rax, rax)
		m:store(rbp, openOff, rax)    -- the open-upvalue list starts empty
	end
	if rt and not region and readsGlobals then
		m:mov(rax, rt.globals)
		m:call(rax)
		m:store(rbp, slot(0), rax)
	end
	if not region then
		for p = 1, proto.numParams do
			m:cmp(r14, p)
			m:jl("param" .. p)
			m:load(rax, r13, 8 * (p - 1))
			m:jmp("paramd" .. p)
			m:label("param" .. p)
			m:mov(rax, r15)
			m:add(rax, 1)   -- the boxed nil
			m:label("paramd" .. p)
			m:store(rbp, slot(p), rax)
		end
	end
	if region then
		for r = 0, maxReg do
			m:load(rax, r13, 8 * r)
			m:store(rbp, slot(r), rax)
		end
		local pad = tonumber(os.getenv("LJ_PAD") or "") or 0
		for _ = 1, pad do m:mov(rax, rax) end
	end

	local bailSeq = 0

	local numericReg = {}
	local constNumOk = {}
	local forState = {}
	local curOp = 0

	local function bailAt()
		m:mov(rax, curOp)   -- the 1-based op to resume at
		m:jmp("bail")
	end
	local function bailTo()
		if region then bailAt() else m:jmp("bail") end
	end
	local function bailIf(cc)
		if region then
			bailSeq = bailSeq + 1
			local ok = "bok" .. bailSeq
			m[cc](m, ok)
			bailAt()
			m:label(ok)
		else
			m[cc](m, "bail")
		end
	end
	local function regOf(off)
		local d = -(off + SAVED)
		if d > 0 and d % 8 == 0 then return d / 8 - 1 end
		return -1
	end
	local pendOff, pendReg, pendLen
	local pendXOff, pendXReg, pendXLen
	if not os.getenv("LJ_NOPEND") then
		local store = m.store
		m.store = function(a, base, disp, rs)
			store(a, base, disp, rs)
			if base == rbp then
				pendOff, pendReg, pendLen = disp or 0, rs, m:size()
			end
		end
		local storesd = m.storesd
		m.storesd = function(a, base, disp, src)
			storesd(a, base, disp, src)
			if base == rbp then
				pendXOff, pendXReg, pendXLen = disp or 0, src, m:size()
			end
		end
		local loadsd = m.loadsd
		m.loadsd = function(a, dst, base, disp)
			if base == rbp and pendXOff == (disp or 0) and pendXLen == m:size() then
				if pendXReg ~= dst then m:movsd(dst, pendXReg) end
				return
			end
			loadsd(a, dst, base, disp)
		end
	end

	local function guardNum(off)
		local r = regOf(off)
		if r >= 0 and numericReg[r] then return end
		if pendOff ~= off or pendReg ~= rax or pendLen ~= m:size() then
			m:load(rax, rbp, off)
		end
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		if region then
			bailSeq = bailSeq + 1
			local ok = "gok" .. bailSeq
			m:jne(ok)
			bailAt()
			m:label(ok)
		else
			m:je("bail")
		end
		if r >= 0 then numericReg[r] = true end
	end

	local function loadBoxed(reg, low) m:mov(reg, r15) m:add(reg, low) end

	local function objTest(v, scratch)
		m:mov(scratch, v)
		m:sar(scratch, 48)
		m:cmp(scratch, -4)
	end

	local function guardNumTo(off, label)
		local r = regOf(off)
		if r >= 0 and numericReg[r] then return end
		m:load(rax, rbp, off)
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		m:je(label)
	end

	local function closeAll()
		if not hasClosure then return end
		m:mov(rdi, rbp)
		m:add(rdi, openOff)
		m:bxor(rsi, rsi)
		m:mov(rax, rt.close)
		m:call(rax)
	end

	local function emitCall(i, a, b, c, imm)
		local selfCall = (not noSelfCall) and imm == nil and b > 0 and c == 2
			and not region and clsOff ~= nil
		if selfCall then
			m:load(rax, rbp, slot(a))     -- the callee, a boxed Value
			m:load(r11, rbp, clsOff)      -- the closure this frame runs as: a
			m:load(r11, r11, 16)          -- raw pointer, as the ABI passes it
			objTest(rax, r10)             -- never dereference a non-object
			m:jne("scs" .. i)
			m:mov(r10, 2 ^ 48 - 1)
			m:band(rax, r10)              -- ... nor a tagged one
			m:load(r10, rax, 16)
			m:cmp(r10, r11)
			m:jne("scs" .. i)
			m:mov(asm.r8, rax)            -- r8 is a raw closure, not a Value
			m:mov(r11, rt.profenabled)
			m:loadl(r11, r11, 0)
			m:test(r11, r11)
			m:jne("scs" .. i)
			for j = 0, b - 2 do
				m:load(rax, rbp, slot(a + 1 + j))
				m:store(rbp, callArgsBase + 8 * j, rax)
			end
			m:mov(rdi, rbp)
			m:add(rdi, callArgsBase)
			m:mov(rsi, b - 1)
			m:mov(rdx, rbp)
			m:add(rdx, slot(a))
			m:mov(rcx, r12)          -- this frame's own constant pool
			m:mov(asm.r9, 1)
			m:call("entry")
			m:test(rax, rax)
			m:js("scs" .. i)         -- it bailed: the helper re-runs it
			m:jmp("scd" .. i)
			m:label("scs" .. i)
		end
		if imm then
			m:mov(rdi, imm)   -- the known callee, baked as an immediate
		else
			m:load(rdi, rbp, slot(a))
		end
		m:mov(rsi, rbp)
		m:add(rsi, slot(a + 1))
		if b > 0 then
			m:mov(rdx, b - 1)
		else
			m:load(rdx, rbp, topOff)
			m:sub(rdx, a + 1)
		end
		m:mov(rcx, rbp)
		m:add(rcx, slot(a))
		if c > 0 then m:mov(asm.r8, c - 1) else m:mov(asm.r8, -1) end
		m:mov(asm.r9, frameReg - a + 1)
		m:mov(rax, rt.call)
		m:call(rax)
		if c == 0 then
			m:add(rax, a)
			m:store(rbp, topOff, rax)
		end
		if selfCall then m:label("scd" .. i) end
	end

	local function emitType(i, a, c)
		m:load(rax, rbp, slot(a + 1))
		m:mov(r11, rax)
		m:band(r11, r15)
		m:cmp(r11, r15)
		m:jne("tynum" .. i)
		loadBoxed(r11, 1)
		m:cmp(rax, r11)
		m:je("tynil" .. i)
		m:mov(r11, rax)
		m:sar(r11, 48)
		m:cmp(r11, -4)
		m:jne("tybool" .. i)   -- the remaining non-objects are FALSE/TRUE
		m:mov(r11, 2 ^ 48 - 1)
		m:band(r11, rax)
		m:loadb(r11, r11, 0)
		m:cmp(r11, 0)
		m:je("tystr" .. i)
		m:cmp(r11, 1)
		m:je("tytab" .. i)
		m:cmp(r11, 6)
		m:jae("tycd" .. i)
		m:load(rax, r12, 8 * (#consts + 5))   -- "function"
		m:jmp("tyd" .. i)
		m:label("tynil" .. i)
		m:load(rax, r12, 8 * (#consts + 0))
		m:jmp("tyd" .. i)
		m:label("tynum" .. i)
		m:load(rax, r12, 8 * (#consts + 1))
		m:jmp("tyd" .. i)
		m:label("tybool" .. i)
		m:load(rax, r12, 8 * (#consts + 2))
		m:jmp("tyd" .. i)
		m:label("tystr" .. i)
		m:load(rax, r12, 8 * (#consts + 3))
		m:jmp("tyd" .. i)
		m:label("tytab" .. i)
		m:load(rax, r12, 8 * (#consts + 4))
		m:jmp("tyd" .. i)
		m:label("tycd" .. i)
		m:load(rax, r12, 8 * (#consts + 6))
		m:label("tyd" .. i)
		m:store(rbp, slot(a), rax)
		if c == 0 then
			m:mov(rax, a + 1)
			m:store(rbp, topOff, rax)
		end
	end

	local INTREG = { rdi, rsi, rdx, rcx, asm.r8, asm.r9 }
	local xmmT = { n = 8 }
	local PAYL = 2 ^ 48 - 1   -- the object-pointer mask

	local function emitTypeEq(i, dst, reg, name)
		m:load(rax, rbp, slot(reg + 1))
		local yes, no, done = "tey" .. i, "ten" .. i, "ted" .. i
		if name == "number" then
			m:mov(r11, rax)
			m:band(r11, r15)
			m:cmp(r11, r15)
			m:jne(yes)
		elseif name == "nil" then
			loadBoxed(r11, 1)
			m:cmp(rax, r11)
			m:je(yes)
		elseif name == "boolean" then
			loadBoxed(r11, 2)
			m:cmp(rax, r11)
			m:je(yes)
			loadBoxed(r11, 3)
			m:cmp(rax, r11)
			m:je(yes)
		else
			m:mov(r11, rax)
			m:sar(r11, 48)
			m:cmp(r11, -4)
			m:jne(no)
			m:mov(r11, 2 ^ 48 - 1)
			m:band(r11, rax)
			m:loadb(r11, r11, 0)
			if name == "string" then
				m:cmp(r11, 0)
				m:je(yes)
			elseif name == "table" then
				m:cmp(r11, 1)
				m:je(yes)
			elseif name == "function" then
				m:cmp(r11, 2)
				m:jb(no)
				m:cmp(r11, 6)
				m:jb(yes)
			else
				m:cmp(r11, 6)
				m:jae(yes)
			end
			m:label(no)
		end
		loadBoxed(rax, 2)
		m:jmp(done)
		m:label(yes)
		loadBoxed(rax, 3)
		m:label(done)
		m:store(rbp, slot(dst), rax)
	end

	local function emitInlineCall(i, a, b, c)
		local info = inlineInfo[i]
		local plan = info.plan
		local slow, done = "fsl" .. i, "fdn" .. i
		if info.guardv and not info.prologue then
			m:load(rax, rbp, slot(a))
			m:mov(r11, info.guardv)   -- movabs: the boxed FFun Value, exact
			m:cmp(rax, r11)
			m:jne(slow)
		end
		local si, ii = 0, 0   -- SSE and integer register counts
		for j = 1, plan.nargs do
			local ty = plan.args[j]
			local roff = slot(a + j)
			local pfx = "fp" .. i .. "_" .. j
			if ty == F_DOUBLE then
				guardNumTo(roff, slow)
				m:loadsd(XMM[si], rbp, roff)
				si = si + 1
			elseif ty == F_F32 then
				guardNumTo(roff, slow)
				m:loadsd(XMM[si], rbp, roff)
				m:cvtsd2ss(XMM[si], XMM[si])
				si = si + 1
			elseif ty == F_INT or ty == F_I64 or ty == F_U64 then
				guardNumTo(roff, slow)
				m:loadsd(xmmT, rbp, roff)
				m:cvttsd2si(rax, xmmT)
				m:store(rbp, scrOff - 8 * ii, rax)
				ii = ii + 1
			elseif ty == F_BOOL then
				m:load(rax, rbp, roff)
				loadBoxed(r10, 1)
				m:sub(rax, r10)
				m:bxor(r10, r10)
				m:cmp(rax, 2)      -- CF iff the value is falsy
				m:sbb(r10, r10)    -- -CF
				m:add(r10, 1)      -- 0 falsy, 1 truthy
				m:store(rbp, scrOff - 8 * ii, r10)
				ii = ii + 1
			elseif ty == F_PTR or ty == F_STR then
				m:load(rax, rbp, roff)
				if ty == F_PTR then
					loadBoxed(r10, 1)
					m:cmp(rax, r10)
					m:je(pfx .. "nil")
					m:mov(r10, rax)
					m:band(r10, r15)
					m:cmp(r10, r15)
					m:jne(pfx .. "num")
				end
				m:mov(r10, rax)
				m:sar(r10, 48)
				m:cmp(r10, -4)
				m:jne(slow)
				m:mov(r10, PAYL)
				m:band(r10, rax)         -- the raw object pointer
				m:loadb(r11, r10, 0)     -- the object kind
				m:cmp(r11, 0)            -- O_STR
				m:je(pfx .. "str")
				m:cmp(r11, 7)            -- O_CD
				m:jne(slow)
				m:load(r11, r10, 16)     -- cdata->ct
				m:loadb(r11, r11, 16)    -- ct->ct
				m:cmp(r11, 10)           -- CT_PTR
				m:jne(pfx .. "ref")
				m:load(r10, r10, 32)     -- unbox the pointer payload
				m:jmp(pfx .. "st")
				m:label(pfx .. "ref")
				m:add(r10, 32)           -- the payload's address
				m:jmp(pfx .. "st")
				m:label(pfx .. "str")
				m:load(r10, r10, 24)     -- str->data
				m:jmp(pfx .. "st")
				if ty == F_PTR then
					m:label(pfx .. "nil")
					m:bxor(r10, r10)
					m:jmp(pfx .. "st")
					m:label(pfx .. "num")
					m:loadsd(xmmT, rbp, roff)
					m:cvttsd2si(r10, xmmT)
				end
				m:label(pfx .. "st")
				m:store(rbp, scrOff - 8 * ii, r10)
				ii = ii + 1
			else
				m:jmp(slow)   -- an F_* type the jit doesn't marshal
			end
		end
		for k = 0, ii - 1 do m:load(INTREG[k + 1], rbp, scrOff - 8 * k) end
		m:mov(rax, si)      -- al: live vector registers, for variadic callees
		m:mov(r11, plan.addr)
		m:call(r11)
		local r = plan.ret
		local dst = slot(a)
		if r == F_VOID then
			if info.store then loadBoxed(rax, 1) m:store(rbp, dst, rax) end
		elseif r == F_DOUBLE then
			if info.store then m:storesd(rbp, dst, xmm0) end
		elseif r == F_F32 then
			if info.store then m:cvtss2sd(xmm0, xmm0) m:storesd(rbp, dst, xmm0) end
		elseif r == F_INT then
			if info.store then
				m:movsxd(rax, rax)
				m:cvtsi2sd(xmm0, rax)
				m:storesd(rbp, dst, xmm0)
			end
		elseif r == F_I64 then
			if info.store then
				m:cvtsi2sd(xmm0, rax)
				m:storesd(rbp, dst, xmm0)
			end
		elseif r == F_U64 then
			if info.store then
				m:test(rax, rax)
				m:js("fu" .. i)
				m:cvtsi2sd(xmm0, rax)
				m:jmp("fud" .. i)
				m:label("fu" .. i)
				m:mov(r10, rax)
				m:shr(r10, 1)
				m:band(rax, 1)
				m:bor(r10, rax)
				m:cvtsi2sd(xmm0, r10)
				m:addsd(xmm0, xmm0)
				m:label("fud" .. i)
				m:storesd(rbp, dst, xmm0)
			end
		elseif r == F_BOOL then
			if info.store then
				m:test(rax, rax)
				m:jne("fb" .. i)
				loadBoxed(rax, 2)
				m:jmp("fbd" .. i)
				m:label("fb" .. i)
				loadBoxed(rax, 3)
				m:label("fbd" .. i)
				m:store(rbp, dst, rax)
			end
		elseif r == F_PTR or r == F_STR then
			if info.store then
				m:mov(rdi, rax)
				m:mov(rax, r == F_PTR and rt.ptrbox or rt.strbox)
				m:call(rax)
				m:store(rbp, dst, rax)
			end
		end
		if c == 0 then
			m:mov(rax, a + 1)
			m:store(rbp, topOff, rax)
		end
		m:jmp(done)
		m:label(slow)
		emitCall(i, a, b, c, info.callee)
		m:label(done)
	end

	local function falsy(r)
		m:load(rax, rbp, slot(r))
		loadBoxed(r10, 1)
		m:sub(rax, r10)
		m:cmp(rax, 1)
	end

	local function zero3()
		m:loadsd(xmm3, rbp, zeroOff)
	end

	local function epilogue()
		m:mov(rsp, rbp)
		m:sub(rsp, SAVED)
		m:pop(r15)
		m:pop(r14)
		m:pop(r13)
		m:pop(r12)
		m:pop(rbx)
		m:pop(rbp)
		m:ret()
	end
	local function loadKeyConst(dst, k)
		if k >= 1 and k <= #consts and consts[k] then
			m:load(dst, r12, 8 * (k - 1))
		elseif k >= 1 and k <= #consts and strs[k] then
			m:mov(r10, r12)
			m:add(r10, strOff[k])
			m:mov(rsi, #strs[k])
			m:mov(rax, rt.str)
			m:mov(rdi, r10)
			m:call(rax)
			m:mov(dst, rax)
		else
			loadBoxed(dst, 1)   -- nil
		end
	end

	local function constIsNum(k)
		local raw = k >= 1 and k <= #consts and consts[k]
		if not raw then return false end
		local b7, b8 = raw:byte(7), raw:byte(8)
		return not (b7 == 0xFC and (b8 == 0x7F or b8 == 0xFF))
	end

	local function opWrites(ins)
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if op == Op.CALL then
			if c == 0 then return nil end   -- dynamic result count
			local t = {}
			for r = a, a + c - 2 do t[r] = true end
			return t
		elseif op == Op.VARARG then
			if b < 2 then return nil end   -- dynamic or packing
			local t = {}
			for r = a, a + b - 2 do t[r] = true end
			return t
		elseif DST[op] then
			return { [a] = true }
		end
		return {}
	end

	local function emitFastGetByte(slow, done, keySlot, dstSlot)
		objTest(rdi, r11)
		m:jne(slow)
		m:mov(r11, 2 ^ 48 - 1)
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 7)
		m:jne(slow)
		m:load(r11, r10, 16)
		m:loadb(r11, r11, 16)
		m:cmp(r11, 10)
		m:jne(slow)
		m:load(r11, r10, 16)
		m:load(r11, r11, 40)
		m:loadb(r11, r11, 16)
		m:cmp(r11, 3)   -- CT_U8
		m:jne(slow)
		m:mov(r11, rsi)
		m:band(r11, r15)
		m:cmp(r11, r15)
		m:je(slow)
		m:loadsd(xmm0, rbp, keySlot)
		m:cvttsd2si(rax, xmm0)
		m:test(rax, rax)
		m:js(slow)
		m:cvtsi2sd(xmm1, rax)
		m:ucomisd(xmm1, xmm0)
		m:jne(slow)
		m:load(r11, r10, 32)
		m:add(r11, rax)
		m:loadb(rax, r11, 0)
		m:cvtsi2sd(xmm0, rax)
		m:storesd(rbp, dstSlot, xmm0)
		m:jmp(done)
	end

	local function emitFastGetTab(slow, done, keySlot, proven)
		if not proven then
			objTest(rdi, r11)
			m:jne(slow)
		end
		m:mov(r11, 2 ^ 48 - 1)   -- the object-pointer mask
		m:mov(r10, rdi)
		m:band(r10, r11)
		if not proven then
			m:loadb(r11, r10, 0)
			m:cmp(r11, 1)
			m:jne(slow)
		end
		m:mov(r11, rsi)
		m:band(r11, r15)
		m:cmp(r11, r15)
		m:je(slow)
		m:loadsd(xmm0, rbp, keySlot)
		m:cvttsd2si(rax, xmm0)
		m:cmp(rax, 1)
		m:jl(slow)
		m:mov(r11, 4294967296)
		m:cmp(rax, r11)
		m:jae(slow)
		m:cvtsi2sd(xmm1, rax)
		m:ucomisd(xmm1, xmm0)
		m:jne(slow)
		m:loadl(r11, r10, 24)  -- alen
		m:cmp(rax, r11)
		m:ja(slow)
		m:load(r11, r10, 32)   -- t->arr
		m:dec(rax)
		m:shl(rax, 3)
		m:add(r11, rax)
		m:load(rax, r11, 0)
		loadBoxed(r11, 1)
		m:cmp(rax, r11)
		m:jne(done)
		m:load(r11, r10, 112)   -- t->meta
		m:test(r11, r11)
		m:jne(slow)
		m:jmp(done)
	end

	local function emitFastGetField(slow, done, hash, dstSlot, tag)
		local loop, hit = "gfq" .. tag, "gfh" .. tag
		objTest(rdi, r11)
		m:jne(slow)
		m:mov(r11, 2 ^ 48 - 1)
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)      -- kind
		m:cmp(r11, 1)             -- O_TAB
		m:jne(slow)
		m:load(r11, r10, 20)      -- cap
		m:test(r11, r11)
		m:je(slow)
		m:dec(r11)                -- (cap - 1) << 4
		m:shl(r11, 4)
		m:mov(rax, hash)
		m:shl(rax, 4)
		m:band(rax, r11)
		m:load(asm.r9, r10, 40)   -- slots
		m:mov(rdx, asm.r9)
		m:add(rdx, rax)           -- &slots[i]
		m:load(asm.r8, rdx, 0)    -- slots[i].key
		m:cmp(asm.r8, rsi)
		m:je(hit)
		m:mov(rcx, r15)
		m:add(rcx, 1)             -- boxed nil
		m:label(loop)
		m:cmp(asm.r8, rcx)
		m:je(hit)                 -- the first free slot: the same answer
		m:add(rax, 16)
		m:band(rax, r11)
		m:mov(rdx, asm.r9)
		m:add(rdx, rax)
		m:load(asm.r8, rdx, 0)
		m:cmp(asm.r8, rsi)
		m:jne(loop)
		m:label(hit)
		m:load(rax, rdx, 8)       -- slots[i].val
		loadBoxed(asm.r8, 1)
		m:cmp(rax, asm.r8)
		m:je(slow)
		m:jmp(done)
	end

	local function emitSelfLookup(slow, done, hash, tag)
		local p1, h1, m1 = "sq" .. tag, "sh" .. tag, "sm" .. tag
		local p2, h2 = "sq2" .. tag, "sh2" .. tag
		local p3, h3 = "sq3" .. tag, "sh3" .. tag
		local nonil = "sni" .. tag

		objTest(rdi, r11)
		m:jne(slow)
		m:mov(r11, 2 ^ 48 - 1)
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)          -- kind
		m:cmp(r11, 1)                 -- O_TAB
		m:jne(slow)
		m:mov(rdi, rt.mmname)
		m:load(rdi, rdi, 8 * 0)       -- mmName[MM_INDEX] is "__index"
		m:mov(rcx, r15)
		m:add(rcx, 1)                 -- boxed nil

		m:load(r11, r10, 20)          -- cap
		m:test(r11, r11)
		m:je(m1)
		m:dec(r11)
		m:shl(r11, 4)                 -- mask in bytes
		m:mov(rax, hash)
		m:shl(rax, 4)
		m:band(rax, r11)
		m:load(asm.r9, r10, 40)       -- slots
		m:mov(rdx, asm.r9)
		m:add(rdx, rax)
		m:load(asm.r8, rdx, 0)
		m:cmp(asm.r8, rsi)
		m:je(h1)
		m:label(p1)
		m:cmp(asm.r8, rcx)
		m:je(m1)
		m:add(rax, 16)
		m:band(rax, r11)
		m:mov(rdx, asm.r9)
		m:add(rdx, rax)
		m:load(asm.r8, rdx, 0)
		m:cmp(asm.r8, rsi)
		m:jne(p1)
		m:label(h1)
		m:load(rax, rdx, 8)           -- the value
		m:cmp(rax, rcx)
		m:je(m1)                      -- nil here is not final: __index
		m:jmp(done)

		m:label(m1)
		m:load(asm.r9, r10, 112)      -- t->meta
		m:test(asm.r9, asm.r9)
		m:je(nonil)                   -- no metatable: absent is nil
		m:mov(r11, 2 ^ 48 - 1)
		m:band(asm.r9, r11)
		m:loadb(r11, asm.r9, 0)
		m:cmp(r11, 1)
		m:jne(slow)                   -- a non-table metatable

		m:load(r11, asm.r9, 20)
		m:test(r11, r11)
		m:je(slow)
		m:dec(r11)
		m:shl(r11, 4)
		m:mov(rax, keyHash("__index"))
		m:shl(rax, 4)
		m:band(rax, r11)
		m:load(r10, asm.r9, 40)       -- the receiver is no longer needed
		m:mov(rdx, r10)
		m:add(rdx, rax)
		m:load(asm.r8, rdx, 0)
		m:cmp(asm.r8, rdi)
		m:je(h2)
		m:label(p2)
		m:cmp(asm.r8, rcx)
		m:je(slow)
		m:add(rax, 16)
		m:band(rax, r11)
		m:mov(rdx, r10)
		m:add(rdx, rax)
		m:load(asm.r8, rdx, 0)
		m:cmp(asm.r8, rdi)
		m:jne(p2)
		m:label(h2)
		m:load(r10, rdx, 8)           -- the __index value
		objTest(r10, r11)
		m:jne(slow)                   -- not an object: a function or absent
		m:mov(r11, 2 ^ 48 - 1)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 1)
		m:jne(slow)                   -- not a table

		m:load(r11, r10, 20)
		m:test(r11, r11)
		m:je(slow)
		m:dec(r11)
		m:shl(r11, 4)
		m:mov(rax, hash)
		m:shl(rax, 4)
		m:band(rax, r11)
		m:load(asm.r9, r10, 40)
		m:mov(rdx, asm.r9)
		m:add(rdx, rax)
		m:load(asm.r8, rdx, 0)
		m:cmp(asm.r8, rsi)
		m:je(h3)
		m:label(p3)
		m:cmp(asm.r8, rcx)
		m:je(slow)                    -- absent even there: the helper decides
		m:add(rax, 16)
		m:band(rax, r11)
		m:mov(rdx, asm.r9)
		m:add(rdx, rax)
		m:load(asm.r8, rdx, 0)
		m:cmp(asm.r8, rsi)
		m:jne(p3)
		m:label(h3)
		m:load(rax, rdx, 8)
		m:cmp(rax, rcx)
		m:je(slow)                    -- nil: the chain may continue further
		m:jmp(done)

		m:label(nonil)
		loadBoxed(rax, 1)
		m:jmp(done)
	end

	local function emitFastSetTab(slow, done, keySlot, proven)
		if not proven then
			objTest(rdi, r11)
			m:jne(slow)
		end
		m:mov(r11, 2 ^ 48 - 1)   -- the object-pointer mask
		m:mov(r10, rdi)
		m:band(r10, r11)
		if not proven then
			m:loadb(r11, r10, 0)
			m:cmp(r11, 1)
			m:jne(slow)
		end
		m:loadb(r11, r10, 2)   -- flags
		m:test(r11, r11)
		m:jne(slow)
		m:mov(r11, rsi)
		m:band(r11, r15)
		m:cmp(r11, r15)
		m:je(slow)
		m:loadsd(xmm0, rbp, keySlot)
		m:cvttsd2si(rax, xmm0)
		m:cmp(rax, 1)
		m:jl(slow)
		m:mov(r11, 4294967296)
		m:cmp(rax, r11)
		m:jae(slow)
		m:cvtsi2sd(xmm1, rax)
		m:ucomisd(xmm1, xmm0)
		m:jne(slow)
		m:load(r11, r10, 112)  -- t->meta
		m:test(r11, r11)
		m:jne(slow)
		m:loadl(r11, r10, 24)  -- alen
		m:cmp(rax, r11)
		m:jbe(done .. "w")    -- occupied slot: raw write
		m:inc(r11)             -- alen + 1
		m:cmp(rax, r11)
		m:jne(slow)            -- sparse key
		m:loadl(r11, r10, 16)  -- t->n
		m:test(r11, r11)
		m:jne(slow)
		loadBoxed(r11, 1)
		m:cmp(rdx, r11)
		m:je(slow)
		m:loadl(r11, r10, 28)  -- t->acap
		m:cmp(rax, r11)
		m:ja(slow)             -- needs growth: the helper reallocs
		m:storel(r10, 24, rax) -- alen = ai
		m:label(done .. "w")
		m:load(r11, r10, 32)   -- t->arr
		m:dec(rax)
		m:shl(rax, 3)
		m:add(r11, rax)
		m:store(r11, 0, rdx)   -- arr[ai-1] = v
		m:jmp(done)
	end

	if region then
		for j = first, last do
			local o = ops[j]
			local k = o and o[1]
			if k == Op.ADDK or k == Op.SUBK or k == Op.MULK or k == Op.MODK then
				local c = o[4]
				if c >= 1 and c <= #consts and not constNumOk[c] then
					constNumOk[c] = true
					m:load(rax, r12, 8 * (c - 1))
					m:mov(r10, rax)
					m:band(r10, r15)
					m:cmp(r10, r15)
					m:je("bail")
				end
			end
		end
	end

	if region then
		local ins0 = ops[first]
		if ins0 and (ins0[1] == Op.FPREP or ins0[1] == Op.FFPREP) then
			local a = ins0[2]
			forState[a], forState[a + 1], forState[a + 2] = true, true, true
			for j = first + 1, last do
				local w = opWrites(ops[j])
				if not w then
					forState = {}
					break
				end
				forState[a] = w[a] and nil or forState[a]
				forState[a + 1] = w[a + 1] and nil or forState[a + 1]
				forState[a + 2] = w[a + 2] and nil or forState[a + 2]
				if not (forState[a] or forState[a + 1] or forState[a + 2]) then break end
			end
		end
	end

	local hoisted = {}
	local shape = {}
	if region then
		local unsafe = {}
		for i = first, last do
			if not chainSkip[i] then
				local ins = ops[i]
				local w = opWrites(ins)
				if not w then
					for r = 0, maxReg do unsafe[r] = true end
				else
					local num = NUMERIC_RESULT[ins[1]]
						or (inlineInfo[i] and NUMERIC_RET[inlineInfo[i].plan.ret])
						or (ins[1] == Op.LOADK and constIsNum(ins[3]))
					if not num then
						for r in pairs(w) do unsafe[r] = true end
					end
				end
			end
		end
		if not os.getenv("LJ_NOSHAPE") then
			for i = first, last do
				local ins = ops[i]
				local op, a, b = ins[1], ins[2], ins[3]
				if op == Op.SETTAB then
					if a >= 1 and not unsafe[a] then shape[a] = true end
				elseif op == Op.GETTAB then
					if b >= 1 and not unsafe[b] then shape[b] = true end
				end
			end
		end

		local function want(r)
			if r >= 1 and r <= maxReg and not unsafe[r] then hoisted[r] = true end
		end
		for i = first, last do
			if not chainSkip[i] then
				local ins = ops[i]
				local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
				if BINARY[op] or op == Op.IDIV or op == Op.MOD or op == Op.POW
				   or BITALU[op] or BITSH[op] then
					want(b) want(c)
				elseif op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK then
					want(b)
				elseif op == Op.CALL and inlineInfo[i] then
					for j = 1, inlineInfo[i].plan.nargs do want(a + j) end
				end
			end
		end
		local rs = {}
		for r in pairs(hoisted) do rs[#rs + 1] = r end
		for r in pairs(shape) do rs[#rs + 1] = r end
		table.sort(rs)
		curOp = first   -- a failing check resumes at the FPREP
		local guardSeq = 0
		local function prologueGuard(body)
			guardSeq = guardSeq + 1
			local ok, bad = "pgok" .. guardSeq, "pgbad" .. guardSeq
			body(bad)
			m:jmp(ok)
			m:label(bad)
			bailAt()
			m:label(ok)
		end
		for _, r in ipairs(rs) do
			if hoisted[r] then guardNum(slot(r)) end
			if shape[r] then
				m:load(rax, rbp, slot(r))
				prologueGuard(function(bad)
					objTest(rax, r11)
					m:jne(bad)
					m:mov(r11, 2 ^ 48 - 1)
					m:band(rax, r11)
					m:loadb(r11, rax, 0)
					m:cmp(r11, 1)            -- O_TAB
					m:jne(bad)
				end)
			end
		end

		local sealed = region ~= nil
		local calleeSite
		if sealed then
			for i = first, last do
				local ins = ops[i]
				local inf = inlineInfo[i]
				local exempt = inf ~= nil and ins[1] == Op.CALL
				if not chainSkip[i] and not exempt
				   and (OPAQUE[ins[1]] or ins[1] == Op.SELF
				        or (ins[1] == Op.CALL and not inf)) then
					sealed = false break
				end
				if inf then
					if not inf.guardv or calleeSite then sealed = false break end
					for _, ty in ipairs(inf.plan.args) do
						if ty == F_PTR or ty == F_STR then sealed = false break end
					end
					if not sealed then break end
					calleeSite = i
				end
			end
		end
		local calleeSkip
		if sealed and calleeSite then
			calleeSkip = traceCall(ops, strs, consts, calleeSite).skip
			local ca = ops[calleeSite][2]
			local written = {}
			for _, p in ipairs(calleeSkip) do written[p] = true end
			for i = first, last do
				if i ~= calleeSite and not written[i] then
					local w = opWrites(ops[i])
					if not w or w[ca] then sealed = false break end
				end
			end
		end
		if sealed and calleeSite then
			local ca, upvIdx = ops[calleeSite][2], ops[calleeSkip[1]][3]
			m:load(rax, rbp, clsOff)
			m:load(rax, rax, 24)
			m:load(rax, rax, 8 * (upvIdx - 1))
			m:load(rax, rax, 16)
			m:load(rax, rax, 0)
			m:store(rbp, slot(ca), rax)
			local ok = "chok" .. calleeSite
			m:mov(r11, inlineInfo[calleeSite].guardv)
			m:cmp(rax, r11)
			m:je(ok)
			m:mov(rax, first)  -- not the resolved FFun: leave it to the VM
			m:jmp("bail")      -- by bailing to the FPREP, which continues
			m:label(ok)        -- the loop in the interpreter
			inlineInfo[calleeSite].prologue = true
			for _, p in ipairs(calleeSkip) do chainSkip[p] = true end
		end
	end

	for i = first, last do
		curOp = i
		if targets[i] and (not region or i <= last) then
			m:label("pc" .. i)
			for k in pairs(numericReg) do numericReg[k] = nil end
			for k in pairs(forState) do numericReg[k] = true end
			for k in pairs(hoisted) do numericReg[k] = true end
		end
		if chainSkip[i] then goto next end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if op <= Op.SAR then
			if op == Op.MOVE then
				m:load(rax, rbp, slot(b))
				m:store(rbp, slot(a), rax)
			elseif op == Op.LOADK then
				if b >= 1 and b <= #consts and consts[b] then
					m:load(rax, r12, 8 * (b - 1))
				elseif b >= 1 and b <= #consts and strs[b] then
					m:mov(rdi, r12)
					m:add(rdi, strOff[b])
					m:mov(rsi, #strs[b])
					m:mov(rax, rt.str)
					m:call(rax)
				else
					loadBoxed(rax, 1)   -- the VM reads out-of-range constants as nil
				end
				m:store(rbp, slot(a), rax)
			elseif BINARY[op] then
				guardNum(slot(b))
				guardNum(slot(c))
				m:loadsd(xmm0, rbp, slot(b))
				m[BINARY[op] .. "m"](m, xmm0, rbp, slot(c))
				m:storesd(rbp, slot(a), xmm0)
			elseif op == Op.GETTAB then
				m:load(rdi, rbp, slot(b))
				m:load(rsi, rbp, slot(c))
				emitFastGetTab("gts" .. i, "gtd" .. i, slot(c),
					shape[regOf(slot(b))] == true)
				m:label("gts" .. i)
				emitFastGetByte("gbs" .. i, "gbd" .. i, slot(c), slot(a))
				m:label("gbs" .. i)
				m:mov(rax, rt.gettab)
				m:call(rax)
				m:label("gtd" .. i)
				m:store(rbp, slot(a), rax)
				m:label("gbd" .. i)
			elseif op == Op.SETTAB then
				m:load(rdi, rbp, slot(a))
				m:load(rsi, rbp, slot(b))
				m:load(rdx, rbp, slot(c))
				emitFastSetTab("sts" .. i, "std" .. i, slot(b),
					shape[regOf(slot(a))] == true)
				m:label("sts" .. i)
				m:mov(rax, rt.settab)
				m:call(rax)
				m:label("std" .. i)
			elseif op == Op.GETFIELD then
				loadKeyConst(rsi, c)
				m:load(rdi, rbp, slot(b))
				if strs[c] then
					emitFastGetField("gfs" .. i, "gfd" .. i, keyHash(strs[c]), slot(a), i)
					m:label("gfs" .. i)
				end
				m:mov(rax, rt.gettab)
				m:call(rax)
				if strs[c] then m:label("gfd" .. i) end
				m:store(rbp, slot(a), rax)
			elseif op == Op.SETFIELD then
				loadKeyConst(rsi, c)
				m:load(rdi, rbp, slot(a))
				m:load(rdx, rbp, slot(b))
				m:mov(rax, rt.settab)
				m:call(rax)
				if strs[c] then m:label("sfd" .. i) end
			elseif op == Op.NEWTAB then
				m:mov(rdi, b)
				m:mov(rsi, c)
				m:mov(rax, rt.newtab)
				m:call(rax)
				m:store(rbp, slot(a), rax)
			elseif op == Op.LEN then
				m:load(rax, rbp, slot(b))
				objTest(rax, r11)
				m:jne("lens" .. i)     -- not an object
				m:mov(r10, PAYL)
				m:band(r10, rax)       -- the object pointer
				m:loadb(r11, r10, 0)   -- the object kind
				m:cmp(r11, 0)          -- O_STR
				m:jne("lens" .. i)
				m:loadl(rax, r10, 16)  -- Str.len, zero-extended
				m:cvtsi2sd(xmm0, rax)
				m:storesd(rbp, slot(a), xmm0)
				m:jmp("lend" .. i)
				m:label("lens" .. i)
				m:load(rdi, rbp, slot(b))
				m:mov(rax, rt.len)
				m:call(rax)
				m:store(rbp, slot(a), rax)
				m:label("lend" .. i)
			elseif op == Op.NOT then
				falsy(b)
				m:jbe("not" .. i)   -- falsy -> true
				loadBoxed(rax, 2)
				m:jmp("notd" .. i)
				m:label("not" .. i)
				loadBoxed(rax, 3)
				m:label("notd" .. i)
				m:store(rbp, slot(a), rax)
			elseif op == Op.UNM then
				guardNum(slot(b))
				m:mov(r10, SIGN)
				m:load(rax, rbp, slot(b))
				m:bxor(rax, r10)
				m:store(rbp, slot(a), rax)
			elseif op == Op.BNOT then
				guardNum(slot(b))
				m:loadsd(xmm0, rbp, slot(b))
				m:cvttsd2si(rax, xmm0)
				m:bnot(rax)
				m:cvtsi2sd(xmm0, rax)
				m:storesd(rbp, slot(a), xmm0)
			elseif op == Op.IDIV or op == Op.MOD then
				guardNum(slot(b))
				guardNum(slot(c))
				m:loadsd(xmm0, rbp, slot(b))
				m:loadsd(xmm1, rbp, slot(c))
				m:divsd(xmm0, xmm1)
				m:roundsd(xmm0, xmm0, 1)   -- toward -inf
				if op == Op.MOD then
					m:mulsd(xmm0, xmm1)
					m:loadsd(xmm2, rbp, slot(b))
					m:subsd(xmm2, xmm0)
					m:storesd(rbp, slot(a), xmm2)
				else
					m:storesd(rbp, slot(a), xmm0)
				end
			elseif op == Op.POW then
				guardNum(slot(b))
				guardNum(slot(c))
				m:loadsd(xmm0, rbp, slot(b))
				m:loadsd(xmm1, rbp, slot(c))
				m:mov(rax, rt.pow)
				m:call(rax)
				m:storesd(rbp, slot(a), xmm0)
			elseif BITALU[op] or BITSH[op] then
				guardNum(slot(b))
				guardNum(slot(c))
				m:loadsd(xmm0, rbp, slot(b))
				m:cvttsd2si(rax, xmm0)
				m:loadsd(xmm1, rbp, slot(c))
				m:cvttsd2si(r10, xmm1)
				if BITALU[op] then
					m[BITALU[op]](m, rax, r10)
				else
					m:mov(rcx, r10)
					m[BITSH[op]](m, rax, "cl")
				end
				m:cvtsi2sd(xmm0, rax)
				m:storesd(rbp, slot(a), xmm0)
			end
		elseif op <= Op.RET then
			if op == Op.JMP then
				m:jmp(targetLabel(i + 1 + b))
			elseif op == Op.JF then
				falsy(a)
				m:jbe(targetLabel(i + 1 + b))
			elseif op == Op.LT or op == Op.LE then
				local jf = ops[i + 1]
				local pair = chainSkip[i + 1] and jf and jf[1] == Op.JF
					and jf[2] == a
				local fused = pair and not chainStore[i + 1]
				local kept = pair and chainStore[i + 1]
				local toFalse = pair and targetLabel(i + 2 + jf[3]) or ("ltf" .. i)
				guardNum(slot(b))
				guardNum(slot(c))
				m:loadsd(xmm0, rbp, slot(b))
				m:loadsd(xmm1, rbp, slot(c))
				m:ucomisd(xmm0, xmm1)
				if fused then
					m:jp(toFalse)
					if op == Op.LT then m:jae(toFalse) else m:ja(toFalse) end
				elseif kept then
					m:jp("ltf" .. i)                -- NaN: false
					if op == Op.LT then m:jb("ltt" .. i) else m:jbe("ltt" .. i) end
					m:label("ltf" .. i)
					loadBoxed(rax, 2)
					m:store(rbp, slot(a), rax)
					m:jmp(toFalse)
					m:label("ltt" .. i)
					loadBoxed(rax, 3)
					m:store(rbp, slot(a), rax)
				else
					m:jp("ltf" .. i)   -- NaN: the compare is false
					if op == Op.LT then m:jb("ltt" .. i) else m:jbe("ltt" .. i) end
					m:label("ltf" .. i)
					loadBoxed(rax, 2)
					m:jmp("ltd" .. i)
					m:label("ltt" .. i)
					loadBoxed(rax, 3)
					m:label("ltd" .. i)
					m:store(rbp, slot(a), rax)
				end
			elseif op == Op.EQ and typeEq[i] then
				emitTypeEq(i, a, typeEq[i].reg, typeEq[i].name)
			elseif op == Op.EQ then
				m:load(rax, rbp, slot(b))
				m:load(r10, rbp, slot(c))
				m:cmp(rax, r10)
				m:je("eq" .. i)
				objTest(rax, r11)
				m:je("eqb" .. i)          -- b is an object
				objTest(r10, r11)
				m:je("eqc" .. i)          -- c is an object
				m:jmp("eqf" .. i)         -- both non-objects: unequal
				m:label("eqb" .. i)
				m:mov(r11, 2 ^ 48 - 1)
				m:band(r11, rax)
				m:loadb(r11, r11, 0)
				m:cmp(r11, 7)
				bailIf("je")
				m:cmp(r11, 1)
				m:jne("eqf" .. i)         -- strings and closures: unequal
				objTest(r10, r11)
				m:jne("eqf" .. i)         -- c is not an object: unequal
				m:label("eqc" .. i)
				m:mov(r11, 2 ^ 48 - 1)
				m:band(r11, r10)
				m:loadb(r11, r11, 0)
				m:cmp(r11, 7)
				bailIf("je")
				m:cmp(r11, 1)
				m:jne("eqf" .. i)         -- strings and closures: unequal
				bailTo()                  -- both tables: the interpreter checks __eq
				m:label("eqf" .. i)
				loadBoxed(rax, 2)
				m:jmp("eqd" .. i)
				m:label("eq" .. i)
				loadBoxed(rax, 3)
				m:label("eqd" .. i)
				m:store(rbp, slot(a), rax)
			elseif op == Op.CALL and typeInfo[i] then
				emitType(i, a, c)
			elseif op == Op.CALL and inlineInfo[i] then
				emitInlineCall(i, a, b, c)
			elseif op == Op.CALL then
				emitCall(i, a, b, c)
			elseif op == Op.CONCAT then
				m:load(rdi, rbp, slot(b))
				m:load(rsi, rbp, slot(c))
				m:mov(rax, rt.concat)
				m:call(rax)
				m:store(rbp, slot(a), rax)
			elseif op == Op.RET then
				if b >= 1 then
					local n = b - 1
					for j = 0, n - 1 do
						m:load(rax, rbp, slot(a + j))
						m:store(rbx, 8 * j, rax)
					end
					closeAll()
					m:mov(rax, n)
					epilogue()
				else
					m:load(r10, rbp, topOff)
					m:sub(r10, a)
					m:load(r11, rbp, nresOff)
					m:test(r11, r11)
					m:js("rtn" .. i)
					m:cmp(r10, r11)
					m:jle("rtn" .. i)
					m:mov(r10, r11)
					m:label("rtn" .. i)
					m:bxor(r11, r11)
					m:label("rtl" .. i)
					m:cmp(r11, r10)
					m:jae("rtd" .. i)
					m:mov(rcx, r11)
					m:shl(rcx, 3)
					m:mov(rax, rbx)
					m:add(rax, rcx)                -- &ret[j]
					m:mov(rdx, rbp)
					m:sub(rdx, rcx)
					m:load(rdx, rdx, slot(a))      -- slot(a + j)
					m:store(rax, 0, rdx)
					m:inc(r11)
					m:jmp("rtl" .. i)
					m:label("rtd" .. i)
					closeAll()
					m:mov(rax, r10)
					epilogue()
				end
			end
		else
			if op == Op.NEWREC then
				m:load(rdi, rbp, slot(a))
				m:mov(rsi, rbp)
				m:add(rsi, slot(a + 2))
				m:mov(rdx, b)
				m:mov(rcx, r12)
				m:add(rcx, 8 * (c - 1))
				m:mov(rax, rt.newrec)
				m:call(rax)
				m:store(rbp, slot(a + 1), rax)
			elseif op == Op.SETLISTK then
				m:load(rdi, rbp, slot(a))
				m:mov(rsi, rbp)
				m:add(rsi, slot(b))
				m:mov(rdx, c)
				m:mov(rax, rt.setlistk)
				m:call(rax)
			elseif op == Op.SELF then
				loadKeyConst(rsi, c)
				m:load(rdi, rbp, slot(b))
				if slot(a + 1) ~= slot(b) then m:store(rbp, slot(a + 1), rdi) end
				if strs[c] then
					emitSelfLookup("sfs" .. i, "sfd" .. i, keyHash(strs[c]), i)
					m:label("sfs" .. i)
					m:load(rdi, rbp, slot(b))
				end
				m:mov(rax, rt.gettab)
				m:call(rax)
				if strs[c] then m:label("sfd" .. i) end
				m:store(rbp, slot(a), rax)
			elseif op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK then
				local bin
				if op == Op.ADDK then bin = "addsd"
				elseif op == Op.SUBK then bin = "subsd"
				elseif op == Op.MULK then bin = "mulsd"
				end
				guardNum(slot(b))
				if not constNumOk[c] then
					m:load(rax, r12, 8 * (c - 1))
					m:mov(r10, rax)
					m:band(r10, r15)
					m:cmp(r10, r15)
					if region then
						bailSeq = bailSeq + 1
						local ok = "gok" .. bailSeq
						m:jne(ok)
						bailAt()
						m:label(ok)
					else
						m:je("bail")
					end
				end
				local kOff = 8 * (c - 1)
				m:loadsd(xmm0, rbp, slot(b))
				if op == Op.MODK then
					m:divsdm(xmm0, r12, kOff)
					m:roundsd(xmm0, xmm0, 1)   -- toward -inf
					m:mulsdm(xmm0, r12, kOff)
					m:loadsd(xmm2, rbp, slot(b))
					m:subsd(xmm2, xmm0)
					m:storesd(rbp, slot(a), xmm2)
				else
					m[bin .. "m"](m, xmm0, r12, kOff)
					m:storesd(rbp, slot(a), xmm0)
				end
			elseif op == Op.FLOOP or op == Op.FFLOOP then
				local stateSafe = op == Op.FFLOOP
				if region and not stateSafe then
					stateSafe = true
					for j = first + 1, i - 1 do
						local w = opWrites(ops[j])
						if not w or w[a] or w[a + 1] or w[a + 2] then
							stateSafe = false
							break
						end
					end
				end
				if not stateSafe then
					guardNum(slot(a))
					guardNum(slot(a + 1))
					guardNum(slot(a + 2))
				end
				local stepReg, limitReg = xmm1, xmm2
				if loopRegs and region and stateSafe then
					stepReg, limitReg = XMM[6], XMM[7]
				else
					m:loadsd(xmm2, rbp, slot(a + 1))
					m:loadsd(xmm1, rbp, slot(a + 2))
				end
				m:loadsd(xmm0, rbp, slot(a))
				m:addsd(xmm0, stepReg)
				m:storesd(rbp, slot(a), xmm0)
				if not (loopRegs and region and stateSafe) then zero3() end
				local noNaN = stateSafe and not os.getenv("LJ_NONAAN")
				m:ucomisd(stepReg, xmm3)
				if not noNaN then m:jp("flp" .. i) end
				m:jb("fln" .. i)
				m:label("flp" .. i)
				m:ucomisd(xmm0, limitReg)
				if not noNaN then m:jp("fld" .. i) end   -- NaN: stop looping
				m:jbe(targetLabel(i + 1 + b))  -- it <= fin: loop
				m:jmp("fld" .. i)
				m:label("fln" .. i)
				m:ucomisd(xmm0, limitReg)
				m:jae(targetLabel(i + 1 + b))  -- it >= fin: loop
				m:label("fld" .. i)
				if region and i == last then m:jmp("rexit") end
			elseif op == Op.FPREP then
				guardNum(slot(a))      -- it
				guardNum(slot(a + 1))  -- fin
				guardNum(slot(a + 2))  -- step
				m:loadsd(xmm0, rbp, slot(a))
				m:loadsd(xmm2, rbp, slot(a + 1))
				m:loadsd(xmm1, rbp, slot(a + 2))
				zero3()
				m:ucomisd(xmm1, xmm3)
				m:jp("fpp" .. i)
				m:jb("fpn" .. i)
				m:label("fpp" .. i)
				m:ucomisd(xmm0, xmm2)
				m:ja(targetLabel(i + 1 + b))   -- it > fin: empty range
				m:jmp("fpd" .. i)
				m:label("fpn" .. i)
				m:ucomisd(xmm0, xmm2)
				m:jp("fpd" .. i)            -- NaN: the compare is false, run the body
				m:jb(targetLabel(i + 1 + b))   -- it < fin: empty range
				m:label("fpd" .. i)
				if loopRegs and region then
					m:loadsd(XMM[7], rbp, slot(a + 1))   -- limit (alias rdi)
					m:loadsd(XMM[6], rbp, slot(a + 2))   -- step (alias rsi)
					zero3()                            -- 0.0, for the sign test
				end
			elseif op == Op.CLOSURE then
				m:load(rdi, r12, 8 * (b - 1))
				m:load(rsi, rbp, clsOff)
				m:mov(rdx, rbp)
				m:add(rdx, slot(0))
				m:mov(rcx, rbp)
				m:add(rcx, openOff)
				m:mov(rax, rt.closure)
				m:call(rax)
				m:store(rbp, slot(a), rax)
			elseif op == Op.GETUPV then
				if clsOff and cacheUpvalueSlots then
					m:load(rax, rbp, clsOff - 8 * b)
					m:load(rax, rax, 0)
				else
					m:load(rax, rbp, clsOff)
					m:load(rax, rax, 24)            -- cl->upvals
					m:load(rax, rax, 8 * (b - 1))   -- the Upval
					m:load(rax, rax, 16)            -- u->slot
					m:load(rax, rax, 0)
				end
				m:store(rbp, slot(a), rax)
			elseif op == Op.SETUPV then
				m:load(r10, rbp, clsOff)
				m:load(r10, r10, 24)
				m:load(r10, r10, 8 * (a - 1))
				m:load(r10, r10, 16)
				m:load(rax, rbp, slot(b))
				m:store(r10, 0, rax)
			elseif op == Op.CLOSE then
				if hasClosure then
					m:mov(rdi, rbp)
					m:add(rdi, openOff)
					m:mov(rsi, rbp)
					m:add(rsi, slot(a))
					m:mov(rax, rt.close)
					m:call(rax)
				end
			elseif op == Op.VARARG then
				if b == 1 then
					m:mov(rdi, r13)
					if proto.numParams > 0 then m:add(rdi, 8 * proto.numParams) end
					m:mov(rsi, r14)
					if proto.numParams > 0 then m:sub(rsi, proto.numParams) end
					m:mov(rax, rt.vpack)
					m:call(rax)
					m:store(rbp, slot(a), rax)
				elseif b == 0 then
					m:mov(rdi, rbp)
					m:add(rdi, slot(a))
					m:mov(rsi, r13)
					if proto.numParams > 0 then m:add(rsi, 8 * proto.numParams) end
					m:mov(rdx, r14)
					if proto.numParams > 0 then m:sub(rdx, proto.numParams) end
					m:mov(rax, rt.vararg)
					m:call(rax)
					m:add(rax, a)
					m:store(rbp, topOff, rax)
				else
					local n = b - 1
					if proto.numParams > 0 then
						m:mov(r10, r14)
						m:sub(r10, proto.numParams)
						m:cmp(r10, n)
					else
						m:cmp(r14, n)
					end
					m:jl("bail")
					for j = 0, n - 1 do
						m:load(rax, r13, 8 * (proto.numParams + j))
						m:store(rbp, slot(a + j), rax)
					end
				end
			elseif op == Op.SETLIST then
				m:load(rdi, rbp, slot(a))
				m:load(rsi, rbp, slot(c))
				m:mov(rdx, rbp)
				m:add(rdx, slot(b))
				m:load(rcx, rbp, topOff)
				m:sub(rcx, b)
				m:mov(rax, rt.setlist)
				m:call(rax)
			end
		end
		do
			local wasNum = op == Op.MOVE and numericReg[b] or false
			local w = opWrites(ins)
			if w then
				for r in pairs(w) do numericReg[r] = nil end
			else
				for r in pairs(numericReg) do numericReg[r] = nil end
			end
			if NUMERIC_RESULT[op] or (inlineInfo[i] and NUMERIC_RET[inlineInfo[i].plan.ret]) then
				if not w or w[a] then numericReg[a] = true end
			elseif op == Op.MOVE and wasNum then
				numericReg[a] = true
			elseif op == Op.LOADK and constIsNum(b) then
				numericReg[a] = true
			end
		end
		::next::
	end

	if region then
		m:label("rexit")
		for r = 0, maxReg do
			m:load(rax, rbp, slot(r))
			m:store(r13, 8 * r, rax)
		end
		m:mov(rax, last + 1)
		epilogue()
		m:label("bail")
		for r = 0, maxReg do
			m:load(r10, rbp, slot(r))
			m:store(r13, 8 * r, r10)
		end
		epilogue()
	else
		m:label("bail")
		closeAll()
		m:mov(rax, -1)
		epilogue()
	end

	local blob = {}
	for i = 1, #consts do
		blob[i] = consts[i] or "\0\0\0\0\0\0\0\0"
	end
	if tyVal then
		for k = 0, 6 do blob[#blob + 1] = tyVal[k] end
	end
	for i = 1, #consts do
		if not consts[i] and strs[i] then blob[#blob + 1] = strs[i] end
	end
	return m:bytes(), table.concat(blob)
end

local M = {}
M.compileProto = compileProto

function M.setNativeRt(rt)
	nativeRt = rt
end

return M

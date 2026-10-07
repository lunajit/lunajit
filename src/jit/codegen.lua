-- Machine-code generation: compiles a decoded proto (from an ljbc image or
-- a live proto) to x86-64 machine code with the VM's jit calling
-- convention.
--
-- The generated function uses the VM's jit calling convention:
--
--   rdi = argument Values, esi = nargs, rdx = result Value slot,
--   rcx = the constant Values (8 bytes each, indexed like LOADK),
--   r8 = the closure the code was compiled from (for GETUPV/SETUPV/CLOSURE),
--   r9 = nres (dynamic returns truncate to it, like the interpreter).
--
-- It returns the number of results written, or -1 to bail out to the
-- interpreter. Every VM register gets a stack slot at [rbp - 40 - 8*(r+1)]
-- that holds its raw Value; the 40 bytes above the slots are the saved
-- callee-saved registers, which keep the calling-convention pointers alive
-- across inlined foreign calls and runtime-helper calls (rbx = result
-- slot, r12 = constants, r13 = arguments, r14 = nargs, r15 = the QNAN
-- tag). Slot 0 is initialized from the VM's globals table when the chunk
-- uses a runtime-helper op, so global reads and writes are plain table
-- operations on it.
--
-- Slots that feed arithmetic or the numeric-for ops are tag-checked (a
-- number's Value bits are the double itself, so a checked slot loads
-- straight into an xmm register); anything unexpected bails out.
-- Comparisons produce the boxed booleans QNAN|2 / QNAN|3; jumps are
-- resolved through one asm label per bytecode pc that is a jump target.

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

-- Code generation runs when user code may have shadowed the math library;
-- capture the unshadowed functions at load time, before any user code runs.
-- (The frame sizing uses ceil; a shadowed math.ceil must never corrupt the
-- emitted stack offsets.)
local ceil = math.ceil

local rax, rcx, rdx, rsi, rdi, rsp, rbp, r10, r11, rbx, r12, r13, r14, r15 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rsp, asm.rbp, asm.r10, asm.r11,
      asm.rbx, asm.r12, asm.r13, asm.r14, asm.r15
-- SSE instructions use the same register numbers: xmm0 is rax, xmm1 is rcx.
local xmm0, xmm1, xmm2, xmm3 = asm.rax, asm.rcx, asm.rdx, asm.rbx
-- The foreign-call argument registers, xmm0..xmm7.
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

-- Ops that compile to a call into the VM's runtime helpers (the jitRt*
-- functions in vm/interp.c). The VM publishes their addresses through the
-- jit.rt native; the codegen bakes them in as immediates. Available only
-- on the lj VM.
local RT_OPS = {
	[Op.GETTAB] = true, [Op.SETTAB] = true,
	[Op.GETFIELD] = true, [Op.SETFIELD] = true,
	[Op.NEWTAB] = true, [Op.CONCAT] = true, [Op.LEN] = true,
}

-- Only lj's ffi has ffi.lib; under a foreign Lua (the host toolchain) the
-- module still loads, but runtime helpers never resolve there.
local onLj = type(ffi) == "table" and type(ffi.lib) == "function"

-- The compiled type(x) special case: a bit test over the operand's tag picks
-- one of seven interned strings.  Captured at load time so a shadowed `type`
-- global can never corrupt the emitted results (the codegen runs before user
-- code, like math.floor below).  The strings themselves are evaluated at
-- compile time through the real native and ride in the consts blob.  (This
-- sits after onLj: the compiler resolves forward references to a local as a
-- global, so the onLj guard above must be declared first.)
local rawType = type
local typeStringsCache
local function typeStrings()
	if typeStringsCache then return typeStringsCache end
	if not onLj then return nil end
	local tf = resolveGlobal("type")
	if type(tf) ~= "function" then return nil end
	-- The boxed Value of an interned string as its raw 8 bytes (the blob
	-- carries Values; table.concat concatenates the bytes).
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

-- The runtime helper addresses as numbers, resolved lazily (nil on the
-- host toolchain, where the jit.rt native does not exist). nativeRt is the
-- VM's `jit.rt` function; init.lua pushes it in via setNativeRt.
local nativeRt
local rtCache
local function runtime()
	if rtCache ~= nil then return rtCache or nil end
	if not onLj or type(nativeRt) ~= "function" then rtCache = false return nil end
	local t = nativeRt()
	rtCache = {
		gettab = ptrU64(t.gettab), settab = ptrU64(t.settab),
		newtab = ptrU64(t.newtab), concat = ptrU64(t.concat),
		len = ptrU64(t.len), pow = ptrU64(t.pow),
		globals = ptrU64(t.globals), str = ptrU64(t.str),
		call = ptrU64(t.call), vararg = ptrU64(t.vararg),
		vpack = ptrU64(t.vpack), setlist = ptrU64(t.setlist),
		closure = ptrU64(t.closure), close = ptrU64(t.close),
		ptrbox = ptrU64(t.ptrbox), strbox = ptrU64(t.strbox),
	}
	return rtCache
end

local BINARY = { [Op.ADD] = "addsd", [Op.SUB] = "subsd", [Op.MUL] = "mulsd", [Op.DIV] = "divsd" }

-- The bitwise ops: integer ALU ops, and shifts whose count goes in cl.
-- Both kinds convert their operands double->int64 (cvttsd2si, exactly C's
-- (int64_t)x) and the result back (cvtsi2sd), matching the interpreter's
-- BITOP macro bit for bit.
local BITALU = { [Op.BAND] = "band", [Op.BOR] = "bor", [Op.BXOR] = "bxor" }
local BITSH = { [Op.SHL] = "shl", [Op.SHR] = "shr", [Op.SAR] = "sar" }

-- Ops that leave a plain number in R[a] on every path that reaches the next
-- op.  A non-number operand does not produce a wrong-but-quiet result: the
-- guard bails (or the op raises) and the interpreter takes over, so compiled
-- code only ever continues past these holding a double.  The comparisons and
-- NOT produce booleans and are absent on purpose.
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

-- The F_* result codes that box as a plain number (see the return handling in
-- emitInlineCall): a compiled foreign call with one of these leaves R[a] a
-- double, so the next op's guard on it is dead weight.
local NUMERIC_RET = { [F_DOUBLE] = true, [F_F32] = true, [F_INT] = true,
                      [F_I64] = true, [F_U64] = true }

-- Ops that can run a line of user Lua: every one of them can reach a
-- metamethod, and a metamethod can reach anything — including an assignment
-- to an upvalue a compiled call has already resolved and checked.  Anything
-- in this set keeps a region's invariants from being hoisted.
local OPAQUE = {}
for _, op in ipairs({ Op.GETTAB, Op.SETTAB, Op.GETFIELD, Op.SETFIELD,
                      Op.LEN, Op.CONCAT, Op.SETLIST, Op.VARARG,
                      Op.CLOSURE, Op.SETUPV, Op.CLOSE }) do
	OPAQUE[op] = true
end

local function slot(r) return -(SAVED + 8 * (r + 1)) end

--- Compiles a decoded proto to machine code. Returns the code as a string
--- and the constant Values as one 8-bytes-each blob.
---
--- With region = { lo = lo, hi = hi } only the for-loop FPREP at lo through
--- the FLOOP at hi is compiled, for the VM's hot-loop on-stack replacement
--- (jit._hotloop): the code expects the interpreter's register array in rdi
--- instead of the call arguments, loads the registers it touches on entry,
--- and returns the continuation pc (hi + 1) after writing the registers
--- back. A guard failure returns 0 without writing anything back, so the
--- interpreter re-runs the loop from the FPREP — exact, because the
--- supported ops have no observable side effects.
---@param proto lj.jit.Proto
---@param region? { lo: number, hi: number }
---@param closure? userdata  the live closure being compiled (upvalue-based
---   callee chains like libc.memcpy resolve through it; nil for image chunks)
---@return string code
---@return string consts
local function compileProto(proto, region, closure)
	local ops, strs, consts = proto.ops, proto.strs, proto.consts
	local nops = #ops
	local first, last = 1, nops
	if region then first, last = region.lo, region.hi end

	-- The VM's runtime helpers: GETTAB/SETTAB/NEWTAB/CONCAT and string
	-- constants compile to calls into the interpreter's own C functions.
	local rt = runtime()
	local usesRt = false

	-- Find inlinable foreign calls (lj VM only). inlineInfo[pc] describes
	-- the call; typeInfo[pc] marks a type() call (the bit-test special case);
	-- chainSkip[pc] marks the chain ops that drop out.  A call that doesn't
	-- resolve to a marshalable foreign function is not an error: it compiles
	-- to a generic runtime call (jitRtCall).
	local canFFI = rt and type(ffi) == "table" and type(ffi.addr) == "function"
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
						-- A module-local ffi function: resolve the callee through
						-- the live closure's upvalue at compile time.  The FFun
						-- stays reachable through the module table, so no anchor.
						local addr = closure and resolveUpvalueCallee(closure, t.upv, consts[t.keyIdx])
						if addr then
							plan = ffunPlanAt(addr)
							callee = objectValueAt(addr)
							if jit and jit._dbg then
								io.stderr:write("  resolved pc=", i, " fnaddr=", tostring(ffi.u64(addr)), " nargs=", plan and plan.nargs, "\n")
							end
						end
					elseif t.upvdirect then
						-- The callee is the upvalue itself (`local floor =
						-- math.floor; floor(x)`).  Its GETUPV stays live code
						-- (see below), so the callee register holds the real
						-- value and the emitted call can guard against it.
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
						-- type(x): a bit test over the operand's tag, no call.  The
						-- result strings are baked into the consts blob.
						if ops[i][3] == 2 and ops[i][4] <= 2 then
							for _, p in ipairs(t.skip) do chainSkip[p] = true end
							typeInfo[i] = true
						end
					elseif plan and plan.nargs == ops[i][3] - 1 and ops[i][4] <= 2 and plan.nargs <= 14 then
						-- The SysV register classes must both fit.
						local ni, ns = 0, 0
						for _, ty in ipairs(plan.args) do
							if ty == F_DOUBLE or ty == F_F32 then ns = ns + 1 else ni = ni + 1 end
						end
						if ni <= 6 and ns <= 8 then
							-- The CALL emits the inlined fast path, a guard on
							-- the callee, and a generic-call slow path.
							--
							-- Only a bare-upvalue callee keeps its GETUPV as
							-- live code, and only that shape can carry a guard.
							-- The other chains are skipped — that is the point of
							-- inlining them — so their callee register holds
							-- whatever the last interpreter execution of the
							-- chain left there.  In a region that value is stale
							-- by construction: the region is entered at the
							-- loop's back edge, after the CALL has already
							-- overwritten the callee slot with its own result.
							-- Those two forms therefore stay baked, exactly as
							-- they were; see docs/jit.md.
							-- The callee register holds the resolved FFun only
							-- when the chain that writes it is still emitted,
							-- and a MOVE hop means the callee is a local whose
							-- copy the fast path does not need — so a guard is
							-- possible only for a bare upvalue reached directly.
							local guard = t.upvdirect ~= nil and not t.hops
							if not guard then
								for _, p in ipairs(t.skip) do chainSkip[p] = true end
							end
							if fn then bakedFns[fn] = true end
							-- guardv: the FFun's boxed Value, compared against
							-- the live callee before inlining.  callee: the baked
							-- immediate for the slow path, used only where there
							-- is no guard to guarantee the register still holds
							-- it.  (Written as an if, not `guard and nil or x`:
							-- that idiom can never produce nil.)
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

	-- The type() result strings, when compiled type() calls exist: seven
	-- interned strings at 8*(#consts + k), loaded by the emitted bit test.
	local tyVal = next(typeInfo) and typeStrings() or nil
	-- String constants live in the consts blob after the Values and the type
	-- strings; strOff[i] is the byte offset of consts i's text.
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

	-- Validate every op, find the frame's register usage, and collect the
	-- jump targets: a jump at pc i lands on i + 1 + offset. Dynamic ops
	-- (multiret CALL, dynamic VARARG/RET, SETLIST) track the frame's stack
	-- top in a dedicated slot at runtime.
	local maxReg = 0
	local function touch(r) if r > maxReg then maxReg = r end end
	-- The prologue writes the parameters into slots 1..numParams.
	if not region then for p = 1, proto.numParams do touch(p) end end
	local targets = {}
	local needsTop = false          -- a runtime slot holds the frame top
	local needsCls = proto.numUpvals > 0   -- upvalue ops need the closure (r8)
	local hasClosure = false        -- CLOSURE ops: an open-upvalue list lives in the frame
	local needsScratch = false      -- an inlined call marshals integer-class arguments
	local readsGlobals = false      -- slot 0 (the globals table) is read
	for i = first, last do
		if chainSkip[i] then goto continue end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		-- The interpreter's R[0] is the globals table; the only way a chunk
		-- reads it is as a table operand.
		if (op == Op.GETTAB or op == Op.GETFIELD) and b == 0 then readsGlobals = true end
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
				-- A static call runs to completion through the runtime helper;
				-- exact bails make its side effects safe in a region.  A
				-- dynamic call tracks the frame top, which a region has no way
				-- to observe, so it stays whole-chunk only.
				if region and (b == 0 or c == 0) then
					error("jit: dynamic CALL inside a hot loop is not supported", 0)
				end
				usesRt = true
				touch(a)
				if b > 0 then
					for r = a + 1, a + b - 1 do touch(r) end
				else
					needsTop = true   -- arguments run up to the frame top
				end
				if c > 0 then
					for r = a, a + c - 2 do touch(r) end
				else
					needsTop = true   -- the results become the frame top
				end
			end
		elseif RT_OPS[op] then
			if not rt then error("jit: unsupported op " .. NAMES[op], 0) end
			-- A runtime call may write a table or run a metamethod.  Exact
			-- bails resume at the failing op, so regions may contain them.
			usesRt = true
			touch(a)
			if op ~= Op.NEWTAB then touch(b) end          -- LEN reads only b
			if op ~= Op.NEWTAB and op ~= Op.LEN then touch(c) end
		elseif op == Op.CLOSURE then
			if not rt then error("jit: unsupported op CLOSURE", 0) end
			-- The captured slots live in the generated frame; a region frame is
			-- re-created on every back-edge, so closures cannot capture it.
			if region then error("jit: CLOSURE inside a hot loop is not supported", 0) end
			-- The sub-proto's raw Value is only known when reflecting a live
			-- proto; an ljbc image has no live objects.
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
			-- A write through an upvalue escapes the frame; a region bail does
			-- not roll it back.
			if region then error("jit: SETUPV inside a hot loop is not supported", 0) end
			needsCls = true
			touch(b)
		elseif op == Op.CLOSE then
			if not rt then error("jit: unsupported op CLOSE", 0) end
			if region then error("jit: CLOSE inside a hot loop is not supported", 0) end
			-- Without a CLOSURE op in the same chunk the frame's open-upvalue
			-- list is always empty, so the CLOSE emits nothing.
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
			-- pow is a bare libm call (its address comes from jit.rt, like the
			-- runtime helpers), but it is pure: no side effects, no errors, so
			-- loop regions may contain it.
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
			-- Inside the region, or the loop exit (hi + 1): the region's
			-- "leave the loop" edge.
			if t < first or t > last + 1 then error("jit: jump target out of range", 0) end
		elseif t < 1 or t > nops then
			error("jit: jump target out of range", 0)
		end
	end
	-- Where a jump to bytecode pc t lands; in a region, the loop exit is the
	-- write-back-and-return stub.
	local function targetLabel(t)
		if region and t == last + 1 then return "rexit" end
		return "pc" .. t
	end

	-- Extra frame slots, below the register slots: the runtime frame top and
	-- nres (dynamic ops), the closure pointer (upvalue ops), the open-
	-- upvalue list head (CLOSURE ops), and the integer-argument marshalling
	-- scratch of inlined foreign calls. With dynamic ops the frame covers
	-- the full register file, because the runtime top can run past the
	-- statically touched registers.
	-- Whether anything in range is a for-loop op.  Its 0.0 compare constant
	-- costs a prologue store and a frame slot, so a chunk with no for loop --
	-- most of them -- does not pay for either.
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
	local openOff = hasClosure and extraSlot() or nil
	local scrOff = needsScratch and extraSlot() or nil
	-- 0.0, for the for-loop step-sign compares (see zero3).
	local zeroOff = usesFor and extraSlot() or nil
	if needsScratch then extra = extra + 5 end   -- 6 u64 at scrOff - 8*j

	local m = asm.new()
	local raw = (frameReg + 1) * 8 + extra * 8
	local frame = ceil((SAVED + raw + 8) / 16) * 16 - 8   -- ≡ 8 (mod 16)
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
	-- 0.0, off the stack.  The for ops compare the step against zero once per
	-- iteration, and materialising it each time (xor + cvtsi2sd) is two
	-- instructions more than a load from a slot filled once here.  Keeping the
	-- compare sequence itself unchanged: it is a three-way NaN/negative/positive
	-- test and not worth restating.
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
	if openOff then
		m:bxor(rax, rax)
		m:store(rbp, openOff, rax)    -- the open-upvalue list starts empty
	end
	if rt and not region and readsGlobals then
		-- R[0] is the globals table: fetch it from the VM, so GETTAB/SETTAB
		-- on globals work exactly like in the interpreter.  Only when the
		-- chunk actually reads slot 0 — a hot recursive function that never
		-- touches globals pays nothing for it.
		m:mov(rax, rt.globals)
		m:call(rax)
		m:store(rbp, slot(0), rax)
	end
	if not region then
		-- R[1..numParams] are the declared arguments, padded with nil when
		-- the call passed fewer. Values load unguarded: every use site that
		-- needs a number checks the tag itself.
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
		-- OSR entry: pull every register the region touches out of the
		-- interpreter's array into the private slots.
		for r = 0, maxReg do
			m:load(rax, r13, 8 * r)
			m:store(rbp, slot(r), rax)
		end
	end

	-- rax = the raw bits of the slot at rbp+off; bails when not a number.
	-- In a region, a bail reports the current op so the interpreter resumes
	-- exactly there: the region may have committed side effects, so it must
	-- never be re-run from the loop head.
	local bailSeq = 0

	-- Registers already proven numeric in the current straight-line run, so a
	-- second guard on the same register is dead weight.  `guardNum` emits seven
	-- instructions (load, tag copy, and, cmp, jne, resume-pc materialise, jump),
	-- which the disassembly shows repeated on every operand of every arithmetic
	-- op in a region -- including operands the loop prologue already proved
	-- numeric, once per iteration.
	--
	-- The property only holds until control can arrive from elsewhere, so it is
	-- cleared at every jump target.  That keeps it sound without any dataflow
	-- analysis, and it still removes the duplication inside a single run:
	-- `sum = sum + (i * 3) % 7` guards `sum`, `i` and the constants repeatedly,
	-- and only the first guard on each survives.
	local numericReg = {}
	local constNumOk = {}
	local forState = {}
	-- The 1-based op a bail resumes at.  A real local: this used to be an
	-- implicit global, which the compiled chunk's own environment could see.
	local curOp = 0

	local function bailAt()
		m:mov(rax, curOp)   -- the 1-based op to resume at
		m:jmp("bail")
	end
	-- Every jump to the bail label has to go through here.  A region bail
	-- *must* leave the op to resume at in rax, because the VM reads rax to
	-- decide where the interpreter continues; a whole-function bail ignores
	-- it and returns -1.  The EQ comparisons below used to jump straight to
	-- the label, which in a region left rax holding whatever the last call
	-- returned: the VM saw a non-positive continuation, assumed the region
	-- had finished the loop, and re-ran the iteration from the loop head —
	-- duplicating work it had already committed, or jumping to a garbage
	-- address when the stale value happened to look positive.
	local function bailTo()
		if region then bailAt() else m:jmp("bail") end
	end
	-- slot(r) is -(SAVED + 8*(r+1)); recover r when this is a register slot,
	-- or -1 when it is one of the frame's scratch slots.  Pure integer
	-- arithmetic: pulling in floor() here would read a global that user code
	-- can shadow.
	local function regOf(off)
		local d = -(off + SAVED)
		if d > 0 and d % 8 == 0 then return d / 8 - 1 end
		return -1
	end
	local function guardNum(off)
		local r = regOf(off)
		if r >= 0 and numericReg[r] then return end
		m:load(rax, rbp, off)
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

	-- reg = the boxed nil / boolean Value (QNAN|1, QNAN|2, QNAN|3).
	local function loadBoxed(reg, low) m:mov(reg, r15) m:add(reg, low) end

	-- An object Value is SIGN|QNAN|ptr48, so its top 16 bits are 0xFFFC
	-- (the C isObj test).  Sign-extending them with sar gives exactly -4
	-- for objects; numbers and the boxed nil/false/true (QNAN|1/2/3) never
	-- do.  Same test as the C isObj with no 64-bit immediate: the naive
	-- -(2^50) mask is wrong because as a Lua *double* it is 0xC340..., not
	-- the i64 -2^50 (0xFFFC...), and the tag itself is a NaN that the
	-- movabs number path cannot emit exactly.
	local function objTest(v, scratch)
		m:mov(scratch, v)
		m:sar(scratch, 48)
		m:cmp(scratch, -4)
	end

	-- Like guardNum, but jumps to a given label instead of bailing (the slow
	-- path of an inlined foreign call), and never records a proof of its own:
	-- only the caller's slow path knows the value survived the conversion.
	local function guardNumTo(off, label)
		local r = regOf(off)
		if r >= 0 and numericReg[r] then return end
		m:load(rax, rbp, off)
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		m:je(label)
	end

	-- Closes every upvalue the frame's CLOSURE ops opened (none when the
	-- chunk has none). Runs before every exit from the generated code, like
	-- the interpreter's frame teardown.
	local function closeAll()
		if not hasClosure then return end
		m:mov(rdi, rbp)
		m:add(rdi, openOff)
		m:bxor(rsi, rsi)
		m:mov(rax, rt.close)
		m:call(rax)
	end

	-- Emits a generic CALL through the runtime helper:
	-- jitRtCall(fn, &slot(a+1), nargs, &slot(a), want, maxout). A dynamic
	-- argument count reads the frame top; a multiret call stores the new top.
	local function emitCall(i, a, b, c, imm)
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
	end

	-- type(x) → the boxed interned string, exactly natType's mapping
	-- (vm/natives.c): number / boolean / string / table / cdata / function /
	-- nil.  A pure bit test over the operand's tag; the result strings ride
	-- in the consts blob at 8*(#consts + k) (k as in typeStrings).
	local function emitType(i, a, c)
		m:load(rax, rbp, slot(a + 1))
		-- a number?  (v & QNAN) != QNAN
		m:mov(r11, rax)
		m:band(r11, r15)
		m:cmp(r11, r15)
		m:jne("tynum" .. i)
		-- nil?  v == QNAN|1
		loadBoxed(r11, 1)
		m:cmp(rax, r11)
		m:je("tynil" .. i)
		-- an object?  the top 16 bits sign-extended are -4
		m:mov(r11, rax)
		m:sar(r11, 48)
		m:cmp(r11, -4)
		m:jne("tybool" .. i)   -- the remaining non-objects are FALSE/TRUE
		-- the object kind: 0 string, 1 table, 2..5 function, 6..7 cdata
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
		-- A dynamic call (c == 0) reports the frame top; a type() call
		-- always produces exactly one result.
		if c == 0 then
			m:mov(rax, a + 1)
			m:store(rbp, topOff, rax)
		end
	end

	-- The SysV integer-argument registers, in order.
	local INTREG = { rdi, rsi, rdx, rcx, asm.r8, asm.r9 }
	-- The marshalling temp: never an argument register (those are xmm0-7).
	local xmmT = { n = 8 }
	local PAYL = 2 ^ 48 - 1   -- the object-pointer mask

	-- Emits an inlined foreign call: the arguments marshal straight into the
	-- SysV registers with type checks, the call is a bare call to the
	-- function's address, and the result is boxed per the signature. Any
	-- value outside the inline-supported kinds jumps to a slow path that
	-- re-does the call through the generic runtime helper — exact, because
	-- the helper applies the full conversions (and produces the proper
	-- errors) itself.
	local function emitInlineCall(i, a, b, c)
		local info = inlineInfo[i]
		local plan = info.plan
		local slow, done = "fsl" .. i, "fdn" .. i
		if info.guardv and not info.prologue then
			-- The callee is a foreign function the compiler resolved; the call
			-- below jumps straight to its address.  Guard that the register
			-- still holds that same FFun, so a rebinding — `M.f = other`, or
			-- an upvalue reassigned between two runs of this loop — takes the
			-- generic path instead of calling a stale address.  Nothing here
			-- is speculative: on a mismatch the slow path calls whatever the
			-- register holds, with the runtime's own argument conversions.
			-- (info.prologue: a sealed region already did this once, in its
			-- own prologue, and nothing in the body can have changed it.)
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
				-- (int64_t)x is cvttsd2si, exactly toInt of a plain number.
				guardNumTo(roff, slow)
				m:loadsd(xmmT, rbp, roff)
				m:cvttsd2si(rax, xmmT)
				m:store(rbp, scrOff - 8 * ii, rax)
				ii = ii + 1
			elseif ty == F_BOOL then
				-- 0 for nil/false, 1 for anything else: the same unsigned
				-- trick as the falsy() check.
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
				-- valueToPtr: nil -> NULL (pointers only), a number converts
				-- like (void*)(int64_t)x (pointers only), a string passes its
				-- data, a ptr cdata unboxes, any other cdata passes the
				-- address of its payload. Anything else takes the slow path.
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
				-- An object Value is SIGN|QNAN|ptr48: sign-extending the top
				-- 16 bits gives -4 exactly for objects.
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
			-- The interpreter pads the wanted result with nil.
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
				-- (double)(uint64_t)x: halve-and-double for the sign-bit case.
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
			-- NULL boxes as nil, anything else as a ptr cdata / a string.
			-- A statement call (c == 1: no results wanted) drops the result
			-- without boxing it, exactly like the interpreter's want = 0
			-- (callForeign skips the return): the ptrbox/strbox call would
			-- allocate a fresh cdata per call for a value nobody reads.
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
		-- The slow path: the callee is known (the plan resolved it), so its
		-- Value is baked as an immediate; jitRtCall applies the full
		-- argument conversions.
		m:label(slow)
		emitCall(i, a, b, c, info.callee)
		m:label(done)
	end

	-- Flags for "R[r] is falsy": nil and false are QNAN|1 and QNAN|2, so
	-- bits - (QNAN|1) <= 1 (unsigned) exactly for the falsy values.
	local function falsy(r)
		m:load(rax, rbp, slot(r))
		loadBoxed(r10, 1)
		m:sub(rax, r10)
		m:cmp(rax, 1)
	end

	-- 0.0 in xmm3, for the step-sign compares of the for ops.  The value itself
	-- is a constant written to zeroOff in the prologue; this is the load.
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
	-- Loads a GETFIELD/SETFIELD key constant (index k, 1-based) into dst,
	-- exactly like LOADK: direct for number/boolean/nil and live-chunk
	-- strings, runtime interning for image-compiled string constants, nil
	-- for an out-of-range index (the interpreter's convention). rdi is
	-- preserved: the caller holds the table operand there.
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

	-- True when constant k is a plain number Value.  The NaN-box tags put
	-- every non-number at 0x7FFC / 0xFFFC in the top 16 bits, so the test is
	-- on the two high bytes of the raw 8 the image carries (a string constant
	-- has no bytes here at all — its text lives after the Values).
	local function constIsNum(k)
		local raw = k >= 1 and k <= #consts and consts[k]
		if not raw then return false end
		local b7, b8 = raw:byte(7), raw:byte(8)
		return not (b7 == 0xFC and (b8 == 0x7F or b8 == 0xFF))
	end

	-- The registers an op writes (nil when a dynamic op may write any).
	-- Used to prove the numeric-for state survives the region body, so the
	-- FLOOP's per-iteration number guards can be dropped.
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

	-- Inline byte-pointer fast path for GETTAB (the pattern engine's
	-- zero-copy scan): t is a byte-pointer cdata (ffi.cast(ffi.ptr(ffi.u8), s))
	-- and k is a non-negative integer: the byte at p[k], boxed as a number
	-- and stored to dstSlot.  Mirrors the interpreter's getByteCdata.  Falls
	-- through to `slow` otherwise; success jumps to `done`.
	-- O_CD = 7, CT_PTR = 10, CT_U8 = 3 (vm/value.h); the object test is the
	-- sar-48 / -4 trick and the pointer mask is 2^48-1.
	local function emitFastGetByte(slow, done, keySlot, dstSlot)
		objTest(rdi, r11)
		m:jne(slow)
		m:mov(r11, 2 ^ 48 - 1)
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 7)
		m:jne(slow)
		-- cdata->ct (offset 16): a refined pointer to a byte type.
		m:load(r11, r10, 16)
		m:loadb(r11, r11, 16)
		m:cmp(r11, 10)
		m:jne(slow)
		m:load(r11, r10, 16)
		m:load(r11, r11, 40)
		m:loadb(r11, r11, 16)
		m:cmp(r11, 3)   -- CT_U8
		m:jne(slow)
		-- The key: a number, an exact integer >= 0.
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
		-- p[k], where the pointer payload lives at cdata+32.
		m:load(r11, r10, 32)
		m:add(r11, rax)
		m:loadb(rax, r11, 0)
		m:cvtsi2sd(xmm0, rax)
		m:storesd(rbp, dstSlot, xmm0)
		m:jmp(done)
	end

	-- Inline array fast path for GETTAB: rax = t->arr[ai-1] when t is a
	-- plain table (no metatable involved for a hit) and k is a dense
	-- integer key within alen holding a non-nil value.  Otherwise falls
	-- through to `slow` (the runtime helper); success leaves the value in
	-- rax and jumps to `done`.  Mirrors tabGet's array fast path exactly.
	-- rdi/rsi keep the boxed operands for the slow path; r10 is the
	-- extracted table pointer.
	local function emitFastGetTab(slow, done, keySlot)
		-- Table layout (vm/value.h): kind@0, n@16, alen@24, acap@28, arr@32,
		-- meta@112; O_TAB = 1.  The pointer mask is 2^48-1.
		objTest(rdi, r11)
		m:jne(slow)
		m:mov(r11, 2 ^ 48 - 1)   -- the object-pointer mask
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 1)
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
		m:load(r11, r10, 24)   -- alen (zero-extend the low 32 bits)
		m:shl(r11, 32)
		m:shr(r11, 32)
		m:cmp(rax, r11)
		m:ja(slow)
		m:load(r11, r10, 32)   -- t->arr
		m:dec(rax)
		m:shl(rax, 3)
		m:add(r11, rax)
		m:load(rax, r11, 0)
		loadBoxed(r11, 1)
		m:cmp(rax, r11)
		m:je(slow)
		m:jmp(done)
	end

	-- Inline array fast path for SETTAB: arr[ai-1] = v for an occupied
	-- slot, or a plain append at alen+1 when the table has no hash entries
	-- and room to grow.  Falls through to `slow` (the runtime helper)
	-- otherwise; success jumps to `done`.  Mirrors settabFast's array
	-- writes exactly (a metatable routes stores through __newindex, so it
	-- always takes the slow path).
	local function emitFastSetTab(slow, done, keySlot)
		objTest(rdi, r11)
		m:jne(slow)
		m:mov(r11, 2 ^ 48 - 1)   -- the object-pointer mask
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 1)
		m:jne(slow)
		-- Table layout (vm/value.h): kind@0, gcMark@1, flags@2, n@16, alen@24,
		-- acap@28, arr@32, meta@112.  Sealed/frozen tables take the slow path:
		-- the runtime helper routes through tabSet, which enforces the flags
		-- (existing keys stay writable on a sealed table).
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
		m:load(r11, r10, 24)   -- alen
		m:shl(r11, 32)
		m:shr(r11, 32)
		m:cmp(rax, r11)
		m:jbe(done .. "w")    -- occupied slot: raw write
		m:inc(r11)             -- alen + 1
		m:cmp(rax, r11)
		m:jne(slow)            -- sparse key
		-- Append: no hash entries (a sparse write could have parked this
		-- key there), a non-nil value, and room in the array.
		m:load(r11, r10, 16)   -- t->n
		m:shl(r11, 32)
		m:shr(r11, 32)
		m:test(r11, r11)
		m:jne(slow)
		loadBoxed(r11, 1)
		m:cmp(rdx, r11)
		m:je(slow)
		m:load(r11, r10, 28)   -- t->acap
		m:shl(r11, 32)
		m:shr(r11, 32)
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

	-- Every constant operand the region's ARITHK ops read, validated once here.
	-- The loop head is a jump target and the back edge re-enters it, so a check
	-- left at the use site runs on every iteration; the consts blob is
	-- immutable, so its answer cannot change and one check at the entry -- which
	-- runs once per region invocation -- is enough.  A constant that is not a
	-- number bails here, before any iteration.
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

	-- The region's numeric-for state (counter, limit, step).  FPREP validates
	-- and coerces all three on entry to every iteration, the body must not write
	-- them for this proof to hold, and FLOOP only adds the step to the counter
	-- -- a numeric operation on numerics -- so they are numeric at the loop head
	-- on every arrival.  Marking them there removes two guards per iteration
	-- from the counter's uses in the body.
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

	-- The region's loop-invariant number proofs.
	--
	-- A register whose every write in the body is a numeric-producing op is a
	-- number everywhere in the body as soon as it is one on entry.  So the
	-- proof can be established once, in the prologue, and then survive the
	-- back edge — which matters because the loop head *is* a jump target and
	-- a jump target clears the proof set.  Without this, every iteration
	-- re-derives a fact one check per region run already settled: the
	-- accumulator in `for i = 1, n do acc = acc + f(i * 1.5) end` holds the
	-- loop's own previous result, and paid seven instructions to be told so
	-- again before every add.
	--
	-- A bailout here resumes at the region's first op, the FPREP, which
	-- coerces the loop state in place and falls through (vm/interp.c): it
	-- re-checks the current counter rather than restarting the loop, which is
	-- exactly right — the region has not run yet.
	local hoisted = {}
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
		-- Only registers an arithmetic op — or an inlined call's argument —
		-- would guard are worth a prologue check.  R[0] is the globals table
		-- and never an arithmetic operand; leaving it out keeps the check set
		-- to registers the body actually reads as numbers.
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
		if #rs > 0 then
			table.sort(rs)
			curOp = first   -- a failing check resumes at the FPREP
			for _, r in ipairs(rs) do guardNum(slot(r)) end
		end

		-- The foreign callee, when the whole body is sealed.
		--
		-- An inlined call re-reads its upvalue and re-checks it against the
		-- resolved FFun on every execution, because that upvalue can be
		-- reassigned between one iteration and the next.  When nothing in
		-- the body can run a line of Lua, nothing can reassign it either,
		-- and both the load and the check belong in the prologue — leaving
		-- the call itself as an argument move and a call.  The seal is what
		-- makes that sound, so it is exact rather than hopeful:
		--
		--   * no SETUPV (this closure's own writes) and no CLOSURE (which
		--     would create a second way to reach the same upvalue);
		--   * no op that can reach a metamethod (GETTAB/SETTAB/GETFIELD/
		--     SETFIELD/LEN/CONCAT/SETLIST) and no generic CALL;
		--   * no inlined call taking a pointer or a string: a C function
		--     can only call back into Lua through a function pointer, and
		--     one can only arrive as an argument.
		--
		-- And one call site only: the prologue loads one register, so several
		-- sites would each need their own prologue slot.  They keep the
		-- per-execution form, which is already correct.
		local sealed = region ~= nil
		local calleeSite
		if sealed then
			for i = first, last do
				local ins = ops[i]
				if not chainSkip[i] and OPAQUE[ins[1]] then sealed = false break end
				local inf = inlineInfo[i]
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
			-- Nothing between here and the call may write the callee register,
			-- or the prologue's check would be guarding a value the call site
			-- no longer reads.  The two ops that do write it are the GETUPV
			-- (skipped below) and the call's own result store.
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
			-- The same callee check the call site would have made, once.
			-- Note this is not a number guard: the callee is an FFun object.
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
			-- Control can arrive here from elsewhere, so the proofs derived
			-- along the straight-line run just ended do not hold.  The two
			-- that do — the loop-invariant ones from the prologue, and the
			-- numeric-for state FPREP validated — are re-established.
			for k in pairs(numericReg) do numericReg[k] = nil end
			for k in pairs(forState) do numericReg[k] = true end
			for k in pairs(hoisted) do numericReg[k] = true end
		end
		if chainSkip[i] then goto next end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		-- Dispatch by opcode group: a few branches instead of one per opcode,
		-- so the hot ops (moves, constants, arithmetic, tables) are reached
		-- after at most two range checks.
		if op <= Op.SAR then
			-- MOVE..SAR: moves, constants, table ops, arithmetic, bitwise.
			if op == Op.MOVE then
				m:load(rax, rbp, slot(b))
				m:store(rbp, slot(a), rax)
			elseif op == Op.LOADK then
				if b >= 1 and b <= #consts and consts[b] then
					m:load(rax, r12, 8 * (b - 1))
				elseif b >= 1 and b <= #consts and strs[b] then
					-- A string constant: intern the text stored after the Values.
					-- Interned strings are immortal, so the result needs no guard.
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
				m:loadsd(xmm1, rbp, slot(c))
				m[BINARY[op]](m, xmm0, xmm1)
				m:storesd(rbp, slot(a), xmm0)
			elseif op == Op.GETTAB then
				m:load(rdi, rbp, slot(b))
				m:load(rsi, rbp, slot(c))
				emitFastGetTab("gts" .. i, "gtd" .. i, slot(c))
				m:label("gts" .. i)
				-- A byte-pointer cdata index (the pattern engine's zero-copy
				-- scan) inlines to a raw byte load; the byte path stores its
				-- own result, so it skips the shared rax store below.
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
				emitFastSetTab("sts" .. i, "std" .. i, slot(b))
				m:label("sts" .. i)
				m:mov(rax, rt.settab)
				m:call(rax)
				m:label("std" .. i)
			elseif op == Op.GETFIELD then
				-- The key is a constant: load it like LOADK does (directly for
				-- live chunks, interning the text for image-compiled ones). The
				-- intern call clobbers rdi, so it runs before the table loads.
				loadKeyConst(rsi, c)
				m:load(rdi, rbp, slot(b))
				m:mov(rax, rt.gettab)
				m:call(rax)
				m:store(rbp, slot(a), rax)
			elseif op == Op.SETFIELD then
				loadKeyConst(rsi, c)
				m:load(rdi, rbp, slot(a))
				m:load(rdx, rbp, slot(b))
				m:mov(rax, rt.settab)
				m:call(rax)
			elseif op == Op.NEWTAB then
				m:mov(rax, rt.newtab)
				m:call(rax)
				m:store(rbp, slot(a), rax)
			elseif op == Op.LEN then
				-- A string's length is a u32 field load (Str.len at offset
				-- 16); anything else — tables, __len metamethods, non-length
				-- values — takes the full jitRtLen path.  The object test is
				-- the sar-48 / -4 trick (never the QNAN-mask test: every
				-- object value matches (v & QNAN) == QNAN because QNAN's low
				-- 48 bits are zero).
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
				-- floor(x/y), and x - floor(x/y)*y: exactly the interpreter's
				-- formulas, so the results are bit-identical.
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
				-- A bare call to libm's pow (rt.pow), the same function the
				-- interpreter's ARITH macro calls: bit-identical results. The
				-- operand/result registers are the SysV f64 ones, as for the
				-- inlined foreign calls.
				guardNum(slot(b))
				guardNum(slot(c))
				m:loadsd(xmm0, rbp, slot(b))
				m:loadsd(xmm1, rbp, slot(c))
				m:mov(rax, rt.pow)
				m:call(rax)
				m:storesd(rbp, slot(a), xmm0)
			elseif BITALU[op] or BITSH[op] then
				-- The interpreter's BITOP: toInt() both operands ((int64_t)x is
				-- cvttsd2si), operate, box (double)res (cvtsi2sd). A non-number
				-- operand bails to the interpreter, whose coercion, cdata and
				-- metamethod paths then apply.
				guardNum(slot(b))
				guardNum(slot(c))
				m:loadsd(xmm0, rbp, slot(b))
				m:cvttsd2si(rax, xmm0)
				m:loadsd(xmm1, rbp, slot(c))
				m:cvttsd2si(r10, xmm1)
				if BITALU[op] then
					m[BITALU[op]](m, rax, r10)
				else
					-- The count must be in cl; the hardware masks it to 6 bits,
					-- exactly the interpreter's y & 63.
					m:mov(rcx, r10)
					m[BITSH[op]](m, rax, "cl")
				end
				m:cvtsi2sd(xmm0, rax)
				m:storesd(rbp, slot(a), xmm0)
			end
		elseif op <= Op.RET then
			-- CONCAT..RET: comparisons, jumps, calls, return.
			if op == Op.JMP then
				m:jmp(targetLabel(i + 1 + b))
			elseif op == Op.JF then
				falsy(a)
				m:jbe(targetLabel(i + 1 + b))
			elseif op == Op.LT or op == Op.LE then
				guardNum(slot(b))
				guardNum(slot(c))
				m:loadsd(xmm0, rbp, slot(b))
				m:loadsd(xmm1, rbp, slot(c))
				m:ucomisd(xmm0, xmm1)
				m:jp("ltf" .. i)   -- NaN: the compare is false
				if op == Op.LT then m:jb("ltt" .. i) else m:jbe("ltt" .. i) end
				m:label("ltf" .. i)
				loadBoxed(rax, 2)
				m:jmp("ltd" .. i)
				m:label("ltt" .. i)
				loadBoxed(rax, 3)
				m:label("ltd" .. i)
				m:store(rbp, slot(a), rax)
			elseif op == Op.EQ then
				-- Bit equality, exactly the interpreter's first check (interned
				-- strings are bit-equal iff equal).  Raw-unequal values are FALSE
				-- unless the interpreter must decide: a cdata operand compares by
				-- value, and two tables may have an __eq metamethod.  Everything
				-- else — numbers, strings, and mixed kinds — is FALSE without a
				-- bail, so type(x) == "cdata" chains compile and run in machine
				-- code.  O_CD = 7, O_TAB = 1 (vm/value.h).
				m:load(rax, rbp, slot(b))
				m:load(r10, rbp, slot(c))
				m:cmp(rax, r10)
				m:je("eq" .. i)
				-- Is the operand a real object?  The boxed nil/false/true
				-- (QNAN|1/2/3) and numbers never pass the sar-48 / -4 test.
				objTest(rax, r11)
				m:je("eqb" .. i)          -- b is an object
				-- b is a number or boxed value: check c.
				objTest(r10, r11)
				m:je("eqc" .. i)          -- c is an object
				m:jmp("eqf" .. i)         -- both non-objects: unequal
				m:label("eqb" .. i)
				m:mov(r11, 2 ^ 48 - 1)
				m:band(r11, rax)
				m:loadb(r11, r11, 0)
				m:cmp(r11, 7)
				bailTo()                  -- cdata: compare by value in the interpreter
				m:cmp(r11, 1)
				m:jne("eqf" .. i)         -- strings and other objects: unequal
				-- b is a table: the interpreter decides when c is a table too.
				objTest(r10, r11)
				m:jne("eqf" .. i)         -- c is not an object: unequal
				m:label("eqc" .. i)
				m:mov(r11, 2 ^ 48 - 1)
				m:band(r11, r10)
				m:loadb(r11, r11, 0)
				m:cmp(r11, 7)
				bailTo()                  -- cdata: compare by value in the interpreter
				m:cmp(r11, 1)
				m:jne("eqf" .. i)         -- strings and other objects: unequal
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
					-- A dynamic return: n = top - a, truncated to nres like the
					-- interpreter (nres < 0 keeps everything).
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
			-- CLOSURE..FLOOP: closures, upvalues, varargs, and the for-loop ops.
			-- The constant-operand arithmetic ops (ADDK/SUBK/MULK) sit above
			-- FLOOP; they are the fast path of the arithmetic group, so handle
			-- them here with the other tail ops.
			if op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK then
				local bin
				if op == Op.ADDK then bin = "addsd"
				elseif op == Op.SUBK then bin = "subsd"
				elseif op == Op.MULK then bin = "mulsd"
				end
				guardNum(slot(b))
				-- The constant operand: its boxed Value sits in the consts blob,
				-- which is immutable for the life of the compiled code, so this
				-- check cannot change its answer between iterations.  It is
				-- hoisted to the region entry (see below) and skipped here; a
				-- constant that is not a number bails before the loop runs.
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
				m:loadsd(xmm1, r12, 8 * (c - 1))
				m:loadsd(xmm0, rbp, slot(b))
				if op == Op.MODK then
					-- x - floor(x/y)*y, exactly the interpreter's formula.
					m:divsd(xmm0, xmm1)
					m:roundsd(xmm0, xmm0, 1)   -- toward -inf
					m:mulsd(xmm0, xmm1)
					m:loadsd(xmm2, rbp, slot(b))
					m:subsd(xmm2, xmm0)
					m:storesd(rbp, slot(a), xmm2)
				else
					m[bin](m, xmm0, xmm1)
					m:storesd(rbp, slot(a), xmm0)
				end
			elseif op == Op.FLOOP or op == Op.FFLOOP then
				-- The FPREP (the region's first op) validated and coerced the
				-- loop state, and when the body never writes it, the counter,
				-- limit and step stay numbers for the whole loop — the guards
				-- are pure per-iteration overhead.  FFLOOP is the compiler's
				-- guarantee of exactly that, so it never needs the guards.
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
				m:loadsd(xmm0, rbp, slot(a))
				m:loadsd(xmm2, rbp, slot(a + 1))
				m:loadsd(xmm1, rbp, slot(a + 2))
				m:addsd(xmm0, xmm1)
				m:storesd(rbp, slot(a), xmm0)
				zero3()
				m:ucomisd(xmm1, xmm3)
				m:jp("flp" .. i)
				m:jb("fln" .. i)
				m:label("flp" .. i)
				m:ucomisd(xmm0, xmm2)
				m:jp("fld" .. i)            -- NaN: stop looping
				m:jbe(targetLabel(i + 1 + b))  -- it <= fin: loop
				m:jmp("fld" .. i)
				m:label("fln" .. i)
				m:ucomisd(xmm0, xmm2)
				m:jae(targetLabel(i + 1 + b))  -- it >= fin: loop
				m:label("fld" .. i)
				if region and i == last then m:jmp("rexit") end
			elseif op == Op.FPREP then
				-- Skip the body when the range is empty; the C ternary treats a
				-- NaN step as positive (jp before jb matches it).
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
			elseif op == Op.CLOSURE then
				-- jitRtClosure(proto, parent, &slot(0), &open): the sub-proto's
				-- Value sits in the consts blob; the captured registers are
				-- addressed off slot 0.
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
				-- R[a] = *cl->upvals[b - 1]->slot (offsets: vm/value.h).
				m:load(rax, rbp, clsOff)
				m:load(rax, rax, 24)            -- cl->upvals
				m:load(rax, rax, 8 * (b - 1))   -- the Upval
				m:load(rax, rax, 16)            -- u->slot
				m:load(rax, rax, 0)
				m:store(rbp, slot(a), rax)
			elseif op == Op.SETUPV then
				-- *cl->upvals[a - 1]->slot = R[b].
				m:load(r10, rbp, clsOff)
				m:load(r10, r10, 24)
				m:load(r10, r10, 8 * (a - 1))
				m:load(r10, r10, 16)
				m:load(rax, rbp, slot(b))
				m:store(r10, 0, rax)
			elseif op == Op.CLOSE then
				-- Close the open upvalues at or above slot a (only reachable when
				-- a CLOSURE op exists; otherwise the list is always empty).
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
					-- Pack the varargs into a table (`function f(...xs)`).
					m:mov(rdi, r13)
					if proto.numParams > 0 then m:add(rdi, 8 * proto.numParams) end
					m:mov(rsi, r14)
					if proto.numParams > 0 then m:sub(rsi, proto.numParams) end
					m:mov(rax, rt.vpack)
					m:call(rax)
					m:store(rbp, slot(a), rax)
				elseif b == 0 then
					-- All of the varargs; the count becomes the frame top.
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
					-- The varargs are the arguments past the declared parameters.
					-- Fewer than wanted: bail; the interpreter pads with nil and
					-- raises the proper error. Values load unguarded: every use site
					-- that needs a number checks the tag itself.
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
				-- jitRtSetlist(t, idx, &slot(b), top - b).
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
		-- The op has run: it invalidated the proof for every register it
		-- wrote, and some ops establish a new one.  Doing this at the end
		-- (rather than at the top) is what makes the set sound — the guard
		-- for `a` inside `ADD a a b` must still see the proof for `a`, and
		-- the proof only dies once the store to `a` has happened.
		do
			local wasNum = op == Op.MOVE and numericReg[b] or false
			local w = opWrites(ins)
			if w then
				for r in pairs(w) do numericReg[r] = nil end
			else
				-- A dynamic CALL/VARARG may write any register.
				for r in pairs(numericReg) do numericReg[r] = nil end
			end
			-- Reaching the next op means the arithmetic succeeded, so these
			-- ops leave a plain number in R[a] whatever the operands were
			-- (a non-number operand bails to the interpreter, which raises
			-- the error).  Without this every use of a computed value pays
			-- the full seven-instruction guard again.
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
		-- The loop finished: write the registers back and continue in the
		-- interpreter right after the FLOOP.
		m:label("rexit")
		for r = 0, maxReg do
			m:load(rax, rbp, slot(r))
			m:store(r13, 8 * r, rax)
		end
		m:mov(rax, last + 1)
		epilogue()
		-- A guard failed: write the registers back and return the op to
		-- resume at (1-based, in rax).  The interpreter continues exactly
		-- there, so side effects the region already committed are never
		-- re-run; the failing op itself has none (guards sit on pure ops).
		m:label("bail")
		for r = 0, maxReg do
			m:load(r10, rbp, slot(r))
			m:store(r13, 8 * r, r10)
		end
		epilogue()
	else
		-- The bailout: -1 sends the call to the interpreted closure. Open
		-- upvalues close first: the frame is about to go away, and the
		-- interpreted re-run creates its own closures.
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
	-- The string constants' text after the Values, in strOff order.
	for i = 1, #consts do
		if not consts[i] and strs[i] then blob[#blob + 1] = strs[i] end
	end
	return m:bytes(), table.concat(blob)
end

local M = {}
M.compileProto = compileProto

--- init.lua pushes the VM's jit.rt function here so the runtime-helper
--- addresses resolve; on the host toolchain it stays nil and runtime()
--- returns nil.
function M.setNativeRt(rt)
	nativeRt = rt
end

return M

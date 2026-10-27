-- jit.emit.calls — CALL emission: the direct runtime call, type() fusion,
-- typed-EQ fusion, inline FFun calls, and the sealed-callee latch.
-- Extracted verbatim from codegen.lua (UNITS.md U18).

local asm = require("lj.asm")
local support = require("lj.jit.analysis.support")
local slot = support.slot
local reflect = require("lj.jit.reflect")
local luainline = require("lj.jit.emit.luainline")
local F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR =
	reflect.F_VOID, reflect.F_BOOL, reflect.F_INT, reflect.F_I64, reflect.F_U64,
	reflect.F_F32, reflect.F_DOUBLE, reflect.F_STR, reflect.F_PTR

local noSelfCall = os.getenv("LJ_NOSELFCALL") ~= nil
local noMetaFast = os.getenv("LJ_NOMETAFAST") ~= nil

local rax, rcx, rdx, rsi, rdi, rbp, rbx, r9, r10, r11, r12, r15 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rbp, asm.rbx, asm.r9, asm.r10, asm.r11, asm.r12, asm.r15
local xmm0 = asm.rax
local XMM = { [0] = asm.rax, asm.rcx, asm.rdx, asm.rbx, asm.rsp, asm.rbp, asm.rsi, asm.rdi }

local M = {}

-- The canonical quiet NaN every double from outside the Value domain is
-- reduced to (vm/value.h NUM_CANON_NAN).  A NaN payload can collide with the
-- object tag, so it must never be stored as-is.
local CANON_NAN = 0x7FF8000000000000

---@param e table
function M.install(e)
	local m, plan = e.m, e.plan
	local region, rt = plan.region, plan.rt
	local consts = plan.consts
	local clsOff, callArgsBase = plan.clsOff, plan.callArgsBase
	local frameReg, topOff, scrOff = plan.frameReg, plan.topOff, plan.scrOff
	local nresOff = plan.nresOff
	local closeAll, epilogue = e.closeAll, e.epilogue
	local guardNumTo, loadBoxed = e.guardNumTo, e.loadBoxed
	local objTest = e.objTest
	-- Shared by type() fusion, typed-EQ fusion and the inline-FFun call: the
	-- integer argument registers, the scratch xmm spill, and the payload mask.
	local INTREG = { rdi, rsi, rdx, rcx, asm.r8, asm.r9 }
	local xmmT = { n = 8 }
	local PAYL = support.PAYL

	-- The kind byte at [Value & PAYL] for the object-tagged Value in `src`.
	local function objectKind(src)
		m:mov(r11, PAYL)
		m:band(r11, src)
		m:loadb(r11, r11, 0)
	end

	-- `src` must be an object: the NaN-box tag must not be -4.
	local function objectTag(src, dst, target)
		m:mov(dst, src)
		m:sar(dst, 48)
		m:cmp(dst, -4)
		m:jne(target)
	end
	local inlineInfo, chainSkip = plan.inlineInfo, plan.chainSkip
	local ops, first = plan.ops, plan.first
	local devirtInfo = plan.devirtInfo or {}
	local metaFastInfo = plan.metaFast or {}

	local function emitCall(i, a, b, c, imm, noFast)
		-- J3d: the methods inline chain owns its two CALL sites.
		local li = plan.luaInline
		if li and imm == nil and not noFast and li.sites[i] then
			e.emitLuaInline(i, a, b, c)
			return
		end
		-- J4b: the setmetatable intrinsic.  Analysis proved the callee was
		-- fetched from the globals by the name `setmetatable` and that the
		-- resolved native behaves like nativeSetmetatable; the guard is the
		-- callee Value the CALL is actually handed, so a rebound global takes
		-- the generic path.  Everything the native rejects -- a non-table, a
		-- frozen table, a metatable that is neither table nor nil -- also
		-- takes the generic path, which owns the error messages.
		local mf = (not noMetaFast) and not noFast and imm == nil and metaFastInfo[i]
		if mf then
			local slow, done, det = "mfs" .. i, "mfd" .. i, "mfn" .. i
			m:load(rax, rbp, slot(a))       -- the callee, a boxed Value
			m:mov(r11, mf.callee)           -- movabs: the native, exact
			m:cmp(rax, r11)
			m:jne(slow)
			m:load(rax, rbp, slot(a + 1))   -- t
			objTest(rax, r10)
			m:jne(slow)
			m:mov(r11, PAYL)
			m:mov(r10, rax)
			m:band(r10, r11)                -- the Table pointer
			m:loadb(r11, r10, 0)
			m:cmp(r11, 1)                   -- O_TAB
			m:jne(slow)
			m:loadb(r11, r10, 2)            -- flags
			m:test(r11, 2)                  -- TB_FROZEN
			m:jne(slow)
			m:load(rdx, rbp, slot(a + 2))   -- the metatable
			loadBoxed(r11, 1)
			m:cmp(rdx, r11)
			m:je(det)
			objTest(rdx, r11)
			m:jne(slow)                     -- a non-object: not a metatable
			m:mov(r11, PAYL)
			m:band(rdx, r11)
			m:loadb(r11, rdx, 0)
			m:cmp(r11, 1)                   -- a table metatable is the only one
			m:jne(slow)
			m:store(r10, 112, rdx)          -- t->meta = the metatable's Table
			m:jmp(done)
			m:label(det)
			m:bxor(rdx, rdx)
			m:store(r10, 112, rdx)          -- setmetatable(t, nil) detaches
			m:label(done)
			m:load(rax, rbp, slot(a + 1))   -- setmetatable returns its table
			m:store(rbp, slot(a), rax)
			if c == 0 then
				m:mov(rax, a + 1)
				m:store(rbp, topOff, rax)
			end
			m:jmp("mfx" .. i)
			m:label(slow)
			emitCall(i, a, b, c, imm, true)
			m:label("mfx" .. i)
			return
		end
		-- J6/J3b: a call whose callee was resolved at compile time -- a
		-- region's SELF+CALL, or a whole function's `GETUPV; GETFIELD` method.
		-- The guard is the closure Value the CALL is actually handed, not the
		-- receiver: whatever path produced it, when its Proto is the baked one
		-- the call means exactly "run this closure on these arguments", which
		-- is what jitTryRun does -- only without the C helper round trip.  Any
		-- mismatch (another method, a rebound metatable or field, a receiver
		-- that changed between iterations) falls through to emitCall's generic
		-- path.  A `tail` site -- `CALL a,b,0; RET a,0` -- forwards this
		-- frame's result slot and nres, so the callee's results are the
		-- function's return values without a marshalling copy.
		local dv = (not noFast) and imm == nil and devirtInfo[i]
		if dv then
			local slow, done = "dvs" .. i, "dvd" .. i
			m:load(rax, rbp, slot(a))    -- the callee, a boxed Value
			objTest(rax, r10)            -- never dereference a non-object
			m:jne(slow)
			m:mov(r9, rax)
			m:shl(r9, 16)
			m:shr(r9, 16)                -- r9: the Closure object
			m:loadb(r11, r9, 0)
			m:cmp(r11, 2)                -- O_CLO: only a Lua closure has a proto
			m:jne(slow)
			m:load(r10, r9, 16)          -- cl->proto
			m:mov(r11, dv.proto)
			m:cmp(r10, r11)
			m:jne(slow)
			-- Resolve the callee's machine code from the proto, never from
			-- compile-time addresses: the method may be compiled after this
			-- region is, and the same code must take the fast path then.  A
			-- proto slot that is not a jit struct cdata is NIL/FALSE -- never
			-- compiled, or jit.off -- and takes the generic path.
			m:load(r11, r10, 80)         -- proto->jit (a Value)
			m:mov(r10, r11)
			m:shl(r10, 16)
			m:shr(r10, 16)               -- r10: the jit struct cdata
			m:loadb(r11, r10, 0)
			m:cmp(r11, 7)                -- O_CD
			m:jne(slow)
			m:load(r11, r10, 64)         -- jit->bails (the cdata's inline Jit
			                             -- starts after the object header)
			m:cmp(r11, 16)               -- JIT_MAX_BAILS
			m:jg(slow)
			-- jitRtCall's marshalling, inline: the frame's arguments are at
			-- descending addresses and the compiled callee reads ascending, so
			-- they are copied into the frame's call-arguments area (sized by
			-- analysis/calls.lua's devirt pass).
			for j = 0, dv.nargs - 1 do
				m:load(rax, rbp, slot(a + 1 + j))
				m:store(rbp, callArgsBase + 8 * j, rax)
			end
			m:mov(rdi, rbp)
			m:add(rdi, callArgsBase)
			m:mov(rsi, dv.nargs)
			if dv.tail then
				m:mov(rdx, rbx)          -- a tail call: the results are this
			else                         -- frame's own return values
				m:mov(rdx, rbp)
				m:add(rdx, slot(a))      -- the result: R[a]
			end
			m:load(rcx, r10, 48)         -- jit->consts
			m:mov(asm.r8, r9)            -- upvalues are read through the closure
			if dv.tail then
				-- The caller's nres, exactly as the dynamic RET would apply it
				-- after copying R[a..top) out: the callee truncates itself.
				m:load(asm.r9, rbp, nresOff)
			else
				m:mov(asm.r9, dv.want)   -- nres
			end
			m:load(r11, r10, 32)         -- jit->code
			m:call(r11)
			m:test(rax, rax)
			m:js(slow)                   -- it bailed: the helper path charges the
			                             -- bail and runs the interpreter fallback
			if dv.tail then
				-- `CALL a,b,0; RET a,0` returns the callee's results, which the
				-- call just wrote straight into this frame's result slot.  The
				-- ret op still follows for the slow path, so this path only
				-- has to close its own upvalues and return the count.
				m:store(rbp, topOff, rax)   -- the frame top is dead from here
				closeAll()
				m:load(rax, rbp, topOff)
				epilogue()
			else
				m:jmp(done)
			end
			m:label(slow)
			emitCall(i, a, b, c, imm, true)
			m:label(done)
			return
		end
		local selfCall = (not noSelfCall) and imm == nil and b > 0 and c == 2
			and not region and clsOff ~= nil
		if selfCall then
			m:load(rax, rbp, slot(a))     -- the callee, a boxed Value
			m:load(r11, rbp, clsOff)      -- the closure this frame runs as: a
			m:load(r11, r11, 16)          -- raw pointer, as the ABI passes it
			objTest(rax, r10)             -- never dereference a non-object
			m:jne("scs" .. i)
			m:mov(r10, PAYL)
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
		objectTag(rax, r11, "tybool" .. i)   -- the remaining non-objects are FALSE/TRUE
		objectKind(rax)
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
			objectTag(rax, r11, no)
			objectKind(rax)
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
				objectTag(rax, r10, slow)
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
		-- A foreign double is outside the Value domain: a NaN it returns can
		-- carry a payload that reads back as an object tag (vm/value.h), so
		-- replace every NaN with the canonical quiet NaN before it reaches the
		-- slot.  ucomisd sets PF on any NaN, so the usual numeric path costs
		-- one compare and one not-taken branch.
		local function canonicalXmm0(tag)
			local ok = tag .. "num"
			m:ucomisd(xmm0, xmm0)
			m:jnp(ok)
			m:mov(rax, CANON_NAN)
			m:movqGprXmm(xmm0, rax)
			m:label(ok)
		end
		if r == F_VOID then
			if info.store then loadBoxed(rax, 1) m:store(rbp, dst, rax) end
		elseif r == F_DOUBLE then
			if info.store then
				canonicalXmm0("fd" .. i)
				m:storesd(rbp, dst, xmm0)
			end
		elseif r == F_F32 then
			if info.store then
				m:cvtss2sd(xmm0, xmm0)
				canonicalXmm0("ff" .. i)
				m:storesd(rbp, dst, xmm0)
			end
		elseif r == F_INT then
			if info.store then
				m:movsxd(rax, rax)
				m:cvtsi2sd(xmm0, rax)
				m:storesd(rbp, dst, xmm0)
			end
		elseif r == F_I64 or r == F_U64 then
			-- rax holds the exact 64-bit payload; a double cannot.  Box it
			-- as the builtin i64/u64 cdata in the VM helper, matching what
			-- callForeign returns for these signatures.
			if info.store then
				m:mov(rdi, rax)
				m:mov(rax, r == F_I64 and rt.boxi64 or rt.boxu64)
				m:call(rax)
				m:store(rbp, dst, rax)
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

	local function seal()
		local sealed, calleeSite = plan.sealed, plan.calleeSite
		local calleeSkip = plan.calleeSkip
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

	luainline.install(e)
	e.emitCall, e.emitType, e.emitTypeEq = emitCall, emitType, emitTypeEq
	e.emitInlineCall, e.seal = emitInlineCall, seal
end

return M

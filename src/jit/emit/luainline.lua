-- jit.emit.luainline — J3c emission for the add/new/dot inline chain.
--
-- The analysis (analysis/luainline.lua) proved the bodies' shapes and pinned
-- their protos; every upvalue is still read at run time from the closure the
-- call is handed.  This module emits:
--   * the once-per-region entry guard for _G.setmetatable (a mismatch bails to
--     the FPREP);
--   * the replacement for the first CALL: a proto guard on the live callee,
--     add's field sums, the nested constructor (table allocation, field
--     stores, setmetatable read from the live `new` closure) and the result
--     mapping into the caller's result register;
--   * the replacement for the second CALL: `__index == metatable` and a proto
--     guard on the live `dot` closure, then dot's body with self read from the
--     constructor's fields (sunk) or from the real table;
--   * the cold-exit materialization of the sunk constructor.
--
-- J5 LICM: when the analysis proved the whole chain loop-invariant, both
-- replacements are emitted once, in the prologue (`li.licm`), and the body
-- keeps only a result load plus the accumulator add.  The prologue's SELF
-- lookup uses the fast path only and bails to the FPREP instead of running an
-- __index metamethod, which per iteration would be a repeated side effect;
-- every other guard is the one the per-iteration form ran, run once.
--
-- Note the label sequences: every emitFastGetField/SetField call needs a
-- unique tag, because the assembler resolves a duplicate label to its last
-- definition and the fast path would jump into another field's probe.
--
-- Every guard failure resumes at the caller CALL (or, for the SELF this pass
-- drops, at that SELF; the hoisted form resumes at the FPREP), so partial
-- effects are invisible: the inline code writes only private slots until it
-- commits the result.

local asm = require("lj.asm")
local support = require("lj.jit.analysis.support")
local slot = support.slot
local PAYL = support.PAYL
local ffi = require("ffi")

local rax, rdx, rsi, rdi, rbp, r10, r11, r15, r12 =
      asm.rax, asm.rdx, asm.rsi, asm.rdi, asm.rbp, asm.r10, asm.r11, asm.r15, asm.r12
local xmm0 = asm.rax

local M = {}

local function bytesU64(s)
	if type(s) ~= "string" or #s < 8 then return nil end
	local v = ffi.u64()
	ffi.copy(ffi.addr(v) + 32, s, 8)
	return v
end

---@param e table
function M.install(e)
	local m, plan = e.m, e.plan
	local li = plan.luaInline
	if not li then return end
	local rt = plan.rt
	local base = plan.inlineBase
	if not base then return end
	local sink = li.sink
	local addP, newP, dotP = li.addProto, li.newProto, li.dotProto
	local kxNew = bytesU64(newP.consts[li.newShape.kx])
	local kyNew = bytesU64(newP.consts[li.newShape.ky])
	local kxDot = bytesU64(dotP.consts[li.dotShape.kx])
	local kyDot = bytesU64(dotP.consts[li.dotShape.ky])
	local kxAdd = bytesU64(addP.consts[li.addShape.kx])
	local kyAdd = bytesU64(addP.consts[li.addShape.ky])
	local newKey = bytesU64(addP.consts[li.addShape.newKey])

	local function off(k) return base + 8 * (k - 1) end
	local function bailPc(pc)
		m:mov(rax, pc)
		m:jmp("bail")
	end
	local function loadBoxedNil(dst) m:mov(dst, r15) m:add(dst, 1) end
	local seq = 0
	local noGuard = os.getenv("LJ_LIGUARDNO") ~= nil
	local onlyGuard = os.getenv("LJ_LIGUARD")

	-- ---- J8: the hoisted result stays in its prologue slot -------------
	-- With LICM the dot result is the same in every iteration, but the body
	-- used to move it out of the chain's private slot into the caller's
	-- result register and the accumulator then read it back, so each
	-- iteration paid a store and a store-to-load forward on the accumulator's
	-- critical path.  The caller's result register is dead across the loop
	-- (a bail resumes at li.s2, which recomputes it), so the body can read
	-- the prologue slot directly and the exit materializers write the
	-- register back, once, for a frame that matches the interpreter's.
	-- The proof: nothing in the region writes that register except the
	-- inlined CALL whose emission is dropped below.
	-- LJ_NOLICALIAS=1 restores the per-iteration move.
	local aliasSrc
	if li.licm and sink and not os.getenv("LJ_NOLICALIAS") then
		local writesOther = false
		for p = plan.first, plan.last do
			local wb, wc = plan.writeBase[p], plan.writeCount[p]
			-- The chain's own SELF/CALL pcs write the register, but their
			-- emission is dropped (the prologue runs the chain instead).
			if not (li.skip[p] or p == li.c1 or p == li.c2) then
				if wc < 0 then writesOther = true break end
				if wc > 0 and li.result2Reg >= wb and li.result2Reg <= wb + wc - 1 then
					writesOther = true break
				end
			end
		end
		if not writesOther then aliasSrc = off(li.licm.resultSlot) end
		-- The slot cache would keep the register in an XMM copy, which the
		-- redirect below cannot see; refuse the alias if it promoted it.
		if aliasSrc and plan.slotCache then
			for k = 1, #plan.slotCache do
				if plan.slotCache[k].off == slot(li.result2Reg) then aliasSrc = nil break end
			end
		end
	end
	if aliasSrc then
		-- Read-only redirect: every load of the caller's result register sees
		-- the chain's value.  Stores are left alone -- the proof above says
		-- there are none left in the region.
		local dstOff = slot(li.result2Reg)
		local function res(base, disp)
			if base == rbp and disp == dstOff then return aliasSrc end
			return disp
		end
		local loadsd, movsdm, addsdm, subsdm, mulsdm, divsdm, load =
			m.loadsd, m.movsdm, m.addsdm, m.subsdm, m.mulsdm, m.divsdm, m.load
		m.loadsd = function(a, dst, base, disp) return loadsd(a, dst, base, res(base, disp)) end
		m.load = function(a, rd, base, disp) return load(a, rd, base, res(base, disp)) end
		for name, raw in pairs({ movsdm = movsdm, addsdm = addsdm, subsdm = subsdm,
		                         mulsdm = mulsdm, divsdm = divsdm }) do
			m[name] = function(a, dst, base, disp) return raw(a, dst, base, res(base, disp)) end
		end
	end

	-- ---- cold-exit materialization -------------------------------------
	e.emitLuaInlineMaterialize = function(tag)
		if not sink then return end
		local done = "lim" .. tag
		m:store(rbp, off(13), rax)          -- the exit's rax (resume pc)
		m:load(rax, rbp, off(12))
		m:test(rax, rax)
		m:je(done)
		m:mov(rdi, li.asize or 0)
		m:mov(rsi, li.hsize or 0)
		m:mov(rax, rt.newtab)
		m:call(rax)
		m:store(rbp, slot(li.result1Reg), rax)
		local function setField(keyVal, fieldSlot)
			m:load(rdi, rbp, slot(li.result1Reg))
			m:mov(r11, keyVal)
			m:mov(rsi, r11)
			m:load(rdx, rbp, off(fieldSlot))
			m:mov(rax, rt.settab)
			m:call(rax)
		end
		setField(kxNew, 14)
		setField(kyNew, 15)
		m:load(rdi, rbp, slot(li.result1Reg))
		m:mov(r11, PAYL)
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:load(rdx, rbp, off(11))
		m:store(r10, 112, rdx)
		if aliasSrc then
			-- J8: the body read the caller's result register through the
			-- chain's slot, so put the value the interpreter would see back
			-- into the register on the way out (the commit flag is set only
			-- when a body iteration ran).
			m:load(rax, rbp, aliasSrc)
			m:store(rbp, slot(li.result2Reg), rax)
		end
		m:label(done)
		m:load(rax, rbp, off(13))
	end

	-- ---- entry guards (emitted here, in the prologue) ------------------
	if sink then
		m:bxor(rax, rax)
		m:store(rbp, off(12), rax)
	end
	e.curOp = plan.first
	for gi, g in ipairs(li.guards) do
		if noGuard then break end
		if onlyGuard and not onlyGuard:find(tostring(gi), 1, true) then goto continueGuard end
		local slow, done, ok = "ligs" .. gi, "ligd" .. gi, "ligo" .. gi
		m:mov(rdi, g.tabValue)
		m:mov(r11, g.keyValue)
		m:mov(rsi, r11)
		e.emitFastGetField(slow, done, e.keyHash(g.key), slot(0), "ln" .. gi)
		m:label(slow)
		bailPc(plan.first, 900)
		m:label(done)
		m:mov(r11, g.want)
		m:cmp(rax, r11)
		m:je(ok)
		bailPc(plan.first, 900)
		m:label(ok)
		::continueGuard::
	end

	-- ---- per-op helpers ------------------------------------------------
	local resume

	local function fieldFrom(dstOff, srcOff, srcImm, keyStr, keyVal)
		seq = seq + 1
		local slow, done = "lfs" .. seq, "lfd" .. seq
		if srcImm then m:mov(rdi, srcImm) else m:load(rdi, rbp, srcOff) end
		m:mov(r11, keyVal)
		m:mov(rsi, r11)
		e.emitFastGetField(slow, done, e.keyHash(keyStr), dstOff, seq)
		m:label(slow)
		bailPc(resume, seq)
		m:label(done)
		m:store(rbp, dstOff, rax)
	end

	local function guardEq(srcOff, want)
		seq = seq + 1
		local ok = "lge" .. seq
		m:load(rax, rbp, srcOff)
		m:mov(r11, want)
		m:cmp(rax, r11)
		m:je(ok)
		bailPc(resume, seq)
		m:label(ok)
	end

	local function arithmetic(dstOff, xOff, yOff, opm)
		seq = seq + 1
		local okx, oky = "lax" .. seq, "lay" .. seq
		m:load(rax, rbp, xOff)
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		m:jne(okx)
		bailPc(resume, seq)
		m:label(okx)
		m:load(rax, rbp, yOff)
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		m:jne(oky)
		bailPc(resume, seq)
		m:label(oky)
		m:loadsd(xmm0, rbp, xOff)
		m[opm](m, xmm0, rbp, yOff)
		m:storesd(rbp, dstOff, xmm0)
	end

	-- Upvalue `idx` of the closure Value in frame slot `cloOff`, read at run
	-- time: the region is shared by every call of the loop's function, and a
	-- fresh closure of the same proto may box a different Point table.
	local function upLoadFrom(dstOff, cloOff, idx)
		m:load(rax, rbp, cloOff)
		m:mov(r11, PAYL)
		m:band(rax, r11)              -- the Closure object
		m:load(rax, rax, 24)          -- cl->upvals
		m:load(rax, rax, 8 * (idx - 1))
		m:load(rax, rax, 16)          -- u->slot
		m:load(rax, rax, 0)
		m:store(rbp, dstOff, rax)
	end

	-- The Value in `srcOff` is a Lua closure whose proto is `protoAddr`.  The
	-- body was analysed from that proto, so any closure of it runs the same
	-- code; only its upvalues differ, and they are read live.  A non-closure,
	-- a different proto (a rebound method) or a non-object takes the generic
	-- call path at the caller's resume pc.
	local function guardProto(srcOff, protoAddr)
		seq = seq + 1
		local ok, bad = "lgp" .. seq, "lgb" .. seq
		m:load(rax, rbp, srcOff)
		m:mov(r10, rax)
		m:sar(r10, 48)
		m:cmp(r10, -4)
		m:jne(bad)                    -- not an object
		m:mov(r11, PAYL)
		m:band(rax, r11)
		m:loadb(r11, rax, 0)
		m:cmp(r11, 2)                 -- O_CLO
		m:jne(bad)
		m:load(rax, rax, 16)          -- cl->proto
		m:mov(r11, protoAddr)
		m:cmp(rax, r11)
		m:je(ok)
		m:label(bad)
		bailPc(resume)
		m:label(ok)
	end

	-- `off(10)` is the metatable itself: the dropped SELF at the second call
	-- only means "look `dot` up in Point" when Point.__index is Point.
	local function guardIndexSelf(metaOff, fieldOff)
		seq = seq + 1
		local ok = "lgi" .. seq
		m:load(rax, rbp, fieldOff)
		m:load(r11, rbp, metaOff)
		m:cmp(rax, r11)
		m:je(ok)
		bailPc(resume)
		m:label(ok)
	end

	-- The constructor's setmetatable: the callee stayed the native (entry
	-- guard), so this is nativeSetmetatable's body against the table the
	-- inline just built.  A non-table metatable bails: the interpreter owns
	-- the error message.  Returns nothing; the result is the table.
	local function setMeta(tblOff, metaOff, sunk)
		local nilv = "lsmn" .. (seq + 1)
		local det, done = "lsmd" .. (seq + 1), "lsmx" .. (seq + 1)
		seq = seq + 1
		m:load(rax, rbp, tblOff)
		m:mov(r11, PAYL)
		m:mov(r10, rax)
		m:band(r10, r11)                 -- the fresh Table pointer
		m:load(rdx, rbp, metaOff)
		loadBoxedNil(r11)
		m:cmp(rdx, r11)
		m:je(det)
		m:mov(r11, rdx)
		m:sar(r11, 48)
		m:cmp(r11, -4)
		m:jne(nilv)
		m:mov(r11, PAYL)
		m:mov(rax, rdx)
		m:band(rax, r11)
		m:loadb(r11, rax, 0)
		m:cmp(r11, 1)                    -- a table metatable
		m:jne(nilv)
		if sunk then
			m:store(rbp, off(11), rax)
		else
			m:store(r10, 112, rax)
		end
		m:jmp(done)
		m:label(det)
		if sunk then
			m:bxor(rax, rax)
			m:store(rbp, off(11), rax)
		else
			m:bxor(rax, rax)
			m:store(r10, 112, rax)
		end
		m:jmp(done)
		m:label(nilv)
		bailPc(resume, seq)
		m:label(done)
	end

	-- The constructor body: params are add regs 4/5 (private slots 2/3).
	local function emitNew(a1, a2)
		-- NEWTAB
		if sink then
			loadBoxedNil(rax)
			m:store(rbp, off(14), rax)
			m:store(rbp, off(15), rax)
		else
			m:mov(rdi, li.asize or 0)
			m:mov(rsi, li.hsize or 0)
			m:mov(rax, rt.newtab)
			m:call(rax)
			m:store(rbp, off(5), rax)     -- new reg 4
		end
		-- SETFIELD x, y
		if sink then
			m:load(rax, rbp, a1)
			m:store(rbp, off(14), rax)
			m:load(rax, rbp, a2)
			m:store(rbp, off(15), rax)
		else
			-- fast raw store on the table this code just built
			seq = seq + 1
			local slow, done = "lss" .. seq, "lsd" .. seq
			m:load(rdi, rbp, off(5))
			m:mov(r11, kxNew)
			m:mov(rsi, r11)
			m:load(rdx, rbp, a1)
			e.emitFastSetField(slow, done, e.keyHash("x"), seq, a1)
			m:label(slow)
			bailPc(resume, seq)
			m:label(done)
			seq = seq + 1
			slow, done = "lss" .. seq, "lsd" .. seq
			m:load(rdi, rbp, off(5))
			m:mov(r11, kyNew)
			m:mov(rsi, r11)
			m:load(rdx, rbp, a2)
			e.emitFastSetField(slow, done, e.keyHash("y"), seq, a2)
			m:label(slow)
			bailPc(resume, seq)
			m:label(done)
		end
		-- GETUPV 1 of the live `new` closure: this call's Point table.
		upLoadFrom(off(6), off(1), 1)
		-- CALL setmetatable(t, mt): the callee was guarded at entry.
		if sink then
			-- a table Value is still needed for the store's source? no: the
			-- virtual table has no Value.  setMeta only needs the meta side.
			local nilv = "lmn" .. (seq + 1)
			local det, done = "lmd" .. (seq + 1), "lmx" .. (seq + 1)
			seq = seq + 1
			m:load(rdx, rbp, off(6))
			loadBoxedNil(r11)
			m:cmp(rdx, r11)
			m:je(det)
			m:mov(r11, rdx)
			m:sar(r11, 48)
			m:cmp(r11, -4)
			m:jne(nilv)
			m:mov(r11, PAYL)
			m:mov(rax, rdx)
			m:band(rax, r11)
			m:loadb(r11, rax, 0)
			m:cmp(r11, 1)
			m:jne(nilv)
			m:store(rbp, off(11), rax)
			m:jmp(done)
			m:label(det)
			m:bxor(rax, rax)
			m:store(rbp, off(11), rax)
			m:jmp(done)
			m:label(nilv)
			bailPc(resume, seq)
			m:label(done)
		else
			setMeta(off(5), off(6), false)
		end
		-- RET 3,0: the call's first result (new's reg 3) is the table.
		if not sink then
			m:load(rax, rbp, off(5))
			m:store(rbp, off(1), rax)
		end
	end

	-- The dot body: self from slots 9/(sunk fields), o from the caller's
	-- second argument register.
	local function emitDot(selfOff, oOff, vecSelf)
		local function selfField(dstOff, fieldSlot, keyStr, keyVal)
			if vecSelf then
				m:load(rax, rbp, off(fieldSlot))
				m:store(rbp, dstOff, rax)
			else
				fieldFrom(dstOff, selfOff, nil, keyStr, keyVal)
			end
		end
		selfField(off(7), 14, "x", kxDot)
		fieldFrom(off(8), oOff, nil, "x", kxDot)
		arithmetic(off(7), off(7), off(8), "mulsdm")
		selfField(off(8), 15, "y", kyDot)
		fieldFrom(off(9), oOff, nil, "y", kyDot)
		arithmetic(off(8), off(8), off(9), "mulsdm")
		arithmetic(off(7), off(7), off(8), "addsdm")
	end

	-- The add half.  `cloOff` holds the live callee: the SELF's result in the
	-- per-iteration form, the prologue lookup in the hoisted one.  add reads
	-- its Point upvalue from that closure, fetches and guards `new`, sums the
	-- receiver's and the argument's fields and builds the virtual Point.
	-- `commit` is the per-iteration exit bookkeeping; the hoisted form sets it
	-- from the loop body instead, so a loop that never runs materializes
	-- nothing.
	local function emitAddHalf(cloOff, recvOff, argOff, commit)
		guardProto(cloOff, li.addProtoAddr)
		-- add: GETUPV 1 of the live callee -> slot 2 (this call's Point)
		upLoadFrom(off(2), cloOff, 1)
		-- GETFIELD new -> slot 1 (the live constructor)
		fieldFrom(off(1), off(2), nil, "new", newKey)
		guardProto(off(1), li.newProtoAddr)
		-- x sums
		fieldFrom(off(2), recvOff, nil, "x", kxAdd)
		fieldFrom(off(3), argOff, nil, "x", kxAdd)
		arithmetic(off(2), off(2), off(3), "addsdm")
		-- y sums
		fieldFrom(off(3), recvOff, nil, "y", kyAdd)
		fieldFrom(off(4), argOff, nil, "y", kyAdd)
		arithmetic(off(3), off(3), off(4), "addsdm")
		-- Point.new(x, y)
		emitNew(off(2), off(3))
		-- RET 3,0 of add
		if commit then
			if sink then
				m:mov(rax, 1)
				m:store(rbp, off(12), rax)    -- commit: materialize on exit
			else
				m:load(rax, rbp, off(1))
				m:store(rbp, slot(li.result1Reg), rax)
			end
		end
	end

	-- The dot half: the dropped SELF's lookup against the live metatable slot
	-- 6 (Point.__index must be Point, then Point.dot must still be a closure
	-- of the analysed proto), then dot's body.  Leaves the result in slot 7.
	local function emitDotHalf(selfOff, argOff, vecSelf)
		fieldFrom(off(10), off(6), nil, "__index", li.indexKey)
		guardIndexSelf(off(6), off(10))
		fieldFrom(off(10), off(6), nil, "dot", li.dotKey)
		guardProto(off(10), li.dotProtoAddr)
		emitDot(selfOff, argOff, vecSelf)
	end

	-- ---- J5 LICM: the invariant chain, evaluated once -------------------
	-- The analysis proved the receiver and argument are region-entry values
	-- and that nothing in the region can write a table or run Lua code, so
	-- the chain's value is the same in every iteration.  It is computed here,
	-- in the prologue after the entry guards, with every per-iteration guard
	-- still running -- once.  The body keeps only the result load and the
	-- accumulator add.  `resume` is the FPREP, so a guard failure restarts
	-- the loop in the interpreter before any region op has committed.
	if li.licm then
		local savedCur = e.curOp
		resume = plan.first
		e.curOp = plan.first
		-- SELF add: the receiver's method through the fast lookup only.  The
		-- slow path can run an __index metamethod, which per iteration would
		-- be a repeated side effect, so it bails instead.
		seq = seq + 1
		local slow, done = "lis" .. seq, "lid" .. seq
		e.loadKeyConst(rsi, li.key1Idx)          -- clobbers rdi: load it after
		m:load(rdi, rbp, slot(li.licm.pReg))
		e.emitSelfLookup(slow, done, e.keyHash(li.key1Name), "L" .. seq)
		m:label(slow)
		bailPc(plan.first)
		m:label(done)
		m:store(rbp, off(16), rax)               -- the add closure
		emitAddHalf(off(16), slot(li.licm.pReg), slot(li.licm.qReg), false)
		emitDotHalf(nil, slot(li.licm.dReg), true)
		m:load(rax, rbp, off(7))
		m:store(rbp, off(li.licm.resultSlot), rax)
		e.curOp = savedCur
	end

	-- ---- the replacement for each CALL --------------------------------
	e.emitLuaInline = function(i, a)
		local savedCur = e.curOp
		if i == li.c1 then
			resume = li.c1
			e.curOp = li.c1
			if li.licm then
				-- The chain ran once in the prologue.  Record that the
				-- virtual Point exists so a cold exit materializes it exactly
				-- as the per-iteration form would.
				m:mov(rax, 1)
				m:store(rbp, off(12), rax)
			else
				emitAddHalf(slot(a), slot(a + 1), slot(a + 2), true)
			end
		elseif i == li.c2 then
			resume = li.s2
			e.curOp = li.s2
			if li.licm then
				if not aliasSrc then
					m:load(rax, rbp, off(li.licm.resultSlot))
					m:store(rbp, slot(li.result2Reg), rax)
				end
			else
				emitDotHalf(slot(a + 1), slot(a + 2), sink)
				-- RET 3,2 of dot: result is reg 3 (slot 7)
				m:load(rax, rbp, off(7))
				m:store(rbp, slot(li.result2Reg), rax)
			end
		end
		e.curOp = savedCur
	end
end

return M

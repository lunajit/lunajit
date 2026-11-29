-- Recorder extension: calls, returns, upvalues, closures and varargs.
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.  Uses
-- only the documented core API (see the header comment there).
--
-- A call to a Lua closure is recorded inline (lj_record.c rec_call): the
-- callee identity is guarded (or, when the trace itself just created the
-- closure with FNEW, known), a virtual frame is pushed at the interpreter's
-- layout offset (base = func + 1, plus the vararg actuals), its parameters
-- alias the caller's argument slots, and the recorder continues in the
-- callee's prototype.  CALLT pops the current frame first and moves the
-- arguments down into its func slot.  RET/RET0/RET1 pop the virtual frame and
-- place results exactly like finishFrame (including a c = 0 "all results"
-- call).  A root trace's own RET ends the trace with an unconditional EXIT,
-- leaving the RET itself to the interpreter.
--
-- Native calls go to the fast-function registry (rec_ff.lua).  Generic-for
-- ops are recorded by rec_tab.lua; this module does not register them.

return function(R)
	local T, GUARD, IR = R.T, R.GUARD, R.IR
	local REF_BIAS = R.REF_BIAS
	local basetype = R.basetype
	local MAX_DEPTH = 100

	--- Emit a helper call with 1..N arguments.  One or two arguments use the
	--- direct call operands; more build a CARG chain whose root operand the
	--- backend ignores.
	local function helperCall(s, name, t, args)
		local J = s.J
		local call
		if #args == 1 then
			call = J:emit("CALLS", t, args[1], 0)
		elseif #args == 2 then
			call = J:emit("CALLS", t, args[1], args[2])
		else
			local chain = J:kint(0)
			for i = 1, #args do
				chain = J:emit("CARG", T.PTR, chain, args[i])
			end
			call = J:emit("CALLS", t, chain, 0)
		end
		J.helper[call] = name
		J.keep[call] = true
		return call
	end

	--- Physical slot access (keys are absolute from the trace's entry base).
	local function physGet(s, phys) return R.getslot(s, phys - s.baseOff) end
	local function physSet(s, phys, ref) R.setslot(s, phys - s.baseOff, ref) end

	--- A callback-ready Value argument: an INT ref is converted to NUM (the
	--- helper ABI's GPR class carries a boxed Value, not an int32).
	local function valueArg(s, ref)
		if basetype(s.J.t[ref]) == T.INT then return R.toNum(s, ref) end
		return ref
	end

	--- The closure/upvalue address of upvalue `idx` in the current frame:
	--- Closure.uv is a flexible array of Upval*, so take its address (FREF)
	--- and select the entry (AREF).  The C helpers dereference it.
	local function upvalueRef(s, idx)
		local J = s.J
		local clo = R.frameClosure(s)
		local arr = R.emit(s, "FREF", T.PTR, clo, 9)
		if not arr then R.fail("arith") end
		local uref = R.emit(s, "AREF", T.PTR, arr, J:kint(idx))
		if not uref then R.fail("arith") end
		return uref
	end

	-- ------------------------------------------------------------- calls

	--- The fast-function call: an FF recorder returns result refs (a ref for
	--- one result, an array of refs otherwise; exact 1 closes the trace) or
	--- aborts through R.fail.  nres < 0 means "all results", so the returned
	--- array's length is the result count.
	local function recordNative(s, fnv, a, nargs, nres)
		-- FFI calls, ctype constructors and the ffi.* natives (rec_ffi.lua).
		-- Its hook takes the CALL operand shape: nargs+1/nres+1, and returns
		-- nil to fall through to the fast-function registry.
		if R.callHook then
			-- nres < 0 is an open-result call; the hook yields one value.
			local done = R.callHook(s, nil, a, nargs + 1,
				nres < 0 and 0 or nres + 1)
			if done ~= nil then return done end
		end
		local ff = R.ffLookup(fnv)
		if not ff then
			if type(fnv) == "function" or type(fnv) == "cdata" then
				R.fail("native")
			end
			R.fail("callmm")
		end
		local cur = R.curFrame(s)
		local J = s.J
		local res = ff(s, a, nargs, nres)
		if res == 1 then return 1 end
		local refs = nil
		if type(res) == "table" then
			refs = res
		elseif type(res) == "number" then
			refs = { res }
		end
		local cnt = refs and #refs or 0
		if refs then
			for i = 1, cnt do R.setslot(s, a + i - 1, refs[i]) end
		end
		if nres < 0 then
			s.gtop = cur.baseOff + a + cnt
		else
			for i = cnt + 1, nres do
				R.setslot(s, a + i - 1, J:kpri(T.NIL))
			end
			s.gtop = cur.baseOff + cur.framesize
		end
		return nil
	end

	--- Guard/identify the callee and return its closure value and ref.  A
	--- closure the trace created itself (FNEW) needs no identity guard: it is
	--- re-created from the same prototype with the same captured slots.
	local function callee(s, a)
		local J = s.J
		local fnv = R.vm.slot(a)
		if not R.vm.isclo(fnv) then return nil, fnv end
		local fnref = R.getslot(s, a)
		if basetype(J.t[fnref]) ~= T.FUNC then R.fail("calltype") end
		-- Guard the callee's *prototype*, not its identity: different closure
		-- instances of the same prototype are equivalent here because every
		-- upvalue is read from the executing closure (FREF on fnref), and the
		-- snapshot carries the actual closure in the call slot.  A constant
		-- ref is already one closure, and an FNEW ref has a known prototype.
		if not (J:isconst(fnref) or s.fresh[fnref]) then
			local pp = R.emit(s, "FLOAD", T.PTR, fnref, 11) -- asm.FIELD.CLO_P
			if not pp then R.fail("arith") end
			R.guard(s, s.pci, "EQ", T.PTR + GUARD, pp,
				R.kgc(s, R.vm.cloproto(fnv), T.PTR))
		end
		return fnv, fnref
	end

	--- Push the virtual frame for `fnv` whose call slot is `funcOff`.
	--- `nargsRefs` are the argument refs (nil-filled past the supplied ones).
	local function pushCallee(s, fnv, fnref, funcOff, nargs, nres, nargsRefs,
	                         bottom)
		local J = s.J
		local np, framesize, isvararg, ncode = R.vm.pinfo(fnv)
		isvararg = isvararg == 1
		local actual = isvararg and (nargs > np and nargs or np) or 0
		local baseOff = funcOff + 1 + actual
		-- Parameters: the interpreter copies the fixed parameters above the
		-- actuals for a vararg frame and nil-fills missing ones.
		for i = 0, np - 1 do
			local ref
			if i < nargs then
				ref = nargsRefs[i + 1] or physGet(s, funcOff + 1 + i)
			else
				ref = J:kpri(T.NIL)
			end
			physSet(s, baseOff + i, ref)
		end
		-- The call slot holds the callee (the FNEW helper already stores it;
		-- this keeps the cache and the snapshot carrier in step).
		physSet(s, funcOff, fnref)
		-- The frame closure is the callee ref itself: upvalue reads see the
		-- executing closure, and the snapshot names the frame by its call slot
		-- (bit 31 in the frame word).  The call slot's entry restores the
		-- actual closure before traceExit rebuilds the frame.
		local cloRef = fnref
		local car = -funcOff - 1
		R.pushFrame(s, {
			fnv = fnv, cloRef = cloRef, car = car, baseOff = baseOff,
			funcOff = funcOff, nres = nres, framesize = framesize,
			numparams = np, isvararg = isvararg, actual = actual,
			ncode = ncode, lo = 0, hi = ncode - 1, loopPc = nil,
			pc = 0, uvrefs = {}, isStart = false, bottom = bottom or false,
		})
		s.gtop = baseOff + framesize
	end

	--- CALL a b c: fixed argument count, results c-1 (or all when c = 0).
	R.op.CALL = function(J, ins, a, b, c)
		local s = J
		-- A foreign callee can take a multret argument list (b = 0) or leave
		-- open results (c = 0); both are expressible for a C signature.  Try
		-- the FFI hook before the Lua-only multret abort.
		if R.callHook then
			local done = R.callHook(s, ins, a, b, c)
			if done ~= nil then return done end
		end
		if b == 0 then
			-- A multret argument list: only native/FFI callees can take it;
			-- the count is what the feeding call left above the frame window.
			local cur = R.curFrame(s)
			local n = s.gtop - (cur.baseOff + a + 1)
			local fnv2, fnref2 = callee(s, a)
			if fnv2 or n < 0 then R.fail("multretcall") end
			return recordNative(s, fnref2, a, n, -1)
		end
		local nargs = b - 1
		local nres = c > 0 and c - 1 or -1
		local fnv, fnref = callee(s, a)
		if not fnv then return recordNative(s, fnref, a, nargs, nres) end
		if #s.frames >= MAX_DEPTH then R.fail("depth") end
		if s.root and fnv == s.startFn then R.fail("recursion") end
		local cur = R.curFrame(s)
		local funcOff = cur.baseOff + a
		local refs = {}
		for i = 1, nargs do refs[i] = R.getslot(s, a + i) end
		cur.pc = s.pci + 1
		pushCallee(s, fnv, fnref, funcOff, nargs, nres, refs)
		return nil
	end

	--- CALLT a b: the callee replaces the current frame; its results go to
	--- the current frame's caller, so it inherits the current nres.
	R.op.CALLT = function(J, ins, a, b)
		local s = J
		local cur = R.curFrame(s)
		local nargs = b > 0 and b - 1 or (s.gtop - (cur.baseOff + a + 1))
		if nargs < 0 then R.fail("multretcall") end
		local fnv, fnref = callee(s, a)
		if not fnv then R.fail("tailnative") end
		if #s.frames >= MAX_DEPTH then R.fail("depth") end
		-- A tail call from the trace's bottom frame would return below the
		-- trace entry: a root trace handles only its own function's entry, and
		-- a loop trace cannot continue past the frame it started in.
		if cur.bottom and not s.root then R.fail("retbelow") end
		if s.root and fnv == s.startFn then R.fail("recursion") end
		local np, framesize, isvararg = R.vm.pinfo(fnv)
		if isvararg == 1 then R.fail("tailvararg") end
		local J2 = s.J
		local refs = {}
		for i = 1, nargs do refs[i] = R.getslot(s, a + i) end
		-- The interpreter closes the replaced frame's upvalues and moves the
		-- arguments down into its func slot.
		helperCall(s, "uclo", T.NIL, { J2:kint(cur.baseOff), J2:kint(0) })
		local funcOff, want, bottom = cur.funcOff, cur.nres, cur.bottom
		R.popFrame(s)
		for i = 1, nargs do physSet(s, funcOff + i, refs[i]) end
		pushCallee(s, fnv, fnref, funcOff, nargs, want, refs, bottom)
		return nil
	end

	-- ----------------------------------------------------------- returns

	--- Pop the current virtual frame and place `n` results from R[a], with
	--- finishFrame's padding and G.top rules.
	local function doRet(s, n, a)
		local cur = R.curFrame(s)
		local J = s.J
		if cur.bottom then
			if not s.root then R.fail("retbelow") end
			-- The root trace ends here: its snapshot restores the registers
			-- and the interpreter executes the RET itself.
			local ex = J:emit("EXIT", T.NIL, 0, 0)
			J.snap[ex] = R.snapFor(s, s.pci)
			return 1
		end
		local refs = {}
		for j = 0, n - 1 do refs[j + 1] = R.getslot(s, a + j) end
		-- Every return closes the frame's open upvalues.
		helperCall(s, "uclo", T.NIL, { J:kint(cur.baseOff), J:kint(0) })
		local funcOff, want = cur.funcOff, cur.nres
		R.popFrame(s)
		for j = 1, n do physSet(s, funcOff + j - 1, refs[j]) end
		if want >= 0 then
			for j = n + 1, want do physSet(s, funcOff + j - 1, J:kpri(T.NIL)) end
			local caller = R.curFrame(s)
			s.gtop = caller.baseOff + caller.framesize
		else
			s.gtop = funcOff + n
		end
		return nil
	end

	R.op.RET = function(J, ins, a, b, c, d)
		local n
		if d ~= 0 then
			n = d - 1
		else
			local cur = R.curFrame(J)
			n = J.gtop - (cur.baseOff + a)
			if J.root and J.gtop ~= cur.baseOff + cur.framesize then
				R.fail("retall")
			end
			if n < 0 then n = 0 end
		end
		return doRet(J, n, a)
	end
	R.op.RET1 = function(J, ins, a) return doRet(J, 1, a) end
	R.op.RET0 = function(J) return doRet(J, 0, 0) end

	-- ------------------------------------------------- upvalues/closures

	R.op.UGET = function(J, ins, a, b, c, d)
		R.setslot(J, a, R.readUpvalue(J, d))
	end

	--- USET: the C helper writes the cell (with the closed-upvalue barrier).
	--- The loop copy must re-read every upvalue afterwards, and an open
	--- upvalue that points into the traced stack keeps its slot cache honest.
	R.op.USET = function(J, ins, a, b, c, d)
		local s = J
		local cur = R.curFrame(s)
		local uref = upvalueRef(s, d)
		local v = valueArg(s, R.getslot(s, a))
		local tv = basetype(s.J.t[v])
		local hname
		if tv == T.NUM then hname = "uvsetn"
		elseif tv == T.NIL or tv == T.FALSE or tv == T.TRUE then hname = "uvsetp"
		else hname = "uvseto" end
		helperCall(s, hname, T.NIL, { uref, v })
		local _, closed, rel = R.vm.uv(cur.fnv, d)
		if not closed then
			local phys = cur.baseOff + rel
			if phys >= 0 then R.setslot(s, phys - s.baseOff, v) end
		end
		R.invalidateUpvalues(s)
		return nil
	end

	--- FNEW: closureNew(proto, frameBaseOff, dst, parentClosure) mirrors
	--- fnewSlow (including the upvalue capture); it stores the closure in its
	--- call slot to root it before the capture allocates.
	R.op.FNEW = function(J, ins, a, b, c, d)
		local s = J
		local cur = R.curFrame(s)
		-- The capture helper binds upvalues to the *interpreter's* frame slots.
		-- An inlined callee has no frame there (its slots are trace registers),
		-- so closure creation inside one stays in the interpreter.
		if not cur.isStart then R.fail("calleeclosure") end
		local J2 = s.J
		local protoVal = R.vm.k(cur.fnv, d)
		local pref = R.kgc(s, protoVal, T.PTR)
		local descs = R.vm.protouvdesc(protoVal)
		for j = 1, #descs do
			local desc = descs[j]
			if desc >= 0 then
				R.getslot(s, desc)
				R.spillSlot(s, cur.baseOff + desc)
			end
		end
		-- The capture helper reads the captured locals from the Lua stack;
		-- store the values the trace holds in SSA first, or the new closure
		-- would capture whatever the pre-trace memory holds (in a loop, the
		-- last interpreted iteration's value for every iteration).
		local cre = helperCall(s, "closureNew", T.FUNC, {
			pref, J2:kint(cur.baseOff), J2:kint(a), R.frameClosure(s) })
		R.setslot(s, a, cre)
		s.fresh[cre] = true
		return nil
	end

	--- UCLO a: close every open upvalue at or above R[a].
	R.op.UCLO = function(J, ins, a)
		local s = J
		local cur = R.curFrame(s)
		-- Same frame requirement as FNEW: closing copies open cells out of
		-- stack slots, and an inlined callee has none.
		if not cur.isStart then R.fail("calleeclosure") end
		-- Closing copies each open cell out of its stack slot, so the slots
		-- the trace holds in SSA must be stored first.
		helperCall(s, "uclo", T.NIL, { s.J:kint(cur.baseOff), s.J:kint(a) })
		return nil
	end

	--- VARG a b: copy b-1 varargs (fixed count) and nil-fill the rest.  The
	--- actuals sit just above the fixed parameter slots in the frame layout;
	--- b = 0 (all, with a dynamic top) and VARGT stay out of traces.
	R.op.VARG = function(J, ins, a, b)
		local s = J
		local cur = R.curFrame(s)
		if b == 0 then R.fail("VARG") end
		local want = b - 1
		local nva = cur.actual - cur.numparams
		if nva < 0 then nva = 0 end
		local n = want < nva and want or nva
		for i = 0, n - 1 do
			local src = cur.funcOff + 1 + cur.numparams + i
			R.setslot(s, a + i, physGet(s, src))
		end
		for i = n, want - 1 do R.setslot(s, a + i, s.J:kpri(T.NIL)) end
		return nil
	end
	R.op.VARGT = function(J) R.fail("VARGT") end

	R.op.FUNCF = function(J) R.fail("FUNCF") end
end

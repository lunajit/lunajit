-- Recorder extension: calls, returns, upvalues and closures.
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.  Uses
-- only the documented core API (see the header comment there).
--
-- Today only UGET is recorded: the recorder runs one loop body and everything
-- that leaves the loop (calls, returns, closure creation, upvalue writes) is
-- still an abort with the opcode name.  CALL is the one place the fast-
-- function registry (rec_ff.lua) plugs in: a registered native records inline
-- through its recorderFn and skips the abort.

return function(R)
	R.op.UGET = function(J, ins, a, b, c, d)
		R.setslot(J, a, R.readUpvalue(J, d))
	end

	R.op.USET = function(J) R.fail("USET") end
	R.op.FNEW = function(J) R.fail("FNEW") end
	R.op.FUNCF = function(J) R.fail("FUNCF") end
	R.op.VARG = function(J) R.fail("VARG") end
	R.op.RET = function(J) R.fail("RET") end
	R.op.RET0 = function(J) R.fail("RET0") end
	R.op.RET1 = function(J) R.fail("RET1") end
	R.op.CALLT = function(J) R.fail("CALLT") end

	--- CALL: hand it to the fast-function registry when the callee is a known
	--- native.  The FF recorder has the contract
	---   recorderFn(J, funcSlot, nargs, nres) -> array of result refs
	--- and this block places them into the call's result slots (a missing
	--- result is nil), so a recorder never writes result slots itself.
	---
	--- TEMPORARY native-only call side: the full CALL recording (Lua calls,
	--- returns, frames) lands from the call-recording branch.  Keep this block
	--- self-contained so that merge is a straight replacement.
	R.op.CALL = function(J, ins, a, b, c)
		local calleeValue = R.vm.slot(a)
		-- FFI calls, constructors and the ffi.* natives are recorded by
		-- rec_ffi.lua; it returns nil to fall through to the fast-function
		-- registry below.  (The call-inlining recorder must offer the same
		-- hook in its native call path.)
		if b ~= 0 and c ~= 0 and R.callHook then
			local done = R.callHook(J, ins, a, b, c)
			if done ~= nil then return done end
		end
		local ff = R.ffLookup(calleeValue)
		if not ff then R.fail("CALL") end
		if b == 0 or c == 0 then R.fail("CALL") end
		-- The trace runs the recorded callee's semantics, so a different
		-- function value at the same slot must exit to the interpreter.
		local callee = R.getslot(J, a)
		if R.basetype(J.J.t[callee]) ~= R.T.FUNC then R.fail("CALL") end
		R.guard(J, J.pci, "EQ", R.T.FUNC + R.GUARD, callee,
			R.kgc(J, calleeValue, R.T.FUNC))
		local nres = c - 1
		local res = ff(J, a, b - 1, nres)
		for i = 1, nres do
			R.setslot(J, a + i - 1, res[i] or J.J:kpri(R.T.NIL))
		end
	end

	-- Generic-for iteration ops are call-like and abort with the historical
	-- 'call' reason.
	R.op.ITERC = function(J) R.fail("call") end
	R.op.ITERN = function(J) R.fail("call") end
	R.op.ITERI = function(J) R.fail("call") end
end

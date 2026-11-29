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
	--- native; recorderFn(J, base, nargs, nres) records it inline.  Otherwise
	--- the trace aborts, exactly as before.
	R.op.CALL = function(J, ins, a, b, c)
		local ff = R.ffLookup(R.vm.slot(a))
		if ff then return ff(J, a, b - 1, c - 1) end
		R.fail("CALL")
	end

	-- Generic-for iteration ops are call-like and abort with the historical
	-- 'call' reason.
	R.op.ITERC = function(J) R.fail("call") end
	R.op.ITERN = function(J) R.fail("call") end
	R.op.ITERI = function(J) R.fail("call") end
end

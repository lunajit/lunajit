-- Recorder extension: the fast-function registry.
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.
--
-- `FF[nativeFunctionValue] = recorderFn(J, base, nargs, nres)` maps a C native
-- (the function value stored in the callee slot) to a recorder that emits its
-- semantics inline.  rec_call.lua's CALL handler looks the callee up here
-- before giving up.  The registry is empty until fast functions are ported
-- (PLAN Phase 3, src/trace/ff.lua).
--
-- A recorderFn records the call at J.pci and leaves its result(s) by writing
-- slots through R.setslot; returning 1 closes the trace.

local FF = {}

return function(R)
	R.FF = FF
	--- The registry entry for native value `v`, or nil.
	function R.ffLookup(v) return FF[v] end
end

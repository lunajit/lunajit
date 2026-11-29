-- Recorder extension: the fast-function registry.
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.
--
-- `FF[nativeFunctionValue] = recorderFn(J, funcSlot, nargs, nres)` maps a C
-- native (the function value stored in the callee slot) to a recorder that
-- emits its semantics inline.  rec_call.lua's CALL handler looks the callee up
-- here before giving up.  The registry is empty until fast functions are
-- ported (PLAN Phase 3, src/trace/ff.lua).
--
-- Contract with rec_call.lua (the CALL handler):
--   * `J` is the recorder session, `funcSlot` the R[a] operand of the CALL
--     (results go to funcSlot, funcSlot+1, ...), `nargs` the argument count
--     (CALL b-1, always known: a b=0 call is never offered) and `nres` the
--     requested result count (CALL c-1, or -1 for "all results").
--   * The recorder emits its semantics at J.pci with the documented R API and
--     returns its results: a single ref for nres == 1, an array of refs for
--     nres > 1 (nil-filled to nres), and for nres < 0 an array whose length is
--     the result count.  It may return nil for no results.  The handler writes
--     the refs into the callee slots and maintains G.top's trace-time model.
--   * Aborting is done through R.fail(reason) (the trace aborts with
--     "nyi:<reason>"); there is no entry for a native the handler cannot
--     record, and the handler then aborts with "nyi:native".

local FF = {}

return function(R)
	R.FF = FF
	--- The registry entry for native value `v`, or nil.
	function R.ffLookup(v) return FF[v] end
end

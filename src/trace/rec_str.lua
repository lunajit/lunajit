-- Recorder extension: string operations.
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.
-- CAT (multi-value concatenation, one SNEW allocation) is not recorded yet, so
-- it aborts with the opcode name like the old generic fallback.  String
-- indexing/length live in rec_tab.lua (TGETS/TSETS/LEN).

return function(R)
	R.op.CAT = function(J) R.fail("CAT") end
end

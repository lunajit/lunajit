-- Instruction fusion (pipeline step 6).
--
-- The contract allows exactly GCALL, TGETH2 and MOV2.  The acceptance rule is
-- a catalog benchmark showing at least a 5% gain with no variant regressing by
-- more than 2%.  None of the three patterns could be shown to clear that bar
-- in the phase-5 measurements, so none is emitted: the pass is a no-op rather
-- than code-size without evidence.  (The measurement to revisit this is a
-- per-pattern A/B of `just bench --platforms lj-rbo,lj-int --only
-- arith,loops,tables,calls`; the catalogue case ids and ratios are in the
-- phase-5 report.)
---
---@module "lj.opt.fuse"

local M = {}

function M.run(_) end

return M

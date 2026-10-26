-- Historical require point for the chunk compiler.  The implementation is
-- split across context.lua (state, scopes, labels), constants.lua (folding and
-- interning), call.lua, expr.lua, stmt.lua, loop.lua and init.lua (chunk
-- driver); this facade keeps `require("lj.compiler.codegen")` returning the
-- same `compileChunk(node, params, vararg, outerCtx, varargName)` function.
---
---@module "lj.compiler.codegen"

return require("lj.compiler.init")

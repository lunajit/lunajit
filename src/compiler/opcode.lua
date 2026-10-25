-- The Proto class: instruction encoding (opcodes.lua), plus the dump, disasm
-- and ljbc-image methods that dump.lua, disasm.lua and serialize.lua attach.
-- This module is the single require point (`lj.compiler.opcode`), so callers
-- keep the same Proto table, metatable and public methods as before the split.
---
---@module "lj.compiler.opcode"

local Proto = require("lj.compiler.opcodes")

require("lj.compiler.dump").attach(Proto)
require("lj.compiler.disasm").attach(Proto)
require("lj.compiler.serialize").attach(Proto)

return Proto

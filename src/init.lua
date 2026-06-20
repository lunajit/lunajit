local VM = require("lj.interpreter.vm")
local Lib = require("lj.lib")

local vm = VM.new()
Lib.load(vm)

print("Result:", vm:doString("local x = 1 + 2 * 3; return x"))

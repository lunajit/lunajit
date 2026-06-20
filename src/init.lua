local util = require("lj.util")

local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local display = require("lj.compiler.display")

local src = "local x = 1; local y = 2"
print(display(parse(lex(src), src)))

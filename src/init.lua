---@alias Span { [1]: integer, [2]: integer }

local util = require("lj.util")

local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local display = require("lj.compiler.display")

print(display(parse(lex("local x = 1; local y = 2"))))

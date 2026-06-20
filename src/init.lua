local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local run = require("lj.interpreter.vm")

local src = "local x = 1 + 2 * 3; return x"
local ast = parse(lex(src), src)
local chunk = compile(ast)
print("Result:", run(chunk))

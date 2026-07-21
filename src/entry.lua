-- entry.lua — Compiler entry point for the C VM.
-- Reads __src (set by main.c), compiles it to binary, and passes
-- the bytecode back to C via __exec_bytecode for execution.

local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local dumpBinary = require("lj.compiler.binary")

local proto = compile(parse(lex(__src), __src))
local bytecode = dumpBinary(proto)
__exec(bytecode)

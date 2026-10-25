-- Chunk compiler: creates the Proto and its context, lays out parameters and
-- the vararg table, compiles the root block, and resolves pending jumps.
-- This module also wires the two cross-module recursions once:
--   expr <-> call (compileExpr), expr <-> init (compileChunk),
--   stmt <-> loop (compileStmt).
---
---@module "lj.compiler.init"

local Proto = require("lj.compiler.opcode")
local context = require("lj.compiler.context")
local call = require("lj.compiler.call")
local expr = require("lj.compiler.expr")
local stmt = require("lj.compiler.stmt")
local loop = require("lj.compiler.loop")
local optimize = require("lj.compiler.optimize")

local PACK = context.PACK
local makeContext = context.makeContext
local allocReg = context.allocReg
local markReg = context.markReg
local applyPatches = context.applyPatches

---@param node Node
---@param params? string[]  function parameter names
---@param vararg? boolean    whether the function accepts varargs
---@param outerCtx? lj.Codegen.Context  enclosing scope for upvalue resolution
---@param varargName? string  name for the packed vararg table, if any
---@return lj.Proto?
local function compileChunk(node, params, vararg, outerCtx, varargName)
	assert(node.type == "block", "codegen root must be a block")
	-- Empty top-level programs return nil, but functions always produce a chunk.
	if #node.body == 0 and params == nil then
		return nil
	end

	local chunk = Proto.new()
	chunk.numParams = params and #params or 0
	chunk.hasVararg = vararg or false
	chunk.upvalues = {} -- list: positive = outer reg, negative = outer upvalue index
	local ctx = makeContext(chunk)
	ctx.outerCtx = outerCtx
	-- Spans are offsets into the chunk's source; nested functions share it.
	ctx.src = outerCtx and outerCtx.src or node.src or ""
	ctx.capturedRegs = {} -- reg -> true for locals captured by inner functions
	ctx.uvMap = {}        -- name -> upvalue index for locals captured as upvalues

	if params then
		for i, name in ipairs(params) do
			ctx.locals[name] = i
		end
		ctx.regCount = #params + 1
		markReg(ctx)
		ctx.liveTop = ctx.regCount
		if varargName then
			local varargReg = allocReg(ctx)
			ctx.chunk:vararg(varargReg, PACK)
			ctx.locals[varargName] = varargReg
			ctx.constLocals[varargName] = true
			ctx.liveTop = ctx.regCount
		end
	end

	stmt.compileBlock(ctx, node)

	-- Every chunk ends with a RETURN so the VM terminates.
	chunk:ret(0, 0)

	-- The number of registers this chunk can touch; the VM clears only these.
	chunk.numRegs = ctx.maxReg

	-- Registers an inner proto captured are observable through their upvalue
	-- cell, so the peephole pass must not fold stores to them.  Compile-time
	-- only: never serialized.
	chunk.captured = ctx.capturedRegs

	applyPatches(ctx)

	-- Run once, at the top of the proto tree: the pass recurses into the nested
	-- protos held in the constants.
	if outerCtx == nil then optimize.optimizeChunk(chunk) end

	return chunk
end

call.setup({ compileExpr = expr.compileExpr })
expr.setup({ compileChunk = compileChunk })
loop.setup({ compileStmt = stmt.compileStmt })

return compileChunk

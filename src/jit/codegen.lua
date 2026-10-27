-- jit.codegen — the facade over the JIT's compile pipeline.  The pipeline
-- lives in the sibling modules: analysis.lua builds a plan (call facts,
-- register/flag facts, branch fusion, frame layout, region proofs) and the
-- emit modules turn that plan into machine code.  This file only keeps the
-- runtime-helper cache and the public `compileProto` entry point
-- (UNITS.md U18).

local ffi = require("ffi")
local reflect = require("lj.jit.reflect")
local ptrU64 = reflect.ptrU64
local analysis = require("lj.jit.analysis")
local expand = require("lj.jit.expand")
local emit = require("lj.jit.emit")

local onLj = type(ffi) == "table" and type(ffi.lib) == "function"

local nativeRt
local runtimeHelpers
local function runtime()
	if runtimeHelpers ~= nil then return runtimeHelpers or nil end
	if not onLj or type(nativeRt) ~= "function" then runtimeHelpers = false return nil end
	local t = nativeRt()
	runtimeHelpers = {
		-- frame budget / bail resume / region capture guard (vm/jitcall.c)
		-- Release fast path: the stack charge is inlined in the emitted
		-- prologue/epilogue; only the overflow path calls the VM.
		stacktop = ptrU64(t.stacktop), stacklimit = ptrU64(t.stacklimit),
		overflow = ptrU64(t.overflow),
		enter = ptrU64(t.enter), leave = ptrU64(t.leave),
		captured = ptrU64(t.captured), refresh = ptrU64(t.refresh),
		resume = ptrU64(t.resume),
		-- Present only in sanitizer builds (see vm/jit_natives.c).
		frameenter = t.frameenter and ptrU64(t.frameenter) or nil,
		frameleave = t.frameleave and ptrU64(t.frameleave) or nil,
		gettab = ptrU64(t.gettab), settab = ptrU64(t.settab),
		newtab = ptrU64(t.newtab), concat = ptrU64(t.concat),
		len = ptrU64(t.len), pow = ptrU64(t.pow),
		globals = ptrU64(t.globals), str = ptrU64(t.str),
		mmname = ptrU64(t.mmname),
		profenabled = ptrU64(t.profenabled),
		call = ptrU64(t.call), vararg = ptrU64(t.vararg),
		vpack = ptrU64(t.vpack), setlist = ptrU64(t.setlist),
		setlistk = ptrU64(t.setlistk),
		newrec = ptrU64(t.newrec),
		closure = ptrU64(t.closure), close = ptrU64(t.close),
		ptrbox = ptrU64(t.ptrbox), strbox = ptrU64(t.strbox),
		boxi64 = ptrU64(t.boxi64), boxu64 = ptrU64(t.boxu64),
		ptrboxof = ptrU64(t.ptrboxof),
	}
	return runtimeHelpers
end

local M = {}

--- Compiles `proto` (or one of its loop regions) to code plus its constant
--- blob.
---@param proto lj.jit.Proto
---@param region? table  { lo, hi }
---@param closure? function  the interpreted fallback, for call inlining
---@param live? table  { regs, nregs, args } the live frame the hot trigger fed
---   (see reflect.liveRegister); read-only and valid only during this call
---@return string code, string consts
function M.compileProto(proto, region, closure, live)
	-- Host/unit-test protos come straight from the image reader; the live VM
	-- path already expanded its reflected copy.  Expanding here makes both
	-- paths see only the historical op pairs.
	proto.ops, proto.opCount = expand.ops(proto.ops, proto)
	return emit.compile(analysis.analyze(proto, region, closure, runtime(), live))
end

function M.setNativeRt(rt)
	nativeRt = rt
end

return M

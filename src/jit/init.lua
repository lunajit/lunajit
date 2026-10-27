-- jit — the method JIT: compiles a chunk's bytecode straight to x86-64
-- machine code (docs/jit.md: stage 2 leaf arithmetic, stage 3 loops and
-- foreign calls). This file is the public API and the hot triggers; the
-- executable memory and callable struct live in exec.lua. The compiler
-- itself lives in the sibling modules — opcode.lua (op data), bytecode.lua
-- (ljbc decoding), reflect.lua (live-VM reflection and foreign-call plans),
-- codegen.lua (the facade), analysis/ (the compile plan) and emit/ (machine
-- code generation).
--
-- jit.compile(src) takes chunk source (or an ljbc image) and returns a
-- callable struct cdata. The VM's call() recognizes the struct type (the
-- first ffi.jitbind registers it) and runs the machine code directly; when
-- the code bails out (a guard fails) the call falls back to the interpreted
-- closure, which re-runs the whole call — always safe here because the
-- supported subset has no observable side effects.
--
-- Supported subset: MOVE, LOADK of number/boolean/nil/string constants,
-- VARARG (fixed, dynamic, and packing), all of the arithmetic (ADD/SUB/MUL/
-- DIV/IDIV/MOD/POW) and bitwise (BAND/BOR/BXOR/BNOT/SHL/SHR/SAR) ops, UNM,
-- NOT, EQ, LT, JMP, JF, FPREP/FLOOP (numeric for), RET (fixed and dynamic),
-- CLOSURE/GETUPV/SETUPV/CLOSE (upvalues), SETLIST, and every form of CALL:
-- a call to a bound foreign function with a marshalable signature becomes a
-- bare SysV call to its address with type checks (the stdlib's math library
-- is exactly that, so `math.floor(x)` is a guard, one movsd, and one call
-- to libc; POW likewise becomes a bare call to libm's pow), and anything
-- else becomes a call back into the VM's call() through the jitRtCall
-- helper, so no call shape is a compile error. Typed foreign calls are
-- planned once per function and cached. On the lj VM only,
-- GETTAB/SETTAB/NEWTAB/CONCAT/LEN also
-- compile to bare calls into the VM's own runtime helpers (the jitRt*
-- functions in vm/interp.c, whose addresses the jit.rt native publishes).
-- Those helpers allocate, intern strings, run metamethods, and raise
-- errors exactly like the interpreter, because they are the same code the
-- interpreter's op cases call; a collection triggered under them stays
-- safe because the GC scans the C stack conservatively and the generated
-- code's register slots live in an ordinary stack frame on it. Anything
-- else is a compile error ("jit: unsupported op ...").  That includes B3's
-- fused generic-for pair (TFORCALL/JNIL): a proto that contains one is
-- refused at both tiers and runs interpreted, where the fused iteration is
-- the faster path anyway.  Numeric-for regions in the same proto still
-- compile on their own.
--
-- jit.watch(src, n) is the compilation counter: it interprets a chunk for
-- its first n - 1 calls and compiles it on call n (stage 3's "compile a
-- function after N calls"; loop-edge counters are a later refinement).
--
-- The ljbc decoding and the code generation have no dependencies beyond the
-- assembler and also run on the host toolchain, which is how the unit tests
-- execute generated code. Call inlining needs the lj ffi (ffi.addr) and
-- therefore only happens on the lj VM, as does jit.compile itself.

local opcode = require("lj.jit.opcode")
local Op, NAMES = opcode.Op, opcode.NAMES
local bytecode = require("lj.jit.bytecode")
local readChunk = bytecode.readChunk
local reflect = require("lj.jit.reflect")
local peek4, peekPtr, reflectProto = reflect.peek4, reflect.peekPtr, reflect.reflectProto
local codegen = require("lj.jit.codegen")
local compileProto = codegen.compileProto
local exec = require("lj.jit.exec")
local expand = require("lj.jit.expand")
local ffi = require("ffi")

local M = {}

-- ============================================================================
-- Profiler bridge (LJ_PROFILE=1)
-- ============================================================================

-- jit.on()/jit.off(): the VM publishes the natives on the `jit` global
-- before this module loads (see openLibs); the bundle then replaces the
-- global with this module, so capture them here. Off turns off both the hot
-- counters and dispatch into already-compiled machine code, for
-- before/after benchmark comparisons. `_prof` (a boolean the VM set when
-- LJ_PROFILE is on) switches the compile-failure recorder on.
local nativeOn, nativeOff, nativeRt, nativeProf
local failures   -- compile failures (the JIT's NYI paths), for the report
local recordFail
do
	local g = type(jit) == "table" and jit or nil
	if g and g.version == nil then   -- not LuaJIT's own jit table (host toolchain)
		nativeOn, nativeOff, nativeRt, nativeProf = g.on, g.off, g.rt, g._prof
	end
end
if nativeProf then failures = {} end
-- The code generator resolves the jitRt* helper addresses through jit.rt.
codegen.setNativeRt(nativeRt)

-- Records a compile failure for the profiler's report: the chunk name (the
-- proto's srcName, a NUL-terminated C string at offset 72 of the Proto,
-- vm/value.h) and the reason. Only when LJ_PROFILE is set.
recordFail = function(base, where, err)
	if not failures then return end
	local p = ffi.cast(ffi.ptr(ffi.u8), base)
	local src = ffi.cast(ffi.ptr, ffi.cast(ffi.ptr(ffi.u64), p + 72)[0])
	local name = ffi.cast(ffi.u64, src) == 0 and "?" or ffi.string(src)
	failures[#failures + 1] = name .. where .. ": " .. tostring(err)
end

-- The VM's profiler report reads this table at exit (profPrint in vm/prof.c).
M._failures = failures

-- ============================================================================
-- Executable memory and the callable struct (lj VM only)
-- ============================================================================

-- Only lj's ffi has ffi.lib; under a foreign Lua (the host toolchain) the
-- module still loads, but only the pure half (the sibling modules) is
-- usable.
local onLj = type(ffi) == "table" and type(ffi.lib) == "function"

-- The Proto slots the VM reads to decide whether a proto or one of its loops
-- is compiled (vm/value.h): jit@80 for a whole function, region@88 and
-- region2@104 for the two hot loops. The VM sets them itself from _hot's and
-- _hotloop's return value, so these writes are redundant on that path; they
-- make a direct jit._hot / jit._hotloop call work too, and the GC traces all
-- three slots, so the cdata stays alive.
local JIT_SLOT, REGION_SLOT, REGION2_SLOT = 80, 88, 104

-- The live frame (J1): the VM's hot triggers pass the interpreter's register
-- base and its length after the compile arguments, as raw addresses.  They are
-- read-only and valid only while the trigger call is running, so they are
-- packaged into the compile plan (analysis's plan.live) and read through
-- reflect.liveRegister.  LJ_NOREGFEEDBACK=1 drops them on this side too; the
-- VM already stops feeding them (vm/jithot.c), which is the bisection knob.
local noRegFeedback = os.getenv("LJ_NOREGFEEDBACK") ~= nil

---@param regs any   the raw register-array address, or nil
---@param nregs any  its length
---@param args boolean  true: `regs` is a call's argument vector, not R
---@return table|nil live  { regs, nregs, args }
local function liveFrame(regs, nregs, args)
	if noRegFeedback or type(regs) ~= "number" or regs == 0 then return nil end
	if type(nregs) ~= "number" or nregs < 0 then return nil end
	return { regs = regs, nregs = nregs, args = args }
end

-- ============================================================================
-- Self-compilation (LJ_SELFJIT=1)
-- ============================================================================
-- The JIT compiler is itself interpreted Lua, and its compile cost is
-- dominated by the assembler's byte emitters.  With LJ_SELFJIT=1 the
-- assembler's hottest helpers are eagerly compiled to machine code on the
-- first jit compile, so the compiler's own inner loop runs jitted.
--
-- Recursion is avoided two ways.  The eager compiles run outside any
-- jitCompiling window (the VM sets that flag only around hot-triggered
-- compiles), and while a compile runs the VM resets hot counters instead
-- of recursing (jitCompiling in vm/interp.c), so the helpers' own hot
-- triggers can never re-enter the compiler.  The proto->jit wiring that
-- makes the compiled helpers dispatch is done by _hot itself (wireJit
-- above), the same write the VM's hot trigger performs.
--
-- Off by default: each helper costs ~0.5-1ms to compile, so the feature
-- only pays off for processes that compile many chunks (a long-running
-- program, a build tool) — never for a one-shot benchmark.  LJ_SELFJIT is
-- read through libc's getenv, since the stdlib's os has no getenv.
local SELFJIT_TARGETS = {
	-- byte emission and encoding (the innermost hot path)
	"u8", "un", "rx", "rex", "mform", "modrm", "rn", "fits8", "fits32", "pos",
	-- the data-movement and ALU emitters
	"mov", "load", "store", "storel", "loadb", "loadl", "loadsd", "storesd",
	"movsd", "movsxd", "add", "sub", "band", "bor", "bxor", "cmp", "test",
	"bnot", "neg", "inc", "sar", "shl", "shr", "cvtsi2sd", "cvttsd2si",
	"cvtsd2ss", "cvtss2sd", "roundsd", "ucomisd", "addsd", "subsd", "mulsd",
	"divsd", "push", "pop", "ret", "call", "label", "je", "jne", "jmp", "jl",
	"jle", "jb", "jbe", "jae", "jp", "js", "jg", "jge",
}
local selfJit, selfJitDone = false, false
do
	local getenvPtr
	if onLj then
		local ok, ec = pcall(ffi.lib, "c", { getenv = ffi.fn({ ffi.str }, ffi.ptr) })
		if ok then getenvPtr = ec.getenv end
	end
	if getenvPtr then
		-- getenv returns a NULL cdata (not Lua nil) when the variable is
		-- unset, and ffi.string(NULL) is nil — distinguish the two.
		local v = getenvPtr("LJ_SELFJIT")
		if v ~= nil then
			local s = ffi.string(v)
			selfJit = s ~= nil and s ~= "" and s ~= "0"
		end
	end
end
local function maybeSelfJit()
	if selfJitDone or not selfJit or not onLj then return end
	selfJitDone = true   -- one attempt; failures stay interpreted
	local asm = require("lj.asm")
	for i = 1, #SELFJIT_TARGETS do
		local fn = asm[SELFJIT_TARGETS[i]]
		if type(fn) == "function" then M._hot(fn, false) end
	end
end

--- Reports a failed compile: the debug trace and the profiler's failure list.
--- The hot triggers return its result, so a failed compile stays interpreted.
---@param protoAddr any
---@param where string
---@param err any
---@return nil
local function compileFailed(protoAddr, where, err)
	if M.debug then io.stderr:write("jit: ", tostring(err), "\n") end
	recordFail(protoAddr, where, err)
	return nil
end

-- Self-compilation (LJ_SELFJIT=1 above) replaces an earlier attempt wired
-- into the emitters' own protos that was reverted: the compiled emitters
-- bailed on their type(x) chains and produced garbage once they ran, and
-- the compile-side win was nil.  The two blockers are gone — the garbage
-- was the VM's lossy cdata equality (L_EQ coercing u64 to double; fixed in
-- reflect.lua's table probe) and the missing proto->jit wiring (wireJit
-- above); machine EQ now lands — but the measured economics are the same:
-- the emitters are a small slice of a compile, so even a heavy 120-compile
-- run loses to the ~15ms one-time self-compile cost.  The capability is
-- kept for when the codegen's per-op dispatch is split into units small
-- enough to compile.

--- Compiles chunk source (or an ljbc image) to machine code and returns it
--- as a callable value. Calls run the machine code; a guard failure bails
--- out to an interpreted copy of the chunk.
---@param src string
---@return cdata
function M.compile(src)
	if not onLj then error("jit.compile only works on the lj VM", 0) end
	exec.setup()
	if type(src) ~= "string" then error("jit.compile expects a source string or an ljbc image", 0) end
	local bc = src
	if bc:sub(1, 4) ~= "ljb2" and bc:sub(1, 4) ~= "ljb3" then
		local err
		bc, err = loadbc(src, "=(jit)")
		if not bc then error(err, 0) end
	end
	local proto = readChunk(bc)
	local ops, _, rev = expand.ops(proto.ops, proto)
	proto.ops, proto.opCount, proto.bailRev = ops, #ops, rev
	local fallback = assert(load(bc, "=(jit)"))
	local f = exec.newMachine(proto, fallback, nil)
	-- Publish the struct like the hot trigger does: the bail-resume path finds
	-- its bail counter through the closure's proto, and jit.iscompiled(fallback)
	-- must agree with a compiled closure either way.
	exec.publish(peekPtr(ffi.addr(fallback), 16), JIT_SLOT, f)
	return f
end

--- The VM's hot-call trigger (see jitHot in vm/interp.c): compiles the hot
--- closure's proto and returns the callable jit struct, with the closure as
--- the interpreted fallback. Returns nil when the proto is outside the
--- supported subset — the VM then blacklists it and stays interpreted.
--- The Closure layout is in vm/value.h; the proto pointer sits at offset 16.
---
--- `regs`/`nregs` are the live frame the VM feeds (J1): the call's argument
--- vector when `fromLoop` is false, the loop's register base when it is true.
--- They are for read-only reflection during this compile only (see
--- reflect.liveRegister), and nil when the VM is not feeding them
--- (LJ_NOREGFEEDBACK=1) or on a direct call.
---@param closure function
---@param fromLoop boolean
---@param regs? number
---@param nregs? number
---@return cdata?
function M._hot(closure, fromLoop, regs, nregs)
	if os.getenv("LJ_JITDEBUG") then M.debug = true end
	if not onLj then return nil end
	maybeSelfJit()
	local protoAddr
	local ok, fn = pcall(function()
		exec.setup()
		protoAddr = peekPtr(ffi.addr(closure), 16)
		local proto = reflectProto(protoAddr)
		-- The reverse map lets a whole-function guard bail return the original
		-- bytecode pc: the interpreter resumes at the owning op instead of
		-- replaying the function (see runResume).
		local ops, _, rev = expand.ops(proto.ops, proto)
		proto.ops, proto.opCount, proto.bailRev = ops, #ops, rev
		if M.debug then
			io.stderr:write("jit: hot fromLoop=", tostring(fromLoop), " params=", proto.numParams, " upvals=", proto.numUpvals, " ops=", #proto.ops, "\n")
			for i = 1, #proto.ops do
				local o = proto.ops[i]
				io.stderr:write("  ", i, " ", NAMES[o[1]] or o[1], " ", o[2], " ", o[3], " ", o[4], "\n")
			end
			io.stderr:write("  consts: ")
			for i = 1, #proto.consts do
				if proto.strs[i] then io.stderr:write(i, "=str[", proto.strs[i], "] ") end
			end
			io.stderr:write("\n")
		end
		local f = exec.newMachine(proto, closure, nil,
			liveFrame(regs, nregs, not fromLoop))
		exec.publish(protoAddr, JIT_SLOT, f)
		return f
	end)
	if ok then return fn end
	return compileFailed(protoAddr, " (function)", fn)
end
--- numeric for-loop whose FLOOP is at floopPc (1-based) into a machine-code
--- region and returns it as a jit struct. The VM enters the region on the
--- loop's back-edge (on-stack replacement); the region runs the loop to
--- completion and hands control back to the interpreter right after the
--- loop, so ops outside the loop (calls, prints, ...) need no support.
--- `regs`/`nregs` are the live interpreter frame (J1): register base R and
--- the frame's register count.  The compile sees them read-only through
--- reflect.liveRegister; they are nil under LJ_NOREGFEEDBACK=1 or on a
--- direct call.
--- Returns nil when the loop is outside the supported subset.
---@param closure function
---@param floopPc number
---@param regs? number
---@param nregs? number
---@return cdata?
function M._hotloop(closure, floopPc, regs, nregs)
	if os.getenv("LJ_JITDEBUG") then M.debug = true end
	-- LJ_NOREGION=1 refuses every region: the bisection knob that tells a
	-- region-JIT bug from a whole-function one (see docs/jit.md).
	if os.getenv("LJ_NOREGION") then return nil end
	if not onLj then return nil end
	maybeSelfJit()
	local protoAddr
	-- The VM's region slots are filled in first-fit order: an empty slot 1, then
	-- slot 2, then no compile at all (jitHotLoop in vm/interp.c). So the first
	-- region this proto compiles belongs in region@88 and the second in
	-- region2@104, and re-compiling the same loop must land back in the slot it
	-- already owns or the VM would stop recognising it.
	local insideFirstRegion
	local ok, fn = pcall(function()
		exec.setup()
		protoAddr = peekPtr(ffi.addr(closure), 16)
		local proto = reflectProto(protoAddr)
		local originalOp = proto.ops[floopPc]
		local ops, pcMap, bailMap = expand.ops(proto.ops, proto)
		proto.ops, proto.opCount = ops, #ops
		-- The VM's regionPc and the region's success continuation are in the
		-- original bytecode's pc space; expansion changed only the JIT's view.
		local originalHi = floopPc
		local raw = ffi.cast(ffi.ptr(ffi.u8), protoAddr)
		-- Slot 1 holds an object (its high byte is 0xFF) once the first
		-- region has been compiled; slot 2 is still NIL or was just
		-- blacklisted to FALSE when this is the second compile.
		insideFirstRegion = raw[REGION_SLOT + 7] ~= 0xFF
		local hi = pcMap[originalHi] or originalHi
		-- ADDLOOP expands into ADD + FFLOOP; the region edge is the FFLOOP.
		if originalOp and originalOp[1] == Op.ADDLOOP then hi = hi + 1 end
		local lo
		local ins = ops[hi]
		if not ins then error("jit: not a loop edge", 0) end
		-- ADDLOOP folds its back edge into the accumulator add, so the VM
		-- reports the fused pc as the hot edge.  Expanded, that pc is the ADD
		-- and the FFLOOP it stands for is the next instruction.
		if ins[1] == Op.ADD and ops[hi + 1] and ops[hi + 1][1] == Op.FFLOOP then
			hi = hi + 1
			ins = ops[hi]
		end
		if ins[1] == Op.FLOOP or ins[1] == Op.FFLOOP then
			-- The FLOOP jumps back to the body's first op; the FPREP precedes
			-- it and skips to hi + 1 when the range is empty.
			lo = hi + ins[3]
			if lo < 1 or ops[lo][1] ~= Op.FPREP or ops[lo][3] ~= hi - lo then
				error("jit: no matching FPREP for the FLOOP", 0)
			end
		elseif ins[1] == Op.JMP and ins[3] < 0 then
			-- A while/repeat back edge: an unconditional backwards jump.  The
			-- region is the loop body, from the jump's target through the jump
			-- itself, and the jump target is where a region entry resumes.
			-- This is the same shape the for-loop region uses, so the loop
			-- gets the same treatment: no per-op guards, and the body runs to
			-- completion in machine code.
			lo = hi + 1 + ins[3]
			if lo < 1 or lo > hi then error("jit: backwards jump out of range", 0) end
			-- A jump out of the body must leave the loop, or bailling back to
			-- `lo` would re-run work instead of resuming after it.
			for k = lo, hi - 2 do
				local o = ops[k]
				if o[1] == Op.JMP then
					local t = k + 1 + o[3]
					if t ~= hi + 1 and (t < lo or t > hi) then
						error("jit: a jump out of the loop body is not supported in a region", 0)
					end
				elseif o[1] == Op.JF then
					local t = k + 1 + o[3]
					if t ~= hi + 1 and (t < lo or t > hi) then
						error("jit: a jump out of the loop body is not supported in a region", 0)
					end
				elseif o[1] == Op.RET then
					error("jit: a return inside the loop body is not supported in a region", 0)
				end
			end
		else
			error("jit: not a loop edge", 0)
		end
		if M.debug then
			io.stderr:write("jit: hotloop lo=", lo, " hi=", hi, " params=", proto.numParams, " upvals=", proto.numUpvals, " ops=", #proto.ops, "\n")
			for i = lo, hi do
				local o = proto.ops[i]
				io.stderr:write("  ", i, " ", NAMES[o[1]] or o[1], " ", o[2], " ", o[3], " ", o[4], "\n")
			end
		end
		local live = liveFrame(regs, nregs, false)
		-- Test seam: a region compile can observe the live receiver/registers.
		-- The compiler itself reads them from plan.live (analysis), and the
		-- hook sees exactly what the VM fed it.
		if M._regionProbe then
			M._regionProbe(closure, floopPc, live and live.regs, live and live.nregs)
		end
		local f = exec.newMachine(proto, closure,
			{ lo = lo, hi = hi, exit = originalHi + 1, bail = bailMap }, live)
		exec.publish(protoAddr, insideFirstRegion and REGION_SLOT or REGION2_SLOT, f)
		return f
	end)
	if ok then return fn end
	return compileFailed(protoAddr, " (loop pc " .. floopPc .. ")", fn)
end

--- True when jit.compile produced this value, or — for a closure — when its
--- proto's hot trigger compiled it (the proto's jit/region/region2 slots at
--- offsets 80/88/104, see vm/value.h, then hold the jit struct cdata instead
--- of NIL/FALSE).
---@return boolean
function M.iscompiled(fn)
	if exec.known(fn) then return true end
	if not onLj or type(fn) ~= "function" then return false end
	local base = ffi.addr(fn)
	if peek4(base, 0) % 256 ~= 2 then return false end   -- O_CLO
	-- The closure's proto pointer sits at offset 16 (vm/value.h); an object
	-- Value is SIGN|QNAN|ptr48, so its top byte is 0xFF (NIL and FALSE are
	-- QNAN|1 / QNAN|2 with a 0x7F top byte).
	local proto = peekPtr(base, 16)
	local v = ffi.cast(ffi.ptr(ffi.u8), proto)
	return v[80 + 7] == 0xFF or v[88 + 7] == 0xFF or v[104 + 7] == 0xFF
end

--- Turns the JIT on (the default; LJ_NOJIT starts it off).
function M.on() if onLj and nativeOn then nativeOn() end end

--- Turns the JIT off: no hot compilation, and compiled functions run their
--- interpreted fallback.
function M.off(fn) if onLj and nativeOff then nativeOff(fn) end end

--- The compilation counter (stage 3): returns a wrapper that interprets the
--- chunk for its first n - 1 calls and compiles it on call n, so a hot
--- function starts paying its compile cost only once it is known hot.
--- A chunk that fails to compile stays interpreted.
---@param src string  chunk source or an ljbc image
---@param n? number   the call that compiles (default 16)
---@return function
function M.watch(src, n)
	if not onLj then error("jit.watch only works on the lj VM", 0) end
	local budget = n or 16
	local compiled, failed
	local fallback = assert(load(src, "=(jit.watch)"))
	return function(...)
		if compiled then return compiled(...) end
		if not failed then
			budget = budget - 1
			if budget <= 0 then
				failed = true   -- one compile attempt; failure blacklists
				local ok, f = pcall(M.compile, src)
				if ok then compiled = f return compiled(...) end
			end
		end
		return fallback(...)
	end
end

-- ============================================================================
-- Exposed for the tests running on the host toolchain.
-- ============================================================================

M._decode = readChunk
M._compileProto = compileProto
M._op = Op
M._selfjit = maybeSelfJit

return M

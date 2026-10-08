-- jit — the method JIT: compiles a chunk's bytecode straight to x86-64
-- machine code (docs/jit.md: stage 2 leaf arithmetic, stage 3 loops and
-- foreign calls). This file is the entry point: executable memory, the
-- callable struct, and the public API. The compiler itself lives in the
-- sibling modules — opcode.lua (op data), bytecode.lua (ljbc decoding),
-- reflect.lua (live-VM reflection and foreign-call plans), codegen.lua
-- (machine-code generation).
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
-- else is a compile error ("jit: unsupported op ...").
--
-- jit.watch(src, n) is the compilation counter: it interprets a chunk for
-- n calls and then compiles it (stage 3's "compile a function after N
-- calls"; loop-edge counters are a later refinement).
--
-- The ljbc decoding and the code generation have no dependencies beyond the
-- assembler and also run on the host toolchain, which is how the unit tests
-- execute generated code. Call inlining needs the lj ffi (ffi.addr) and
-- therefore only happens on the lj VM, as does jit.compile itself.

local opcode = require("lj.jit.opcode")
local Op, NAMES, DST = opcode.Op, opcode.NAMES, opcode.DST
local bytecode = require("lj.jit.bytecode")
local readChunk = bytecode.readChunk
local reflect = require("lj.jit.reflect")
local peek4, peekPtr, reflectProto = reflect.peek4, reflect.peekPtr, reflect.reflectProto
local peekStr = reflect.peekStr
local objectValueU64 = reflect.objectValueU64
local codegen = require("lj.jit.codegen")
local compileProto = codegen.compileProto
local ffi = require("ffi")

-- Code generation and the executable-memory sizing run when user code may
-- have shadowed the math library; capture the unshadowed functions at load
-- time, before any user code runs.
local ceil = math.ceil

--- Which comparisons can compile to a compare-and-branch (see codegen's LT/LE
--- case).  `if x < y then` is LT/LE followed by a JF on the value the
--- comparison just wrote, so the boolean exists only for that test; when
--- nothing can observe it afterwards the pair compiles to a compare and a
--- branch.
---
--- The proof is one pass: the comparison's destination must be written by that
--- comparison and by nothing else, and read by the JF and by nothing else.
--- Then the boolean cannot escape -- no other op can see it, no upvalue can
--- (registers a sub-proto captures are excluded), and nothing can jump straight
--- to the JF.  An earlier version used a liveness fixpoint; it was correct and
--- cost more than the fusion saved, so what is left is this.
---
--- Everything is done with arrays indexed by register, reused between calls, so
--- the analysis allocates nothing and never walks a table with `pairs` (a
--- traversal can cycle forever on a table whose key sits in both array and
--- hash -- docs/jit.md, "A pairs loop that never ends").  It lives here rather
--- than in codegen because compileProto is at Lua's 60-upvalue ceiling there.
local cmpWpc, cmpRpc = {}, {}      -- register -> the pc that wrote / read it
local cmpWcnt, cmpRcnt = {}, {}    -- how many pcs did
local cmpTouched = {}              -- registers this call has used, to reset

local function cmpReset()
	for i = 1, #cmpTouched do
		local r = cmpTouched[i]
		cmpWpc[r] = nil
		cmpRpc[r] = nil
		cmpWcnt[r] = nil
		cmpRcnt[r] = nil
	end
	cmpTouched[1] = nil
end

local function cmpNote(r, pc, write)
	if write then
		if cmpWpc[r] == nil then
			cmpWpc[r] = pc
			cmpWcnt[r] = 1
			cmpTouched[#cmpTouched + 1] = r
		else
			cmpWcnt[r] = cmpWcnt[r] + 1
		end
	else
		if cmpRpc[r] == nil then
			cmpRpc[r] = pc
			cmpRcnt[r] = 1
			cmpTouched[#cmpTouched + 1] = r
		else
			cmpRcnt[r] = cmpRcnt[r] + 1
		end
	end
end

---@param proto lj.jit.Proto
---@param first number
---@param last number
---@return table?  pcs of JF ops that must not be emitted, as a dense array
local function compareBranches(proto, first, last)
	if os.getenv("LJ_NOCMPBRANCH") then return nil end
	local ops, consts = proto.ops, proto.consts
	local nops = #ops
	cmpReset()
	-- Ops whose operands are exactly their reads and whose destination is
	-- exactly their write.  A constant index counts as a false register, which
	-- only loses the fusion.
	local SIMPLE = {
		[Op.MOVE] = true, [Op.LOADK] = true, [Op.GETTAB] = true,
		[Op.GETFIELD] = true, [Op.SELF] = true, [Op.SETTAB] = true,
		[Op.SETFIELD] = true, [Op.NEWTAB] = true, [Op.LEN] = true,
		[Op.NOT] = true, [Op.UNM] = true, [Op.BNOT] = true,
		[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
		[Op.IDIV] = true, [Op.MOD] = true, [Op.POW] = true,
		[Op.ADDK] = true, [Op.SUBK] = true, [Op.MULK] = true,
		[Op.MODK] = true, [Op.BAND] = true, [Op.BOR] = true,
		[Op.BXOR] = true, [Op.SHL] = true, [Op.SHR] = true,
		[Op.SAR] = true, [Op.CONCAT] = true, [Op.EQ] = true,
		[Op.LT] = true, [Op.LE] = true, [Op.JMP] = true, [Op.JF] = true,
		[Op.GETUPV] = true, [Op.SETUPV] = true, [Op.VARARG] = true,
	}
	for j = 1, nops do
		local ins = ops[j]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		local dst = DST[op] and a or nil
		if op == Op.CALL then
			cmpNote(a, j, false)
			if b > 0 then for r = a + 1, a + b - 1 do cmpNote(r, j, false) end
			else return nil end
			if c > 0 then for r = a, a + c - 2 do cmpNote(r, j, true) end
			else return nil end
		elseif op == Op.RET then
			if b > 0 then for r = a, a + b - 2 do cmpNote(r, j, false) end
			else return nil end
		elseif op == Op.SETLIST then
			cmpNote(a, j, false) cmpNote(b, j, false)
			if c > 0 then for r = b, b + c - 2 do cmpNote(r, j, false) end
			else return nil end
		elseif op == Op.SETLISTK then
			cmpNote(a, j, false)
			for r = b, b + c - 1 do cmpNote(r, j, false) end
		elseif op == Op.VARARG then
			if b > 0 then for r = a, a + b - 2 do cmpNote(r, j, true) end
			else return nil end
		elseif op == Op.FPREP or op == Op.FLOOP or op == Op.FFLOOP then
			cmpNote(a, j, false) cmpNote(a + 1, j, false) cmpNote(a + 2, j, false)
			cmpNote(a, j, true) cmpNote(a + 1, j, true) cmpNote(a + 2, j, true)
		elseif op == Op.CLOSURE then
			-- A closure captures registers of this frame, and an upvalue reads
			-- one whenever the closure runs -- which is not bounded by program
			-- order, so a captured register must never be fused.  The sub-proto
			-- lists them, and vm/interp.c addresses them as `&slot0[-d]`, so an
			-- entry d > 0 *is* the enclosing register number.  A sub-proto that
			-- is not a live object (an ljbc image constant) turns the whole
			-- analysis off rather than guessing.
			local bytes = consts[ins[3]]
			if type(bytes) ~= "string" or #bytes < 8 then return nil end
			local addr = 0
			for i = 1, 6 do addr = addr + bytes:byte(i) * 2 ^ (8 * (i - 1)) end
			if addr == 0 then return nil end
			local head = peekStr(addr, 40)     -- numUpvals @20, upvals @32
			if #head < 40 then return nil end
			local n = head:byte(21) + head:byte(22) * 256
			if n > 0 then
				local ups = 0
				for i = 1, 6 do ups = ups + head:byte(32 + i) * 2 ^ (8 * (i - 1)) end
				if ups == 0 then return nil end
				local arr = peekStr(ups, 2 * n)
				if #arr < 2 * n then return nil end
				for k = 0, n - 1 do
					local d = arr:byte(2 * k + 1) + arr:byte(2 * k + 2) * 256
					-- Marked as "can be read at any time" by giving it a second
					-- reader, which no sole-reader proof can pass.
					if d > 0 and d < 32768 then cmpNote(d, 1, false) cmpNote(d, 1, false) end
				end
			end
			if dst then cmpNote(dst, j, true) end
		elseif op == Op.NEWREC then
			return nil            -- reads a register run the instruction does not size
		elseif SIMPLE[op] then
			for pos = 2, #ins do
				if pos ~= 2 or not dst then cmpNote(ins[pos], j, false) end
			end
			if dst then cmpNote(dst, j, true) end
		else
			return nil            -- an op this pass does not know: assume the worst
		end
	end
	-- Jump targets inside the compiled range: a JF something else can jump to
	-- has to test the register, not the comparison behind it.
	local targets = {}
	for j = first, last do
		local ins = ops[j]
		local op = ins[1]
		if op == Op.JMP or op == Op.JF or op == Op.FPREP or op == Op.FLOOP
			or op == Op.FFLOOP then
			local t = j + 1 + ins[3]
			if t >= first and t <= last + 1 then targets[t] = true end
		end
	end
	-- Two sets, and the difference between them is what the codegen is allowed
	-- to do with the boolean the comparison would have built.
	--
	-- `fused` is the proven case: the destination is written and read exactly
	-- once in the whole proto, so the boolean cannot be observed by anything --
	-- not by a later op, not by the interpreter after a bail, not by whatever
	-- runs after the range -- and the codegen drops it entirely.
	--
	-- `lax` is everything else that still has the shape: an LE/LT with the JF
	-- on its destination immediately behind it.  There the codegen folds the
	-- *branch* into the comparison and keeps the store, so the register file is
	-- left exactly as the interpreter would have left it and nothing needs
	-- proving.  This is the set that fires: the strict proof wants the
	-- destination written once in the whole proto, and the compiler reuses
	-- temporaries hard -- a scan loop writes the same register from a GETUPV, an
	-- ADD and the comparison itself -- so the strict form is rare and this one
	-- covers the loops it was written for.
	local lax = not os.getenv("LJ_NOLAXBRANCH")
	local fused, kept = {}, {}
	for i = first, math.min(last, nops) - 1 do
		local op = ops[i][1]
		if op == Op.LT or op == Op.LE then
			local a = ops[i][2]
			local jf = ops[i + 1]
			if jf and jf[1] == Op.JF and jf[2] == a and not targets[i + 1] then
				if cmpWcnt[a] == 1 and cmpWpc[a] == i
				   and cmpRcnt[a] == 1 and cmpRpc[a] == i + 1 then
					fused[#fused + 1] = i + 1
				elseif lax then
					kept[#kept + 1] = i + 1
				end
			end
		end
	end
	if #fused == 0 and #kept == 0 then return nil, nil end
	return fused, kept
end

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

local JitFn, C, MAP_FAILED

-- Every value jit.compile produced (directly or through jit._hot), for
-- jit.iscompiled.
local compiledFns = {}

-- Writes the boxed JitFn cdata into the proto's jit slot (offset 80,
-- vm/value.h) so every closure of the proto dispatches to the machine
-- code.  The VM's hot trigger (jitHot in vm/interp.c) does exactly this
-- with _hot's return value, so the write is redundant on that path; doing
-- it here makes direct jit._hot calls — the self-compiler below — work
-- too.  The GC traces Proto.jit, so the cdata stays alive.
local function wireJit(protoAddr, f)
	local boxed = objectValueU64(f)
	local slot = ffi.cast(ffi.ptr(ffi.u8), protoAddr) + 80
	local bp = ffi.cast(ffi.ptr(ffi.u8), ffi.addr(boxed) + 32)
	for i = 0, 7 do slot[i] = bp[i] end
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

local function setup()
	if C then return end
	C = ffi.lib("c", {
		mmap = ffi.fn({ ffi.ptr, ffi.u64, ffi.i32, ffi.i32, ffi.i32, ffi.i64 }, ffi.ptr),
		mprotect = ffi.fn({ ffi.ptr, ffi.u64, ffi.i32 }, ffi.i32),
		munmap = ffi.fn({ ffi.ptr, ffi.u64 }, ffi.i32),
	})
	MAP_FAILED = ffi.cast(ffi.ptr, -1)
	-- The layout is a contract with the VM (see callJit in vm/interp.c);
	-- the field order must not change.
	JitFn = ffi.struct({
		{ "code", ffi.ptr },      -- machine code with the jit calling convention
		{ "fallback", ffi.ptr },  -- the interpreted closure (written by ffi.jitbind, traced by the GC)
		{ "consts", ffi.ptr },    -- the constant Values the code loads
		{ "calls", ffi.i64 },     -- how often the machine code ran (written by the VM)
		{ "bails", ffi.i64 },     -- how often it bailed out (written by the VM)
	})
end

--- Copies code and constants onto one executable page.
---@return cdata page, number size, number constsOffset
local function exec(code, consts)
	local pad = #code % 8 == 0 and 0 or 8 - #code % 8
	local coff = #code + pad
	local size = ceil((coff + #consts) / 4096) * 4096
	local flags = ffi.os == "macos" and 0x1002 or 0x22   -- MAP_PRIVATE | MAP_ANONYMOUS
	local page = C.mmap(nil, size, 3, flags, -1, 0)      -- PROT_READ | PROT_WRITE
	if page == MAP_FAILED then error("jit: mmap failed", 0) end
	-- Fresh anonymous pages are zero-filled, so the alignment pad needs no
	-- explicit write; two copies instead of building one padded string.
	ffi.copy(page, code, #code)
	ffi.copy(page + coff, consts, #consts)
	if C.mprotect(page, size, 5) ~= 0 then error("jit: mprotect failed", 0) end   -- PROT_READ | PROT_EXEC
	return page, size, coff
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
	setup()
	if type(src) ~= "string" then error("jit.compile expects a source string or an ljbc image", 0) end
	local bc = src
	if bc:sub(1, 4) ~= "ljb2" then
		local err
		bc, err = loadbc(src, "=(jit)")
		if not bc then error(err, 0) end
	end
	local code, consts = compileProto(readChunk(bc))
	local page, size, coff = exec(code, consts)
	local fn = JitFn()
	fn.code = page
	fn.consts = page + coff
	local fallback = assert(load(bc, "=(jit)"))
	ffi.jitbind(fn, fallback)
	-- The finalizer closure keeps the page alive as long as the function
	-- and hands it back to the OS when the function dies.
	ffi.gc(fn, function() C.munmap(page, size) end)
	compiledFns[fn] = true
	return fn
end

--- The VM's hot-call trigger (see jitHot in vm/interp.c): compiles the hot
--- closure's proto and returns the callable jit struct, with the closure as
--- the interpreted fallback. Returns nil when the proto is outside the
--- supported subset — the VM then blacklists it and stays interpreted.
--- The Closure layout is in vm/value.h; the proto pointer sits at offset 16.
---@return cdata?
function M._hot(closure, fromLoop)
	if os.getenv("LJ_JITDEBUG") then M.debug = true end
	if not onLj then return nil end
	maybeSelfJit()
	local protoAddr
	local ok, fn = pcall(function()
		setup()
		protoAddr = peekPtr(ffi.addr(closure), 16)
		local proto = reflectProto(protoAddr)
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
		proto.cmpfuse, proto.cmpfuseB = compareBranches(proto, 1, #proto.ops)
		local code, consts = compileProto(proto, nil, closure)
		local page, size, coff = exec(code, consts)
		local f = JitFn()
		f.code = page
		f.consts = page + coff
		ffi.jitbind(f, closure)
		ffi.gc(f, function() C.munmap(page, size) end)
		compiledFns[f] = true
		wireJit(protoAddr, f)
		return f
	end)
	local ok, fn = pcall(function()
		setup()
		protoAddr = peekPtr(ffi.addr(closure), 16)
		local proto = reflectProto(protoAddr)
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
		proto.cmpfuse, proto.cmpfuseB = compareBranches(proto, 1, #proto.ops)
		local code, consts = compileProto(proto, nil, closure)
		local page, size, coff = exec(code, consts)
		local f = JitFn()
		f.code = page
		f.consts = page + coff
		ffi.jitbind(f, closure)
		ffi.gc(f, function() C.munmap(page, size) end)
		compiledFns[f] = true
		wireJit(protoAddr, f)
		return f
	end)
	if ok then return fn end
	if M.debug then io.stderr:write("jit: ", tostring(fn), "\n") end
	recordFail(protoAddr, " (function)", fn)
	return nil
end
--- numeric for-loop whose FLOOP is at floopPc (1-based) into a machine-code
--- region and returns it as a jit struct. The VM enters the region on the
--- loop's back-edge (on-stack replacement); the region runs the loop to
--- completion and hands control back to the interpreter right after the
--- loop, so ops outside the loop (calls, prints, ...) need no support.
--- Returns nil when the loop is outside the supported subset.
---@return cdata?
function M._hotloop(closure, floopPc)
	if os.getenv("LJ_JITDEBUG") then M.debug = true end
	-- LJ_NOREGION=1 refuses every region: the bisection knob that tells a
	-- region-JIT bug from a whole-function one (see docs/jit.md).
	if os.getenv("LJ_NOREGION") then return nil end
	if not onLj then return nil end
	maybeSelfJit()
	local protoAddr
	local ok, fn = pcall(function()
		setup()
		protoAddr = peekPtr(ffi.addr(closure), 16)
		local proto = reflectProto(protoAddr)
		local ops = proto.ops
		local hi = floopPc
		local lo
		local ins = ops[hi]
		if not ins then error("jit: not a loop edge", 0) end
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
		proto.cmpfuse, proto.cmpfuseB = compareBranches(proto, lo, hi)
		local code, consts = compileProto(proto, { lo = lo, hi = hi }, closure)
		local page, size, coff = exec(code, consts)
		local f = JitFn()
		f.code = page
		f.consts = page + coff
		ffi.jitbind(f, closure)
		ffi.gc(f, function() C.munmap(page, size) end)
		compiledFns[f] = true
		wireJit(protoAddr, f)
		return f
	end)
	local ok, fn = pcall(function()
		setup()
		protoAddr = peekPtr(ffi.addr(closure), 16)
		local proto = reflectProto(protoAddr)
		local ops = proto.ops
		local hi = floopPc
		local lo
		local ins = ops[hi]
		if not ins then error("jit: not a loop edge", 0) end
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
		proto.cmpfuse, proto.cmpfuseB = compareBranches(proto, lo, hi)
		local code, consts = compileProto(proto, { lo = lo, hi = hi }, closure)
		local page, size, coff = exec(code, consts)
		local f = JitFn()
		f.code = page
		f.consts = page + coff
		ffi.jitbind(f, closure)
		ffi.gc(f, function() C.munmap(page, size) end)
		compiledFns[f] = true
		wireJit(protoAddr, f)
		return f
	end)
	if ok then return fn end
	if M.debug then io.stderr:write("jit: ", tostring(fn), "\n") end
	recordFail(protoAddr, " (function)", fn)
	return nil
end
--- numeric for-loop whose FLOOP is at floopPc (1-based) into a machine-code
--- region and returns it as a jit struct. The VM enters the region on the
--- loop's back-edge (on-stack replacement); the region runs the loop to
--- completion and hands control back to the interpreter right after the
--- loop, so ops outside the loop (calls, prints, ...) need no support.
--- Returns nil when the loop is outside the supported subset.
---@return cdata?
function M._hotloop(closure, floopPc)
	if os.getenv("LJ_JITDEBUG") then M.debug = true end
	-- LJ_NOREGION=1 refuses every region: the bisection knob that tells a
	-- region-JIT bug from a whole-function one (see docs/jit.md).
	if os.getenv("LJ_NOREGION") then return nil end
	if not onLj then return nil end
	maybeSelfJit()
	local protoAddr
	local ok, fn = pcall(function()
		setup()
		protoAddr = peekPtr(ffi.addr(closure), 16)
		local proto = reflectProto(protoAddr)
		local ops = proto.ops
		local hi = floopPc
		local lo
		local ins = ops[hi]
		if not ins then error("jit: not a loop edge", 0) end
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
		proto.cmpfuse, proto.cmpfuseB = compareBranches(proto, lo, hi)
		local code, consts = compileProto(proto, { lo = lo, hi = hi }, closure)
		local page, size, coff = exec(code, consts)
		local f = JitFn()
		f.code = page
		f.consts = page + coff
		ffi.jitbind(f, closure)
		ffi.gc(f, function() C.munmap(page, size) end)
		compiledFns[f] = true
		return f
	end)
	local ok, fn = pcall(function()
		setup()
		protoAddr = peekPtr(ffi.addr(closure), 16)
		local proto = reflectProto(protoAddr)
		local ops = proto.ops
		local hi = floopPc
		local lo
		local ins = ops[hi]
		if not ins then error("jit: not a loop edge", 0) end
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
		proto.cmpfuse, proto.cmpfuseB = compareBranches(proto, lo, hi)
		local code, consts = compileProto(proto, { lo = lo, hi = hi }, closure)
		local page, size, coff = exec(code, consts)
		local f = JitFn()
		f.code = page
		f.consts = page + coff
		ffi.jitbind(f, closure)
		ffi.gc(f, function() C.munmap(page, size) end)
		compiledFns[f] = true
		return f
	end)
	if ok then return fn end
	if M.debug then io.stderr:write("jit: ", tostring(fn), "\n") end
	recordFail(protoAddr, " (loop pc " .. floopPc .. ")", fn)
	return nil
end

--- True when jit.compile produced this value, or — for a closure — when its
--- proto's hot trigger compiled it (the proto's jit/region slots at offsets
--- 80/88, see vm/value.h, then hold the jit struct cdata instead of
--- NIL/FALSE).
---@return boolean
function M.iscompiled(fn)
	if compiledFns[fn] ~= nil then return true end
	if not onLj or type(fn) ~= "function" then return false end
	local base = ffi.addr(fn)
	if peek4(base, 0) % 256 ~= 2 then return false end   -- O_CLO
	-- The closure's proto pointer sits at offset 16 (vm/value.h); an object
	-- Value is SIGN|QNAN|ptr48, so its top byte is 0xFF (NIL and FALSE are
	-- QNAN|1 / QNAN|2 with a 0x7F top byte).
	local proto = peekPtr(base, 16)
	local v = ffi.cast(ffi.ptr(ffi.u8), proto)
	return v[80 + 7] == 0xFF or v[88 + 7] == 0xFF
end

-- jit.on()/jit.off(): the VM publishes the natives on the `jit` global
-- before this module loads (see openLibs); the bundle then replaces the
-- global with this module, so capture them here. Off turns off both the hot
-- counters and dispatch into already-compiled machine code, for
-- before/after benchmark comparisons.
local nativeOn, nativeOff, nativeRt, nativeProf
local failures   -- profiler mode (LJ_PROFILE=1): compile failures (NYI paths)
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
local function recordFail(base, where, err)
	if not failures then return end
	local p = ffi.cast(ffi.ptr(ffi.u8), base)
	local src = ffi.cast(ffi.ptr, ffi.cast(ffi.ptr(ffi.u64), p + 72)[0])
	local name = ffi.cast(ffi.u64, src) == 0 and "?" or ffi.string(src)
	failures[#failures + 1] = name .. where .. ": " .. tostring(err)
end

--- Publishes the recorded failures for the VM's profiler report.
M._failures = failures

--- Turns the JIT on (the default; LJ_NOJIT starts it off).
function M.on() if onLj and nativeOn then nativeOn() end end

--- Turns the JIT off: no hot compilation, and compiled functions run their
--- interpreted fallback.
function M.off(fn) if onLj and nativeOff then nativeOff(fn) end end

--- The compilation counter (stage 3): returns a wrapper that interprets the
--- chunk for the first n calls and then compiles it to machine code, so a
--- hot function starts paying its compile cost only once it is known hot.
--- A chunk that fails to compile stays interpreted.
---@param src string  chunk source or an ljbc image
---@param n? number   calls before compiling (default 16)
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
			if budget < 0 then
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

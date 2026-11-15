-- lj — the T2 method JIT: RBO -> x86-64 SysV.  vm/jit.c owns the contract: one
-- position-independent body per Rbo, guards exit at their rbo pc (no speculation
-- here), base[] is write-through and xmm6..15 mirror numbers, reloaded after
-- calls.  Pinned: rbx=base, r12=&G, r14=Frame*; r13=xk when the body uses it.
local x64 = require("lj.jit.x64")
local jitdecode = require("lj.jit.decode")
local ops = require("lj.ops")
local rax, rcx, rdx, rbx, rsp, rsi, rdi =
	x64.rax, x64.rcx, x64.rdx, x64.rbx, x64.rsp, x64.rsi, x64.rdi
local r8, r9, r10, r11, r12, r13, r14, r15 =
	x64.r8, x64.r9, x64.r10, x64.r11, x64.r12, x64.r13, x64.r14, x64.r15
local xmm0, xmm1, xmm2, xmm3 = x64.xmm0, x64.xmm1, x64.xmm2, x64.xmm3
local mem = x64.mem
local SPEC, OP = {}, {}
for i, op in ipairs(ops) do
	local s = { idx = i - 1, name = op.name, ad = op.d ~= nil, a = op.a or "_",
		b = op.b or "_", c = op.c or op.d or "_", flags = op.flags or {} }
	SPEC[i - 1] = s
	OP[op.name] = i - 1
end
local FREAD = {}
local CACHEBAD = { VARG = true, ITERN = true, ITERI = true }
for _, n in ipairs({
	"FADD", "FSUB", "FMUL", "FDIV", "FMOD", "FPOW", "FADDK", "FSUBK", "FMULK",
	"FDIVK", "FMODK", "FSUBKV", "FDIVKV", "FUNM", "FLT", "FGE", "FLE", "FGT",
	"FEQ", "FNE", "FLTK", "FGEK", "FLEK", "FGTK", "FEQK", "FNEK",
}) do FREAD[n] = true end
local J
local function fail(reason) error(reason, 0) end
local function newLabel(name) return J.a:newLabel(name) end
local function bind(label) J.a:bind(label) end
local function lay(key)
	local v = J.L[key]
	if v == nil then fail("layout missing " .. key) end
	return v
end
local function gl(key)
	local v = J.L["G." .. key]
	if v == nil then v = J.L["GState." .. key] end
	if v == nil then fail("layout missing G." .. key) end
	return v
end
local function rt(name)
	local addr = J.rt[name]
	if type(addr) ~= "number" then fail("missing rt." .. name) end
	return addr
end
local S_CODE, S_PROTO, S_K, S_TMP = 0, 8, 16, 24
local S_QNAN, S_OBJTAG, S_PAYL, S_NIL, S_FALSE, S_TRUE, S_SIGN = 32, 40, 48, 56, 64, 72, 80
local function savec(rpc)
	local a = J.a
	a:mov(rax, mem(rsp, S_CODE))
	a:lea(rax, mem(rax, 4 * rpc))
	a:mov(mem(r14, lay("Frame.pc")), rax)
end
local function exitAt(o)
	savec(o.rpc)
	J.a:mov(rax, -1)
	J.a:jmp(J.epi)
end
local function reloadCache()
	local a = J.a
	for i, reg in ipairs(J.cache) do a:movsd(J.cacheOf[reg], mem(rbx, 8 * reg)) end
end
local function callRt(name)
	J.a:callAbs(rt(name))
	reloadCache()
end
local function loadK(reg, kd)
	local a = J.a
	a:mov(reg, mem(rsp, S_K))
	a:mov(reg, mem(reg, 8 * kd))
end
local function load32(reg, m)
	local a = J.a
	a:mov(reg, m)
	a:shl(reg, 32)
	a:shr(reg, 32)
end
local function storeValue(r, src)
	local a = J.a
	a:mov(mem(rbx, 8 * r), src)
	local c = J.cacheOf[r]
	if c then a:movq(c, src) end
end
local function storeF(r, x)
	local a = J.a
	a:movsd(mem(rbx, 8 * r), x)
	local c = J.cacheOf[r]
	if c and c ~= x then a:movsd(c, x) end
end
local function readF(r, scratch)
	local c = J.cacheOf[r]
	if c then return c end
	J.a:movsd(scratch, mem(rbx, 8 * r))
	return scratch
end
local function emitBarrier(ptr, val)
	local a = J.a
	local skip = newLabel("bar")
	a:mov(rax, rt("epoch"))
	a:movzxb(rcx, mem(rax, 0))
	a:movzxb(rdx, mem(ptr, lay("GCHead.mark")))
	a:cmp(rdx, rcx)
	a:jne(skip)
	a:mov(rdi, ptr)
	a:mov(rsi, val)
	callRt("barrier")
	bind(skip)
end
local function needNum(reg, target)
	local a = J.a
	a:mov(rax, reg)
	a:band(rax, mem(rsp, S_QNAN))
	a:cmp(rax, mem(rsp, S_QNAN))
	a:je(target)
end
local function needKind(reg, kind, target)
	local a = J.a
	a:mov(rax, reg)
	a:band(rax, mem(rsp, S_OBJTAG))
	a:cmp(rax, mem(rsp, S_OBJTAG))
	a:jne(target)
	a:mov(rax, reg)
	a:band(rax, mem(rsp, S_PAYL))
	a:movzxb(rdx, mem(rax, lay("GCHead.kind")))
	a:cmp(rdx, kind)
	a:jne(target)
end
--- The string-key get IC shared by GGET/TGETS/TGETH/SELF/GCALL.
local function emitGetStr(dst, tReg, kReg, rpc)
	local a = J.a
	local slow, done = newLabel("gs_slow"), newLabel("gs_done")
	a:mov(rax, mem(r14, lay("Frame.rbo")))
	a:mov(rax, mem(rax, lay("Rbo.hint")))
	a:mov(rdx, mem(rax, 4 * rpc))
	a:band(rdx, 0xFFFFFF)
	a:test(rdx, rdx)
	a:jz(slow)
	a:mov(rax, tReg)
	a:band(rax, mem(rsp, S_OBJTAG))
	a:cmp(rax, mem(rsp, S_OBJTAG))
	a:jne(slow)
	a:mov(r10, tReg)
	a:band(r10, mem(rsp, S_PAYL))
	a:movzxb(rax, mem(r10, lay("GCHead.kind")))
	a:cmp(rax, lay("O_TAB"))
	a:jne(slow)
	a:mov(rax, mem(r10, lay("Table.node")))
	a:test(rax, rax)
	a:jz(slow)
	a:dec(rdx)
	load32(rcx, mem(r10, lay("Table.hmask")))
	a:cmp(rdx, rcx)
	a:ja(slow)
	a:shl(rdx, 4)
	a:add(rax, rdx)
	a:cmp(mem(rax, 0), kReg)
	a:jne(slow)
	a:mov(rcx, mem(rsp, S_NIL))
	a:cmp(mem(rax, 8), rcx)
	a:je(slow)
	a:mov(rax, mem(rax, 8))
	storeValue(dst, rax)
	a:jmp(done)
	bind(slow)
	savec(rpc)
	a:mov(rdi, mem(rsp, S_PROTO))
	a:mov(rax, mem(r14, lay("Frame.rbo")))
	a:mov(rsi, mem(rax, lay("Rbo.hint")))
	a:mov(rdx, rpc)
	a:mov(rcx, tReg)
	a:mov(r8, kReg)
	callRt("getStr")
	storeValue(dst, rax)
	bind(done)
end
--- The string-key store IC, barrier included; __index keys take the helper.
local function emitSetStr(vReg, tReg, kReg, rpc, forceSlow)
	local a = J.a
	local slow, done = newLabel("ss_slow"), newLabel("ss_done")
	if not forceSlow then
		a:mov(rax, mem(r14, lay("Frame.rbo")))
		a:mov(rax, mem(rax, lay("Rbo.hint")))
		a:mov(rdx, mem(rax, 4 * rpc))
		a:band(rdx, 0xFFFFFF)
		a:test(rdx, rdx)
		a:jz(slow)
		a:mov(rax, tReg)
		a:band(rax, mem(rsp, S_OBJTAG))
		a:cmp(rax, mem(rsp, S_OBJTAG))
		a:jne(slow)
		a:mov(r10, tReg)
		a:band(r10, mem(rsp, S_PAYL))
		a:movzxb(rax, mem(r10, lay("GCHead.kind")))
		a:cmp(rax, lay("O_TAB"))
		a:jne(slow)
		a:movzxb(rax, mem(r10, lay("Table.tflags")))
		a:test(rax, rax)
		a:jnz(slow)
		a:mov(rax, mem(r10, lay("Table.node")))
		a:test(rax, rax)
		a:jz(slow)
		a:dec(rdx)
		load32(rcx, mem(r10, lay("Table.hmask")))
		a:cmp(rdx, rcx)
		a:ja(slow)
		a:shl(rdx, 4)
		a:add(rax, rdx)
		a:cmp(mem(rax, 0), kReg)
		a:jne(slow)
		a:mov(rcx, mem(rsp, S_NIL))
		a:cmp(mem(rax, 8), rcx)
		a:je(slow)
		a:mov(mem(rax, 8), vReg)
		emitBarrier(r10, vReg)
		a:jmp(done)
	end
	bind(slow)
	savec(rpc)
	a:mov(rdi, mem(rsp, S_PROTO))
	a:mov(rax, mem(r14, lay("Frame.rbo")))
	a:mov(rsi, mem(rax, lay("Rbo.hint")))
	a:mov(rdx, rpc)
	a:mov(rcx, tReg)
	a:mov(r8, kReg)
	a:mov(r9, vReg)
	callRt("setStr")
	bind(done)
end
--- Enter the JMP when the numeric compare holds (FGE/FGT are NaN-exact).
local function emitCond(kind, xl, y, after)
	local a = J.a
	a:ucomisd(xl, y)
	if kind == "lt" then
		a:jp(after); a:jae(after)
	elseif kind == "le" then
		a:jp(after); a:ja(after)
	elseif kind == "eq" then
		a:jp(after); a:jne(after)
	else
		local yes = newLabel("ct")
		a:jp(yes)
		if kind == "ne" then a:jne(yes)
		elseif kind == "ge" then a:jae(yes)
		else a:ja(yes) end
		a:jmp(after)
		bind(yes)
	end
end
local function afterJmp(o)
	local label = J.labByPos[o.pos + 2]
	if not label then fail("compare falls off the end at rbo pc " .. o.rpc) end
	return label
end
local emitArith, emitBit, emitFArith, emitFSpecial, emitFCmp, emitIntr, emitBinSlow, emitCmpSlow

--- Lua modulo: exact 32-bit integer fast path, otherwise the C modDouble.
local function emitMod(a)
	local slow, done = newLabel("md_s"), newLabel("md_d")
	a:cvttsd2si(rax, xmm0); a:cvtsi2sd(xmm2, rax)
	a:ucomisd(xmm2, xmm0); a:jp(slow); a:jne(slow)
	a:cvttsd2si(rcx, xmm1); a:cvtsi2sd(xmm2, rcx)
	a:ucomisd(xmm2, xmm1); a:jp(slow); a:jne(slow)
	a:mov(rdx, rax); a:bor(rdx, rcx); a:shr(rdx, 32); a:jnz(slow)
	a:test(rcx, rcx); a:jz(slow)
	a:bxor(rdx, rdx); a:div32(rcx); a:cvtsi2sd(xmm0, rdx); a:jmp(done)
	bind(slow); callRt("mod")
	bind(done)
end
local function loadOps(o, mode)
	local a = J.a
	if mode == "kv" then loadK(r8, o.b); a:mov(r9, mem(rbx, 8 * o.c))
	else
		a:mov(r8, mem(rbx, 8 * o.b))
		if mode == "vk" then loadK(r9, o.c) else a:mov(r9, mem(rbx, 8 * o.c)) end
	end
end
function emitArith(o, kindName, mode, op)
	local a = J.a
	local slow, done = newLabel("as"), newLabel("ad")
	loadOps(o, mode)
	needNum(r8, slow); needNum(r9, slow)
	a:movq(xmm0, r8); a:movq(xmm1, r9)
	if op == "add" then a:addsd(xmm0, xmm1)
	elseif op == "sub" then a:subsd(xmm0, xmm1)
	elseif op == "mul" then a:mulsd(xmm0, xmm1)
	elseif op == "div" then a:divsd(xmm0, xmm1)
	elseif op == "idiv" then a:divsd(xmm0, xmm1); a:roundsd(xmm0, xmm0, "floor")
	elseif op == "mod" then emitMod(a)
	else
		callRt(op); storeF(o.a, xmm0); a:jmp(done)
	end
	storeF(o.a, xmm0)
	a:jmp(done)
	bind(slow)
	emitBinSlow(o, "arith", kindName, r8, r9, o.a)
	bind(done)
end
function emitBit(o, opName, mode, insn)
	local a = J.a
	local slow, done = newLabel("bs"), newLabel("bd")
	loadOps(o, mode)
	needNum(r8, slow); needNum(r9, slow)
	a:movq(xmm0, r8); a:movq(xmm1, r9)
	a:cvttsd2si(rax, xmm0); a:cvttsd2si(rcx, xmm1)
	if insn == "band" then a:band(rax, rcx)
	elseif insn == "bor" then a:bor(rax, rcx)
	elseif insn == "bxor" then a:bxor(rax, rcx)
	elseif insn == "shl" then a:shl(rax, "cl")
	elseif insn == "shr" then a:shr(rax, "cl")
	else a:sar(rax, "cl") end
	a:cvtsi2sd(xmm0, rax)
	storeF(o.a, xmm0)
	a:jmp(done)
	bind(slow)
	emitBinSlow(o, "bit", opName, r8, r9, o.a)
	bind(done)
end
function emitCall(aReg, bEnc, cEnc, rpc)
	local a = J.a
	local nres, inrbo = lay("Frame.nres"), lay("Frame.inrbo")
	local fs, fro = lay("Frame.framesize"), lay("Frame.rbo")
	local slow, slowpost, done = newLabel("cl_slow"), newLabel("cl_post"), newLabel("cl_done")
	savec(rpc)
	if bEnc == 0 or cEnc == 0 or inrbo - nres ~= 4 or fs - nres ~= 8 or fro - fs ~= 8 then
		a:mov(rdi, r12); a:mov(rsi, rbx); a:mov(rdx, aReg); a:mov(rcx, bEnc); a:mov(r8, cEnc)
		callRt("call")
		return
	end
	local nargs, want = bEnc - 1, cEnc - 1
	-- The compiled call: prove closure -> rbo -> mcode, push the frame inline.
	a:mov(r10, mem(rbx, 8 * aReg))
	a:mov(rcx, r10); a:band(rcx, mem(rsp, S_OBJTAG)); a:cmp(rcx, mem(rsp, S_OBJTAG)); a:jne(slow)
	a:band(r10, mem(rsp, S_PAYL))
	a:movzxb(rdx, mem(r10, lay("GCHead.kind"))); a:cmp(rdx, lay("O_CLO")); a:jne(slow)
	a:mov(rcx, mem(r10, lay("Closure.p")))
	a:mov(r8, mem(rcx, lay("Proto.rbo"))); a:test(r8, r8); a:jz(slow)
	a:mov(r9, mem(r8, lay("Rbo.mcode"))); a:test(r9, r9); a:jz(slow)
	a:movzxb(rdx, mem(rcx, lay("Proto.isvararg"))); a:test(rdx, rdx); a:jnz(slow)
	load32(rdx, mem(r12, gl("nframes"))); a:cmp(rdx, lay("LJ_MAXFRAMES")); a:jae(slow)
	load32(rdx, mem(r8, lay("Rbo.framesize")))
	a:lea(rax, mem(rbx, 8 * (aReg + 1 + nargs)))
	a:lea(r11, mem(rax, rdx, 8, 0))
	a:lea(rax, mem(r12, gl("stackend"))); a:cmp(r11, rax); a:ja(slow)
	a:mov(mem(rsp, J.gprRbx), rbx); a:mov(mem(rsp, J.gprFrame), r14)
	a:movzxb(rcx, mem(rcx, lay("Proto.numparams"))); a:mov(rsi, nargs)
	a:lea(rdi, mem(rbx, 8 * (aReg + 1))); a:mov(rax, mem(rsp, S_NIL))
	local fill, filled = newLabel("cl_fill"), newLabel("cl_filled")
	a:cmp(rsi, rcx); a:jae(filled)
	bind(fill)
	a:mov(mem(rdi, rsi, 8, 0), rax); a:inc(rsi); a:cmp(rsi, rcx); a:jb(fill)
	bind(filled)
	a:lea(r11, mem(rbx, 8 * aReg)); a:mov(rbx, rdi)
	load32(rax, mem(r12, gl("nframes"))); a:imul(rax, rax, lay("Frame.size"))
	a:lea(rcx, mem(r12, gl("frames"))); a:add(rax, rcx); a:mov(r14, rax)
	a:mov(mem(r14, lay("Frame.cl")), r10)
	a:mov(rax, mem(r8, lay("Rbo.code"))); a:mov(mem(r14, lay("Frame.pc")), rax)
	a:mov(mem(r14, lay("Frame.base")), rbx); a:mov(mem(r14, lay("Frame.func")), r11)
	a:mov(rax, string.format("0x%x", want + 4294967296)); a:mov(mem(r14, nres), rax)
	a:mov(mem(r14, fs), rdx); a:mov(mem(r14, fro), r8)
	load32(rax, mem(r12, gl("nframes"))); a:inc(rax); a:mov(mem(r12, gl("nframes")), rax)
	a:mov(mem(r12, gl("frame")), r14)
	a:lea(rax, mem(rbx, rdx, 8, 0)); a:mov(mem(r12, gl("top")), rax)
	a:call(r9)
	a:test(rax, rax); a:js(slowpost)
	a:mov(r8, rax)
	a:mov(rbx, mem(rsp, J.gprRbx)); a:mov(r14, mem(rsp, J.gprFrame))
	load32(rcx, mem(r12, gl("nframes"))); a:dec(rcx); a:mov(mem(r12, gl("nframes")), rcx)
	a:mov(mem(r12, gl("frame")), r14)
	load32(rdx, mem(r14, lay("Frame.framesize")))
	a:lea(rax, mem(rbx, rdx, 8, 0)); a:mov(mem(r12, gl("top")), rax)
	if want > 0 then
		local pad, loop = newLabel("cl_pad"), newLabel("cl_padloop")
		a:lea(rdi, mem(rbx, 8 * aReg)); a:mov(rcx, r8); a:cmp(rcx, want); a:jae(pad)
		a:mov(rax, mem(rsp, S_NIL))
		bind(loop)
		a:mov(mem(rdi, rcx, 8, 0), rax); a:inc(rcx); a:cmp(rcx, want); a:jb(loop)
		bind(pad)
	end
	reloadCache(); a:jmp(done)
	bind(slowpost)
	a:mov(r8, rax)
	a:mov(rbx, mem(rsp, J.gprRbx)); a:mov(r14, mem(rsp, J.gprFrame))
	a:mov(rdi, r12); a:mov(rsi, rbx); a:mov(rdx, aReg); a:mov(rcx, cEnc)
	a:callAbs(rt("callPost")); reloadCache(); a:jmp(done)
	bind(slow)
	a:mov(rdi, r12); a:mov(rsi, rbx); a:mov(rdx, aReg); a:mov(rcx, bEnc); a:mov(r8, cEnc)
	callRt("call")
	bind(done)
end
function emitRet(o)
	local a = J.a
	if not J.noOpen then savec(o.rpc); a:mov(rdi, rbx); callRt("closeUp") end
	local n = -1
	if o.name == "RET0" then n = 0
	elseif o.name == "RET1" then n = 1
	elseif o.d ~= 0 then n = o.d - 1 end
	a:mov(rsi, rbx); a:add(rsi, 8 * o.a)
	a:mov(rdi, mem(r14, lay("Frame.func")))
	if n < 0 then
		a:mov(rcx, mem(r12, gl("top"))); a:sub(rcx, rsi); a:shr(rcx, 3); a:mov(r8, rcx)
	else
		a:mov(r8, n); a:mov(rcx, n)
	end
	local loop, done = newLabel("rc"), newLabel("rd")
	a:test(rcx, rcx)
	a:jz(done)
	bind(loop)
	a:mov(rax, mem(rsi, 0)); a:mov(mem(rdi, 0), rax)
	a:add(rsi, 8); a:add(rdi, 8); a:dec(rcx); a:jnz(loop)
	bind(done)
	a:mov(rax, r8)
	a:jmp(J.epi)
end
function emitVarg(o)
	if not J.rt.varg then return exitAt(o) end
	local a = J.a
	savec(o.rpc)
	a:mov(rdi, r12); a:mov(rsi, rbx); a:mov(rdx, o.a); a:mov(rcx, o.b)
	callRt("varg")
end
function emitTGetA(o)
	local a = J.a
	local slow, done = newLabel("tga_s"), newLabel("tga_d")
	local hit = newLabel("tga_h")
	a:mov(r8, mem(rbx, 8 * o.b)); a:mov(r9, mem(rbx, 8 * o.c))
	needKind(r8, lay("O_TAB"), slow)
	a:mov(r10, r8); a:band(r10, mem(rsp, S_PAYL))
	needNum(r9, slow)
	a:movq(xmm0, r9); a:cvttsd2si(rax, xmm0); a:cvtsi2sd(xmm1, rax)
	a:ucomisd(xmm1, xmm0); a:jp(slow); a:jne(slow)
	a:test(rax, rax); a:jle(slow)
	load32(rcx, mem(r10, lay("Table.asize"))); a:cmp(rax, rcx); a:ja(slow)
	a:mov(rdx, mem(r10, lay("Table.arr")))
	a:mov(rsi, mem(rdx, rax, 8, -8))
	a:mov(rcx, mem(rsp, S_NIL)); a:cmp(rsi, rcx)
	a:jne(hit)
	a:cmp(mem(r10, lay("Table.meta")), 0)
	a:jne(slow)
	bind(hit)
	storeValue(o.a, rsi)
	a:jmp(done)
	bind(slow)
	savec(o.rpc); a:mov(rdi, r8); a:mov(rsi, r9)
	callRt("getIndex")
	storeValue(o.a, rax)
	bind(done)
end
function emitTSetA(o)
	local a = J.a
	local slow, done = newLabel("tsa_s"), newLabel("tsa_d")
	a:mov(r8, mem(rbx, 8 * o.b)); a:mov(r9, mem(rbx, 8 * o.c))
	a:mov(r11, mem(rbx, 8 * o.a))
	needKind(r8, lay("O_TAB"), slow)
	a:mov(r10, r8); a:band(r10, mem(rsp, S_PAYL))
	a:movzxb(rax, mem(r10, lay("Table.tflags"))); a:test(rax, rax); a:jnz(slow)
	a:cmp(mem(r10, lay("Table.meta")), 0); a:jne(slow)
	needNum(r9, slow)
	a:movq(xmm0, r9); a:cvttsd2si(rax, xmm0); a:cvtsi2sd(xmm1, rax)
	a:ucomisd(xmm1, xmm0); a:jp(slow); a:jne(slow)
	a:test(rax, rax); a:jle(slow)
	local hit = newLabel("tsa_a")
	load32(rcx, mem(r10, lay("Table.asize"))); a:cmp(rax, rcx); a:jbe(hit)
	a:lea(rdx, mem(rcx, 1)); a:cmp(rax, rdx); a:jne(slow)
	a:cmp(r11, mem(rsp, S_NIL)); a:je(slow)
	load32(rcx, mem(r10, lay("Table.acap"))); a:cmp(rax, rcx); a:ja(slow)
	a:shl(rcx, 32); a:bor(rcx, rax); a:mov(mem(r10, lay("Table.asize")), rcx)
	bind(hit)
	a:mov(rdx, mem(r10, lay("Table.arr")))
	a:mov(mem(rdx, rax, 8, -8), r11)
	emitBarrier(r10, r11)
	a:jmp(done)
	bind(slow)
	savec(o.rpc); a:mov(rdi, r8); a:mov(rsi, r9); a:mov(rdx, r11)
	callRt("setIndex")
	bind(done)
end
function emitCmpSlow(o, kind, x, y, after)
	local a = J.a
	savec(o.rpc); a:mov(rdi, lay(kind)); a:mov(rsi, x); a:mov(rdx, y)
	callRt("cmp")
	a:test(rax, rax); a:jz(after)
end
function emitBinSlow(o, helper, kind, x, y, dst)
	local a = J.a
	savec(o.rpc); a:mov(rdi, mem(rsp, S_PROTO)); a:mov(rsi, o.rpc); a:mov(rdx, lay(kind))
	a:mov(rcx, x); a:mov(r8, y)
	callRt(helper)
	storeValue(dst, rax)
end
function emitCmpNum(o, kind, opName, mode)
	local a = J.a
	local after = afterJmp(o)
	local slow, enter = newLabel("cns"), newLabel("cne")
	a:mov(r8, mem(rbx, 8 * o.a))
	if mode == "vk" then loadK(r9, o.d) else a:mov(r9, mem(rbx, 8 * o.d)) end
	needNum(r8, slow); needNum(r9, slow)
	a:movq(xmm0, r8); a:movq(xmm1, r9)
	emitCond(kind, xmm0, xmm1, after)
	a:jmp(enter)
	bind(slow)
	emitCmpSlow(o, opName, r8, r9, after)
	bind(enter)
end
function emitCmpEq(o, ne)
	local a = J.a
	local after = afterJmp(o)
	local slow, enter = newLabel("ces"), newLabel("cee")
	a:mov(r8, mem(rbx, 8 * o.a)); a:mov(r9, mem(rbx, 8 * o.d))
	local nums, ndone = newLabel("cen"), newLabel("cend")
	needNum(r8, nums); needNum(r9, nums)
	a:movq(xmm0, r8); a:movq(xmm1, r9)
	emitCond(ne and "ne" or "eq", xmm0, xmm1, after)
	a:jmp(ndone)
	bind(nums)
	a:cmp(r8, r9)
	if ne then a:je(after) else a:je(enter) end
	a:jmp(slow)
	bind(ndone)
	a:jmp(enter)
	bind(slow)
	emitCmpSlow(o, ne and "CMP_NE" or "CMP_EQ", r8, r9, after)
	bind(enter)
end
function emitCmpEqK(o, ne)
	if type(J.k[o.d]) == "number" then
		return emitCmpNum(o, ne and "ne" or "eq", ne and "CMP_NE" or "CMP_EQ", "vk")
	end
	local a = J.a
	local after = afterJmp(o)
	local enter = newLabel("cke")
	a:mov(r8, mem(rbx, 8 * o.a)); loadK(r9, o.d)
	local slow = newLabel("cks")
	a:cmp(r8, r9)
	if ne then a:je(after) else a:je(enter) end
	a:mov(rax, r8); a:band(rax, mem(rsp, S_OBJTAG)); a:cmp(rax, mem(rsp, S_OBJTAG))
	a:jne(ne and enter or after)
	a:mov(rax, r8); a:band(rax, mem(rsp, S_PAYL))
	a:movzxb(rdx, mem(rax, lay("GCHead.kind")))
	a:cmp(rdx, lay("O_CD")); a:je(slow)
	a:cmp(rdx, lay("O_CDV")); a:je(slow)
	if ne then a:jmp(enter) else a:jmp(after) end
	bind(slow)
	emitCmpSlow(o, ne and "CMP_NE" or "CMP_EQ", r8, r9, after)
	bind(enter)
end
function emitTruth(o, wantTruthy)
	local a = J.a
	local after = afterJmp(o)
	a:mov(r8, mem(rbx, 8 * o.d))
	if wantTruthy then
		a:cmp(r8, mem(rsp, S_NIL)); a:je(after)
		a:cmp(r8, mem(rsp, S_FALSE)); a:je(after)
	else
		local skip = newLabel("tr")
		a:cmp(r8, mem(rsp, S_NIL)); a:je(skip)
		a:cmp(r8, mem(rsp, S_FALSE)); a:je(skip)
		a:jmp(after)
		bind(skip)
	end
end
local COMMUTATIVE = { addsd = true, mulsd = true }
function emitFArith(o, insn, mode)
	local a = J.a
	local xd = J.cacheOf[o.a]
	if mode == "kv" then
		a:mov(r10, mem(rsp, S_K)); a:movsd(xmm0, mem(r10, 8 * o.b))
		a:movsd(xmm1, readF(o.c, xmm1))
		a[insn](a, xmm0, xmm1)
		storeF(o.a, xmm0)
		return
	end
	if mode == "vk" then
		a:mov(r10, mem(rsp, S_K))
		local xb = readF(o.b, xmm0)
		if xd and o.a == o.b then
			a[insn](a, xb, mem(r10, 8 * o.c))
		else
			if xb ~= xmm0 then a:movsd(xmm0, xb) end
			a[insn](a, xmm0, mem(r10, 8 * o.c))
		end
		storeF(o.a, xd and o.a == o.b and xb or xmm0)
		return
	end
	local xb = readF(o.b, xmm0)
	local xc = readF(o.c, xmm1)
	if xd and o.a == o.b then
		a[insn](a, xb, xc)
		storeF(o.a, xb)
	elseif xd and o.a == o.c and COMMUTATIVE[insn] then
		a[insn](a, xc, xb)
		storeF(o.a, xc)
	elseif xd and xc ~= xd then
		if xb ~= xd then a:movsd(xd, xb) end
		a[insn](a, xd, xc)
		storeF(o.a, xd)
	else
		if xb ~= xmm0 then a:movsd(xmm0, xb) end
		a[insn](a, xmm0, xc)
		storeF(o.a, xmm0)
	end
end
function emitFSpecial(o, name, mode)
	local a = J.a
	a:movsd(xmm0, readF(o.b, xmm0))
	if mode == "vk" then
		a:mov(r10, mem(rsp, S_K)); a:movsd(xmm1, mem(r10, 8 * o.c))
	else
		a:movsd(xmm1, readF(o.c, xmm1))
	end
	if name == "mod" then emitMod(a) else callRt(name) end
	storeF(o.a, xmm0)
end
function emitFCmp(o, kind, mode)
	local a = J.a
	local after = afterJmp(o)
	local x = readF(o.a, xmm0)
	if x ~= xmm0 then a:movsd(xmm0, x) end
	if mode == "vk" then
		a:mov(r10, mem(rsp, S_K))
		emitCond(kind, xmm0, mem(r10, 8 * o.d), after)
	else
		emitCond(kind, xmm0, J.cacheOf[o.d] or mem(rbx, 8 * o.d), after)
	end
end
--- INTR: identity check, inline SSE ids 1-4, rt.intr for the rest.
function emitIntr(o)
	local a = J.a
	local L = J.L
	local id = o.c
	local bad, done = newLabel("ib"), newLabel("id")
	a:mov(rax, mem(rbx, 8 * o.a))
	a:mov(rcx, mem(r12, gl("intrFns") + 8 * id))
	a:cmp(rax, rcx); a:jne(bad)
	if o.b ~= 0 then a:mov(rdx, o.b - 1)
	else
		a:mov(rdx, mem(r12, gl("top"))); a:lea(rcx, mem(rbx, 8 * (o.a + 1)))
		a:sub(rdx, rcx); a:shr(rdx, 3)
	end
	if id >= 1 and id <= 4 then
		a:test(rdx, rdx); a:jz(bad)
		a:mov(r8, mem(rbx, 8 * (o.a + 1)))
		needNum(r8, bad)
		a:movq(xmm0, r8)
		if id == 1 then a:roundsd(xmm0, xmm0, "floor")
		elseif id == 2 then a:roundsd(xmm0, xmm0, "ceil")
		elseif id == 3 then a:sqrtsd(xmm0, xmm0)
		else
			a:movq(rax, xmm0); a:mov(rcx, "0x7fffffffffffffff")
			a:band(rax, rcx); a:movq(xmm0, rax)
		end
		storeF(o.a, xmm0)
	else
		a:mov(rdi, id); a:lea(rsi, mem(rbx, 8 * (o.a + 1))); a:lea(rcx, mem(rsp, S_TMP))
		callRt("intr")
		a:test(rax, rax); a:js(bad)
		a:mov(rax, mem(rsp, S_TMP)); storeValue(o.a, rax)
	end
	a:mov(rax, mem(r14, L["Frame.rbo"])); a:mov(rax, mem(rax, L["Rbo.framesize"]))
	a:shl(rax, 32); a:shr(rax, 32)
	a:lea(rax, mem(rbx, rax, 8, 0))
	a:mov(mem(r12, gl("top")), rax)
	a:jmp(done)
	bind(bad); exitAt(o); bind(done)
end
local T = {}
T.MOV = function(o)
	local a = J.a
	a:mov(rax, mem(rbx, 8 * o.d)); storeValue(o.a, rax)
end
T.KGET = function(o) loadK(rax, o.d); storeValue(o.a, rax) end
T.KSHORT = function(o)
	local a = J.a
	local v = o.d
	if v >= 0x8000 then v = v - 0x10000 end
	a:mov(rax, v); a:cvtsi2sd(xmm0, rax); storeF(o.a, xmm0)
end
T.KPRI = function(o)
	local a = J.a
	a:mov(rax, lay(o.d == 0 and "Value.nil" or (o.d == 1 and "Value.false" or "Value.true")))
	storeValue(o.a, rax)
end
T.KNIL = function(o)
	local a = J.a
	a:mov(rax, mem(rsp, S_NIL))
	for r = o.a, o.d do storeValue(r, rax) end
end
T.NOT = function(o)
	local a = J.a
	local f, done = newLabel("nf"), newLabel("nd")
	a:mov(r8, mem(rbx, 8 * o.d))
	a:cmp(r8, mem(rsp, S_NIL)); a:je(f)
	a:cmp(r8, mem(rsp, S_FALSE)); a:je(f)
	a:mov(rax, mem(rsp, S_FALSE)); storeValue(o.a, rax); a:jmp(done)
	bind(f)
	a:mov(rax, mem(rsp, S_TRUE)); storeValue(o.a, rax)
	bind(done)
end
T.UNM = function(o)
	local a = J.a
	local slow, done = newLabel("us"), newLabel("ud")
	a:mov(r8, mem(rbx, 8 * o.d))
	needNum(r8, slow)
	a:mov(rax, r8); a:mov(rcx, lay("Value.sign")); a:bxor(rax, rcx)
	storeValue(o.a, rax); a:jmp(done)
	bind(slow)
	savec(o.rpc); a:mov(rdi, r8)
	callRt("unm")
	storeValue(o.a, rax)
	bind(done)
end
T.LEN = function(o)
	local a = J.a
	local slow, done = newLabel("ls"), newLabel("ld")
	a:mov(r8, mem(rbx, 8 * o.d))
	a:mov(rax, r8); a:band(rax, mem(rsp, S_OBJTAG)); a:cmp(rax, mem(rsp, S_OBJTAG)); a:jne(slow)
	a:mov(rax, r8); a:band(rax, mem(rsp, S_PAYL))
	a:movzxb(rcx, mem(rax, lay("GCHead.kind"))); a:cmp(rcx, lay("O_STR")); a:jne(slow)
	load32(rcx, mem(rax, lay("Str.len"))); a:cvtsi2sd(xmm0, rcx)
	storeF(o.a, xmm0); a:jmp(done)
	bind(slow)
	savec(o.rpc); a:mov(rdi, r8)
	callRt("len")
	storeValue(o.a, rax)
	bind(done)
end
T.BNOT = function(o)
	local a = J.a
	local slow, done = newLabel("bs"), newLabel("bd")
	a:mov(r8, mem(rbx, 8 * o.d))
	needNum(r8, slow)
	a:movq(xmm0, r8); a:cvttsd2si(rax, xmm0)
	a:mov(rcx, -1); a:bxor(rax, rcx); a:cvtsi2sd(xmm0, rax)
	storeF(o.a, xmm0); a:jmp(done)
	bind(slow); exitAt(o); bind(done)
end
T.ADDVV = function(o) emitArith(o, "A_ADD", "vv", "add") end
T.SUBVV = function(o) emitArith(o, "A_SUB", "vv", "sub") end
T.MULVV = function(o) emitArith(o, "A_MUL", "vv", "mul") end
T.DIVVV = function(o) emitArith(o, "A_DIV", "vv", "div") end
T.MODVV = function(o) emitArith(o, "A_MOD", "vv", "mod") end
T.POWVV = function(o) emitArith(o, "A_POW", "vv", "pow") end
T.IDIVVV = function(o) emitArith(o, "A_IDIV", "vv", "idiv") end
T.ADDVK = function(o) emitArith(o, "A_ADD", "vk", "add") end
T.SUBVK = function(o) emitArith(o, "A_SUB", "vk", "sub") end
T.MULVK = function(o) emitArith(o, "A_MUL", "vk", "mul") end
T.DIVVK = function(o) emitArith(o, "A_DIV", "vk", "div") end
T.MODVK = function(o) emitArith(o, "A_MOD", "vk", "mod") end
T.POWVK = function(o) emitArith(o, "A_POW", "vk", "pow") end
T.IDIVVK = function(o) emitArith(o, "A_IDIV", "vk", "idiv") end
T.SUBKV = function(o) emitArith(o, "A_SUB", "kv", "sub") end
T.DIVKV = function(o) emitArith(o, "A_DIV", "kv", "div") end
T.BANDVV = function(o) emitBit(o, "BIT_BAND", "vv", "band") end
T.BORVV = function(o) emitBit(o, "BIT_BOR", "vv", "bor") end
T.BXORVV = function(o) emitBit(o, "BIT_BXOR", "vv", "bxor") end
T.SHLVV = function(o) emitBit(o, "BIT_SHL", "vv", "shl") end
T.SHRVV = function(o) emitBit(o, "BIT_SHR", "vv", "shr") end
T.SARVV = function(o) emitBit(o, "BIT_SAR", "vv", "sar") end
T.BANDVK = function(o) emitBit(o, "BIT_BAND", "vk", "band") end
T.BORVK = function(o) emitBit(o, "BIT_BOR", "vk", "bor") end
T.BXORVK = function(o) emitBit(o, "BIT_BXOR", "vk", "bxor") end
T.SHLVK = function(o) emitBit(o, "BIT_SHL", "vk", "shl") end
T.SHRVK = function(o) emitBit(o, "BIT_SHR", "vk", "shr") end
T.SARVK = function(o) emitBit(o, "BIT_SAR", "vk", "sar") end
T.CAT = function(o)
	local a = J.a
	savec(o.rpc)
	a:mov(rdi, mem(rsp, S_PROTO)); a:mov(rsi, o.rpc); a:mov(rdx, rbx); a:mov(rcx, o.b); a:mov(r8, o.c)
	callRt("concat")
	storeValue(o.a, rax)
end
T.ISLT = function(o) emitCmpNum(o, "lt", "CMP_LT", "vv") end
T.ISGE = function(o) emitCmpNum(o, "ge", "CMP_GE", "vv") end
T.ISLE = function(o) emitCmpNum(o, "le", "CMP_LE", "vv") end
T.ISGT = function(o) emitCmpNum(o, "gt", "CMP_GT", "vv") end
T.ISEQV = function(o) emitCmpEq(o, false) end
T.ISNEV = function(o) emitCmpEq(o, true) end
T.ISEQK = function(o) emitCmpEqK(o, false) end
T.ISNEK = function(o) emitCmpEqK(o, true) end
T.ISEQP = function(o)
	local a = J.a
	a:mov(rax, lay(o.d == 0 and "Value.nil" or (o.d == 1 and "Value.false" or "Value.true")))
	a:cmp(mem(rbx, 8 * o.a), rax); a:jne(afterJmp(o))
end
T.ISNEP = function(o)
	local a = J.a
	a:mov(rax, lay(o.d == 0 and "Value.nil" or (o.d == 1 and "Value.false" or "Value.true")))
	a:cmp(mem(rbx, 8 * o.a), rax); a:je(afterJmp(o))
end
T.ISLTK = function(o) emitCmpNum(o, "lt", "CMP_LT", "vk") end
T.ISGEK = function(o) emitCmpNum(o, "ge", "CMP_GE", "vk") end
T.ISLEK = function(o) emitCmpNum(o, "le", "CMP_LE", "vk") end
T.ISGTK = function(o) emitCmpNum(o, "gt", "CMP_GT", "vk") end
T.IST = function(o) emitTruth(o, true) end
T.ISF = function(o) emitTruth(o, false) end
T.ISTC = function(o)
	local a = J.a
	a:mov(rax, mem(rbx, 8 * o.d)); storeValue(o.a, rax)
	emitTruth(o, true)
end
T.ISFC = function(o)
	local a = J.a
	a:mov(rax, mem(rbx, 8 * o.d)); storeValue(o.a, rax)
	emitTruth(o, false)
end
T.JMP = function(o)
	local a = J.a
	if o.a ~= 0 and not J.noOpen then
		a:mov(rdi, rbx); a:add(rdi, 8 * o.a)
		callRt("closeUp")
	end
	if o.target ~= J.labByPos[o.pos + 1] then a:jmp(o.target) end
end
T.LOOP = function() end
T.FORI = function(o)
	local a = J.a
	savec(o.rpc); a:mov(rdi, rbx); a:mov(rsi, o.a)
	callRt("fori")
	a:test(rax, rax); a:jz(o.target)
end
T.FORL = function(o)
	local a = J.a
	local xi = readF(o.a, xmm0)
	local xl = readF(o.a + 1, xmm1)
	local xs = readF(o.a + 2, xmm2)
	a:addsd(xi, xs); storeF(o.a, xi)
	a:xorpd(xmm3, xmm3); a:ucomisd(xs, xmm3)
	local body, out, pos = newLabel("flb"), newLabel("flo"), newLabel("flp")
	a:ja(pos)
	a:ucomisd(xi, xl); a:jp(body); a:jb(out); a:jmp(body)
	bind(pos)
	a:ucomisd(xi, xl); a:ja(out)
	bind(body)
	storeF(o.a + 3, xi)
	a:jmp(o.target)
	bind(out)
end
local function iterFnCheck(o, field, ok)
	local a = J.a
	a:mov(rax, mem(rbx, 8 * (o.a - 3))); a:cmp(rax, mem(r12, gl(field)))
	a:je(ok)
	exitAt(o)
	bind(ok)
end
T.ISNEXT = function(o)
	local target = J.code[o.pos + 1 + (o.d - 0x8000)]
	local top = target and target & 0xFF
	local ok = newLabel("iso")
	if top == OP.ITERN then
		iterFnCheck(o, "nextFn", ok)
	elseif top == OP.ITERI then
		if not J.L["G.ipairsAux"] then return exitAt(o) end
		iterFnCheck(o, "ipairsAux", ok)
	end
	J.a:jmp(o.target)
end
T.ITERC = function(o)
	local a = J.a
	a:mov(rax, mem(rbx, 8 * (o.a - 3))); storeValue(o.a, rax)
	a:mov(rax, mem(rbx, 8 * (o.a - 2))); storeValue(o.a + 1, rax)
	a:mov(rax, mem(rbx, 8 * (o.a - 1))); storeValue(o.a + 2, rax)
	emitCall(o.a, 3, o.b, o.rpc)
end
T.ITERL = function(o)
	local a = J.a
	local out = newLabel("ilo")
	a:mov(rax, mem(rbx, 8 * o.a)); a:cmp(rax, mem(rsp, S_NIL)); a:je(out)
	local prev = J.code[o.pos - 1]
	if not prev or ((prev & 0xFF) ~= OP.ITERN and (prev & 0xFF) ~= OP.ITERI) then
		a:mov(rcx, mem(rbx, 8 * o.a)); storeValue(o.a - 1, rcx)
	end
	if o.target ~= J.labByPos[o.pos + 1] then a:jmp(o.target) end
	bind(out)
end
--- ITERN/ITERI return 0 for a non-specialized shape: run generic ITERC.
local function emitIterFallback(o)
	local a = J.a
	a:mov(rax, mem(rbx, 8 * (o.a - 3))); storeValue(o.a, rax)
	a:mov(rax, mem(rbx, 8 * (o.a - 2))); storeValue(o.a + 1, rax)
	a:mov(rax, mem(rbx, 8 * (o.a - 1))); storeValue(o.a + 2, rax)
	emitCall(o.a, 3, o.b, o.rpc)
	a:mov(rax, mem(rbx, 8 * o.a)); storeValue(o.a - 1, rax)
end
--- Dense-array ITERN/ITERI step; holes/hash/odd controls go to the C helper.
local function emitIterArray(o, miss, done)
	local a = J.a
	a:mov(r8, mem(rbx, 8 * (o.a - 2)))
	needKind(r8, lay("O_TAB"), miss)
	a:mov(r9, mem(rbx, 8 * (o.a - 1)))
	local zero, have = newLabel("it0"), newLabel("ith")
	a:cmp(r9, mem(rsp, S_NIL)); a:je(zero)
	needNum(r9, miss)
	a:movq(xmm0, r9); a:cvttsd2si(rax, xmm0); a:test(rax, rax); a:js(miss)
	a:jmp(have)
	bind(zero); a:mov(rax, 0)
	bind(have)
	a:inc(rax)
	a:test(rax, rax); a:jle(miss)
	a:mov(r10, r8); a:band(r10, mem(rsp, S_PAYL))
	load32(rcx, mem(r10, lay("Table.asize"))); a:cmp(rax, rcx); a:ja(miss)
	a:mov(rdx, mem(r10, lay("Table.arr")))
	a:mov(rsi, mem(rdx, rax, 8, -8)); a:cmp(rsi, mem(rsp, S_NIL)); a:je(miss)
	a:cvtsi2sd(xmm1, rax); storeF(o.a, xmm1); storeValue(o.a + 1, rsi); storeF(o.a - 1, xmm1)
	a:jmp(done)
end
local function emitIter(o, name, save)
	local a = J.a
	local fallback, done, miss = newLabel("itf"), newLabel("itd"), newLabel("itm")
	emitIterArray(o, miss, done)
	bind(miss)
	if save then savec(o.rpc) end
	a:mov(rdi, r12); a:mov(rsi, rbx); a:mov(rdx, o.a)
	if name == "itern" then a:callAbs(rt(name)) else callRt(name) end
	a:test(rax, rax); a:jz(fallback)
	a:jmp(done)
	bind(fallback)
	emitIterFallback(o)
	bind(done)
end
T.ITERN = function(o) emitIter(o, "itern", false) end
T.ITERI = function(o) emitIter(o, "iteri", true) end
T.TNEW = function(o)
	local a = J.a
	savec(o.rpc); a:mov(rdi, o.b); a:mov(rsi, o.c ~= 0 and (2 ^ o.c) or 0)
	callRt("newTab")
	a:bor(rax, mem(rsp, S_OBJTAG)); storeValue(o.a, rax)
end
T.GGET = function(o)
	local a = J.a
	a:mov(r8, mem(r12, gl("globals"))); loadK(r9, o.d)
	emitGetStr(o.a, r8, r9, o.rpc)
end
T.GSET = function(o)
	local a = J.a
	a:mov(r8, mem(r12, gl("globals"))); loadK(r9, o.d); a:mov(r11, mem(rbx, 8 * o.a))
	emitSetStr(r11, r8, r9, o.rpc, J.k[o.d] == "__index")
end
local function emitIndexGet(o, key)
	local a = J.a
	savec(o.rpc); a:mov(rdi, mem(rbx, 8 * o.b)); a:mov(rsi, key)
	callRt("getIndex"); storeValue(o.a, rax)
end
local function emitIndexSet(o, key)
	local a = J.a
	savec(o.rpc); a:mov(rdi, mem(rbx, 8 * o.b)); a:mov(rsi, key)
	a:mov(rdx, mem(rbx, 8 * o.a)); callRt("setIndex")
end
local function numKey(c)
	local a = J.a
	a:mov(rax, c); a:cvtsi2sd(xmm0, rax); a:movsd(mem(rsp, S_TMP), xmm0)
end
T.TGETV = function(o) emitIndexGet(o, mem(rbx, 8 * o.c)) end
T.TGETS = function(o)
	local a = J.a
	a:mov(r8, mem(rbx, 8 * o.b)); loadK(r9, o.c)
	emitGetStr(o.a, r8, r9, o.rpc)
end
T.TGETI = function(o) numKey(o.c); emitIndexGet(o, mem(rsp, S_TMP)) end
T.TSETV = function(o) emitIndexSet(o, mem(rbx, 8 * o.c)) end
T.TSETS = function(o)
	local a = J.a
	a:mov(r8, mem(rbx, 8 * o.b)); loadK(r9, o.c); a:mov(r11, mem(rbx, 8 * o.a))
	emitSetStr(r11, r8, r9, o.rpc, J.k[o.c] == "__index")
end
T.TSETI = function(o) numKey(o.c); emitIndexSet(o, mem(rsp, S_TMP)) end
T.SELF = function(o)
	local a = J.a
	a:mov(r8, mem(rbx, 8 * o.b)); a:mov(mem(rsp, S_TMP), r8)
	loadK(r9, o.c)
	emitGetStr(o.a, r8, r9, o.rpc)
	a:mov(rax, mem(rsp, S_TMP)); storeValue(o.a + 1, rax)
end
T.SETLIST = function(o)
	local a = J.a
	savec(o.rpc)
	if o.b == 0 then
		a:mov(rax, mem(r12, gl("top")))
		a:lea(rcx, mem(rbx, 8 * (o.a + 1)))
		a:sub(rax, rcx)
		a:sar(rax, 3)
		a:mov(r8, rax)
	else
		a:mov(r8, o.b - 1)
	end
	a:mov(rdi, r12); a:mov(rsi, rbx); a:mov(rdx, o.a); a:mov(rcx, o.c)
	callRt("setList")
end
T.UGET = function(o)
	local a = J.a
	a:mov(rax, mem(r14, lay("Frame.cl")))
	a:mov(rax, mem(rax, lay("Closure.uv") + 8 * o.d))
	a:mov(rax, mem(rax, lay("Upval.v"))); a:mov(rax, mem(rax, 0))
	storeValue(o.a, rax)
end
T.USET = function(o)
	local a = J.a
	local store = newLabel("ust")
	a:mov(r8, mem(r14, lay("Frame.cl"))); a:mov(r8, mem(r8, lay("Closure.uv") + 8 * o.d))
	a:mov(r9, mem(rbx, 8 * o.a)); a:lea(rcx, mem(r8, lay("Upval.closed")))
	a:cmp(mem(r8, lay("Upval.v")), rcx); a:jne(store)
	a:mov(rdi, r8); a:mov(rsi, r9)
	callRt("barrier")
	a:mov(r8, mem(r14, lay("Frame.cl"))); a:mov(r8, mem(r8, lay("Closure.uv") + 8 * o.d))
	a:mov(r9, mem(rbx, 8 * o.a))
	bind(store)
	a:mov(rax, mem(r8, lay("Upval.v"))); a:mov(mem(rax, 0), r9)
end
T.UCLO = function(o)
	if J.noOpen then return end
	local a = J.a
	a:mov(rdi, rbx); a:add(rdi, 8 * o.a)
	callRt("closeUp")
end
T.FNEW = function(o)
	local a = J.a
	savec(o.rpc)
	a:mov(rdi, r12); a:mov(rsi, rbx); a:mov(rdx, o.a)
	loadK(rcx, o.d); a:band(rcx, mem(rsp, S_PAYL))
	callRt("fnew")
end
T.CALL = function(o) emitCall(o.a, o.b, o.c, o.rpc) end
T.CALLT = function(o) exitAt(o) end
for _, name in ipairs({ "RET", "RET0", "RET1" }) do T[name] = emitRet end
T.VARG = function(o) emitVarg(o) end
T.VARGT = function(o) exitAt(o) end
local function emitGNum(r, o)
	local a = J.a
	a:mov(rax, mem(rbx, 8 * r)); a:band(rax, mem(rsp, S_QNAN)); a:cmp(rax, mem(rsp, S_QNAN))
	local ok = newLabel("gno")
	a:jne(ok)
	exitAt(o)
	bind(ok)
end
T.GNUM = function(o) emitGNum(o.a, o) end
T.GNUM2 = function(o) for _, r in ipairs({ o.a, o.b, o.c }) do emitGNum(r, o) end end
T.GSTR = function(o)
	local a = J.a
	local bad, ok = newLabel("gsb"), newLabel("gso")
	a:mov(r8, mem(rbx, 8 * o.a)); needKind(r8, lay("O_STR"), bad)
	a:jmp(ok)
	bind(bad); exitAt(o); bind(ok)
end
T.GTAB = function(o)
	local a = J.a
	local bad, ok = newLabel("gtb"), newLabel("gto")
	a:mov(r8, mem(rbx, 8 * o.a)); needKind(r8, lay("O_TAB"), bad)
	a:jmp(ok)
	bind(bad); exitAt(o); bind(ok)
end
T.GVAL = function(o)
	local a = J.a
	local ok = newLabel("gvo")
	a:mov(rax, mem(rbx, 8 * o.a)); a:cmp(rax, mem(r13, 8 * o.d)); a:je(ok)
	exitAt(o)
	bind(ok)
end
T.GFUN = function(o)
	local a = J.a
	local bad, ok = newLabel("gfb"), newLabel("gfo")
	a:mov(r8, mem(rbx, 8 * o.a)); a:mov(r9, mem(r13, 8 * o.d))
	a:mov(rax, r8); a:band(rax, mem(rsp, S_OBJTAG)); a:cmp(rax, mem(rsp, S_OBJTAG)); a:jne(bad)
	a:mov(rax, r8); a:band(rax, mem(rsp, S_PAYL))
	a:movzxb(rdx, mem(rax, lay("GCHead.kind"))); a:cmp(rdx, lay("O_CLO")); a:jne(bad)
	a:mov(rcx, r9); a:band(rcx, mem(rsp, S_PAYL))
	a:mov(rax, mem(rax, lay("Closure.p"))); a:mov(rcx, mem(rcx, lay("Closure.p")))
	a:cmp(rax, rcx); a:je(ok)
	bind(bad); exitAt(o); bind(ok)
end
T.FADD = function(o) emitFArith(o, "addsd", "vv") end
T.FSUB = function(o) emitFArith(o, "subsd", "vv") end
T.FMUL = function(o) emitFArith(o, "mulsd", "vv") end
T.FDIV = function(o) emitFArith(o, "divsd", "vv") end
T.FADDK = function(o) emitFArith(o, "addsd", "vk") end
T.FSUBK = function(o) emitFArith(o, "subsd", "vk") end
T.FMULK = function(o) emitFArith(o, "mulsd", "vk") end
T.FDIVK = function(o) emitFArith(o, "divsd", "vk") end
T.FSUBKV = function(o) emitFArith(o, "subsd", "kv") end
T.FDIVKV = function(o) emitFArith(o, "divsd", "kv") end
T.FMOD = function(o) emitFSpecial(o, "mod", "vv") end
T.FMODK = function(o) emitFSpecial(o, "mod", "vk") end
T.FPOW = function(o) emitFSpecial(o, "pow", "vv") end
T.FUNM = function(o)
	local a = J.a
	a:movsd(xmm0, readF(o.d, xmm0)); a:xorpd(xmm0, mem(rsp, S_SIGN))
	storeF(o.a, xmm0)
end
T.FLT = function(o) emitFCmp(o, "lt", "vv") end
T.FGE = function(o) emitFCmp(o, "ge", "vv") end
T.FLE = function(o) emitFCmp(o, "le", "vv") end
T.FGT = function(o) emitFCmp(o, "gt", "vv") end
T.FEQ = function(o) emitFCmp(o, "eq", "vv") end
T.FNE = function(o) emitFCmp(o, "ne", "vv") end
T.FLTK = function(o) emitFCmp(o, "lt", "vk") end
T.FGEK = function(o) emitFCmp(o, "ge", "vk") end
T.FLEK = function(o) emitFCmp(o, "le", "vk") end
T.FGTK = function(o) emitFCmp(o, "gt", "vk") end
T.FEQK = function(o) emitFCmp(o, "eq", "vk") end
T.FNEK = function(o) emitFCmp(o, "ne", "vk") end
T.TGETA = function(o) emitTGetA(o) end
T.TSETA = function(o) emitTSetA(o) end
T.TGETH = function(o)
	local a = J.a
	a:mov(r8, mem(rbx, 8 * o.b)); loadK(r9, o.c)
	emitGetStr(o.a, r8, r9, o.rpc)
end
T.TSETH = function(o)
	local a = J.a
	a:mov(r8, mem(rbx, 8 * o.b)); loadK(r9, o.c); a:mov(r11, mem(rbx, 8 * o.a))
	emitSetStr(r11, r8, r9, o.rpc, J.k[o.c] == "__index")
end
T.CALLL = function(o)
	local a = J.a
	local bad, done = newLabel("clo_b"), newLabel("clo_d")
	a:mov(r8, mem(rbx, 8 * o.a)); needKind(r8, lay("O_CLO"), bad)
	emitCall(o.a, o.b, o.c, o.rpc)
	a:jmp(done)
	bind(bad); exitAt(o); bind(done)
end
T.INTR = function(o) emitIntr(o) end
--- Cache numeric registers; reload after calls; skip captured/reshaped ones.
local function pickCache()
	local fs = J.rbo.framesize
	local writeBad, use, captured = {}, {}, {}
	local nested = J.proto.nested
	if type(nested) == "table" then
		for _, np in ipairs(nested) do
			local ok, pinfo = pcall(J.vm.proto, np)
			local desc = ok and type(pinfo) == "table" and type(pinfo.uvdesc) == "table" and pinfo.uvdesc or {}
			for _, slot in ipairs(desc) do
				if type(slot) == "number" and slot >= 0 then captured[slot] = true end
			end
		end
	end
	for _, o in ipairs(J.ins) do
		local mark = {}
		local function w(r) if r and r >= 0 and r < fs then mark[r] = true end end
		local name = o.name
		if o.spec.a == "dst" then w(o.a)
		elseif name == "KNIL" then for r = o.a, o.d do w(r) end
		elseif name == "FORI" then for r = o.a, o.a + 3 do w(r) end
		elseif name == "FORL" then w(o.a); w(o.a + 3)
		elseif name == "CALL" or name == "CALLL" or name == "GCALL" then
			if o.c == 0 then for r = o.a, fs - 1 do w(r) end
			elseif o.c >= 2 then for r = o.a, o.a + o.c - 2 do w(r) end end
		elseif name == "INTR" then w(o.a)
		elseif name == "ITERC" then for r = o.a, o.a + o.b - 2 do w(r) end
		elseif name == "ITERN" or name == "ITERI" then w(o.a); w(o.a + 1); w(o.a - 1)
		elseif name == "VARG" then
			if o.b == 0 then for r = o.a, fs - 1 do w(r) end
			else for r = o.a, o.a + o.b - 2 do w(r) end end
		elseif name == "VARGT" then w(o.a)
		elseif name == "SELF" then w(o.a); w(o.a + 1)
		elseif name == "ISTC" or name == "ISFC" then w(o.a) end
		if CACHEBAD[name] then for r in pairs(mark) do writeBad[r] = true end end
		local wf = name == "FORL" and 2 or (name == "FORI" and 1 or 0)
		if wf > 0 then
			for r = o.a, o.a + 2 do use[r] = (use[r] or 0) + wf end
		elseif FREAD[name] then
			local s = o.spec
			if s.a == "reg" then use[o.a] = (use[o.a] or 0) + 1 end
			if s.ad then
				if s.c == "reg" then use[o.d] = (use[o.d] or 0) + 1 end
			else
				if s.b == "reg" then use[o.b] = (use[o.b] or 0) + 1 end
				if s.c == "reg" then use[o.c] = (use[o.c] or 0) + 1 end
			end
		end
	end
	local cand = {}
	for r, n in pairs(use) do
		if r < fs and not captured[r] and not writeBad[r] then cand[#cand + 1] = { r = r, n = n } end
	end
	table.sort(cand, function(x, y)
		if x.n ~= y.n then return x.n > y.n end
		return x.r < y.r
	end)
	J.cache, J.cacheOf = {}, {}
	for i = 1, math.min(#cand, 10) do
		local r = cand[i].r
		J.cache[i] = r
		J.cacheOf[r] = x64["xmm" .. (5 + i)]
	end
end
local function prologue(check)
	local a = J.a
	local L = J.L
	a:push(rbx); a:push(r14)
	if J.usesXk then a:push(r13) end
	a:sub(rsp, J.frame)
	a:mov(rax, mem(r14, L["Frame.rbo"])); a:mov(rax, mem(rax, L["Rbo.code"]))
	a:mov(mem(rsp, S_CODE), rax)
	if check ~= false then
		local ok = newLabel("dep")
		a:mov(rax, mem(r12, gl("nframes"))); a:cmp(rax, 4096); a:jb(ok)
		savec(0); a:mov(rax, -1); a:jmp(J.epi)
		bind(ok)
	end
	a:mov(rax, mem(r14, L["Frame.cl"])); a:mov(rax, mem(rax, L["Closure.p"]))
	a:mov(mem(rsp, S_PROTO), rax)
	a:mov(rax, mem(rax, L["Proto.k"])); a:mov(mem(rsp, S_K), rax)
	if J.usesXk then
		a:mov(r13, mem(r14, L["Frame.rbo"])); a:mov(r13, mem(r13, L["Rbo.xk"]))
	end
	local consts = {
		{ S_QNAN, "Value.qnan" }, { S_OBJTAG, "Value.objtag" }, { S_PAYL, "Value.payl" },
		{ S_NIL, "Value.nil" }, { S_FALSE, "Value.false" }, { S_TRUE, "Value.true" },
		{ S_SIGN, "Value.sign" },
	}
	for _, c in ipairs(consts) do
		a:mov(rax, lay(c[2])); a:mov(mem(rsp, c[1]), rax)
	end
	for i, reg in ipairs(J.cache) do
		a:movsd(x64["xmm" .. (5 + i)], mem(rbx, 8 * reg))
	end
end
local function epilogue()
	local a = J.a
	bind(J.epi)
	a:add(rsp, J.frame)
	if J.usesXk then a:pop(r13) end
	a:pop(r14); a:pop(rbx)
	a:ret()
end
local function compileOne(vm, fn)
	local rbo = vm.rbo(fn)
	if type(rbo) ~= "table" then fail("no rbo") end
	local pinfo = vm.proto(fn)
	if type(pinfo) ~= "table" then fail("no proto") end
	local k = vm.k(fn)
	if type(k) ~= "table" then fail("no constants") end
	J = { vm = vm, L = vm.layout, rt = vm.rt, rbo = rbo, proto = pinfo, k = k,
		a = x64.new(), cache = {}, cacheOf = {}, xmm = {} }
	jitdecode.run(J, SPEC, newLabel, fail)
	pickCache()
	J.noOpen = type(J.proto.nested) ~= "table" or #J.proto.nested == 0
	J.usesXk = false
	for _, o in ipairs(J.ins) do
		if o.name == "GVAL" or o.name == "GFUN" or o.name == "GCT" then J.usesXk = true break end
	end
	-- Entry rsp is 8 mod 16; leave it 0 mod 16 at calls for the SysV ABI.
	J.frame = 96 + 16 + (J.usesXk and 0 or 8)
	J.epi = newLabel("epi")
	J.gprRbx, J.gprFrame = J.frame - 16, J.frame - 8
	prologue()
	for _, o in ipairs(J.ins) do
		bind(o.lab)
		local fnOp = T[o.name]
		if fnOp then fnOp(o) else exitAt(o) end
	end
	epilogue()
	local osr = rbo.osr or {}
	local offsets = {}
	for i = 1, #osr, 2 do
		local target = J.labByRpc[osr[i + 1]]
		if target then
			local stub = newLabel("osr" .. i)
			bind(stub)
			prologue(false)
			J.a:jmp(target)
			offsets[#offsets + 1] = J.a:labelPos(stub)
		else
			offsets[#offsets + 1] = false
		end
	end
	local bytes = J.a:bytes()
	if #bytes > 1048576 then fail("code too large") end
	local ok, err = vm.mcode(fn, bytes, offsets)
	if not ok then fail(tostring(err)) end
	return true
end
--- The C-ABI stub vm.enter installs: int enter(G*, Value *base, void *addr).
local function stubBytes(layout)
	local a = x64.new()
	a:push(rbx); a:push(r12); a:push(r14)
	a:mov(r12, rdi); a:mov(rbx, rsi); a:mov(rax, rdx)
	a:mov(r14, mem(r12, layout["G.frame"] or layout["GState.frame"]))
	a:call(rax)
	a:pop(r14); a:pop(r12); a:pop(rbx)
	a:ret()
	return a:bytes()
end
return function(vm)
	if type(vm) ~= "table" or type(vm.layout) ~= "table" or type(vm.rt) ~= "table" then
		if type(vm) == "table" and type(vm.log) == "function" then vm.log("jit: missing layout/rt") end
		return
	end
	local ok, err = vm.enter(stubBytes(vm.layout))
	if not ok then
		vm.log("jit: entry stub: " .. tostring(err))
		return
	end
	vm.onjit(function(fn)
		local okc, cerr = pcall(compileOne, vm, fn)
		J = nil
		if not okc then vm.log("jit: " .. tostring(cerr)) end
	end)
end

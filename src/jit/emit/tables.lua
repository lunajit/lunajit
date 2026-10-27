-- jit.emit.tables — the inline GETTAB/SETTAB/GETFIELD/SELF fast paths and
-- their runtime-helper fallbacks.  Extracted verbatim from codegen.lua
-- (UNITS.md U18).

local bit = require("bit")
local asm = require("lj.asm")
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor = rawmath.floor

local rax, rcx, rdx, rsi, rdi, rbp, r8, r9, r10, r11, r15 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rbp, asm.r8, asm.r9,
      asm.r10, asm.r11, asm.r15
local xmm0, xmm1 = asm.rax, asm.rcx

local M = {}

local PAYL = 2 ^ 48 - 1   -- the object-pointer mask

-- The canonical quiet NaN for doubles from outside the Value domain
-- (vm/value.h NUM_CANON_NAN).
local CANON_NAN = 0x7FF8000000000000

-- FNV-1a of a key string, memoized for the process: a key hash is a pure
-- function of the string and the same literals recur in every compile (J3).
local keyHashCache = {}

local function keyHash(s)
	local h = keyHashCache[s]
	if h ~= nil then return h end
	h = 2166136261
	for i = 1, #s do
		local x = bit.bxor(h, s:byte(i))
		local hi, lo = floor(x / 65536), x % 65536
		h = (((hi * 16777619) % 65536) * 65536 + lo * 16777619) % 4294967296
	end
	keyHashCache[s] = h
	return h
end

---@param e table
function M.install(e)
	local m, plan = e.m, e.plan
	local rt, consts, strs, strOff = plan.rt, plan.consts, plan.strs, plan.strOff
	local r12 = asm.r12
	local objTest, loadBoxed = e.objTest, e.loadBoxed

	-- The object pointer of the Value in rdi, into `dst`: `Value & PAYL`.
	local function payload(dst)
		m:mov(r11, PAYL)
		m:mov(dst, rdi)
		m:band(dst, r11)
	end

	-- [r10], the object pointer from `payload`, must be O_TAB.
	local function requireTab(slow)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 1)
		m:jne(slow)
	end

	-- The boxed nil in `dst`, for a probe's empty-slot test.
	local function boxedNil(dst)
		m:mov(dst, r15)
		m:add(dst, 1)
	end

	-- One open-addressing probe over `tab`'s hash part: the index comes from
	-- `hash`, the slot array is loaded into `slots`, and `key` is compared
	-- against slots[i].key.  `rcx` holds the boxed nil unless `setupNil` asks
	-- the probe to materialize it.  A hit jumps to `hit`; a table with no hash
	-- part jumps to `noHash` (the slow path), while the first free slot jumps
	-- to `empty` (nil is final only when there is no metatable).
	local function probe(tab, slots, key, hash, hit, noHash, empty, loop, setupNil)
		m:load(r11, tab, 20)           -- cap
		m:test(r11, r11)
		m:je(noHash)
		m:dec(r11)
		m:shl(r11, 4)                  -- mask in bytes
		m:mov(rax, hash)
		m:shl(rax, 4)
		m:band(rax, r11)
		m:load(slots, tab, 40)         -- slots
		m:mov(rdx, slots)
		m:add(rdx, rax)                -- &slots[i]
		m:load(r8, rdx, 0)             -- slots[i].key
		m:cmp(r8, key)
		m:je(hit)
		if setupNil then boxedNil(rcx) end
		m:label(loop)
		m:cmp(r8, rcx)
		m:je(empty)                    -- the first free slot: not present
		m:add(rax, 16)
		m:band(rax, r11)
		m:mov(rdx, slots)
		m:add(rdx, rax)
		m:load(r8, rdx, 0)
		m:cmp(r8, key)
		m:jne(loop)
		m:label(hit)
	end

	local function loadKeyConst(dst, k)
		if k >= 1 and k <= #consts and consts[k] then
			m:load(dst, r12, 8 * (k - 1))
		elseif k >= 1 and k <= #consts and strs[k] then
			m:mov(r10, r12)
			m:add(r10, strOff[k])
			m:mov(rsi, #strs[k])
			m:mov(rax, rt.str)
			m:mov(rdi, r10)
			m:call(rax)
			m:mov(dst, rax)
		else
			loadBoxed(dst, 1)   -- nil
		end
	end

	-- CType/cdata layout facts the aggregate fast paths read directly.
	-- vm/value.h pins them: CData.ct and CDataRef.ct both sit at 16, and the
	-- owned payload / reference pointer both at 32, so one kind test selects
	-- the addressing form.
	local CT_F32, CT_F64 = 0, 1
	local CT_I8, CT_U8, CT_I16, CT_U16, CT_I32, CT_U32 = 2, 3, 4, 5, 6, 7
	local CT_I64, CT_U64, CT_PTR = 8, 9, 10
	local CT_BOOL, CT_ARRAY = 15, 16
	local CT_SIZE, CT_BASE = 20, 40

	-- rdi = the cdata Value.  On success rcx = the storage address (the
	-- payload for an owned cdata, the reference's pointer otherwise) and rdx =
	-- its CType; rax, r8, r10 and r11 are scratch, rdi/rsi stay intact so the
	-- slow path can still call jitRtGettab.  Only a fixed array or a refined
	-- pointer has an element type here; everything else falls back.
	local function cdataBase(slow, tag, forWrite)
		objTest(rdi, r11)
		m:jne(slow)
		payload(r10)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 7)                 -- O_CD: payload lives inline
		m:je(tag .. "own")
		m:cmp(r11, 8)                 -- O_CDV: ptr at the same offset
		m:jne(slow)
		m:load(rcx, r10, 32)
		if forWrite then
			-- CDREF_READONLY: writing through a const view is an error, so
			-- let cdataSet raise it on the generic path.
			m:loadb(r11, r10, 40)
			m:test(r11, 1)
			m:jne(slow)
		end
		m:jmp(tag .. "cat")
		m:label(tag .. "own")
		m:mov(rcx, r10)
		m:add(rcx, 32)
		m:label(tag .. "cat")
		m:load(rdx, r10, 16)          -- CType*
		m:loadb(r11, rdx, 16)         -- ct->ct
		m:cmp(r11, CT_ARRAY)
		m:je(tag .. "arr")
		m:cmp(r11, CT_PTR)
		m:jne(slow)
		m:load(rax, rcx, 0)           -- the pointer payload
		m:mov(rcx, rax)
		m:load(rdx, rdx, CT_BASE)
		m:test(rdx, rdx)
		m:je(slow)                    -- a generic pointer has no element type
		m:loadl(r11, rdx, CT_SIZE)
		m:test(r11, r11)
		m:je(slow)                    -- pointer arith on a sizeless type errors
		m:jmp(tag .. "elem")
		m:label(tag .. "arr")
		m:load(rdx, rdx, CT_BASE)
		m:test(rdx, rdx)
		m:je(slow)
		m:loadl(r11, rdx, CT_SIZE)    -- element stride, zero-extended
		m:label(tag .. "elem")
	end

	-- rdi/rsi as cdataBase left them, r11 = the element stride.  On success
	-- rax = the index and the element count has been folded into rcx.  A
	-- numeric key must be integral; an integer cdata key is loaded exactly.
	-- Anything else (including a cdata reference) goes to the generic helper.
	local function cdataIndex(keySlot, slow, tag)
		local num, done = tag .. "num", tag .. "idx"
		m:mov(rax, rsi)
		m:band(rax, r15)
		m:cmp(rax, r15)
		m:jne(num)
		m:mov(rax, rsi)
		m:sar(rax, 48)
		m:cmp(rax, -4)
		m:jne(slow)
		m:mov(rax, PAYL)
		m:mov(r8, rsi)
		m:band(r8, rax)
		m:loadb(rax, r8, 0)
		m:cmp(rax, 7)
		m:jne(slow)                   -- references and other kinds go generic
		m:load(rax, r8, 16)
		m:loadb(rax, rax, 16)         -- the key cdata's ct
		m:cmp(rax, CT_I8)
		m:jl(slow)
		m:cmp(rax, CT_U64)
		m:jg(slow)
		local function ci(label, body)
			m:cmp(rax, label)
			m:je(tag .. body)
		end
		ci(CT_I8, "ci8") ci(CT_U8, "cu8") ci(CT_I16, "ci16") ci(CT_U16, "cu16")
		ci(CT_I32, "ci32") ci(CT_U32, "cu32")
		ci(CT_I64, "ci64") ci(CT_U64, "cu64")
		local function loadByte(hi)
			m:loadb(rax, r8, 32)
			if hi then
				m:loadb(r10, r8, 33)
				m:shl(r10, 8)
				m:bor(rax, r10)
			end
		end
		m:label(tag .. "ci8")
		m:loadb(rax, r8, 32) m:shl(rax, 56) m:sar(rax, 56) m:jmp(done)
		m:label(tag .. "cu8")
		loadByte(false) m:jmp(done)
		m:label(tag .. "ci16")
		loadByte(true) m:shl(rax, 48) m:sar(rax, 48) m:jmp(done)
		m:label(tag .. "cu16")
		loadByte(true) m:jmp(done)
		m:label(tag .. "ci32")
		m:loadl(rax, r8, 32) m:movsxd(rax, rax) m:jmp(done)
		m:label(tag .. "cu32")
		m:loadl(rax, r8, 32) m:jmp(done)
		m:label(tag .. "ci64")
		m:load(rax, r8, 32) m:jmp(done)
		m:label(tag .. "cu64")
		m:load(rax, r8, 32) m:jmp(done)
		m:label(num)
		m:loadsd(xmm0, rbp, keySlot)
		m:cvttsd2si(rax, xmm0)
		m:cvtsi2sd(xmm1, rax)
		m:ucomisd(xmm1, xmm0)
		m:jp(slow)                    -- unordered (NaN): cvttsd2si made INT64_MIN
		m:jne(slow)                   -- fractional or out of int64 range
		m:label(done)
		m:imul(rax, r11)
		m:add(rcx, rax)
		m:loadb(rax, rdx, 16)         -- the element type, for the scalar dispatch
	end

	-- Reads an element into rax and jumps to `done`, the same convention the
	-- inline GETTAB paths use.  Scalars only; an aggregate element goes back
	-- to the helper, which materializes the reference.
	local function cdataScalarGet(slow, done, tag)
		local function numOut()
			m:cvtsi2sd(xmm0, r10)
			m:movqXmmGpr(rax, xmm0)
		end
		local function word()
			m:loadb(r10, rcx, 0)
			m:loadb(r11, rcx, 1)
			m:shl(r11, 8)
			m:bor(r10, r11)
		end
		local function choose(ct, label)
			m:cmp(rax, ct)
			m:je(tag .. label)
		end
		choose(CT_I32, "i32") choose(CT_U32, "u32")
		choose(CT_F64, "f64") choose(CT_F32, "f32")
		choose(CT_I64, "i64") choose(CT_U64, "u64")
		choose(CT_PTR, "ptr") choose(CT_BOOL, "bool")
		choose(CT_I8, "i8") choose(CT_U8, "u8")
		choose(CT_I16, "i16") choose(CT_U16, "u16")
		m:jmp(slow)
		m:label(tag .. "i32")
		m:loadl(r10, rcx, 0) m:movsxd(r10, r10) numOut() m:jmp(done)
		m:label(tag .. "u32")
		m:loadl(r10, rcx, 0) numOut() m:jmp(done)
		m:label(tag .. "f64")
		-- Element memory is outside the Value domain: a NaN payload stored
		-- there could read back as an object tag (vm/value.h NUM_CANON_NAN).
		-- Replace every NaN with the canonical quiet NaN; the numeric path adds
		-- one register move, one compare and one not-taken branch.
		m:load(rax, rcx, 0)
		m:movqGprXmm(xmm0, rax)
		m:ucomisd(xmm0, xmm0)
		m:jnp(tag .. "f64n")
		m:mov(rax, CANON_NAN)
		m:label(tag .. "f64n")
		m:jmp(done)
		m:label(tag .. "f32")
		m:loadl(r10, rcx, 0)
		m:movqGprXmm(xmm0, r10)
		m:cvtss2sd(xmm0, xmm0)
		m:ucomisd(xmm0, xmm0)
		m:jnp(tag .. "f32n")
		m:mov(r10, CANON_NAN)
		m:movqGprXmm(xmm0, r10)
		m:label(tag .. "f32n")
		m:movqXmmGpr(rax, xmm0)
		m:jmp(done)
		m:label(tag .. "i64")
		m:load(rdi, rcx, 0)
		m:mov(rax, rt.boxi64) m:call(rax) m:jmp(done)
		m:label(tag .. "u64")
		m:load(rdi, rcx, 0)
		m:mov(rax, rt.boxu64) m:call(rax) m:jmp(done)
		m:label(tag .. "ptr")
		m:mov(rdi, rdx)
		m:load(rsi, rcx, 0)
		m:mov(rax, rt.ptrboxof) m:call(rax) m:jmp(done)
		m:label(tag .. "bool")
		m:loadb(r10, rcx, 0)
		m:test(r10, r10)
		m:je(tag .. "bfalse")
		loadBoxed(rax, 3)
		m:jmp(done)
		m:label(tag .. "bfalse")
		loadBoxed(rax, 2)
		m:jmp(done)
		m:label(tag .. "i8")
		m:loadb(r10, rcx, 0) m:shl(r10, 56) m:sar(r10, 56) numOut() m:jmp(done)
		m:label(tag .. "u8")
		m:loadb(r10, rcx, 0) numOut() m:jmp(done)
		m:label(tag .. "i16")
		word() m:shl(r10, 48) m:sar(r10, 48) numOut() m:jmp(done)
		m:label(tag .. "u16")
		word() numOut() m:jmp(done)
	end

	-- GETTAB on a fixed array or a pointer with scalar elements.
	local function emitFastCdataGet(slow, done, keySlot, tag)
		cdataBase(slow, tag)
		cdataIndex(keySlot, slow, tag)
		cdataScalarGet(slow, done, tag)
	end

	-- SETTAB on the same shapes.  Only a plain Lua number is stored inline:
	-- cdata values and the unsigned-at-2^63 corner go back to the interpreter
	-- helper, which owns those exact conversions.
	local function emitFastCdataSet(slow, done, keySlot, tag)
		m:mov(r9, rdx)                -- preserve the value across the prologue
		cdataBase(slow, tag, true)
		cdataIndex(keySlot, slow, tag)
		m:mov(r10, r9)
		m:band(r10, r15)
		m:cmp(r10, r15)
		m:je(slow)                    -- not a number: jitRtSettab converts
		local function utf64(reg)
			m:mov(r11, 1)
			m:shl(r11, 63)
			m:cmp(reg, r11)
			m:je(slow)                -- >= 2^63 needs ffiNumToU64's wrap
		end
		local function conv()
			m:movqGprXmm(xmm0, r9)
			m:cvttsd2si(r10, xmm0)
		end
		local function choose(ct, label)
			m:cmp(rax, ct)
			m:je(tag .. label)
		end
		choose(CT_I32, "i32") choose(CT_U32, "u32")
		choose(CT_F64, "f64") choose(CT_F32, "f32")
		choose(CT_I64, "i64") choose(CT_U64, "u64")
		choose(CT_PTR, "ptr")
		m:jmp(slow)
		m:label(tag .. "i32")
		conv() m:storel(rcx, 0, r10) m:jmp(done)
		m:label(tag .. "u32")
		conv() utf64(r10) m:storel(rcx, 0, r10) m:jmp(done)
		m:label(tag .. "f64")
		m:movqGprXmm(xmm0, r9) m:storesd(rcx, 0, xmm0) m:jmp(done)
		m:label(tag .. "f32")
		m:movqGprXmm(xmm0, r9)
		m:cvtsd2ss(xmm0, xmm0)
		m:movqXmmGpr(r10, xmm0)
		m:storel(rcx, 0, r10)
		m:jmp(done)
		m:label(tag .. "i64")
		conv() m:store(rcx, 0, r10) m:jmp(done)
		m:label(tag .. "u64")
		conv() utf64(r10) m:store(rcx, 0, r10) m:jmp(done)
		m:label(tag .. "ptr")
		conv() utf64(r10) m:store(rcx, 0, r10) m:jmp(done)
	end

	local function emitFastGetTab(slow, done, keySlot, proven)
		if not proven then
			objTest(rdi, r11)
			m:jne(slow)
		end
		payload(r10)
		if not proven then requireTab(slow) end
		-- Three checks classify the key, and nothing else is needed: a
		-- non-number Value is always a quiet NaN as a double, and cvttsd2si
		-- maps every NaN and every out-of-range double to INT64_MIN.  The
		-- signed compare against 1 rejects that (-2^63 < 1), the round-trip
		-- through cvtsi2sd rejects a fractional key, and the unsigned compare
		-- against `alen` rejects everything above the array part.  So an
		-- explicit `isNum(k)` test and a 2^32 range test would both be dead:
		-- they reject a subset of what these three already reject.
		m:loadl(r11, r10, 24)  -- alen (issued early: its latency overlaps)
		m:load(rdx, r10, 32)   -- t->arr
		m:loadsd(xmm0, rbp, keySlot)
		m:cvttsd2si(rax, xmm0)
		m:cmp(rax, 1)
		m:jl(slow)
		m:cvtsi2sd(xmm1, rax)
		m:ucomisd(xmm1, xmm0)
		m:jne(slow)            -- not integral (unordered too, on a NaN)
		m:cmp(rax, r11)
		m:ja(slow)             -- unsigned: also rejects a negative key
		m:dec(rax)
		m:shl(rax, 3)
		m:add(rdx, rax)
		m:load(rax, rdx, 0)
		loadBoxed(r11, 1)
		m:cmp(rax, r11)
		m:jne(done)
		m:load(r11, r10, 112)   -- t->meta
		m:test(r11, r11)
		m:jne(slow)
		m:jmp(done)
	end

	local function emitFastGetField(slow, done, hash, dstSlot, tag)
		local loop, hit = "gfq" .. tag, "gfh" .. tag
		objTest(rdi, r11)
		m:jne(slow)
		payload(r10)
		requireTab(slow)
		probe(r10, r9, rsi, hash, hit, slow, hit, loop, true)
		m:load(rax, rdx, 8)       -- slots[i].val
		loadBoxed(r8, 1)
		m:cmp(rax, r8)
		m:je(slow)
		m:jmp(done)
	end

	local function emitSelfLookup(slow, done, hash, tag)
		local p1, h1, m1 = "sq" .. tag, "sh" .. tag, "sm" .. tag
		local p2, h2 = "sq2" .. tag, "sh2" .. tag
		local p3, h3 = "sq3" .. tag, "sh3" .. tag
		local nonil = "sni" .. tag

		objTest(rdi, r11)
		m:jne(slow)
		payload(r10)
		requireTab(slow)
		m:mov(rdi, rt.mmname)
		m:load(rdi, rdi, 8 * 0)       -- mmName[MM_INDEX] is "__index"
		boxedNil(rcx)

		probe(r10, r9, rsi, hash, h1, m1, m1, p1, false)
		m:load(rax, rdx, 8)           -- the value
		m:cmp(rax, rcx)
		m:je(m1)                      -- nil here is not final: __index
		m:jmp(done)

		m:label(m1)
		m:load(r9, r10, 112)          -- t->meta
		m:test(r9, r9)
		m:je(nonil)                   -- no metatable: absent is nil
		m:mov(r11, PAYL)
		m:band(r9, r11)
		m:loadb(r11, r9, 0)
		m:cmp(r11, 1)
		m:jne(slow)                   -- a non-table metatable

		probe(r9, r10, rdi, keyHash("__index"), h2, slow, slow, p2, false)
		m:load(r10, rdx, 8)           -- the __index value
		objTest(r10, r11)
		m:jne(slow)                   -- not an object: a function or absent
		m:mov(r11, PAYL)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 1)
		m:jne(slow)                   -- not a table

		probe(r10, r9, rsi, hash, h3, slow, slow, p3, false)
		m:load(rax, rdx, 8)
		m:cmp(rax, rcx)
		m:je(slow)                    -- nil: the chain may continue further
		m:jmp(done)

		m:label(nonil)
		loadBoxed(rax, 1)
		m:jmp(done)
	end

	local function emitFastSetTab(slow, done, keySlot, proven)
		if not proven then
			objTest(rdi, r11)
			m:jne(slow)
		end
		payload(r10)
		if not proven then requireTab(slow) end
		m:loadb(r11, r10, 2)   -- flags
		m:test(r11, r11)
		m:jne(slow)
		m:loadsd(xmm0, rbp, keySlot)
		m:cvttsd2si(rax, xmm0)
		m:cmp(rax, 1)
		m:jl(slow)             -- 0, negatives, and every NaN or out-of-range
		                       -- double, which cvttsd2si turns into INT64_MIN;
		                       -- a non-number Value is always such a NaN
		                       -- (emitFastGetTab has the same three checks)
		m:cvtsi2sd(xmm1, rax)
		m:ucomisd(xmm1, xmm0)
		m:jne(slow)            -- not integral
		m:load(r11, r10, 112)  -- t->meta
		m:test(r11, r11)
		m:jne(slow)
		m:loadl(r11, r10, 24)  -- alen
		m:cmp(rax, r11)
		m:jbe(done .. "w")    -- occupied slot: raw write
		m:inc(r11)             -- alen + 1
		m:cmp(rax, r11)
		m:jne(slow)            -- sparse key
		m:loadl(r11, r10, 16)  -- t->n
		m:test(r11, r11)
		m:jne(slow)
		loadBoxed(r11, 1)
		m:cmp(rdx, r11)
		m:je(slow)
		m:loadl(r11, r10, 28)  -- t->acap
		m:cmp(rax, r11)
		m:ja(slow)             -- needs growth: the helper reallocs
		m:storel(r10, 24, rax) -- alen = ai
		m:label(done .. "w")
		m:load(r11, r10, 32)   -- t->arr
		m:dec(rax)
		m:shl(rax, 3)
		m:add(r11, rax)
		m:store(r11, 0, rdx)   -- arr[ai-1] = v
		m:jmp(done)
	end

	-- The hash-part half of setTabFast (vm/jitruntime.h) for a constant-string
	-- key: a raw write when the table is not sealed or frozen, has no
	-- metatable (so nothing can route the store through __newindex), has a
	-- hash part, and is below the load factor at which tabSet rehashes.  The
	-- probe then lands on the key's own slot or the first free one, and either
	-- way the store is the one tabSet performs.  Every other case jumps to
	-- `slow`, which re-establishes the helper's arguments and calls
	-- jitRtSettab: this path is a subset of setTabFast's raw-write branch, so
	-- it can never disagree with it.  Correctness does not depend on where it
	-- is emitted -- the guards are complete -- but profitability does: ops_core
	-- emits it only for a table this code just built (freshTable), because a
	-- table from elsewhere usually sends the guards to `slow` anyway.
	local function emitFastSetField(slow, done, hash, tag, valSlot)
		local loop, hit, empty = "sfq" .. tag, "sfh" .. tag, "sfe" .. tag
		objTest(rdi, r11)
		m:jne(slow)
		payload(r10)
		requireTab(slow)
		m:loadb(r11, r10, 2)      -- flags
		m:test(r11, r11)
		m:jne(slow)               -- sealed or frozen
		m:load(r11, r10, 112)     -- t->meta
		m:test(r11, r11)
		m:jne(slow)               -- __newindex may own the store
		m:loadl(r11, r10, 20)     -- cap
		m:test(r11, r11)
		m:je(slow)                -- no hash part yet: tabSet allocates one
		m:loadl(rax, r10, 16)     -- n
		m:mov(rdx, r11)
		m:shr(rdx, 1)             -- (cap + 1) / 2 == cap >> 1, cap a power of two
		m:cmp(rax, rdx)
		m:jae(slow)               -- tabSet would rehash at this load factor
		probe(r10, r9, rsi, hash, hit, slow, empty, loop, true)
		m:load(r8, rbp, valSlot)
		m:store(rdx, 8, r8)       -- slots[i].val = v
		m:jmp(done)
		m:label(empty)
		m:store(rdx, 0, rsi)      -- slots[i].key = key
		m:load(r8, rbp, valSlot)
		m:store(rdx, 8, r8)       -- slots[i].val = v
		m:loadl(r11, r10, 16)
		m:inc(r11)
		m:storel(r10, 16, r11)    -- t->n++
		m:jmp(done)
	end

	e.keyHash, e.loadKeyConst = keyHash, loadKeyConst
	e.emitFastGetTab = emitFastGetTab
	e.emitFastCdataGet, e.emitFastCdataSet = emitFastCdataGet, emitFastCdataSet
	e.emitFastGetField, e.emitSelfLookup = emitFastGetField, emitSelfLookup
	e.emitFastSetTab, e.emitFastSetField = emitFastSetTab, emitFastSetField
end

return M

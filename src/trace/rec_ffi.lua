-- Recorder extension: the FFI (PLAN.md §FFI "JIT" and the Phase 4 slice).
--
-- Registered as `return function(R) ... end` by src/trace/record.lua, last, so
-- it can wrap the generic table/arith handlers and supply the CALL hook
-- rec_call.lua consults for foreign calls and ctype constructors.
--
-- Covered:
--   * cdata field/element access (O_CD owned cdata, O_CDV reference views and
--     O_VSTRUCT value structs): a ctype guard on the object, a constant field
--     offset or scaled index, then an XLOAD/XSTORE with the field's C width
--     and signedness.  Aggregates become cdata views through helpers.
--   * 64-bit integer cdata arithmetic and comparisons as I64/U64 IR ops in
--     GPRs; the box is materialized only where a snapshot needs a Lua value
--     (prepSnap emits CNEWI, which the sink pass can remove).
--   * ffi.u64(x)/ffi.i64(x)/scalar and value-struct constructors as CNEW /
--     CNEWI, and tonumber(cdata).
--   * direct FFI calls (bound FFun objects and function-pointer cdata) as
--     CALLXS with the SysV register shape, a pending-callback guard after the
--     call and value-struct pointer parameters marshalled through a temp.
--   * ffi.copy / ffi.fill / ffi.string through C helpers.
--
-- Anything outside these shapes aborts with a named reason; the interpreter
-- keeps running the loop.

return function(R)
	local T, GUARD, IR, OP = R.T, R.GUARD, R.IR, R.OP
	local basetype = R.basetype
	local REF_BIAS = R.REF_BIAS

	-- CType.ct codes (vm/lj.h) and FFun signature kinds (vm/ffi.h).
	local CT = {
		F32 = 0, F64 = 1, I8 = 2, U8 = 3, I16 = 4, U16 = 5, I32 = 6, U32 = 7,
		I64 = 8, U64 = 9, PTR = 10, STRUCT = 11, VOID = 12, FN = 13,
		STR = 14, BOOL = 15, ARRAY = 16, UNION = 17, VSTRUCT = 18,
	}
	local F = {
		VOID = 0, BOOL = 1, INT = 2, I64 = 3, U64 = 4, F32 = 5,
		DOUBLE = 6, STR = 7, PTR = 8,
	}

	local function fail(x) R.fail(x) end
	local function cdc(v) return R.vm.cdkind(v) end
	local function ctof(v) return R.vm.ctof(v) end
	local function ctc(ct) return R.vm.ctcode(ct) end
	local function isIntCode(c) return c >= CT.I8 and c <= CT.U64 end
	local function isAggCode(c)
		return c == CT.STRUCT or c == CT.UNION or c == CT.ARRAY
			or c == CT.VSTRUCT
	end
	local function isFloatCode(c) return c == CT.F32 or c == CT.F64 end

	-- C width/sign for XLOAD/XSTORE, keyed by the field's ctype code.
	local KIND = {
		[CT.I8] = { sz = 1, sgn = true }, [CT.U8] = { sz = 1 },
		[CT.I16] = { sz = 2, sgn = true }, [CT.U16] = { sz = 2 },
		[CT.I32] = { sz = 4, sgn = true }, [CT.U32] = { sz = 4 },
		[CT.I64] = { sz = 8, sgn = true }, [CT.U64] = { sz = 8 },
		[CT.PTR] = { sz = 8 }, [CT.FN] = { sz = 8 },
		[CT.F32] = { fp = "f32" }, [CT.F64] = { fp = "f64" },
		[CT.BOOL] = { sz = 1, bool = true },
	}

	local function kct(J, ct) return R.kgc(J, ct, T.CDATA) end

	--- A C helper call emitted as CALLS/CARG.  The helper's arguments follow
	--- the backend ABI: objects as raw GPR pointers, numbers in XMM.
	local function ccall(J, name, t, args)
		local chain = 0
		for i = 1, #args do
			chain = R.emit(J, "CARG", T.NIL, chain, args[i])
		end
		local r = R.emit(J, "CALLS", t, chain, 0)
		if not r then fail("ffi") end
		J.J.helper[r] = name
		return r
	end

	--- Guard that the cdata-like object `ref` has ctype `ct` (the ct pointer
	--- lives at offset 8 in CData, CDataRef and VStruct alike).
	local function guardCt(J, pc, ref, ct)
		local cp = R.emit(J, "FLOAD", T.PTR, ref, 12)
		if not cp then fail("ffi") end
		R.guard(J, pc, "EQ", T.PTR + GUARD, cp, kct(J, ct))
	end

	--- The payload/data pointer of a cdata-like value: an owned CData stores
	--- its payload inline at +24, a reference view or value struct stores a
	--- pointer there.
	local function dataAddr(J, ref, kind)
		local r
		if kind == 0 then
			r = R.emit(J, "FREF", T.PTR, ref, 13)
		else
			r = R.emit(J, "FLOAD", T.PTR, ref, 13)
		end
		if not r then fail("ffi") end
		return r
	end

	local function addOff(J, base, off)
		if not off or off == 0 then return base end
		local r = R.emit(J, "AREF", T.PTR, base, J.J:kint(off))
		if not r then fail("ffi") end
		J.J.ascale[r] = 1
		return r
	end

	-- ------------------------------------------------------- value access

	local LOADT = {
		[CT.I64] = T.I64, [CT.U64] = T.U64, [CT.F32] = T.NUM,
		[CT.F64] = T.NUM, [CT.PTR] = T.PTR, [CT.FN] = T.PTR,
	}

	local function xload(J, addr, off, fcode)
		local k = KIND[fcode]
		-- mem.lua's forwarding runs inside the fold, before the ref exists:
		-- hand it the new load's C width through J.xnext (never through a
		-- guessed ref index, which a folded/CSE'd instruction would not own).
		J.J.xnext = k
		local r = R.emit(J, "XLOAD", LOADT[fcode] or T.INT, addr, off)
		J.J.xnext = nil
		if not r then fail("ffi") end
		J.J.xkind[r] = k
		J.J.xoff[r] = off
		return r
	end

	local function xstore(J, addr, off, fcode, t, vref)
		local r = R.emit(J, "XSTORE", T.NIL, addr, vref)
		if not r then fail("ffi") end
		J.J.xkind[r] = KIND[fcode]
		J.J.xoff[r] = off
		return r
	end

	--- A cdata value's numeric payload as a NUM ref.
	local function unboxNum(J, pc, ref, v)
		local bt = basetype(J.J.t[ref])
		if bt == T.NUM then return ref end
		if bt == T.INT then
			local r = R.emit(J, "CONV", T.NUM, ref, IR.convmode(T.INT, T.NUM))
			if not r then fail("ffi") end
			return r
		end
		if bt == T.I64 then
			local r = R.emit(J, "CONV", T.NUM, ref, IR.convmode(T.I64, T.NUM))
			if not r then fail("ffi") end
			return r
		end
		if bt == T.U64 then return ccall(J, "u64tonum", T.NUM, { ref }) end
		if bt ~= T.CDATA then fail("ffi:num") end
		local ct = ctof(v)
		if not ct then fail("ffi:num") end
		local code = ctc(ct)
		guardCt(J, pc, ref, ct)
		local a = dataAddr(J, ref, cdc(v))
		if isFloatCode(code) then return xload(J, a, 0, code) end
		if code == CT.BOOL then
			local byte = xload(J, a, 0, CT.U8)
			return R.emit(J, "CONV", T.NUM, byte, IR.convmode(T.INT, T.NUM))
		end
		if isIntCode(code) then
			local iv = xload(J, a, 0, code)
			return R.emit(J, "CONV", T.NUM, iv, IR.convmode(T.INT, T.NUM))
		end
		fail("ffi:num")
	end

	--- An integer cdata value as a 64-bit GPR ref (I64 or U64 type tag).
	--- Non-U64 ctypes sign-extend (the interpreter's cdataToI64).
	local function unboxInt(J, pc, ref, v)
		local ct = ctof(v)
		if not ct then fail("ffi:int") end
		local code = ctc(ct)
		local uns = code == CT.U64
		guardCt(J, pc, ref, ct)
		local a = dataAddr(J, ref, cdc(v))
		if not isIntCode(code) then fail("ffi:int") end
		local r = xload(J, a, 0, code)
		if uns then
			-- A load narrower than 64 bits already zero-extends.
			if code ~= CT.U64 then
				local c = R.emit(J, "CONV", T.U64, r, IR.convmode(T.INT, T.U64))
				if not c then fail("ffi") end
				return c
			end
			return r
		end
		if code ~= CT.I64 then
			local c = R.emit(J, "CONV", T.I64, r, IR.convmode(T.INT, T.I64))
			if not c then fail("ffi") end
			return c
		end
		return r
	end

	--- Any operand as a 64-bit ref, converting numbers exactly as the
	--- interpreter's ffiNumToI64/ffiNumToU64 do.
	local function toInt64(J, pc, ref, v, uns)
		local bt = basetype(J.J.t[ref])
		local want = uns and T.U64 or T.I64
		if bt == T.I64 or bt == T.U64 then return ref end
		if bt == T.INT then
			local r = R.emit(J, "CONV", want, ref, IR.convmode(T.INT, want))
			if not r then fail("ffi") end
			return r
		end
		if bt == T.NUM then
			if uns then return ccall(J, "numtou64", T.U64, { ref }) end
			local r = R.emit(J, "CONV", T.I64, ref, IR.convmode(T.NUM, T.I64))
			if not r then fail("ffi") end
			return r
		end
		if bt == T.CDATA then
			local ct = ctof(v)
			if not ct then fail("ffi:int") end
			local code = ctc(ct)
			if isFloatCode(code) then
				local n = unboxNum(J, pc, ref, v)
				if uns then return ccall(J, "numtou64", T.U64, { n }) end
				local r = R.emit(J, "CONV", T.I64, n, IR.convmode(T.NUM, T.I64))
				if not r then fail("ffi") end
				return r
			end
			return unboxInt(J, pc, ref, v)
		end
		fail("ffi:int")
	end

	--- A pointer-typed argument as a raw PTR ref (the interpreter's
	--- valueToPtr): strings pass their bytes, pointer cdata its payload,
	--- arrays/structs/unions their storage address, nil NULL.
	local function toPtr(J, pc, ref, v)
		local bt = basetype(J.J.t[ref])
		if bt == T.STR then
			local r = R.emit(J, "STRREF", T.PTR, ref, J.J:kint(0))
			if not r then fail("ffi") end
			return r
		end
		if bt == T.NIL or bt == T.FALSE or bt == T.TRUE then
			return J.J:knull()
		end
		if bt == T.NUM or bt == T.INT then
			-- A number is cast through ffiNumToU64.
			local iv = toInt64(J, pc, ref, v, true)
			return iv
		end
		if bt == T.CDATA then
			local ct = ctof(v)
			if not ct then fail("ffi:ptr") end
			local kind = cdc(v)
			local code = ctc(ct)
			guardCt(J, pc, ref, ct)
			if code == CT.PTR or code == CT.FN then
				local a = R.emit(J, "FLOAD", T.PTR, ref, 13)
				if not a then fail("ffi") end
				return a
			end
			if kind == 0 and (code == CT.ARRAY or code == CT.STRUCT
				or code == CT.UNION) then
				return dataAddr(J, ref, 0)
			end
			if kind == 2 then fail("ffi:vsptr") end
			return dataAddr(J, ref, kind)
		end
		fail("ffi:ptr")
	end

	--- A length/byte argument as an INT ref, guarded into the native's range.
	local function toLength(J, pc, ref, v)
		local bt = basetype(J.J.t[ref])
		if bt == T.INT then
			R.guard(J, pc, "GE", T.INT + GUARD, ref, J.J:kint(0))
			return ref
		end
		if bt == T.NUM then
			local idx = R.narrow.index(J, pc, ref)
			R.guard(J, pc, "GE", T.INT + GUARD, idx, J.J:kint(0))
			return idx
		end
		if bt == T.I64 or bt == T.U64 then
			local c = R.emit(J, "CONV", T.INT, ref, IR.convmode(bt, T.INT))
			if not c then fail("ffi") end
			R.guard(J, pc, "GE", T.INT + GUARD, c, J.J:kint(0))
			return c
		end
		if bt == T.CDATA then
			local iv = toInt64(J, pc, ref, v, false)
			local c = R.emit(J, "CONV", T.INT, iv, IR.convmode(T.I64, T.INT))
			if not c then fail("ffi") end
			R.guard(J, pc, "GE", T.INT + GUARD, c, J.J:kint(0))
			return c
		end
		fail("ffi:len")
	end

	--- A field/element read at `addr + off` (packed for a value struct).
	local function readAt(J, pc, owner, addr, off, fct, fcode, vbase, actual)
		if fcode == CT.BOOL then
			local byte = xload(J, addOff(J, addr, off), 0, CT.U8)
			if actual then
				R.guard(J, pc, "NE", T.INT + GUARD, byte, J.J:kint(0))
				return J.J:kpri(T.TRUE)
			end
			R.guard(J, pc, "EQ", T.INT + GUARD, byte, J.J:kint(0))
			return J.J:kpri(T.FALSE)
		end
		if fcode == CT.PTR then
			local raw = xload(J, addOff(J, addr, off), 0, CT.PTR)
			return ccall(J, "ptrOf", T.CDATA, { raw, kct(J, fct) })
		end
		if fcode == CT.FN then fail("ffi:fnfield") end
		if isAggCode(fcode) then
			if vbase then
				return ccall(J, "vsField", T.CDATA,
					{ owner, kct(J, fct), J.J:kint(off) })
			end
			local a = addOff(J, addr, off)
			return ccall(J, "cdataRef", T.CDATA, { owner, a, kct(J, fct) })
		end
		local r = xload(J, addr, off, fcode)
		if vbase then J.J.vbase[addr] = true end
		return r
	end

	--- A field/element store of `vref` at `addr + off`.
	local function storeAt(J, pc, owner, addr, off, fct, fcode, vref, vv, vbase)
		if vbase then J.J.vbase[addr] = true end
		if isAggCode(fcode) then fail("ffi:aggstore") end
		if fcode == CT.FN then fail("ffi:fnstore") end
		if fcode == CT.BOOL then
			local bt = basetype(J.J.t[vref])
			if bt == T.NUM then fail("ffi:boolnum") end
			return xstore(J, addr, off, fcode, T.NIL, vref)
		end
		if fcode == CT.PTR then
			local p = toPtr(J, pc, vref, vv)
			return xstore(J, addr, off, fcode, T.NIL, p)
		end
		if isFloatCode(fcode) then
			local n = unboxNum(J, pc, vref, vv)
			return xstore(J, addr, off, fcode, T.NIL, n)
		end
		local iv = toInt64(J, pc, vref, vv, fcode == CT.U64)
		return xstore(J, addr, off, fcode, T.NIL, iv)
	end

	-- ------------------------------------------------------- index access

	--- A numeric index as an INT/I64/U64 ref (arrayIndex's integer rule).
	local function intKey(J, pc, ref, v)
		local bt = basetype(J.J.t[ref])
		if bt == T.INT or bt == T.I64 or bt == T.U64 then return ref end
		if bt == T.NUM then return R.narrow.index(J, pc, ref) end
		if bt == T.CDATA then
			local ct = ctof(v)
			if not ct or not isIntCode(ctc(ct)) then fail("ffi:idx") end
			return unboxInt(J, pc, ref, v)
		end
		fail("ffi:idx")
	end

	--- The recorded field/element value, for the bool/aggregate decisions.
	local function slotValue(J, key) return R.vm.slot(J.baseOff + key) end

	--- FFI IR is recorded only for traces rooted in user code with no virtual
	--- frames yet: the stdlib/compiler/trace images contain bookkeeping loops
	--- whose foreign accesses must stay interpreted until frame
	--- materialisation and side-effect-free replay exist.
	local function ffiRootOK(J)
		if J.ffiOK ~= nil then return J.ffiOK end
		local root = J.frames and J.frames[1] and J.frames[1].fnv or J.fn
		local nm = R.vm.proname(root)
		-- Embedded images are named src/... or <compiler>/<trace>; neither
		-- may record FFI IR yet.
		local bad = type(nm) == "string"
			and (nm:find("^src/") ~= nil or nm:find("^<") ~= nil)
		J.ffiOK = not bad
		return J.ffiOK
	end

	--- Resolve a cdata field/index read.  Returns a ref, or nil to let the
	--- general table recorder abort.
	local function readIndex(J, pc, baseRef, baseValue, keyRef, keyValue)
		local kind = cdc(baseValue)
		if kind < 0 then return nil end
		local ct = ctof(baseValue)
		if not ct then return nil end
		local code = ctc(ct)
		if code == CT.STRUCT or code == CT.UNION or code == CT.VSTRUCT then
			if type(keyValue) ~= "string" then
				fail("ffi:field")
			end
			local off, fct = R.vm.cfield(ct, keyValue)
			if not off then fail("ffi:field") end
			if not J.J:isconst(keyRef) then
				R.guard(J, pc, "EQ", T.STR + GUARD, keyRef,
					R.kgc(J, keyValue, T.STR))
			end
			guardCt(J, pc, baseRef, ct)
			if not (code == CT.VSTRUCT) and isAggCode(ctc(fct)) then
				fail("ffi:aggfield")
			end
			local vbase = code == CT.VSTRUCT
			return readAt(J, pc, baseRef, dataAddr(J, baseRef, kind), off,
				fct, ctc(fct), vbase, R.vm.get(baseValue, keyValue))
		end
		if code == CT.ARRAY or code == CT.PTR then
			local ebase, esize = R.vm.celem(ct)
			if code == CT.PTR and type(keyValue) == "string" then
				-- A pointer to a struct also accepts a field name.
				if not ebase then fail("ffi:field") end
				local bcode = ctc(ebase)
				if bcode ~= CT.STRUCT and bcode ~= CT.UNION then
					fail("ffi:field")
				end
				local off, fct = R.vm.cfield(ebase, keyValue)
				if not off then fail("ffi:field") end
				if not J.J:isconst(keyRef) then
					R.guard(J, pc, "EQ", T.STR + GUARD, keyRef,
						R.kgc(J, keyValue, T.STR))
				end
				guardCt(J, pc, baseRef, ct)
				local payload = R.emit(J, "FLOAD", T.PTR, baseRef, 13)
				if not payload then fail("ffi") end
				return readAt(J, pc, baseRef, payload, off, fct, ctc(fct),
					false, R.vm.get(baseValue, keyValue))
			end
			if not ebase then fail("ffi:idx") end
			-- Numeric indexing of a raw pointer is disabled until the address
			-- computation is proven under the call-inlining backend; the
			-- interpreter handles those loops (array cdata still records).
			if code == CT.PTR then fail("ffi:ptrindex") end
			guardCt(J, pc, baseRef, ct)
			local data = dataAddr(J, baseRef, kind)
			local idx = intKey(J, pc, keyRef, keyValue)
			local addr = R.emit(J, "AREF", T.PTR, data, idx)
			if not addr then fail("ffi") end
			J.J.ascale[addr] = esize
			return readAt(J, pc, baseRef, addr, 0, ebase, ctc(ebase),
				false, R.vm.get(baseValue, keyValue))
		end
		return nil
	end

	--- Resolve a cdata field/index store.  Returns true when recorded.
	local function writeIndex(J, pc, baseRef, baseValue, keyRef, keyValue,
	                          vref, vv)
		local kind = cdc(baseValue)
		if kind < 0 then return false end
		local ct = ctof(baseValue)
		if not ct then return false end
		local code = ctc(ct)
		if code == CT.STRUCT or code == CT.UNION or code == CT.VSTRUCT then
			if type(keyValue) ~= "string" then fail("ffi:field") end
			local off, fct = R.vm.cfield(ct, keyValue)
			if not off then fail("ffi:field") end
			if not J.J:isconst(keyRef) then
				R.guard(J, pc, "EQ", T.STR + GUARD, keyRef,
					R.kgc(J, keyValue, T.STR))
			end
			guardCt(J, pc, baseRef, ct)
			local vbase = code == CT.VSTRUCT
			storeAt(J, pc, baseRef, dataAddr(J, baseRef, kind), off, fct,
				ctc(fct), vref, vv, vbase)
			return true
		end
		if code == CT.ARRAY or code == CT.PTR then
			local ebase, esize = R.vm.celem(ct)
			if code == CT.PTR and type(keyValue) == "string" then
				fail("ffi:fieldstore")
			end
			if not ebase then fail("ffi:idx") end
			if code == CT.PTR then fail("ffi:ptrindex") end
			guardCt(J, pc, baseRef, ct)
			local data = dataAddr(J, baseRef, kind)
			local idx = intKey(J, pc, keyRef, keyValue)
			local addr = R.emit(J, "AREF", T.PTR, data, idx)
			if not addr then fail("ffi") end
			J.J.ascale[addr] = esize
			storeAt(J, pc, baseRef, addr, 0, ebase, ctc(ebase), vref, vv,
				false)
			return true
		end
		return false
	end

	-- ------------------------------------------------ bytecode wrappers

	local function getKey(J, name, c)
		if name == "TGETI" then
			return J.J:knum(c), c
		elseif name == "TGETS" then
			local kv = R.vm.k(J.fn, c)
			return R.kgc(J, kv, T.STR), kv
		end
		return R.getslot(J, c), R.vm.slot(J.baseOff + c)
	end

	local function setKey(J, name, c)
		if name == "TSETI" then
			return J.J:knum(c), c
		elseif name == "TSETS" then
			local kv = R.vm.k(J.fn, c)
			return R.kgc(J, kv, T.STR), kv
		end
		return R.getslot(J, c), R.vm.slot(J.baseOff + c)
	end

	for _, name in ipairs({ "TGETV", "TGETI", "TGETS" }) do
		local orig = R.op[name]
		local nm = name
		R.op[name] = function(J, ins, a, b, c, d)
			local baseValue = slotValue(J, b)
			if ffiRootOK(J) and cdc(baseValue) >= 0 then
				local keyRef, keyValue = getKey(J, nm, c)
				local baseRef = R.getslot(J, b)
				local r = readIndex(J, J.pci, baseRef, baseValue, keyRef,
					keyValue)
				if r == nil then fail("ffi:idx") end
				R.setslot(J, a, r)
				return nil
			end
			return orig(J, ins, a, b, c, d)
		end
	end

	for _, name in ipairs({ "TSETV", "TSETI", "TSETS" }) do
		local orig = R.op[name]
		local nm = name
		R.op[name] = function(J, ins, a, b, c, d)
			local baseValue = slotValue(J, b)
			if ffiRootOK(J) and cdc(baseValue) >= 0 then
				local vref = R.getslot(J, a)
				local vv = slotValue(J, a)
				local keyRef, keyValue = setKey(J, nm, c)
				local baseRef = R.getslot(J, b)
				if not writeIndex(J, J.pci, baseRef, baseValue, keyRef,
					keyValue, vref, vv) then
					fail("ffi:idx")
				end
				return nil
			end
			return orig(J, ins, a, b, c, d)
		end
	end

	-- ------------------------------------------------- 64-bit arithmetic

	local ARITH = {
		ADD = true, SUB = true, MUL = true, DIV = true, MOD = true,
		POW = true, IDIV = true,
	}
	local ARITH_IR = { ADD = "ADD", SUB = "SUB", MUL = "MUL" }
	local BIT = { BAND = "BAND", BOR = "BOR", BXOR = "BXOR",
		SHL = "BSHL", SHR = "BSHR", SAR = "BSAR" }
	local BIT_NAME = { BAND = "BAND", BOR = "BOR", BXOR = "BXOR" }

	local function isIntCdata(v)
		if type(v) ~= "cdata" then return false end
		if cdc(v) < 0 then return false end
		local ct = ctof(v)
		return ct ~= nil and isIntCode(ctc(ct))
	end

	local function isU64(v)
		if type(v) ~= "cdata" or cdc(v) < 0 then return false end
		local ct = ctof(v)
		return ct ~= nil and ctc(ct) == CT.U64
	end

	local function arithOperands(J, shape, b, c)
		local xr, xv, yr, yv
		if shape == "VV" then
			xr, xv = R.getslot(J, b), slotValue(J, b)
			yr, yv = R.getslot(J, c), slotValue(J, c)
		elseif shape == "VK" then
			xr, xv = R.getslot(J, b), slotValue(J, b)
			yv = R.vm.k(J.fn, c)
			yr = R.constRef(J, c)
		else
			xv = R.vm.k(J.fn, b)
			xr = R.constRef(J, b)
			yr, yv = R.getslot(J, c), slotValue(J, c)
		end
		return xr, xv, yr, yv
	end

	local function ffiArith(J, shape, base, a, b, c)
		local xr, xv, yr, yv = arithOperands(J, shape, b, c)
		if not (isIntCdata(xv) or isIntCdata(yv)) then return false end
		if not ARITH_IR[base] then fail("ffi:arith") end
		local uns = isU64(xv) or isU64(yv)
		local tt = uns and T.U64 or T.I64
		local x = toInt64(J, J.pci, xr, xv, uns)
		local y = toInt64(J, J.pci, yr, yv, uns)
		local r = R.emit(J, ARITH_IR[base], tt, x, y)
		if not r then fail("ffi:arith") end
		R.setslot(J, a, r)
		return true
	end

	local function ffiBit(J, shape, base, a, b, c)
		local xr, xv, yr, yv = arithOperands(J, shape, b, c)
		if not (isIntCdata(xv) or isIntCdata(yv)) then return false end
		local uns = isU64(xv) or isU64(yv)
		local tt = uns and T.U64 or T.I64
		local x = toInt64(J, J.pci, xr, xv, uns)
		local y = toInt64(J, J.pci, yr, yv, uns)
		local r = R.emit(J, BIT_NAME[base], tt, x, y)
		if not r then fail("ffi:bit") end
		R.setslot(J, a, r)
		return true
	end

	local function ffiUnm(J, a, d)
		local v = slotValue(J, d)
		if not isIntCdata(v) then return false end
		local uns = isU64(v)
		local x = toInt64(J, J.pci, R.getslot(J, d), v, uns)
		local r = R.emit(J, "NEG", uns and T.U64 or T.I64, x, 0)
		if not r then fail("ffi:arith") end
		R.setslot(J, a, r)
		return true
	end

	local function ffiBnot(J, a, d)
		local v = slotValue(J, d)
		if not isIntCdata(v) then return false end
		local uns = isU64(v)
		local x = toInt64(J, J.pci, R.getslot(J, d), v, uns)
		local r = R.emit(J, "BNOT", uns and T.U64 or T.I64, x, 0)
		if not r then fail("ffi:bit") end
		R.setslot(J, a, r)
		return true
	end

	--- Wrap one arithmetic-shape op so cdata operands take the 64-bit path.
	for _, spec in ipairs(R.ops) do
		local name = spec.name
		local suffix = name:sub(-2)
		if suffix == "VV" or suffix == "VK" or suffix == "KV" then
			local base = name:sub(1, -3)
			local orig = R.op[name]
			if orig then
				if ARITH[base] then
					R.op[name] = function(J, ins, a, b, c, d)
						if ffiRootOK(J) and ffiArith(J, suffix, base, a, b, c) then
							return nil
						end
						return orig(J, ins, a, b, c, d)
					end
				elseif BIT[base] then
					local bse = base
					R.op[name] = function(J, ins, a, b, c, d)
						if ffiRootOK(J) and ffiBit(J, suffix, bse, a, b, c) then
							return nil
						end
						return orig(J, ins, a, b, c, d)
					end
				end
			end
		end
	end
	do
		local orig = R.op.UNM
		if orig then
			R.op.UNM = function(J, ins, a, b, c, d)
				if ffiRootOK(J) and ffiUnm(J, a, d) then return nil end
				return orig(J, ins, a, b, c, d)
			end
		end
		local origB = R.op.BNOT
		if origB then
			R.op.BNOT = function(J, ins, a, b, c, d)
				if ffiRootOK(J) and ffiBnot(J, a, d) then return nil end
				return origB(J, ins, a, b, c, d)
			end
		end
	end

	-- ---------------------------------------------------- 64-bit compares

	local POS = {
		ISLT = "LT", ISGE = "GE", ISLE = "LE", ISGT = "GT",
		ISEQV = "EQ", ISNEV = "NE", ISEQK = "EQ", ISNEK = "NE",
		ISLTK = "LT", ISGEK = "GE", ISLEK = "LE", ISGTK = "GT",
	}
	local NEG = { LT = "GE", GE = "LT", LE = "GT", GT = "LE", EQ = "NE",
		NE = "EQ" }
	local UNS = { LT = "ULT", LE = "ULE", GT = "UGT", GE = "UGE" }

	--- The guard the compare's recorded direction asserts.
	local function ffiCmp(J, ins, name, pos)
		local jins = R.vm.ins(J.fn, J.pci + 1)
		if R.opOf(jins) ~= R.O.JMP or R.aOf(jins) ~= 0 then return false end
		local xr, xv, yr, yv
		local ai = R.aOf(ins)
		if name:sub(-1) == "K" then
			xr, xv = R.getslot(J, ai), slotValue(J, ai)
			yr = R.constRef(J, R.dOf(ins))
			yv = R.vm.k(J.fn, R.dOf(ins))
		else
			xr, xv = R.getslot(J, ai), slotValue(J, ai)
			yr, yv = R.getslot(J, R.dOf(ins)), slotValue(J, R.dOf(ins))
		end
		if not (isIntCdata(xv) or isIntCdata(yv)) then return false end
		-- No pcall here: a Lua closure invoked under the recorder would run
		-- through the recording interpreter and can re-enter the bridge.
		local taken
		if name == "ISLT" or name == "ISLTK" then taken = xv < yv
		elseif name == "ISGE" or name == "ISGEK" then taken = not (xv < yv)
		elseif name == "ISLE" or name == "ISLEK" then taken = xv <= yv
		elseif name == "ISGT" or name == "ISGTK" then taken = not (xv <= yv)
		elseif name == "ISEQV" or name == "ISEQK" then taken = xv == yv
		elseif name == "ISNEV" or name == "ISNEK" then taken = xv ~= yv
		else fail("ffi:cmp") end
		local uns = isU64(xv) or isU64(yv)
		local x = toInt64(J, J.pci, xr, xv, uns)
		local y = toInt64(J, J.pci, yr, yv, uns)
		local op = taken and pos or NEG[pos]
		if uns and UNS[op] then op = UNS[op] end
		local outPc = taken and J.pci + 2
			or J.pci + 2 + R.dOf(jins) - 0x8000
		R.guard(J, outPc, op, (uns and T.U64 or T.I64) + GUARD, x, y)
		return true
	end

	for name in pairs(POS) do
		local orig = R.op[name]
		if orig then
			local nm = name
			R.op[name] = function(J, ins, a, b, c, d)
				if ffiRootOK(J) and ffiCmp(J, ins, nm, POS[nm]) then
					return nil
				end
				return orig(J, ins, a, b, c, d)
			end
		end
	end

	-- ------------------------------------------------------ tonumber(cdata)

	local function recordToNumberFfi(J, funcSlot, nargs, nres)
		if nargs < 1 then fail("tonumber") end
		local v = slotValue(J, funcSlot + 1)
		if type(v) == "number" then
			return { R.numRef(J, funcSlot + 1) }
		end
		if type(v) ~= "cdata" or cdc(v) < 0 then
			local bt = basetype(J.J.t[R.getslot(J, funcSlot + 1)])
			if bt == T.NUM or bt == T.INT then
				return { R.getslot(J, funcSlot + 1) }
			end
			fail("tonumber")
		end
		local ref = R.getslot(J, funcSlot + 1)
		local n = unboxNum(J, J.pci, ref, v)
		if not n then fail("tonumber") end
		return { n }
	end

	-- -------------------------------------------------------- constructors

	local function recordCtor(J, funcSlot, nargs, nres, ctValue)
		local ct = ctof(ctValue)
		local code = ctc(ct)
		local cref = R.getslot(J, funcSlot)
		R.guard(J, J.pci, "EQ", T.CDATA + GUARD, cref,
			R.kgc(J, ctValue, T.CDATA))
		local out
		if code == CT.VSTRUCT then
			out = R.emit(J, "CNEW", T.CDATA, kct(J, ct), 0)
			if not out then fail("ffi") end
			J.J.xnew[out] = "vs"
			if nargs > 1 then fail("ffi:ctor") end
			if nargs == 1 then fail("ffi:ctor") end
		elseif code == CT.F32 or code == CT.F64 or code == CT.PTR
			or code == CT.BOOL or code == CT.FN then
			if nargs > 1 then fail("ffi:ctor") end
			out = R.emit(J, "CNEW", T.CDATA, kct(J, ct), 0)
			if not out then fail("ffi") end
			if nargs == 1 then
				local v = slotValue(J, funcSlot + 1)
				local vref = R.getslot(J, funcSlot + 1)
				local data = dataAddr(J, out, 0)
				storeAt(J, J.pci, out, data, 0, ct, code, vref, v, false)
			end
		elseif isIntCode(code) then
			if nargs > 1 then fail("ffi:ctor") end
			if nargs == 0 then
				if code == CT.I64 or code == CT.U64 then
					out = R.emit(J, "CNEWI", T.CDATA, kct(J, ct), J.J:kint(0))
				else
					out = R.emit(J, "CNEW", T.CDATA, kct(J, ct), 0)
				end
			else
				local v = slotValue(J, funcSlot + 1)
				local vref = R.getslot(J, funcSlot + 1)
				if code == CT.I64 or code == CT.U64 then
					local iv = toInt64(J, J.pci, vref, v,
						code == CT.U64)
					out = R.emit(J, "CNEWI", T.CDATA, kct(J, ct), iv)
				else
					out = R.emit(J, "CNEW", T.CDATA, kct(J, ct), 0)
					if not out then fail("ffi") end
					local data = dataAddr(J, out, 0)
					storeAt(J, J.pci, out, data, 0, ct, code, vref, v, false)
				end
			end
			if not out then fail("ffi") end
		else
			-- Arrays/structs need an initializer the recorder does not model.
			if nargs ~= 0 then fail("ffi:ctor") end
			out = R.emit(J, "CNEW", T.CDATA, kct(J, ct), 0)
			if not out then fail("ffi") end
		end
		R.setslot(J, funcSlot, out)
		for i = 2, nres do R.setslot(J, funcSlot + i - 1, J.J:kpri(T.NIL)) end
	end

	-- ------------------------------------------------------- FFI calls

	local function argCtor(J, pc, key, kind, argct)
		local v = slotValue(J, key)
		local r = R.getslot(J, key)
		if kind == F.INT then
			if basetype(J.J.t[r]) == T.CDATA then
				if isIntCdata(v) then
					return toInt64(J, pc, r, v, false)
				end
			end
			return toInt64(J, pc, r, v, false)
		elseif kind == F.BOOL then
			local bt = basetype(J.J.t[r])
			if bt == T.NIL or bt == T.FALSE then return J.J:kint(0) end
			if bt == T.TRUE then return J.J:kint(1) end
			-- Every other Lua value is truthy to intArg's F_BOOL rule.
			return J.J:kint(1)
		elseif kind == F.I64 then
			return toInt64(J, pc, r, v, false)
		elseif kind == F.U64 then
			return toInt64(J, pc, r, v, true)
		elseif kind == F.F32 or kind == F.DOUBLE then
			return unboxNum(J, pc, r, v)
		elseif kind == F.PTR then
			return toPtr(J, pc, r, v)
		elseif kind == F.STR then
			local p = toPtr(J, pc, r, v)
			R.guard(J, pc, "NE", T.PTR + GUARD, p, J.J:knull())
			return p
		end
		fail("ffi:arg")
	end

	local function ptrTypeOf(ct)
		if not ct then return nil end
		local base = R.vm.celem(ct)
		if base and ctc(base) == CT.VSTRUCT then return base end
		return nil
	end

	local function recordCallXS(J, funcSlot, nargs, nres, info, fv)
		local pc = J.pci
		if info.nargs ~= nargs then fail("ffi:args") end
		local callee = R.getslot(J, funcSlot)
		local fnref
		if info.cdata then
			local ct = ctof(fv)
			if not ct then fail("ffi:callee") end
			guardCt(J, pc, callee, ct)
			fnref = R.emit(J, "FLOAD", T.PTR, callee, 13)
			if not fnref then fail("ffi") end
		else
			R.guard(J, pc, "EQ", T.FUNC + GUARD, callee,
				R.kgc(J, fv, T.FUNC))
			fnref = J.J:kptr(info.fn)
		end
		local g = R.vm.globals
		local ffi = type(g) == "table" and g.ffi or nil
		local args, kinds, marshal = {}, {}, {}
		for i = 1, nargs do
			local key = funcSlot + i
			local kind = info.args[i]
			local argct = info.argct[i]
			local v = slotValue(J, key)
			local r = R.getslot(J, key)
			local vs = ptrTypeOf(argct)
			if vs then
				if v == nil then
					args[i] = J.J:knull()
				else
					if type(v) ~= "cdata" or cdc(v) ~= 2 then
						fail("ffi:vsarg")
					end
					guardCt(J, pc, r, vs)
					if not ffi then fail("ffi") end
					local size = R.vm.vscsize(vs)
					local tempct = ffi.array(ffi.u8, size)
					local temp = R.emit(J, "CNEW", T.CDATA,
						kct(J, tempct), 0)
					if not temp then fail("ffi") end
					local taddr = dataAddr(J, temp, 0)
					ccall(J, "vsToC", T.NIL, { r, taddr })
					args[i] = taddr
					marshal[#marshal + 1] = { r, taddr }
				end
				kinds[i] = F.PTR
			else
				args[i] = argCtor(J, pc, key, kind, argct)
				kinds[i] = kind
			end
		end
		local chain = 0
		for i = 1, #args do
			chain = R.emit(J, "CARG", T.NIL, chain, args[i])
		end
		-- Only a signature that carries a function pointer can hand this
		-- call a Lua callback (PLAN.md's callback-capable calls).  A function
		-- that found a callback elsewhere was reached through such a call
		-- outside the trace; the enclosing interpreter ffiCall rethrows.
		local check = false
		for i = 1, nargs do
			local act = info.argct[i]
			if act and R.vm.ctcode(act) == CT.PTR then
				local b = R.vm.celem(act)
				if b and R.vm.ctcode(b) == CT.FN then check = true break end
			elseif act and R.vm.ctcode(act) == CT.FN then
				check = true break
			end
		end
		local ret = info.ret
		local rt = T.NIL
		if ret == F.INT or ret == F.BOOL then rt = T.INT
		elseif ret == F.I64 then rt = T.I64
		elseif ret == F.U64 then rt = T.U64
		elseif ret == F.F32 or ret == F.DOUBLE then rt = T.NUM
		elseif ret == F.PTR or ret == F.STR then rt = T.PTR
		end
		-- CALLXS.a is the CARG chain (as for every call op) and .b the
		-- function pointer/address.
		local call = R.emit(J, "CALLXS", rt, chain, fnref)
		if not call then fail("ffi") end
		J.J.xcall[call] = {
			ret = ret, args = kinds, check = check,
			flagAddr = R.vm.cbfail(),
		}
		for _, m in ipairs(marshal) do
			ccall(J, "vsFromC", T.NIL, { m[1], m[2] })
		end
		-- Results.  A pointer/string return is NULL-or-object; speculate a
		-- non-null result and let the guard's exit restore nil (the C call
		-- already ran, so the exit resumes after the call).
		if nres >= 1 then
			if ret == F.VOID then
				R.setslot(J, funcSlot, J.J:kpri(T.NIL))
			elseif ret == F.INT then
				R.setslot(J, funcSlot, call)
			elseif ret == F.I64 then
				R.setslot(J, funcSlot, call)
			elseif ret == F.U64 then
				R.setslot(J, funcSlot, call)
			elseif ret == F.F32 or ret == F.DOUBLE then
				R.setslot(J, funcSlot, call)
			elseif ret == F.BOOL then
				-- The byte in eax is C's bool.  Record the true path; the
				-- guard's exit snapshot carries false.
				R.setslot(J, funcSlot, J.J:kpri(T.FALSE))
				R.guard(J, J.pci + 1, "EQ", T.INT + GUARD, call,
					J.J:kint(1))
				R.setslot(J, funcSlot, J.J:kpri(T.TRUE))
			elseif ret == F.PTR then
				R.setslot(J, funcSlot, J.J:kpri(T.NIL))
				R.guard(J, J.pci + 1, "NE", T.PTR + GUARD, call,
					J.J:knull())
				local ptrct = ffi and ffi.ptr or nil
				local boxed = ccall(J, "ptrOf", T.CDATA,
					{ call, kct(J, ptrct) })
				R.setslot(J, funcSlot, boxed)
			elseif ret == F.STR then
				R.setslot(J, funcSlot, J.J:kpri(T.NIL))
				R.guard(J, J.pci + 1, "NE", T.PTR + GUARD, call,
					J.J:knull())
				local boxed = ccall(J, "boxStr", T.STR, { call })
				R.setslot(J, funcSlot, boxed)
			end
			for i = 2, nres do
				R.setslot(J, funcSlot + i - 1, J.J:kpri(T.NIL))
			end
		end
		-- The pending-callback check is compiled inside the CALLXS handler
		-- (a byte load of ffi.c's error flag); it needs an exit snapshot at
		-- the instruction after the call, with the results already in place.
		if check then J.J.snap[call] = R.snapFor(J, J.pci + 1) end
	end

	-- ------------------------------------------------------ ffi.* natives

	local function recordFfiCopy(J, funcSlot, nargs, nres)
		if nargs ~= 3 then fail("ffi:copy") end
		local dstV = slotValue(J, funcSlot + 1)
		local srcV = slotValue(J, funcSlot + 2)
		local dst = toPtr(J, J.pci, R.getslot(J, funcSlot + 1), dstV)
		local src = toPtr(J, J.pci, R.getslot(J, funcSlot + 2), srcV)
		local len = toLength(J, J.pci, R.getslot(J, funcSlot + 3),
			slotValue(J, funcSlot + 3))
		R.guard(J, J.pci, "NE", T.PTR + GUARD, dst, J.J:knull())
		R.guard(J, J.pci, "NE", T.PTR + GUARD, src, J.J:knull())
		ccall(J, "ffiCopy", T.NIL, { dst, src, len })
		if nres >= 1 then
			R.setslot(J, funcSlot, R.getslot(J, funcSlot + 1))
		end
	end

	local function recordFfiFill(J, funcSlot, nargs, nres)
		if nargs < 2 then fail("ffi:fill") end
		local dstV = slotValue(J, funcSlot + 1)
		local dst = toPtr(J, J.pci, R.getslot(J, funcSlot + 1), dstV)
		local len = toLength(J, J.pci, R.getslot(J, funcSlot + 2),
			slotValue(J, funcSlot + 2))
		R.guard(J, J.pci, "NE", T.PTR + GUARD, dst, J.J:knull())
		local byte
		if nargs < 3 or slotValue(J, funcSlot + 3) == nil then
			byte = J.J:kint(0)
		else
			local vref = R.getslot(J, funcSlot + 3)
			local bt = basetype(J.J.t[vref])
			if bt == T.INT then byte = vref
			elseif bt == T.NUM then
				byte = R.emit(J, "CONV", T.INT, vref,
					IR.convmode(T.NUM, T.INT) | IR.CONV.ANY)
				if not byte then fail("ffi") end
			else fail("ffi:fill") end
		end
		ccall(J, "ffiFill", T.NIL, { dst, len, byte })
		if nres >= 1 then
			R.setslot(J, funcSlot, R.getslot(J, funcSlot + 1))
		end
	end

	local function recordFfiString(J, funcSlot, nargs, nres)
		if nargs < 1 then fail("ffi:string") end
		local pv = slotValue(J, funcSlot + 1)
		local ptr = toPtr(J, J.pci, R.getslot(J, funcSlot + 1), pv)
		R.guard(J, J.pci, "NE", T.PTR + GUARD, ptr, J.J:knull())
		local len
		if nargs >= 2 and slotValue(J, funcSlot + 2) ~= nil then
			local n = unboxNum(J, J.pci, R.getslot(J, funcSlot + 2),
				slotValue(J, funcSlot + 2))
			local idx = R.narrow.index(J, J.pci, n)
			R.guard(J, J.pci, "GE", T.INT + GUARD, idx, J.J:kint(0))
			len = R.emit(J, "CONV", T.NUM, idx, IR.convmode(T.INT, T.NUM))
			if not len then fail("ffi") end
		else
			len = J.J:knum(-1)
		end
		local s = ccall(J, "ffiString", T.STR, { ptr, len })
		if nres >= 1 then R.setslot(J, funcSlot, s) end
	end

	-- ------------------------------------------------------------ hooking

	local function isCtype(v)
		return type(v) == "cdata" and cdc(v) < 0 and ctof(v) == v
	end

	local function isFnCdata(v)
		if type(v) ~= "cdata" or cdc(v) < 0 then return false end
		local ct = ctof(v)
		if not ct then return false end
		if ctc(ct) == CT.FN then return true end
		if ctc(ct) == CT.PTR then
			local base = R.vm.celem(ct)
			return base ~= nil and ctc(base) == CT.FN
		end
		return false
	end

	R.callHook = function(J, ins, a, b, c)
		-- b == 0 is a multret argument list (a call feeding another call);
		-- its count comes from the recorder's G.top.
		local nargs
		if b == 0 then
			local cur = R.curFrame(J)
			nargs = J.gtop - (cur.baseOff + a + 1)
			if nargs < 0 then return nil end
		end
		-- c == 0 is an open-result call (a call feeding another call): a C
		-- function still yields exactly one value, a void one none.
		local open = (c == 0)
		if not R.vm.ready() then return nil end
		-- A foreign call from inside an inlined Lua call would need the
		-- virtual frames materialized around it (PLAN "Calls from traces");
		-- until that exists, leave those loops to the interpreter rather
		-- than risk a snapshot replaying a side-effecting call.
		if J.frames and #J.frames > 1 then return nil end
		-- A trace rooted in an embedded image (stdlib/compiler/trace) can
		-- contain bookkeeping loops whose foreign calls are not safe to
		-- replay from a guard snapshot yet; keep those interpreted.
		if not ffiRootOK(J) then return nil end
		local nres = open and 1 or c - 1
		nargs = nargs or (b - 1)
		local fv = slotValue(J, a)
		if isCtype(fv) then
			recordCtor(J, a, nargs, nres, fv)
			J.gtop = open and (J.baseOff + a + 1)
				or (J.baseOff + (R.curFrame(J) and R.curFrame(J).framesize))
			return 0
		end
		if type(fv) ~= "function" and type(fv) ~= "cdata" then return nil end
		local info = R.vm.ffinfo(fv)
		if info then
			local nr = nres
			if open and info.ret == F.VOID then nr = 0 end
			recordCallXS(J, a, nargs, nr, info, fv)
			J.gtop = open and (J.baseOff + a + nr)
				or (J.baseOff + (R.curFrame(J) and R.curFrame(J).framesize))
			return 0
		end
		local g = R.vm.globals
		local ffi = type(g) == "table" and g.ffi or nil
		if ffi then
			if fv == ffi.copy then
				recordFfiCopy(J, a, nargs, nres)
				return 0
			elseif fv == ffi.fill then
				recordFfiFill(J, a, nargs, nres)
				return 0
			elseif fv == ffi.string then
				recordFfiString(J, a, nargs, nres)
				return 0
			end
		end
		return nil
	end

	-- tonumber must run before the generic fast-function entry (which only
	-- handles numbers).  The registry is built lazily by rec_ff.lua, so this
	-- wrapper is installed now and consulted first.
	local origLookup = R.ffLookup
	local FFI = {}
	local ffiBuilt = false
	R.ffLookup = function(v)
		if not ffiBuilt then
			ffiBuilt = true
			local g = R.vm and R.vm.globals
			if type(g) == "table" and type(g.tonumber) == "function" then
				FFI[g.tonumber] = recordToNumberFfi
			end
		end
		local f = FFI[v]
		if f then return f end
		return origLookup(v)
	end

	-- An unboxed 64-bit integer that a snapshot names must be boxed before
	-- the guard: CNEWI is emitted at the guard's definition point (the sink
	-- pass removes it when the value never escapes) and snapFor substitutes
	-- the box for the raw ref.
	local function prepSnap(s)
		local g = R.vm and R.vm.globals
		local ffi = type(g) == "table" and g.ffi or nil
		if not ffi then return end
		local J = s.J
		local box = J.boxmap
		if not box then
			box = {}
			J.boxmap = box
		end
		for _, ref in pairs(s.slots) do
			if type(ref) == "number" and ref >= REF_BIAS and not box[ref] then
				local bt = basetype(J.t[ref])
				if bt == T.I64 or bt == T.U64 then
					local ct = bt == T.I64 and ffi.i64 or ffi.u64
					local b = R.emit(s, "CNEWI", T.CDATA, kct(s, ct), ref)
					if b then box[ref] = b end
				end
			end
		end
	end
	R.boxSnap = prepSnap

	-- The session hook is installed by record.lua's setup/startSide through
	-- the documented `prepSnap` field; wire it here for every new session.
	local start = R.startSessionHook
	R.startSessionHook = function(s)
		s.prepSnap = prepSnap
		local J = s.J
		J.xkind = J.xkind or {}
		J.xoff = J.xoff or {}
		J.xcall = J.xcall or {}
		J.xnew = J.xnew or {}
		J.vbase = J.vbase or {}
		J.ascale = J.ascale or {}
		J.boxmap = J.boxmap or {}
		if start then start(s) end
	end
	-- Older/newer cores without the session hook still call s.prepSnap if it
	-- exists; record.lua's setup consults R.startSessionHook when available.
end

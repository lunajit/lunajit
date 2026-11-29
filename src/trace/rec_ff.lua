-- Recorder extension: the fast-function registry.
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.
--
-- `FF[nativeFunctionValue] = recorderFn(J, funcSlot, nargs, nres)` maps a C
-- native (the function value stored in the callee slot) to a recorder that
-- emits its semantics inline.  rec_call.lua's CALL handler looks the callee up
-- here, places the returned result refs (missing ones become nil) into the
-- call's result slots and skips the abort.  A recorder returns an array of
-- result refs or calls R.fail.
--
-- The registry is built on the first lookup, not at module load: modules are
-- loaded before lj.trace.record.init hands us the private vm table, and the
-- entries are keyed by the *current* value of the global function, so a program
-- that replaced math.floor with a Lua function simply gets no fast path (a Lua
-- closure is recognized through vm.pinfo; a different native is a different
-- value and is not in the table).
--
-- Semantics follow the interpreter's own natives exactly; anything the
-- recorder cannot pin down (a non-number argument, a fractional string index,
-- a metamethod-shaped value) aborts and the interpreter keeps running.
-- For nres < 0 ("all results") the array length is the result
-- count; aborting uses R.fail(reason) ("nyi:<reason>").

local FF = {}
local built = false

return function(R)
	R.FF = FF
	local T, GUARD, IR = R.T, R.GUARD, R.IR

	local function basetype(t) return R.basetype(t) end

	--- The C number -> string conversion, as used by tostring and CAT.
	local function numStr(J, r)
		local s = R.emit(J, "CALLN", T.STR, R.toNum(J, r), 0)
		if not s then R.fail("ff") end
		J.J.helper[s] = "numstr"
		return s
	end

	--- A numeric ref as a guarded INT ref (exact integral doubles only).
	local function intRef(J, r)
		local bt = basetype(J.J.t[r])
		if bt == T.INT then return r end
		if bt ~= T.NUM then R.fail("ffnum") end
		return R.narrow.index(J, J.pci, r)
	end

	--- Emit a CALLN/CALLS whose arguments are `args` (right-nested CARGs).
	local function callHelper(J, op, t, name, args)
		local IRj = J.J
		local chain = 0
		for i = 1, #args do
			chain = R.emit(J, "CARG", T.NIL, chain, args[i])
		end
		local r = R.emit(J, op, t, chain, 0)
		if not r then R.fail("ff") end
		IRj.helper[r] = name
		return r
	end

	-- A statement call (nres == 0) discards the results; the recorders simply
	-- still emit their semantics (or nothing for a pure read) and the call side
	-- has no slots to fill.
	local function argsOk(nargs, nres, need)
		if nargs < (need or 1) then R.fail("ffargs") end
	end

	-- ------------------------------------------------------ math unary/binary

	--- floor/ceil/sqrt/abs through the IR's native forms.
	local function fpmRecorder(op, fpm)
		return function(J, funcSlot, nargs, nres)
			argsOk(nargs, nres)
			local x = R.numSlot(J, funcSlot + 1)
			local r = R.emit(J, op, T.NUM, x, fpm)
			if not r then R.fail("ff") end
			return { r }
		end
	end

	--- libm functions that have no IR form: one CALLN each.
	local function cmathRecorder(name)
		return function(J, funcSlot, nargs, nres)
			argsOk(nargs, nres)
			local x = R.numSlot(J, funcSlot + 1)
			return { callHelper(J, "CALLN", T.NUM, name, { x }) }
		end
	end

	local function cmath2Recorder(name)
		return function(J, funcSlot, nargs, nres)
			argsOk(nargs, nres, 2)
			local x = R.numSlot(J, funcSlot + 1)
			local y = R.numSlot(J, funcSlot + 2)
			return { callHelper(J, "CALLN", T.NUM, name, { x, y }) }
		end
	end

	local function minmaxRecorder(op)
		return function(J, funcSlot, nargs, nres)
			argsOk(nargs, nres)
			-- math.min/math.max take a leading argument; the recorded call is
			-- folded only when there is exactly one comparison to make.
			if nargs ~= 2 then R.fail("minmax") end
			local x = R.numSlot(J, funcSlot + 1)
			local y = R.numSlot(J, funcSlot + 2)
			local r = R.emit(J, op, T.NUM, x, y)
			if not r then R.fail("ff") end
			return { r }
		end
	end

	-- --------------------------------------------------------------- type()

	local TYPE_NAME = {
		[R.C_NIL] = "nil", [R.C_FALSE] = "boolean", [R.C_TRUE] = "boolean",
		[R.C_STR] = "string", [R.C_TAB] = "table", [R.C_FUNC] = "function",
		[R.C_CDATA] = "cdata", [R.C_NUM] = "number",
	}

	--- type(v): the argument's guard fixes the class, so the name is constant.
	local function recordType(J, funcSlot, nargs, nres)
		argsOk(nargs, nres)
		local x = R.getslot(J, funcSlot + 1)
		local code = R.valueClass(R.vm.slot(funcSlot + 1))
		if not code then R.fail("slottype") end
		local name = TYPE_NAME[code]
		if not name then R.fail("type") end
		return { R.kgc(J, name, T.STR) }
	end

	-- ------------------------------------------------ tonumber / tostring

	local function recordToNumber(J, funcSlot, nargs, nres)
		argsOk(nargs, nres)
		local x = R.getslot(J, funcSlot + 1)
		local bt = basetype(J.J.t[x])
		if bt ~= T.NUM and bt ~= T.INT then R.fail("tonumber") end
		return { x }
	end

	-- Set below, once hashNode exists: it guards that a table has no
	-- __tostring metamethod before the object form is recorded.
	local tostringGuard

	--- tostring: strings are their own result, numbers go through numstr,
	--- nil/true/false are constant strings, and an object with no __tostring
	--- method is formatted by the VM's toStr helper (the interpreter's own
	--- "table: 0x..." / "function: 0x..." form).
	local function recordToString(J, funcSlot, nargs, nres)
		argsOk(nargs, nres)
		local x = R.getslot(J, funcSlot + 1)
		local bt = basetype(J.J.t[x])
		if bt == T.STR then return { x } end
		if bt == T.NUM or bt == T.INT then return { numStr(J, x) } end
		if bt == T.NIL then return { R.kgc(J, "nil", T.STR) } end
		if bt == T.FALSE then return { R.kgc(J, "false", T.STR) } end
		if bt == T.TRUE then return { R.kgc(J, "true", T.STR) } end
		if bt == T.TAB then tostringGuard(J, funcSlot + 1, x) end
		if bt == T.TAB or bt == T.FUNC then
			return { callHelper(J, "CALLS", T.STR, "objstr", { x }) }
		end
		R.fail("tostring")
	end

	-- --------------------------------------------------- raw table access

	--- A table with no seal/freeze flags and a node for the recorded key.
	local function hashNode(J, pc, tab, keyRef, slot)
		local IRj = J.J
		local hmask = R.emit(J, "FLOAD", T.INT, tab, 4) -- Table.hmask
		if not hmask then R.fail("arith") end
		R.guard(J, pc, "UGE", T.INT + GUARD, hmask, IRj:kint(slot))
		local node = R.emit(J, "FLOAD", T.PTR, tab, 3) -- Table.node
		if not node then R.fail("arith") end
		local kslot = IRj:kslot(keyRef, slot)
		local r = R.guard(J, pc, "HREFK", T.PTR, node, kslot)
		if not r then R.fail("hrefk") end
		return r
	end

	--- Guard that a table value has no __tostring metamethod.  The trace then
	--- formats it with the interpreter's toStr; a later metatable or a later
	--- __tostring on the same metatable exits to the interpreter, which calls
	--- the method.  (LuaJIT's own recorder cannot inline this and aborts.)
	tostringGuard = function(J, tabSlot, tab)
		local pc = J.pci
		local _, _, _, _, meta = R.vm.tinfo(R.vm.slot(tabSlot))
		if not meta then
			local m = R.emit(J, "FLOAD", T.PTR, tab, 5) -- Table.meta
			if not m then R.fail("tostring") end
			R.guard(J, pc, "EQ", T.PTR + GUARD, m, J.J:knull())
			return
		end
		local m = R.emit(J, "FLOAD", T.TAB, tab, 5) -- Table.meta
		if not m then R.fail("tostring") end
		R.guard(J, pc, "EQ", T.TAB + GUARD, m, R.kgc(J, meta, T.TAB))
		local key = R.kgc(J, "__tostring", T.STR)
		local v = R.rawget(meta, "__tostring")
		local slot = R.vm.hslot(meta, "__tostring")
		local node
		if slot >= 0 then
			node = hashNode(J, pc, m, key, slot)
		else
			node = R.emit(J, "HREF", T.PTR, m, key)
			if not node then R.fail("tostring") end
			J.J.helper[node] = "tabGetRefObj"
		end
		if not R.guard(J, pc, "HLOAD", T.NIL + GUARD, node, 0) then
			R.fail("tostring")
		end
		if v ~= nil then R.fail("tostring") end
	end

	local function inArray(tabValue, key)
		if type(key) ~= "number" then return false end
		if key ~= R.floor(key) or key < 1 then return false end
		return key <= R.vm.tinfo(tabValue)
	end

	--- The address of R[key] in `tab` for rawget/rawset.  Returns "array", addr
	--- or "hash", node; a runtime key outside the guarded shape exits.
	local function rawAddr(J, pc, tabSlot, tab, tabValue, keyRef, keyValue)
		local IRj = J.J
		if inArray(tabValue, keyValue) then
			local idx = R.narrow.index(J, pc, keyRef)
			R.guard(J, pc, "GE", T.INT + GUARD, idx, IRj:kint(1))
			local asize = R.emit(J, "FLOAD", T.INT, tab, 2)
			if not asize then R.fail("arith") end
			R.guard(J, pc, "UGE", T.INT + GUARD, asize, idx)
			local arr = R.emit(J, "FLOAD", T.PTR, tab, 1)
			if not arr then R.fail("arith") end
			local off = R.emit(J, "SUB", T.INT, idx, IRj:kint(1))
			if not off then R.fail("arith") end
			local aref = R.emit(J, "AREF", T.PTR, arr, off)
			if not aref then R.fail("arith") end
			return "array", aref
		end
		if not IRj:isconst(keyRef) then R.fail("rawkey") end
		local slot = R.vm.hslot(tabValue, keyValue)
		if slot < 0 then R.fail("rawkey") end
		return "hash", hashNode(J, pc, tab, keyRef, slot)
	end

	local function typedValue(J, pc, kind, addr, v)
		local t = R.typeOf(v)
		local r
		if kind == "array" then
			r = R.guard(J, pc, "ALOAD", t + GUARD, addr, 0)
		else
			r = R.guard(J, pc, "HLOAD", t + GUARD, addr, 0)
		end
		if r and R.isPriType(t) then return J.J:kpri(t) end
		return r
	end

	local function recordRawGet(J, funcSlot, nargs, nres)
		argsOk(nargs, nres, 2)
		local tab = R.tabSlot(J, funcSlot + 1)
		local tabValue = R.vm.slot(funcSlot + 1)
		local key = R.getslot(J, funcSlot + 2)
		local keyValue = R.vm.slot(funcSlot + 2)
		local kind, addr = rawAddr(J, J.pci, funcSlot + 1, tab, tabValue,
			key, keyValue)
		local v = R.rawget(tabValue, keyValue)
		local r = typedValue(J, J.pci, kind, addr, v)
		if not r then R.fail("ff") end
		return { r }
	end

	local function recordRawSet(J, funcSlot, nargs, nres)
		argsOk(nargs, nres, 3)
		local tab = R.tabSlot(J, funcSlot + 1)
		local tabValue = R.vm.slot(funcSlot + 1)
		local _, _, _, flags = R.vm.tinfo(tabValue)
		if flags ~= 0 then R.fail("tabflags") end
		local key = R.getslot(J, funcSlot + 2)
		local keyValue = R.vm.slot(funcSlot + 2)
		local vref = R.getslot(J, funcSlot + 3)
		local kind, addr = rawAddr(J, J.pci, funcSlot + 1, tab, tabValue,
			key, keyValue)
		if kind == "array" then
			R.emit(J, "ASTORE", T.NIL, addr, vref)
		else
			R.emit(J, "HSTORE", T.NIL, addr, vref)
		end
		if R.isObjType(J.J.t[vref]) then
			local bar = R.emit(J, "CALLN", T.NIL, tab, vref)
			if bar then J.J.helper[bar] = "tbar" end
		end
		return { tab }
	end

	local function recordRawLen(J, funcSlot, nargs, nres)
		argsOk(nargs, nres)
		local x = R.getslot(J, funcSlot + 1)
		local bt = basetype(J.J.t[x])
		if bt == T.STR then
			local len = R.emit(J, "FLOAD", T.INT, x, 7)
			if not len then R.fail("arith") end
			local num = R.emit(J, "CONV", T.NUM, len,
				IR.convmode(T.INT, T.NUM))
			if not num then R.fail("arith") end
			return { num }
		end
		if bt == T.TAB then
			return { callHelper(J, "CALLN", T.NUM, "tabLen", { x }) }
		end
		R.fail("rawlen")
	end

	local function recordRawEqual(J, funcSlot, nargs, nres)
		argsOk(nargs, nres, 2)
		local x = R.getslot(J, funcSlot + 1)
		local y = R.getslot(J, funcSlot + 2)
		local IRj = J.J
		local xv, yv = R.vm.slot(funcSlot + 1), R.vm.slot(funcSlot + 2)
		local same = xv == yv
		local tx, ty = basetype(IRj.t[x]), basetype(IRj.t[y])
		local numeric = (tx == T.NUM or tx == T.INT)
			and (ty == T.NUM or ty == T.INT)
		if numeric then
			R.guard(J, J.pci, same and "EQ" or "NE", T.NUM + GUARD,
				R.toNum(J, x), R.toNum(J, y))
		elseif tx ~= ty then
			-- Different classes are never equal.
			if same then R.fail("rawequal") end
		else
			R.guard(J, J.pci, same and "EQ" or "NE", tx + GUARD, x, y)
		end
		return { IRj:kpri(same and T.TRUE or T.FALSE) }
	end

	-- ---------------------------------------------------------- select()

	local function recordSelect(J, funcSlot, nargs, nres)
		if nargs < 1 then R.fail("select") end
		if nres < 1 then return {} end
		local first = R.getslot(J, funcSlot + 1)
		local IRj = J.J
		local v = R.vm.slot(funcSlot + 1)
		if type(v) == "string" and v == "#" then
			if not IRj:isconst(first) then R.fail("select") end
			return { IRj:kint(nargs - 1) }
		end
		if type(v) ~= "number" or not IRj:isconst(first) then R.fail("select") end
		local d = IRj.kvals[first]
		if d ~= R.floor(d) then R.fail("select") end
		local n = nargs - 1
		if d < 0 then d = n + d + 1 end
		if d < 1 or d > n + 1 then R.fail("select") end
		local out = {}
		for k = 0, nres - 1 do
			local m = d + k
			if m > n then break end
			out[#out + 1] = R.getslot(J, funcSlot + 1 + m)
		end
		return out
	end

	-- ------------------------------------------- setmetatable/getmetatable

	local function recordGetMeta(J, funcSlot, nargs, nres)
		argsOk(nargs, nres)
		local tab = R.tabSlot(J, funcSlot + 1)
		local _, _, hasMeta = R.vm.tinfo(R.vm.slot(funcSlot + 1))
		local m = R.emit(J, "CALLN", T.TAB, tab, 0)
		if not m then R.fail("ff") end
		J.J.helper[m] = "getmeta"
		if hasMeta then
			R.guard(J, J.pci, "NE", T.TAB + GUARD, m, J.J:knull())
			return { m }
		end
		R.guard(J, J.pci, "EQ", T.TAB + GUARD, m, J.J:knull())
		return { J.J:kpri(T.NIL) }
	end

	local function recordSetMeta(J, funcSlot, nargs, nres)
		argsOk(nargs, nres, 2)
		local tab = R.tabSlot(J, funcSlot + 1)
		local _, _, _, flags = R.vm.tinfo(R.vm.slot(funcSlot + 1))
		if flags ~= 0 then R.fail("tabflags") end
		local mt = R.getslot(J, funcSlot + 2)
		local bt = basetype(J.J.t[mt])
		if bt == T.TAB then
			callHelper(J, "CALLS", T.NIL, "setmeta", { tab, mt })
		elseif bt == T.NIL then
			callHelper(J, "CALLS", T.NIL, "setmetanil", { tab })
		else
			R.fail("setmeta")
		end
		return { tab }
	end

	-- ------------------------------------------------------------ strings

	--- string.byte(s, i [, j]) for the fixed-result call shapes.  Bounds are
	--- explicit guards on the string length, so a shorter string (or a moved
	--- index) exits to the interpreter before any byte is read.
	local function recordByte(J, funcSlot, nargs, nres)
		argsOk(nargs, nres)
		if nres < 1 then return {} end
		local IRj = J.J
		local s = R.getslot(J, funcSlot + 1)
		if basetype(IRj.t[s]) ~= T.STR then R.fail("strbyte") end
		local sval = R.vm.slot(funcSlot + 1)
		local len = #sval
		local iv
		local iRef
		if nargs >= 2 then
			iv = R.vm.slot(funcSlot + 2)
			if type(iv) ~= "number" or iv ~= R.floor(iv) then
				R.fail("strbyte")
			end
			iRef = intRef(J, R.getslot(J, funcSlot + 2))
		else
			iv, iRef = 1, IRj:kint(1)
		end
		local jv
		if nargs >= 3 then
			jv = R.vm.slot(funcSlot + 3)
			if type(jv) ~= "number" or jv ~= R.floor(jv) then
				R.fail("strbyte")
			end
			local jRef = intRef(J, R.getslot(J, funcSlot + 3))
			if not IRj:isconst(jRef) then
				R.guard(J, J.pci, "EQ", T.INT + GUARD, jRef, IRj:kint(jv))
			end
		else
			jv = iv
			if nres ~= 1 then R.fail("strbyte") end
		end
		-- The recorded values must already take the untraced shape.
		if iv < 1 or iv > len then R.fail("strbyte") end
		if iv + nres - 1 > len then R.fail("strbyte") end
		local j2 = jv
		if j2 < 0 then j2 = len + j2 + 1 end
		if j2 > len then j2 = len end
		if j2 < iv then R.fail("strbyte") end
		if R.floor(j2) ~= j2 and nargs >= 3 then R.fail("strbyte") end
		if nres > R.floor(j2 - iv + 1) then R.fail("strbyte") end

		local lenRef = R.emit(J, "FLOAD", T.INT, s, 7)
		if not lenRef then R.fail("arith") end
		local out = {}
		for m = 0, nres - 1 do
			local idx
			if m == 0 then
				idx = iRef
			else
				idx = R.emit(J, "ADD", T.INT, iRef, IRj:kint(m))
				if not idx then R.fail("arith") end
			end
			R.guard(J, J.pci, "LE", T.INT + GUARD, idx, lenRef)
			local off = R.emit(J, "SUB", T.INT, idx, IRj:kint(1))
			if not off then R.fail("arith") end
			local addr = R.emit(J, "STRREF", T.PTR, s, off)
			if not addr then R.fail("arith") end
			local byte = R.emit(J, "XLOAD", T.INT, addr, 0)
			if not byte then R.fail("arith") end
			out[#out + 1] = byte
		end
		return out
	end

	--- string.char over up to four already-narrowed integer arguments.
	local function recordChar(J, funcSlot, nargs, nres)
		if nargs > 4 then R.fail("strchar") end
		if nargs == 0 then return { R.kgc(J, "", T.STR) } end
		local args = {}
		for i = 1, nargs do
			args[i] = intRef(J, R.getslot(J, funcSlot + i))
		end
		return { callHelper(J, "CALLN", T.STR, "strchar" .. nargs, args) }
	end

	--- string.sub's native entry (reachable through the Lua wrapper once Lua
	--- calls are inlined).  The indices may be any number; the helper repeats
	--- the native's clamping and truncation.
	local function recordSub(J, funcSlot, nargs, nres)
		argsOk(nargs, nres)
		local IRj = J.J
		local s = R.getslot(J, funcSlot + 1)
		if basetype(IRj.t[s]) ~= T.STR then R.fail("strsub") end
		local i = IRj:knum(1)
		local j = IRj:knum(-1)
		if nargs >= 2 then i = R.numSlot(J, funcSlot + 2) end
		if nargs >= 3 then j = R.numSlot(J, funcSlot + 3) end
		return { callHelper(J, "CALLN", T.STR, "strsub", { s, i, j }) }
	end

	--- string._find_plain (the native literal search behind string.find).  The
	--- helper answers the position or -1; the miss case is a guard plus nil.
	local function recordFindPlain(J, funcSlot, nargs, nres)
		argsOk(nargs, nres, 2)
		if nres < 1 then return {} end
		local IRj = J.J
		local s = R.getslot(J, funcSlot + 1)
		local p = R.getslot(J, funcSlot + 2)
		if basetype(IRj.t[s]) ~= T.STR or basetype(IRj.t[p]) ~= T.STR then
			R.fail("findplain")
		end
		local init
		if nargs >= 3 then
			local iv0 = R.vm.slot(funcSlot + 3)
			if type(iv0) ~= "number" or iv0 ~= R.floor(iv0) then
				R.fail("findplain")
			end
			init = intRef(J, R.getslot(J, funcSlot + 3))
		else
			init = IRj:kint(1)
		end
		-- The recorded outcome decides which way the trace continues; the
		-- helper's result is guarded against it, so a different outcome exits
		-- and the interpreter answers that iteration.
		local sv = R.vm.slot(funcSlot + 1)
		local pv = R.vm.slot(funcSlot + 2)
		local initv = nargs >= 3 and R.vm.slot(funcSlot + 3) or nil
		local ok, f0 = pcall(R.vm.slot(funcSlot), sv, pv, initv)
		if not ok then R.fail("findplain") end
		local found = f0 ~= nil
		local r = callHelper(J, "CALLN", T.NUM, "findplain", { s, p, init })
		if not found then
			R.guard(J, J.pci, "LT", T.NUM + GUARD, r, IRj:knum(0))
			return {}
		end
		R.guard(J, J.pci, "GE", T.NUM + GUARD, r, IRj:knum(0))
		if nres == 1 then return { r } end
		local plen = R.emit(J, "FLOAD", T.INT, p, 7)
		if not plen then R.fail("arith") end
		local plenNum = R.emit(J, "CONV", T.NUM, plen,
			IR.convmode(T.INT, T.NUM))
		if not plenNum then R.fail("arith") end
		local last = R.emit(J, "SUB", T.NUM, plenNum, IRj:knum(1))
		if not last then R.fail("arith") end
		local to = R.emit(J, "ADD", T.NUM, r, last)
		if not to then R.fail("arith") end
		return { r, to }
	end

	-- ------------------------------------------------------- registration

	local function isNative(f)
		if type(f) ~= "function" then return false end
		-- vm.pinfo only accepts a Lua closure; a C function (native or bound
		-- FFI function) makes it fail, which is what we want here.
		return not pcall(R.vm.pinfo, f)
	end

	local function add(tbl, name, rec)
		if type(tbl) ~= "table" then return end
		local f = tbl[name]
		if isNative(f) then FF[f] = rec end
	end

	local function build()
		built = true
		local g = R.vm.globals
		local mathlib = type(g) == "table" and g.math or nil
		local strlib = type(g) == "table" and g.string or nil
		add(mathlib, "floor", fpmRecorder("FPMATH", IR.FPM.FLOOR))
		add(mathlib, "ceil", fpmRecorder("FPMATH", IR.FPM.CEIL))
		add(mathlib, "sqrt", fpmRecorder("FPMATH", IR.FPM.SQRT))
		add(mathlib, "abs", fpmRecorder("ABS", nil))
		add(mathlib, "sin", cmathRecorder("sin"))
		add(mathlib, "cos", cmathRecorder("cos"))
		add(mathlib, "tan", cmathRecorder("tan"))
		add(mathlib, "exp", cmathRecorder("exp"))
		add(mathlib, "log", cmathRecorder("log"))
		add(mathlib, "atan", cmathRecorder("atan"))
		add(mathlib, "fmod", cmath2Recorder("fmod"))
		add(mathlib, "pow", cmath2Recorder("pow"))
		add(mathlib, "min", minmaxRecorder("MIN"))
		add(mathlib, "max", minmaxRecorder("MAX"))
		add(g, "type", recordType)
		add(g, "tonumber", recordToNumber)
		add(g, "tostring", recordToString)
		add(g, "rawget", recordRawGet)
		add(g, "rawset", recordRawSet)
		add(g, "rawlen", recordRawLen)
		add(g, "rawequal", recordRawEqual)
		add(g, "select", recordSelect)
		add(g, "setmetatable", recordSetMeta)
		add(g, "getmetatable", recordGetMeta)
		add(strlib, "byte", recordByte)
		add(strlib, "char", recordChar)
		add(strlib, "sub", recordSub)
		add(strlib, "_find_plain", recordFindPlain)
	end

	--- The registry entry for native value `v`, or nil.
	function R.ffLookup(v)
		if not built then build() end
		return FF[v]
	end
end

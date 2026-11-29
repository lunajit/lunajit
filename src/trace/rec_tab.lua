-- Recorder extension: tables (GGET/GSET, TGET*/TSET*, LEN) and the array/hash
-- access helpers.
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.  Uses
-- only the documented core API (see the header comment there).

return function(R)
	local T, GUARD = R.T, R.GUARD

	--- Guard that the table has no metatable: its fast store path and its
	--- nil-value load path both require that, and the trace bypasses
	--- index/newindex.
	local function guardNoMeta(J, pc, tab)
		local m = R.emit(J, "FLOAD", T.PTR, tab, 5) -- Table.meta
		if not m then R.fail("arith") end
		R.guard(J, pc, "EQ", T.PTR + GUARD, m, J.J:knull())
	end

	--- asize >= key (unsigned): the array part owns the key at run time.
	local function guardArray(J, pc, tab, keyInt)
		local asize = R.emit(J, "FLOAD", T.INT, tab, 2) -- Table.asize
		if not asize then R.fail("arith") end
		R.guard(J, pc, "UGE", T.INT + GUARD, asize, keyInt)
	end

	--- A pointer to node `slot`: guard that the table still has that hash slot
	--- (hmask >= slot) and still holds the key there, then HREFK.
	local function hashNode(J, pc, tab, keyRef, slot)
		local IR = J.J
		local hmask = R.emit(J, "FLOAD", T.INT, tab, 4) -- Table.hmask
		if not hmask then R.fail("arith") end
		R.guard(J, pc, "UGE", T.INT + GUARD, hmask, IR:kint(slot))
		local node = R.emit(J, "FLOAD", T.PTR, tab, 3) -- Table.node
		if not node then R.fail("arith") end
		local kslot = IR:kslot(keyRef, slot)
		local r = R.guard(J, pc, "HREFK", T.PTR, node, kslot)
		if not r then R.fail("hrefk") end
		return r
	end

	--- Load a Value from an array element or a hash node, guarded by its type.
	--- A priority value (nil/false/true) becomes a constant after the guard:
	--- the backend keeps no register for it, and a snapshot can only restore
	--- priority values as constants.
	local function loadValue(J, pc, addr, v)
		local t = R.typeOf(v)
		local r = R.guard(J, pc, "ALOAD", t + GUARD, addr, 0)
		if r and R.isPriType(t) then return J.J:kpri(t) end
		return r
	end

	local function loadNode(J, pc, node, v)
		local t = R.typeOf(v)
		local r = R.guard(J, pc, "HLOAD", t + GUARD, node, 0)
		if r and R.isPriType(t) then return J.J:kpri(t) end
		return r
	end

	--- The write barrier for an object value: the store itself is an ASTORE or
	--- HSTORE, so the parent table must join the remembered set.  j.keep
	--- defeats DCE for the call (it has no IR result).
	local function barrier(J, tab, vref)
		local IR = J.J
		if not R.isObjType(IR.t[vref]) then return end
		local call = R.emit(J, "CALLN", T.NIL, tab, vref)
		IR.helper[call] = "tbar"
		IR.keep[call] = true
	end

	--- A store-time safety check shared by TSETV/TSETI/TSETS: the interpreter's
	--- fast store path needs a table with no metatable and no seal flags.
	local function checkStore(J, pc, tab, tabValue)
		local _, _, _, flags = R.vm.tinfo(tabValue)
		if flags ~= 0 then R.fail("tabflags") end
		guardNoMeta(J, pc, tab)
	end

	--- Convert a number key ref to a 0-based array index, guarding that it is an
	--- exact int32 in 1..asize.  An already-INT key (the narrowed FOR index)
	--- skips the CONV; the narrowed index of a positive-step loop replaces the
	--- per-iteration bounds check with the loop-invariant range proof.
	local function arrayIndex(J, pc, tabSlotNo, tab, keyRef)
		local idx = R.narrow.index(J, pc, keyRef)
		if not R.narrow.arrayInBounds(J, pc, tabSlotNo, idx, tab) then
			guardArray(J, pc, tab, idx)
		end
		local idx0 = R.emit(J, "SUB", T.INT, idx, J.J:kint(1))
		if not idx0 then R.fail("arith") end
		return idx0
	end

	--- Is the recorded run-time key in the array part of `tabValue`?
	local function inArray(tabValue, key)
		if type(key) ~= "number" then return false end
		local d = key
		if d ~= R.floor(d) or d < 1 then return false end
		return d <= R.vm.tinfo(tabValue)
	end

	--- The array or hash read used by TGETV/TGETI.
	local function recordIndex(J, pc, tabSlotNo, tab, tabValue, keyRef, keyValue)
		if inArray(tabValue, keyValue) then
			local idx0 = arrayIndex(J, pc, tabSlotNo, tab, keyRef)
			local arr = R.emit(J, "FLOAD", T.PTR, tab, 1) -- Table.arr
			if not arr then R.fail("arith") end
			local aref = R.emit(J, "AREF", T.PTR, arr, idx0)
			if not aref then R.fail("arith") end
			return loadValue(J, pc, aref, R.rawget(tabValue, keyValue))
		end
		-- Hash part: only a key the trace knows as a constant can use HREFK.
		if not J.J:isconst(keyRef) then R.fail("hashkey") end
		local slot = R.vm.hslot(tabValue, keyValue)
		if slot < 0 then R.fail("absentkey") end
		local v = R.rawget(tabValue, keyValue)
		if v == nil then guardNoMeta(J, pc, tab) end
		local node = hashNode(J, pc, tab, keyRef, slot)
		return loadNode(J, pc, node, v)
	end

	local function tgetv(J, ins, a, b, c)
		local tab = R.tabSlot(J, b)
		R.setslot(J, a, recordIndex(J, J.pci, b, tab, R.vm.slot(b),
			R.getslot(J, c), R.vm.slot(c)))
	end

	local function tgeti(J, ins, a, b, c)
		local tab = R.tabSlot(J, b)
		R.setslot(J, a, recordIndex(J, J.pci, b, tab, R.vm.slot(b),
			J.J:knum(c), c))
	end

	local function hashLoad(J, pci, tab, tabValue, keyValue)
		local keyRef = R.kgc(J, keyValue, T.STR)
		local slot = R.vm.hslot(tabValue, keyValue)
		if slot < 0 then R.fail("absentkey") end
		local v = R.rawget(tabValue, keyValue)
		if v == nil then guardNoMeta(J, pci, tab) end
		return loadNode(J, pci, hashNode(J, pci, tab, keyRef, slot), v)
	end

	local function tgets(J, ins, a, b, c)
		local key = R.vm.k(J.fn, c)
		if type(key) ~= "string" then R.fail("tgets") end
		R.setslot(J, a, hashLoad(J, J.pci, R.tabSlot(J, b), R.vm.slot(b), key))
	end

	local function gget(J, ins, a, b, d)
		local key = R.vm.k(J.fn, d)
		if type(key) ~= "string" then R.fail("gget") end
		local globals = R.vm.globals
		local tab = R.kgc(J, globals, T.TAB)
		R.setslot(J, a, hashLoad(J, J.pci, tab, globals, key))
	end

	--- The shared array-or-hash store body.
	local function recordStore(J, pci, tabSlotNo, tab, tabValue, keyRef,
		keyValue, vref)
		if inArray(tabValue, keyValue) then
			checkStore(J, pci, tab, tabValue)
			local idx0 = arrayIndex(J, pci, tabSlotNo, tab, keyRef)
			local arr = R.emit(J, "FLOAD", T.PTR, tab, 1)
			if not arr then R.fail("arith") end
			local aref = R.emit(J, "AREF", T.PTR, arr, idx0)
			if not aref then R.fail("arith") end
			R.emit(J, "ASTORE", T.NIL, aref, vref)
			barrier(J, tab, vref)
			return
		end
		if not J.J:isconst(keyRef) then R.fail("hashkey") end
		local slot = R.vm.hslot(tabValue, keyValue)
		if slot < 0 then R.fail("newkey") end
		checkStore(J, pci, tab, tabValue)
		local node = hashNode(J, pci, tab, keyRef, slot)
		R.emit(J, "HSTORE", T.NIL, node, vref)
		barrier(J, tab, vref)
	end

	local function tsetv(J, ins, a, b, c)
		local vref = R.getslot(J, a)
		local tab = R.tabSlot(J, b)
		recordStore(J, J.pci, b, tab, R.vm.slot(b), R.getslot(J, c),
			R.vm.slot(c), vref)
	end

	local function tseti(J, ins, a, b, c)
		local vref = R.getslot(J, a)
		local tab = R.tabSlot(J, b)
		recordStore(J, J.pci, b, tab, R.vm.slot(b), J.J:knum(c), c, vref)
	end

	local function tsets(J, ins, a, b, c)
		local vref = R.getslot(J, a)
		local tab = R.tabSlot(J, b)
		local key = R.vm.k(J.fn, c)
		if type(key) ~= "string" then R.fail("tsets") end
		recordStore(J, J.pci, b, tab, R.vm.slot(b), R.kgc(J, key, T.STR),
			key, vref)
	end

	local function recordLen(J, a, d)
		local r = R.getslot(J, d)
		if R.basetype(J.J.t[r]) ~= T.STR then R.fail("len") end
		local len = R.emit(J, "FLOAD", T.INT, r, 7) -- Str.len
		if not len then R.fail("arith") end
		local num = R.emit(J, "CONV", T.NUM, len,
			R.IR.convmode(T.INT, T.NUM))
		if not num then R.fail("arith") end
		R.setslot(J, a, num)
	end

	-- --------------------------------------------------------- registration

	R.op.TGETV = function(J, ins, a, b, c) return tgetv(J, ins, a, b, c) end
	R.op.TGETI = function(J, ins, a, b, c) return tgeti(J, ins, a, b, c) end
	R.op.TGETS = function(J, ins, a, b, c) return tgets(J, ins, a, b, c) end
	R.op.TSETV = function(J, ins, a, b, c) return tsetv(J, ins, a, b, c) end
	R.op.TSETI = function(J, ins, a, b, c) return tseti(J, ins, a, b, c) end
	R.op.TSETS = function(J, ins, a, b, c) return tsets(J, ins, a, b, c) end
	R.op.GGET = function(J, ins, a, b, c, d)
		return gget(J, ins, a, b, d)
	end
	-- Global stores are not recorded yet (same abort reason as the old
	-- generic fallback).
	R.op.GSET = function(J) R.fail("GSET") end
	R.op.LEN = function(J, ins, a, b, c, d) return recordLen(J, a, d) end
end

-- Recorder extension: tables (TNEW/SETLIST, GGET/GSET, TGET*/TSET*, SELF,
-- LEN) and generic-for iteration (ITERN/ITERI/ITERC/ITERL).
--
-- Registered as `return function(R) ... end` by src/trace/record.lua.  Uses
-- only the documented core API (see the header comment there).
--
-- Table shape: an array key that the border owns (1..asize) is AREF+ALOAD/
-- ASTORE after a bounds guard.  A constant key known to live in a hash node is
-- HREFK+HLOAD/HSTORE after an hmask guard and the node-key compare.  Anything
-- else goes through vm/trace_tab.c: HREF (tabGetRef*) returns the node (or a
-- static nil node) and HLOAD reads its value; NEWREF (tabNewKey*) inserts an
-- absent object key and returns the node to store into.  A dynamic numeric key
-- that may be an array append goes to the full tabSet helper.
--
-- Metatables: a raw hit is authoritative.  A raw miss either guards that the
-- table still has no metatable (FLOAD meta == NULL) or, for a table-valued
-- __index/__newindex, guards the metatable identity and the metamethod slot,
-- then repeats the lookup in that table (depth <= 4).  A function-valued
-- __index/__newindex aborts with 'nyi:mmfunc' (the call recorder will take
-- these over).

return function(R)
	local T, GUARD = R.T, R.GUARD
	local OP = R.OP

	local function basetype(t) return t % 32 end
	local function isConst(J, r) return J.J:isconst(r) end

	-- ------------------------------------------------------------ emissions

	--- Emit a C helper call returning `t`; `args` are refs.  Up to two
	--- arguments ride J.a/J.b directly, more go through a CARG chain.  The
	--- backend passes GC objects as raw pointers and numbers in XMM, so the
	--- caller must pick a helper matching that register class.
	local function ccall(J, op, name, t, args, keep)
		local IR = J.J
		local n = #args
		local a, b
		if n == 1 then
			a, b = args[1], 0
		elseif n == 2 then
			a, b = args[1], args[2]
		else
			-- One CARG per argument, rooted at 0: the backend walks the chain
			-- from the call's a and collects every CARG.b, so the base node
			-- must not itself be an argument.
			a = 0
			for i = 1, n do
				a = IR:emit("CARG", T.NIL, a, args[i])
			end
			b = 0
		end
		local r = R.emit(J, op, t, a, b)
		if not r then R.fail("arith") end
		IR.helper[r] = name
		-- A call that reads mutable VM state (a table's length, an iterator
		-- scan) must not be hoisted as a loop-invariant helper result even
		-- when its operands are invariant.
		if keep or op == "CALLS" then IR.keep[r] = true end
		return r
	end

	--- HREF: a Node* for t[key] (or the static nil node for a miss).
	local function href(J, tab, key, name)
		local IR = J.J
		local r = R.emit(J, "HREF", T.PTR, tab, key)
		if not r then R.fail("arith") end
		IR.helper[r] = name
		return r
	end

	--- NEWREF: insert an absent key and return its node.
	local function newref(J, tab, key, name)
		local IR = J.J
		local r = R.emit(J, "NEWREF", T.PTR, tab, key)
		if not r then R.fail("arith") end
		IR.helper[r] = name
		IR.keep[r] = true
		return r
	end

	-- Key register classes: the backend passes a numeric key in XMM, an object
	-- key as a raw pointer, and a priority constant boxed in a GPR.
	local function isObjKey(J, r)
		return R.isObjType(J.J.t[r])
	end

	--- Convert a numeric key ref to NUM (INT -> NUM is exact).
	local function numKey(J, r)
		if basetype(J.J.t[r]) == T.INT then return R.toNum(J, r) end
		return r
	end

	-- ------------------------------------------------------------ metamaps

	local function tabInfo(v)
		local asize, hmask, hasmeta, flags, meta = R.vm.tinfo(v)
		return asize, hmask, hasmeta, flags, meta
	end

	local function metaOf(v)
		local _, _, _, _, meta = R.vm.tinfo(v)
		return meta
	end

	--- Guard that the table has no metatable: its fast store path and its
	--- nil-value load path both require that, and the trace bypasses
	--- index/newindex.
	local function guardNoMeta(J, pc, tab)
		local m = R.emit(J, "FLOAD", T.PTR, tab, 5) -- Table.meta
		if not m then R.fail("arith") end
		R.guard(J, pc, "EQ", T.PTR + GUARD, m, J.J:knull())
	end

	--- Guard the metatable identity and return it as a table ref.
	local function guardMeta(J, pc, tab, mt)
		local m = R.emit(J, "FLOAD", T.TAB, tab, 5) -- Table.meta
		if not m then R.fail("arith") end
		R.guard(J, pc, "EQ", T.TAB + GUARD, m, R.kgc(J, mt, T.TAB))
		return m
	end

	--- asize >= key (unsigned): the array part owns the key at run time.
	local function guardArray(J, pc, tab, keyInt)
		local asize = R.emit(J, "FLOAD", T.INT, tab, 2) -- Table.asize
		if not asize then R.fail("arith") end
		R.guard(J, pc, "UGE", T.INT + GUARD, asize, keyInt)
	end

	--- Guard that a numeric key lives in the hash part (not the array border):
	--- the tabGetRef helper only searches hash nodes.
	local function guardHashKey(J, pc, tab, keyRef, keyValue)
		if type(keyValue) ~= "number" then return end
		local IR = J.J
		if isConst(J, keyRef) then
			-- Constant key: the recorded lookup already decided hash vs array.
			-- Only an asize growth can bring an integral key into the border.
			if keyValue == R.floor(keyValue) and keyValue >= 1
				and keyValue <= 2147483647 then
				local asize = R.emit(J, "FLOAD", T.INT, tab, 2)
				if not asize then R.fail("arith") end
				R.guard(J, pc, "ULT", T.INT + GUARD, asize, J.J:kint(keyValue))
			end
			return
		end
		local idx = R.narrow.index(J, pc, keyRef)
		local asize = R.emit(J, "FLOAD", T.INT, tab, 2)
		if not asize then R.fail("arith") end
		R.guard(J, pc, "UGT", T.INT + GUARD, idx, asize)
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
		if not r then R.fail("arith") end
		if R.isPriType(t) then return J.J:kpri(t) end
		return r
	end

	local function loadNode(J, pc, node, v)
		local t = R.typeOf(v)
		local r = R.guard(J, pc, "HLOAD", t + GUARD, node, 0)
		if not r then R.fail("arith") end
		if R.isPriType(t) then return J.J:kpri(t) end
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

	--- Record-time store preconditions: a frozen/sealed table aborts (the
	--- trace cannot raise), and the fast paths need the flags clear.
	local function checkFlags(J, tabValue)
		local _, _, _, flags = R.vm.tinfo(tabValue)
		if flags ~= 0 then R.fail("tabflags") end
	end

	-- ---------------------------------------------------------- invalidation

	--- A store with a string key invalidates the metatable-absence cache of the
	--- written table ("__"-prefixed keys), which the interpreter's mm lookup
	--- relies on.  "__index" additionally maintains Table.mmindex, which the
	--- trace store path does not write, so such a store aborts.
	local function cacheKey(J, pc, tab, keyRef, keyValue)
		if type(keyValue) ~= "string" then return end
		local IR = J.J
		if isConst(J, keyRef) then
			if keyValue == "__index" then R.fail("mmstore") end
			if #keyValue >= 2 and keyValue:sub(1, 2) == "__" then
				ccall(J, "CALLS", "tabCaches", T.NIL, { tab, keyRef })
			end
			return
		end
		if basetype(IR.t[keyRef]) ~= T.STR then return end
		R.guard(J, pc, "NE", T.STR + GUARD, keyRef, R.kgc(J, "__index", T.STR))
		ccall(J, "CALLS", "tabCaches", T.NIL, { tab, keyRef })
	end

	-- ------------------------------------------------------- index lookups

	--- Is the recorded run-time key in the array part of `tabValue`?
	local function inArray(tabValue, key)
		if type(key) ~= "number" then return false end
		local d = key
		if d ~= R.floor(d) or d < 1 then return false end
		local asize = R.vm.tinfo(tabValue)
		return d <= asize
	end

	--- Hash lookup of a key that is (or may be) outside the array border.
	local function hashLoad(J, pc, tab, keyRef, keyValue, v)
		guardHashKey(J, pc, tab, keyRef, keyValue)
		local kref = numKey(J, keyRef)
		local name
		if isObjKey(J, kref) then
			name = "tabGetRefObj"
		elseif R.isPriType(J.J.t[kref]) then
			name = "tabGetRefVal"
		else
			name = "tabGetRef"
		end
		local node = href(J, tab, kref, name)
		return loadNode(J, pc, node, v)
	end

	--- A raw lookup of a metamethod field (a constant string) in a metatable.
	--- Only the raw hash slot matters: getmeta reads the metatable itself with
	--- tabGet, not through its own metatable.
	local function metaField(J, pc, mref, mtab, key)
		local slot = R.vm.hslot(mtab, key)
		local v = R.rawget(mtab, key)
		if slot >= 0 then
			local node = hashNode(J, pc, mref, R.kgc(J, key, T.STR), slot)
			return loadNode(J, pc, node, v)
		end
		local node = href(J, mref, R.kgc(J, key, T.STR), "tabGetRefObj")
		R.guard(J, pc, "HLOAD", T.NIL + GUARD, node, 0)
		return J.J:kpri(T.NIL)
	end

	local readIndex

	--- Follow a table-valued __index chain for a missed raw lookup, or return
	--- the nil constant when the chain ends without a metatable.
	local function chainIndex(J, pc, tab, tabValue, keyRef, keyValue, depth)
		if depth > 4 then R.fail("mmchain") end
		local meta = metaOf(tabValue)
		if not meta then
			guardNoMeta(J, pc, tab)
			return J.J:kpri(T.NIL)
		end
		local mref = guardMeta(J, pc, tab, meta)
		local mm = R.rawget(meta, "__index")
		local mmref = metaField(J, pc, mref, meta, "__index")
		if mm == nil then return J.J:kpri(T.NIL) end
		if type(mm) ~= "table" then R.fail("nyi:mmfunc") end
		return readIndex(J, pc, -1, mmref, mm, keyRef, keyValue, depth + 1)
	end

	--- The array read used by TGETV/TGETI.
	local function arrayRead(J, pc, tabSlotNo, tab, keyRef, v)
		local idx = R.narrow.index(J, pc, keyRef)
		local ok = tabSlotNo and tabSlotNo >= 0
			and R.narrow.arrayInBounds(J, pc, tabSlotNo, idx, tab)
		if not ok then guardArray(J, pc, tab, idx) end
		local idx0 = R.emit(J, "SUB", T.INT, idx, J.J:kint(1))
		if not idx0 then R.fail("arith") end
		local arr = R.emit(J, "FLOAD", T.PTR, tab, 1) -- Table.arr
		if not arr then R.fail("arith") end
		local aref = R.emit(J, "AREF", T.PTR, arr, idx0)
		if not aref then R.fail("arith") end
		return loadValue(J, pc, aref, v)
	end

	--- The shared read body for TGETV/TGETI/TGETS/GGET/SELF.
	readIndex = function(J, pc, tabSlotNo, tab, tabValue, keyRef, keyValue, depth)
		if depth > 4 then R.fail("mmchain") end
		local v = R.rawget(tabValue, keyValue)
		if inArray(tabValue, keyValue) then
			local r = arrayRead(J, pc, tabSlotNo, tab, keyRef, v)
			if v ~= nil then return r end
			return chainIndex(J, pc, tab, tabValue, keyRef, keyValue, depth)
		end
		if isConst(J, keyRef) and type(keyValue) ~= "number" and v ~= nil then
			-- A constant string/priority key that a hash node holds: HREFK.
			local slot = R.vm.hslot(tabValue, keyValue)
			if slot >= 0 then
				return loadNode(J, pc, hashNode(J, pc, tab, keyRef, slot), v)
			end
		end
		local r = hashLoad(J, pc, tab, keyRef, keyValue, v)
		if v ~= nil then return r end
		return chainIndex(J, pc, tab, tabValue, keyRef, keyValue, depth)
	end

	-- ------------------------------------------------------- index stores

	--- The full tabSet helper for a dynamic numeric key: it decides array
	--- append / border growth / hole / hash insert exactly as the interpreter.
	local function tabSetHelper(J, tab, keyRef, vref)
		local IR = J.J
		local key = numKey(J, keyRef)
		local vt = basetype(IR.t[vref])
		local name
		if vt == T.INT then
			vref = R.toNum(J, vref)
			name = "tabSetNum"
		elseif R.isObjType(IR.t[vref]) then
			name = "tabSetObj"
		elseif vt == T.NUM then
			name = "tabSetNum"
		else
			name = "tabSetVal"
		end
		ccall(J, "CALLS", name, T.NIL, { tab, key, vref })
	end

	--- A raw store to an absent key (no metamethod takes it).
	local function rawNewKey(J, pc, tab, keyRef, keyValue, vref)
		if type(keyValue) == "number" then
			-- tabSet decides append vs hash insert at run time.
			tabSetHelper(J, tab, keyRef, vref)
			return
		end
		local kref = keyRef
		local name
		if isObjKey(J, kref) then
			name = "tabNewKeyObj"
		elseif R.isPriType(J.J.t[kref]) then
			name = "tabNewKeyVal"
		else
			name = "tabNewKey"
		end
		local node = newref(J, tab, kref, name)
		R.emit(J, "HSTORE", T.NIL, node, vref)
		barrier(J, tab, vref)
	end

	--- The shared store body for TSETV/TSETI/TSETS/GSET.
	local function writeIndex(J, pc, tabSlotNo, tab, tabValue, keyRef, keyValue,
		vref, depth)
		if depth > 4 then R.fail("mmchain") end
		if keyValue ~= keyValue then R.fail("storenn") end
		if keyValue == nil then R.fail("storenn") end
		local old = R.rawget(tabValue, keyValue)
		if inArray(tabValue, keyValue) then
			checkFlags(J, tabValue)
			guardNoMeta(J, pc, tab)
			local idx = R.narrow.index(J, pc, keyRef)
			local ok = tabSlotNo and tabSlotNo >= 0
				and R.narrow.arrayInBounds(J, pc, tabSlotNo, idx, tab)
			if not ok then guardArray(J, pc, tab, idx) end
			local idx0 = R.emit(J, "SUB", T.INT, idx, J.J:kint(1))
			if not idx0 then R.fail("arith") end
			local arr = R.emit(J, "FLOAD", T.PTR, tab, 1)
			if not arr then R.fail("arith") end
			local aref = R.emit(J, "AREF", T.PTR, arr, idx0)
			if not aref then R.fail("arith") end
			R.emit(J, "ASTORE", T.NIL, aref, vref)
			barrier(J, tab, vref)
			cacheKey(J, pc, tab, keyRef, keyValue)
			return
		end

		if old ~= nil then
			-- A raw hit is authoritative even with a metatable; when the table
			-- has one, guard that the stored value stays non-nil (a nil would
			-- route the store through __newindex).
			checkFlags(J, tabValue)
			guardHashKey(J, pc, tab, keyRef, keyValue)
			local meta = metaOf(tabValue)
			local node
			local slot = isConst(J, keyRef) and R.vm.hslot(tabValue, keyValue) or -1
			if slot >= 0 then
				node = hashNode(J, pc, tab, keyRef, slot)
			else
				local kref = numKey(J, keyRef)
				local name = isObjKey(J, kref) and "tabGetRefObj"
					or (R.isPriType(J.J.t[kref]) and "tabGetRefVal" or "tabGetRef")
				node = href(J, tab, kref, name)
			end
			if meta then loadNode(J, pc, node, old) else guardNoMeta(J, pc, tab) end
			R.emit(J, "HSTORE", T.NIL, node, vref)
			barrier(J, tab, vref)
			cacheKey(J, pc, tab, keyRef, keyValue)
			return
		end

		-- Absent raw key: __newindex, when present, decides where the store
		-- goes.  A function-valued one needs a call into Lua.
		local meta = metaOf(tabValue)
		if meta then
			-- The metamethod path only applies while the raw value stays nil.
			hashLoad(J, pc, tab, keyRef, keyValue, nil)
			local mref = guardMeta(J, pc, tab, meta)
			local mm = R.rawget(meta, "__newindex")
			local mmref = metaField(J, pc, mref, meta, "__newindex")
			if type(mm) == "table" then
				return writeIndex(J, pc, -1, mmref, mm, keyRef, keyValue,
					vref, depth + 1)
			elseif mm ~= nil then
				R.fail("nyi:mmfunc")
			end
			-- __newindex absent at run time too (guarded by metaField): raw.
			checkFlags(J, tabValue)
			rawNewKey(J, pc, tab, keyRef, keyValue, vref)
			cacheKey(J, pc, tab, keyRef, keyValue)
			return
		end
		guardNoMeta(J, pc, tab)
		checkFlags(J, tabValue)
		rawNewKey(J, pc, tab, keyRef, keyValue, vref)
		cacheKey(J, pc, tab, keyRef, keyValue)
	end

	-- --------------------------------------------------------- constructors

	local function tnew(J, ins, a, b, c)
		local r = R.emit(J, "TNEW", T.TAB, b, c)
		if not r then R.fail("arith") end
		R.setslot(J, a, r)
	end

	--- SETLIST for a fresh TNEW: the trace writes the elements into the array
	--- capacity the constructor reserved, then one helper call publishes the
	--- border.  Only a table this trace just allocated is eligible.
	local function setlist(J, ins, a, b, c)
		if b == 0 then R.fail("setlist") end
		local n = b - 1
		if n <= 0 then return end
		local IR = J.J
		local tab = R.tabSlot(J, a)
		if IR.op[tab] ~= OP.TNEW then R.fail("setlist") end
		local start = R.vm.k(J.fn, c)
		if type(start) ~= "number" or start ~= R.floor(start)
			or start < 1 or start + n - 1 > 2147483647 then
			R.fail("setlist")
		end
		local last = start + n - 1
		local tabValue = R.vm.slot(a)
		local asize = R.vm.tinfo(tabValue)
		if asize ~= 0 then R.fail("setlist") end
		checkFlags(J, tabValue)
		guardNoMeta(J, J.pci, tab)
		local az = R.emit(J, "FLOAD", T.INT, tab, 2)
		if not az then R.fail("arith") end
		R.guard(J, J.pci, "EQ", T.INT + GUARD, az, IR:kint(0))
		local acap = R.emit(J, "FLOAD", T.INT, tab, 10)
		if not acap then R.fail("arith") end
		R.guard(J, J.pci, "UGE", T.INT + GUARD, acap, IR:kint(last))
		local arr = R.emit(J, "FLOAD", T.PTR, tab, 1)
		if not arr then R.fail("arith") end
		for i = 0, n - 1 do
			local aref = R.emit(J, "AREF", T.PTR, arr, IR:kint(start - 1 + i))
			if not aref then R.fail("arith") end
			local vref = R.getslot(J, a + 1 + i)
			R.emit(J, "ASTORE", T.NIL, aref, vref)
			barrier(J, tab, vref)
		end
		ccall(J, "CALLS", "setListDone", T.NIL, { tab, IR:kint(last) })
	end

	-- ---------------------------------------------------------------- length

	local function recordLen(J, a, d)
		local r = R.getslot(J, d)
		local t = R.basetype(J.J.t[r])
		if t == T.STR then
			local len = R.emit(J, "FLOAD", T.INT, r, 7) -- Str.len
			if not len then R.fail("arith") end
			local num = R.emit(J, "CONV", T.NUM, len,
				R.IR.convmode(T.INT, T.NUM))
			if not num then R.fail("arith") end
			R.setslot(J, a, num)
			return
		end
		if t ~= T.TAB then R.fail("len") end
		local tabValue = R.vm.slot(d)
		local meta = metaOf(tabValue)
		if meta then
			local mm = R.rawget(meta, "__len")
			if mm ~= nil then R.fail("nyi:mmfunc") end
			local mref = guardMeta(J, J.pci, r, meta)
			metaField(J, J.pci, mref, meta, "__len")
		else
			guardNoMeta(J, J.pci, r)
		end
		local num = ccall(J, "CALLN", "tabLen", T.NUM, { r }, true)
		R.setslot(J, a, num)
	end

	-- ------------------------------------------------------------ bytecode

	local function tgetv(J, ins, a, b, c)
		local tab = R.tabSlot(J, b)
		R.setslot(J, a, readIndex(J, J.pci, b, tab, R.vm.slot(b),
			R.getslot(J, c), R.vm.slot(c), 0))
	end

	local function tgeti(J, ins, a, b, c)
		local tab = R.tabSlot(J, b)
		R.setslot(J, a, readIndex(J, J.pci, b, tab, R.vm.slot(b),
			J.J:knum(c), c, 0))
	end

	local function tgets(J, ins, a, b, c)
		local key = R.vm.k(J.fn, c)
		if type(key) ~= "string" then R.fail("tgets") end
		local tab = R.tabSlot(J, b)
		R.setslot(J, a, readIndex(J, J.pci, b, tab, R.vm.slot(b),
			R.kgc(J, key, T.STR), key, 0))
	end

	local function gget(J, ins, a, b, d)
		local key = R.vm.k(J.fn, d)
		if type(key) ~= "string" then R.fail("gget") end
		local globals = R.vm.globals
		local tab = R.kgc(J, globals, T.TAB)
		R.setslot(J, a, readIndex(J, J.pci, -1, tab, globals,
			R.kgc(J, key, T.STR), key, 0))
	end

	local function gset(J, ins, a, b, c, d)
		local key = R.vm.k(J.fn, d)
		if type(key) ~= "string" then R.fail("gset") end
		local globals = R.vm.globals
		writeIndex(J, J.pci, -1, R.kgc(J, globals, T.TAB), globals,
			R.kgc(J, key, T.STR), key, R.getslot(J, a), 0)
	end

	local function tsetv(J, ins, a, b, c)
		local vref = R.getslot(J, a)
		local tab = R.tabSlot(J, b)
		writeIndex(J, J.pci, b, tab, R.vm.slot(b), R.getslot(J, c),
			R.vm.slot(c), vref, 0)
	end

	local function tseti(J, ins, a, b, c)
		local vref = R.getslot(J, a)
		local tab = R.tabSlot(J, b)
		writeIndex(J, J.pci, b, tab, R.vm.slot(b), J.J:knum(c), c, vref, 0)
	end

	local function tsets(J, ins, a, b, c)
		local vref = R.getslot(J, a)
		local key = R.vm.k(J.fn, c)
		if type(key) ~= "string" then R.fail("tsets") end
		local tab = R.tabSlot(J, b)
		writeIndex(J, J.pci, b, tab, R.vm.slot(b), R.kgc(J, key, T.STR), key,
			vref, 0)
	end

	--- SELF: R[a] = R[b][K[c]] (through any table __index chain), R[a+1] = R[b].
	local function self(J, ins, a, b, c)
		local key = R.vm.k(J.fn, c)
		if type(key) ~= "string" then R.fail("self") end
		local tab = R.tabSlot(J, b)
		local v = readIndex(J, J.pci, b, tab, R.vm.slot(b),
			R.kgc(J, key, T.STR), key, 0)
		R.setslot(J, a + 1, tab)
		R.setslot(J, a, v)
	end

	-- -------------------------------------------------------- iteration

	--- ITERN: R[a-2] is the table, R[a-1] the scan index; write key, value and
	--- the next index.  A recorded end (nil key) leaves the loop, which the
	--- closing ITERL turns into 'iterleave'.
	local function itern(J, ins, a, b, c)
		local IR = J.J
		local state = R.vm.slot(a - 2)
		local ctrlv = R.vm.slot(a - 1)
		if type(state) ~= "table" then R.fail("iterstate") end
		if type(ctrlv) ~= "number" then R.fail("iterctrl") end
		local keyv, valv = R.vm.iterprobe(state, ctrlv)
		if keyv == nil then R.fail("iterleave") end
		local tab = R.tabSlot(J, a - 2)
		local ctrl = R.numSlot(J, a - 1)
		local ptr = ccall(J, "CALLN", "iterNext", T.PTR, { tab, ctrl }, true)
		local function addr(i)
			local r = R.emit(J, "AREF", T.PTR, ptr, IR:kint(i))
			if not r then R.fail("arith") end
			return r
		end
		local key = loadValue(J, J.pci, addr(0), keyv)
		local val = loadValue(J, J.pci, addr(1), valv)
		local nc = R.guard(J, J.pci, "ALOAD", T.NUM + GUARD, addr(2), 0)
		if not nc then R.fail("arith") end
		R.setslot(J, a, key)
		R.setslot(J, a + 1, val)
		R.setslot(J, a - 1, nc)
	end

	--- ITERI and the ITERC/ipairs-aux path: i = ctrl + 1, v = state[i], with
	--- the array fast path.  Anything else (hole, past the border, __index)
	--- falls back to the interpreter.
	local function iteri(J, ins, a, b, c)
		local IR = J.J
		local state = R.vm.slot(a - 2)
		local ctrlv = R.vm.slot(a - 1)
		if type(state) ~= "table" then R.fail("iterstate") end
		if type(ctrlv) ~= "number" or ctrlv ~= R.floor(ctrlv) then
			R.fail("iterctrl")
		end
		local iv = ctrlv + 1
		if iv < 1 or iv > 2147483647 then R.fail("iteri") end
		if not inArray(state, iv) then R.fail("iteri") end
		local valv = R.rawget(state, iv)
		if valv == nil then R.fail("iteri") end
		local tab = R.tabSlot(J, a - 2)
		local ctrl = R.numSlot(J, a - 1)
		local i = R.emit(J, "ADD", T.NUM, ctrl, IR:knum(1))
		if not i then R.fail("arith") end
		local idx = R.narrow.index(J, J.pci, i)
		guardArray(J, J.pci, tab, idx)
		local idx0 = R.emit(J, "SUB", T.INT, idx, IR:kint(1))
		if not idx0 then R.fail("arith") end
		local arr = R.emit(J, "FLOAD", T.PTR, tab, 1)
		if not arr then R.fail("arith") end
		local aref = R.emit(J, "AREF", T.PTR, arr, idx0)
		if not aref then R.fail("arith") end
		local val = loadValue(J, J.pci, aref, valv)
		R.setslot(J, a, i)
		R.setslot(J, a + 1, val)
		R.setslot(J, a - 1, i)
	end

	--- ITERC: the specialized iterator functions from ISNEXT's rewrite (the
	--- loop normally carries ITERN/ITERI by the time a trace starts).  next's
	--- iterator state is the previous key, which the scan-index helper cannot
	--- express, so only ipairs' aux is recorded here.
	local function iterc(J, ins, a, b, c)
		local f = R.getslot(J, a - 3)
		local fv = R.vm.slot(a - 3)
		if fv == R.vm.ipairsAux then
			R.guard(J, J.pci, "EQ", T.FUNC + GUARD, f,
				R.kgc(J, fv, T.FUNC))
			return iteri(J, ins, a, b, c)
		end
		if fv == R.vm.nextFn then R.fail("iterc") end
		R.fail("call")
	end

	--- ITERL: the specialized iterators keep their own control slot; the
	--- generic ITERC path copies the first result back as the next control.
	local function closeIterl(J, pci, ins)
		local a = R.aOf(ins)
		local v = R.getslot(J, a)
		if R.basetype(J.J.t[v]) == T.NIL then R.fail("iterleave") end
		local prev = R.opOf(R.vm.ins(J.fn, pci - 1))
		if prev ~= R.O.ITERN and prev ~= R.O.ITERI then
			R.setslot(J, a - 1, v)
		end
		return 1
	end

	-- --------------------------------------------------------- registration

	R.op.TGETV = function(J, ins, a, b, c) return tgetv(J, ins, a, b, c) end
	R.op.TGETI = function(J, ins, a, b, c) return tgeti(J, ins, a, b, c) end
	R.op.TGETS = function(J, ins, a, b, c) return tgets(J, ins, a, b, c) end
	R.op.TSETV = function(J, ins, a, b, c) return tsetv(J, ins, a, b, c) end
	R.op.TSETI = function(J, ins, a, b, c) return tseti(J, ins, a, b, c) end
	R.op.TSETS = function(J, ins, a, b, c) return tsets(J, ins, a, b, c) end
	R.op.GGET = function(J, ins, a, b, c, d) return gget(J, ins, a, b, d) end
	R.op.GSET = function(J, ins, a, b, c, d) return gset(J, ins, a, b, c, d) end
	R.op.SELF = function(J, ins, a, b, c) return self(J, ins, a, b, c) end
	R.op.TNEW = function(J, ins, a, b, c) return tnew(J, ins, a, b, c) end
	R.op.SETLIST = function(J, ins, a, b, c) return setlist(J, ins, a, b, c) end
	R.op.LEN = function(J, ins, a, b, c, d) return recordLen(J, a, d) end
	R.op.ITERN = function(J, ins, a, b, c) return itern(J, ins, a, b, c) end
	R.op.ITERI = function(J, ins, a, b, c) return iteri(J, ins, a, b, c) end
	R.op.ITERC = function(J, ins, a, b, c) return iterc(J, ins, a, b, c) end
	R.close.ITERL = closeIterl

	-- record.lua re-applies these after loading every extension module, so a
	-- later module cannot shadow the iteration ops.
	R.iterOps = {
		ITERN = R.op.ITERN, ITERI = R.op.ITERI, ITERC = R.op.ITERC,
	}
end

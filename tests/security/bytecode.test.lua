-- P0-2 / P0-3 / P0-12 / P0-14 / P0-15, P1-17..P1-21: the .ljbc reader is the
-- verifier for everything the interpreter trusts.
--
-- `load`, `loadstring` and the command-line reader all hand untrusted bytes to
-- vm/bytecode.c, and the interpreter's hot handlers index registers, constants,
-- upvalue cells and branch targets without repeating a bounds check.  So an
-- image that reaches run() with a bad operand corrupts memory, and an image
-- that is rejected must be rejected *before* it can be called, with the loader
-- still usable afterwards.
--
-- The fixtures come from the real compiler: a valid image is compiled, then one
-- operand is patched in the Proto before serialization.  The valid-image half
-- of this file -- a corpus that runs with every fusion pass enabled and with
-- them disabled -- is what keeps the verifier from being stricter than the
-- compiler, and the synthetic chunks cover the opcodes that no default source
-- emits in this configuration (FLOOP/FFLOOP, NEWTAB2, the CALLG/CALLU/CALL0/
-- CALL1 family, TABADD, LTK/LEK, MODK, and the shift forms, which have no
-- source syntax).  Together they exercise all 82 opcode numbers.
--
-- Every VM run goes through `timeout`: a loader regression that wedges or
-- crashes must fail this file, not hang the suite.

local test     = require("lde-test")
local Proto    = require("lj.compiler.opcode")
local lex      = require("lj.compiler.lexer")
local parse    = require("lj.compiler.parser")
local compile  = require("lj.compiler.codegen")
local optimize = require("lj.compiler.optimize")
local process  = require("process")

local VM  = os.getenv("LJ_VM") or "vm/target/lj"
local DIR = "target/security"

--- Creates a directory tree on the harness host (cmd.exe has no `mkdir -p`).
local function mkdirp(dir)
	dir = dir:gsub("[/\\]+$", "")
	if package.config:sub(1, 1) == "\\" then
		os.execute("mkdir " .. dir:gsub("/", "\\") .. " 2>nul")
	else
		os.execute("mkdir -p " .. dir)
	end
end

---@param src string
---@return lj.Proto
local function chunkOf(src)
	local proto = compile(parse(lex(src, "<security>"), "<security>"))
	assert(proto, "compilation produced no chunk")
	return proto
end

local dirReady = false

---@param name string
---@param bytes string
---@return string path
local function writeImage(name, bytes)
	if not dirReady then
		mkdirp(DIR)
		dirReady = true
	end
	local path = DIR .. "/" .. name .. ".ljbc"
	local f = assert(io.open(path, "wb"))
	f:write(bytes)
	f:close()
	return path
end

--- Runs a compiled chunk on the VM with a deadline.
---@param proto lj.Proto
---@return number code, string stdout, string stderr
local function runProto(proto)
	local code, stdout, stderr = process.exec("timeout", { "30", VM, "-" },
		{ stdin = proto:bytecode() })
	return code or -1, (stdout or ""):gsub("\n$", ""), stderr or ""
end

--- Loads every image in one VM process and prints one result row per image.
---
--- Row statuses: THROW (load raised -- must never happen), ERR (load returned
--- nil, msg), OK (load returned a function; with `call`, it was also called),
--- RUNERR (the function raised when called).
---@param paths string[]
---@param call boolean
---@return number code, string stdout, string stderr
local function loadBatch(paths, call)
	local quoted = {}
	for i, path in ipairs(paths) do quoted[i] = string.format("%q", path) end
	local script = string.format([[
local paths = {%s}
for i = 1, #paths do
	local f = assert(io.open(paths[i], "rb"))
	local bytes = f:read("*a")
	f:close()
	local ok, fn, err = pcall(load, bytes)
	if not ok then
		print(i .. "\tTHROW\t" .. tostring(fn))
	elseif not fn then
		print(i .. "\tERR\t" .. tostring(err))
	elseif %s then
		local okr, res = pcall(fn)
		if okr then print(i .. "\tOK\t" .. tostring(res))
		else print(i .. "\tRUNERR\t" .. tostring(res)) end
	else
		print(i .. "\tOK\t")
	end
end
]], table.concat(quoted, ","), call and "true" or "false")
	return runProto(chunkOf(script))
end

---@param stdout string
---@return table<number, { status: string, payload: string }>
local function rows(stdout)
	local outRows, count = {}, 0
	for line in stdout:gmatch("[^\n]+") do
		local i, status, payload = line:match("^(%d+)\t(%u+)\t?(.*)$")
		if i then
			outRows[tonumber(i)] = { status = status, payload = payload }
			count = count + 1
		end
	end
	outRows.count = count
	return outRows
end

--- Asserts every image loads and, when `want` is set, that calling it produced
--- `want`.
---@param cases { name: string, image: string, want: string? }[]
local function expectRuns(cases)
	local paths = {}
	for i, c in ipairs(cases) do paths[i] = writeImage(c.name, c.image) end
	local code, stdout, stderr = loadBatch(paths, true)
	test.equal(code, 0, stderr)
	local got = rows(stdout)
	test.equal(got.count, #cases, "one row per image")
	for i, c in ipairs(cases) do
		local r = got[i]
		if not r then error("no result for " .. c.name) end
		test.equal(r.status, "OK", c.name .. ": " .. r.status .. " " .. r.payload)
		if c.want ~= nil then test.equal(r.payload, c.want, c.name) end
	end
end

--- Asserts every image is rejected with a message containing `want`.  A THROW
--- row or an OK row fails the case: a malformed image must return nil, err and
--- must never become a callable function.
---@param cases { name: string, image: string, want: string }[]
local function expectRejected(cases)
	local paths = {}
	for i, c in ipairs(cases) do paths[i] = writeImage(c.name, c.image) end
	local code, stdout, stderr = loadBatch(paths, false)
	test.equal(code, 0, stderr)
	local got = rows(stdout)
	test.equal(got.count, #cases, "one row per image")
	for i, c in ipairs(cases) do
		local r = got[i]
		if not r then error("no result for " .. c.name) end
		test.equal(r.status, "ERR", c.name .. ": " .. r.status .. " " .. r.payload)
		test.includes(r.payload, c.want, c.name)
	end
end

-- ---------------------------------------------------------------------------
-- Proto-tree helpers for the patched images
-- ---------------------------------------------------------------------------

---@param proto lj.Proto
---@param fn fun(p: lj.Proto)
local function walk(proto, fn)
	fn(proto)
	for _, k in ipairs(proto.constants or {}) do
		if type(k) == "table" and k.ops then walk(k, fn) end
	end
end

--- The first instruction with `op`, as (proto, index).  A mutation that finds
--- nothing is a fixture bug, so this asserts instead of skipping.
---@return lj.Proto, number
local function findOp(proto, op)
	local found
	walk(proto, function(p)
		for i = 1, p.opCount do
			if p.ops[i][1] == op and not found then found = { p, i } end
		end
	end)
	assert(found, "fixture: no opcode " .. tostring(op))
	return found[1], found[2]
end

---@param proto lj.Proto
---@return number
local function lastRet(proto)
	for i = proto.opCount, 1, -1 do
		if proto.ops[i][1] == Proto.Op.RET then return i end
	end
	error("fixture: chunk has no RET")
end

--- A hand-built proto, the same shape tests/callpath.test.lua uses for the
--- superinstructions no default source emits.
---@param ops table
---@param constants table
---@param opts? { numParams?: number, numRegs?: number, upvalues?: number[] }
---@return lj.Proto
local function chunk(ops, constants, opts)
	opts = opts or {}
	local proto = setmetatable({
		numParams = opts.numParams or 0,
		hasVararg = false,
		numRegs = opts.numRegs or 8,
		upvalues = opts.upvalues or {},
		constants = constants or {},
		ops = ops,
		opCount = #ops,
		lines = {},
		cols = {},
	}, Proto)
	for i = 1, #ops do
		proto.lines[i] = 1
		proto.cols[i] = 1
	end
	return proto
end

--- A proto tree nested `depth` levels deep, built from Proto tables so the
--- fixture does not also have to pass the compiler/parser's own nesting limit:
--- the loader's cap is what the case is about.
---@param depth integer
---@return string image
local function deepImage(depth)
	local inner = chunk({ { Proto.Op.RET, 0, 1, 0 } }, {}, { numRegs = 1 })
	for _ = 2, depth do
		inner = chunk({
			{ Proto.Op.CLOSURE, 1, 1, 0 },   -- R1 = closure(K[1])
			{ Proto.Op.RET, 1, 2, 0 },
		}, { inner }, { numRegs = 2 })
	end
	return inner:bytecode({ debug = false })
end

-- ============================================================================
-- Valid images still load and run
-- ============================================================================

-- One source per opcode family the compiler emits through a fusion pass:
-- numeric and generic loops, methods, records, upvalues, field pairs, packed
-- arithmetic, comparisons and the call superinstructions.  Expected values are
-- the programs' own results, so a wrong verifier rule shows up as a load
-- failure and a wrong compiler shows up as a mismatch.
local CORPUS = {
	{ "arith", "local a=7 local b=2 return a-b+a*b", "19" },
	{ "idiv", "local x=7 return x // 2", "3" },
	{ "bit", "local a=7 local b=2 return a & b | (a << 2)", "30" },
	{ "concat", "local a='x' local b='y' return a..b", "xy" },
	{ "cmp", "local a=1 local b=2 return (a==b) and 1 or ((a<b) and 2 or 3)", "2" },
	{ "numfor", "local s=0 for i=1,10 do s=s+i end return s", "55" },
	{ "numfor_floop", "local s=0 for i=1,10 do i=i+1 s=s+i end return s", "30" },
	{ "genfor", "local s=0 for k,v in pairs({a=1,b=2}) do s=s+v end return s", "3" },
	{ "genfor_count", "local n=0 for k,v in pairs({a=1,b=2,c=3}) do n=n+1 end return n", "3" },
	{ "method", "local o={v=2,m=function(self,x) return self.v+x end} return o:m(3)", "5" },
	{ "method_loop", "local o={v=1,m=function(self,x) return self.v+x end} local s=0 for i=1,3 do s=s+o:m(i) end return s", "9" },
	{ "closure", "local n=0 local function inc() n=n+1 return n end inc() return inc()", "2" },
	{ "getupv2", "local x,y=1,2 local function g() return x,y end local a,b=g() return a+b", "3" },
	{ "record", "local function f(t) return t.a end return f{a=5}", "5" },
	{ "tablelit", "local t={1,2,3} return t[1]+t[2]+t[3]", "6" },
	{ "fieldadd", "local function g(p,q) return p.x + q.x end return g({x=1},{x=2})", "3" },
	{ "fieldmul", "local function g(p,q) return p.x * q.x end return g({x=3},{x=2})", "6" },
	{ "tabaddloop", "local function g(t) local s=0 for i=1,3 do s=s+t[i] end return s end return g({1,2,3})", "6" },
	{ "mksetloop", "local function g(t) for i=1,3 do t[i]=i*2 end return t[3] end return g({})", "6" },
	{ "mkmaddloop", "local function g() local s=0 for i=1,3 do s=s+(i*3)%7 end return s end return g()", "11" },
	{ "typeeq", [[local function g(x) if type(x)=="number" then return 1 end return 2 end return g(1)]], "1" },
	{ "eqbranch", "local function f(x) if x==5 then return 10 end return 20 end return f(5)", "10" },
	{ "ltbranch", "local function f(x) if x<5 then return 10 end return 20 end return f(1)", "10" },
	{ "lebranch", "local function f(x) if x<=5 then return 10 end return 20 end return f(5)", "10" },
	{ "jt", "local function f(x) if not x then return 10 end return 20 end return f(nil)", "10" },
	{ "modkaddk", "local function g(v) return v % 3 + 4 end return g(10)", "5" },
	{ "mulkmodk", "local function g(v) return (v * 3) % 4 end return g(5)", "3" },
	{ "callu", "local f=print local function g() return type(f) end return g()", "function" },
	{ "callg1", "local x=1 return type(x)", "number" },
	{ "callu1sub", "local id=function(x) return x end local function outer() local f=id return function(x) return f(x - 1) end end return outer()(11)", "10" },
	{ "getfield2", "local function g(p,q) local a,b=p.x,q.x return a*10+b end return g({x=1},{x=2})", "12" },
	{ "upvadd", "local x=1 local function g() x=x+1 end g() return x", "2" },
	{ "getupvfield", "local x={y=4} local function g() return x.y end return g()", "4" },
	{ "getupvself", "local x={m=function() return 6 end} local function g() return x:m() end return g()", "6" },
	{ "move2", "local x,y=1,2 local function g() x,y=y,x end g() return x*10+y", "21" },
	{ "varargs", "local function f(...) return select('#',...) end return f(1,2,3)", "3" },
	{ "setlist", "local function f(...) return {...} end local t=f(1,2,3) return t[3]", "3" },
	{ "newtab", "local t={} t.a=1 return t.a", "1" },
	{ "len_unm", "local t={1,2} local a=3 return #t + -a", "-1" },
	{ "gettabsettab", "local t={} t[1]=2 return t[1]", "2" },
	{ "selfcall1", "local o={m=function(self,x) return x end} local function g(o,x) return o:m(x) end return g(o,7)", "7" },
	{ "gettab", "local function g(t,k) t[k]=2 return t[k] end return g({},1)", "2" },
	{ "divmodpow", "local function g(a,b) return a/b + a%b + a^b end return g(7,2)", "53.5" },
	{ "bitunary", "local function g(a,b) return ~a + (a ~ b) + (a << b) end return g(7,2)", "25" },
	{ "eqlt", "local function g(a,b) return (a==b) and 10 or ((a<b) and 20 or 30) end return g(1,2)", "20" },
	{ "le", "local function h(a,b) return a<=b end return h(1,2)", "true" },
	{ "close", "local f do local y=1 f=function() return y end end return f()", "1" },
	{ "mulsettab", "local function g(t,k) t[k] = k * 2 return t[k] end return g({},3)", "6" },
	{ "modk_loop", "local s=0 for i=1,4 do s = s + (i % 2) end return s", "2" },
}

test.it("every opcode family the compiler emits still loads and runs", function()
	-- Both streams: the optimizer's fusion passes are on for embedded bundles
	-- and off for runtime-compiled user code, and the verifier has to accept
	-- both without weakening a rule.
	for _, fusion in ipairs({ false, true }) do
		optimize.fuseEnabled = fusion
		local cases = {}
		for i, c in ipairs(CORPUS) do
			local proto = chunkOf(c[2])
			cases[i] = {
				name = ("corpus-%s-%s"):format(c[1], fusion and "fused" or "plain"),
				image = proto:bytecode({ debug = true }),
				want = c[3],
			}
		end
		expectRuns(cases)
	end
	optimize.fuseEnabled = false
end)

test.it("a 210-variable generic-for image loads and runs", function()
	-- The old TFORCALL check read op[4] (the next instruction's opcode) instead
	-- of c, so this valid image was rejected: b + c is 213, and the byte after
	-- the instruction made the sum exceed REGS.  It must load and iterate.
	local vars = {}
	for i = 1, 210 do vars[i] = "a" .. i end
	local src = "local t={10,20} local n=0 for " .. table.concat(vars, ",") ..
		" in ipairs(t) do n = n + a1 + a2 end return n"
	local proto = chunkOf(src)
	local code, stdout, stderr = runProto(proto)
	test.equal(code, 0, stderr)
	test.equal(stdout, "33")
end)

test.it("serialized synthetic images for the remaining opcodes load and run", function()
	-- Ops no default source emits in this build.  Their images are built from
	-- Proto tables (the tests/callpath.test.lua pattern) so the verifier's
	-- operand rules for them are exercised too.
	local floop = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },     -- R1 = 1 (counter)
		{ Proto.Op.LOADK, 2, 2, 0 },     -- R2 = 3 (limit)
		{ Proto.Op.LOADK, 3, 3, 0 },     -- R3 = 1 (step)
		{ Proto.Op.FLOOP, 1, 65535, 0 }, -- offset -1: 1,2,3 then fall out at 4
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 1, 3, 1 }, { numRegs = 4 })

	local newtab2 = chunk({
		{ Proto.Op.LOADK, 1, 3, 0 },     -- R1 = 1
		{ Proto.Op.LOADK, 2, 4, 0 },     -- R2 = 2
		{ Proto.Op.NEWTAB2, 3, 17, 34 }, -- R3 = { a=1, b=2 }
		{ Proto.Op.GETFIELD, 4, 3, 1 },
		{ Proto.Op.GETFIELD, 5, 3, 2 },
		{ Proto.Op.ADD, 6, 4, 5 },
		{ Proto.Op.RET, 6, 2, 0 },
	}, { "a", "b", 1, 2 }, { numRegs = 7 })

	local callg = chunk({
		{ Proto.Op.LOADK, 2, 2, 0 },     -- R2 = 1 (the argument)
		{ Proto.Op.CALLG, 1, 1, 34 },    -- R1 = _G["type"](R2)
		{ Proto.Op.RET, 1, 2, 0 },
	}, { "type", 1 }, { numRegs = 3 })

	local calluInner = chunk({
		{ Proto.Op.LOADK, 2, 1, 0 },
		{ Proto.Op.CALLU, 1, 1, 34 },    -- upvalue[1](R2)
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 1 }, { numRegs = 3, upvalues = { 1 } })
	local callu = chunk({
		{ Proto.Op.GETFIELD, 1, 0, 2 },  -- R1 = _G["type"]
		{ Proto.Op.CLOSURE, 2, 1, 0 },
		{ Proto.Op.CALL, 2, 1, 2 },
		{ Proto.Op.RET, 2, 2, 0 },
	}, { calluInner, "type" }, { numRegs = 3 })

	local plus10 = chunk({
		{ Proto.Op.ADDK, 1, 1, 1 },
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 10 }, { numParams = 1, numRegs = 2 })
	local subInner = chunk({
		{ Proto.Op.LOADK, 2, 1, 0 },
		{ Proto.Op.CALLU1SUB, 1, 1, 18 }, -- R1 = upvalue[1](R2 - K[1])
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 1 }, { numRegs = 3, upvalues = { 1 } })
	local callu1sub = chunk({
		{ Proto.Op.CLOSURE, 1, 1, 0 },
		{ Proto.Op.CLOSURE, 2, 2, 0 },
		{ Proto.Op.CALL, 2, 1, 2 },
		{ Proto.Op.RET, 2, 2, 0 },
	}, { plus10, subInner }, { numRegs = 3 })

	local tabadd = chunk({
		{ Proto.Op.NEWTAB, 1, 0, 2 },
		{ Proto.Op.LOADK, 2, 1, 0 },
		{ Proto.Op.LOADK, 3, 2, 0 },
		{ Proto.Op.SETTAB, 1, 3, 2 },    -- R1[1] = 5
		{ Proto.Op.LOADK, 4, 3, 0 },     -- R4 = 0
		{ Proto.Op.TABADD, 4, 1, 3 },    -- R4 = R4 + R1[1]
		{ Proto.Op.RET, 4, 2, 0 },
	}, { 5, 1, 0 }, { numRegs = 5 })

	local seven = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 7 }, { numRegs = 2 })
	local call0 = chunk({
		{ Proto.Op.CLOSURE, 1, 1, 0 },
		{ Proto.Op.CALL0, 2, 1, 2 },     -- R2 = R1; R2 = R2()
		{ Proto.Op.RET, 2, 2, 0 },
	}, { seven }, { numRegs = 3 })

	local ffloop = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },
		{ Proto.Op.LOADK, 2, 2, 0 },
		{ Proto.Op.LOADK, 3, 3, 0 },
		{ Proto.Op.FFLOOP, 1, 65535, 0 }, -- same shape as FLOOP, fused checks
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 1, 3, 1 }, { numRegs = 4 })

	local callg1 = chunk({
		{ Proto.Op.LOADK, 2, 2, 0 },
		{ Proto.Op.CALLG1, 1, 1, 2 },   -- R1 = _G["type"](R2)
		{ Proto.Op.RET, 1, 2, 0 },
	}, { "type", 1 }, { numRegs = 3 })

	local jt = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },    -- R1 = false
		{ Proto.Op.JT, 1, 0, 0 },       -- R1 = not R1; branch if it was true
		{ Proto.Op.RET, 1, 2, 0 },
	}, { false }, { numRegs = 2 })

	local eqkjf = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },    -- R1 = 5
		{ Proto.Op.EQKJF, 1, 1, 0 },    -- R1 = (R1 == K[1]); branch if false
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 5 }, { numRegs = 2 })

	-- Comparison and bitwise ops whose fusions take them out of compiler
	-- output in this configuration (LTK/LTKJF, LEK/LEKJF, MODK/MODKADDK); the
	-- shift forms have no source syntax in this front-end at all.
	local ltk = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },
		{ Proto.Op.LTK, 1, 1, 2 },
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 1, 5 }, { numRegs = 2 })

	local lek = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },
		{ Proto.Op.LEK, 1, 1, 2 },
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 5, 5 }, { numRegs = 2 })

	local modk = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },
		{ Proto.Op.MODK, 1, 1, 2 },
		{ Proto.Op.RET, 1, 2, 0 },
	}, { 7, 5 }, { numRegs = 2 })

	local shr = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },
		{ Proto.Op.LOADK, 2, 2, 0 },
		{ Proto.Op.SHR, 3, 1, 2 },
		{ Proto.Op.RET, 3, 2, 0 },
	}, { 8, 2 }, { numRegs = 4 })

	local sar = chunk({
		{ Proto.Op.LOADK, 1, 1, 0 },
		{ Proto.Op.LOADK, 2, 2, 0 },
		{ Proto.Op.SAR, 3, 1, 2 },
		{ Proto.Op.RET, 3, 2, 0 },
	}, { -8, 1 }, { numRegs = 4 })

	local id = chunk({
		{ Proto.Op.RET, 1, 2, 0 },
	}, {}, { numParams = 1, numRegs = 2 })
	local call1 = chunk({
		{ Proto.Op.CLOSURE, 1, 1, 0 },
		{ Proto.Op.LOADK, 3, 2, 0 },
		{ Proto.Op.CALL1, 1, 3, 2 },     -- R2 = R3; R1 = R1(R2)
		{ Proto.Op.RET, 1, 2, 0 },
	}, { id, 5 }, { numRegs = 4 })

	-- numRegs == 0 means "unknown": the frame clears every slot, so a register
	-- beyond the compiler's 250-register cap is still in bounds here.
	local noRegsHint = chunk({
		{ Proto.Op.LOADK, 200, 1, 0 },
		{ Proto.Op.RET, 200, 2, 0 },
	}, { 11 }, { numRegs = 0 })

	local cases = {
		{ name = "synth-floop", image = floop:bytecode(), want = "4" },
		{ name = "synth-newtab2", image = newtab2:bytecode(), want = "3" },
		{ name = "synth-callg", image = callg:bytecode(), want = "number" },
		{ name = "synth-callu", image = callu:bytecode(), want = "number" },
		{ name = "synth-callu1sub", image = callu1sub:bytecode(), want = "10" },
		{ name = "synth-tabadd", image = tabadd:bytecode(), want = "5" },
		{ name = "synth-call0", image = call0:bytecode(), want = "7" },
		{ name = "synth-call1", image = call1:bytecode(), want = "5" },
		{ name = "synth-numregs0", image = noRegsHint:bytecode(), want = "11" },
		{ name = "synth-ffloop", image = ffloop:bytecode(), want = "4" },
		{ name = "synth-callg1", image = callg1:bytecode(), want = "number" },
		{ name = "synth-jt", image = jt:bytecode(), want = "true" },
		{ name = "synth-eqkjf", image = eqkjf:bytecode(), want = "true" },
		{ name = "synth-ltk", image = ltk:bytecode(), want = "true" },
		{ name = "synth-lek", image = lek:bytecode(), want = "true" },
		{ name = "synth-modk", image = modk:bytecode(), want = "2" },
		{ name = "synth-shr", image = shr:bytecode(), want = "2" },
		{ name = "synth-sar", image = sar:bytecode(), want = "-4" },
	}
	expectRuns(cases)
end)

-- ============================================================================
-- Malformed images are rejected at load time
-- ============================================================================

-- Each mutation is chosen so exactly one verifier rule is the first to fail;
-- the expected message is the one that rule emits.  The images come from the
-- compiler, so the surrounding bytes -- header, constants, debug runs -- are
-- exactly what valid output looks like.
test.it("malformed images are rejected with a loader error", function()
	local cases = {}
	local function add(name, image, want)
		cases[#cases + 1] = { name = name, image = image, want = want }
	end

	-- Opcode byte.
	local p = chunkOf("return 1")
	p.ops[1][1] = 200
	add("bad-opcode", p:bytecode({ debug = false }), "bad opcode")

	-- numOps == 0: run() would fetch past the code array on the first op.
	p = chunkOf("return 1")
	p.opCount, p.ops, p.lines, p.cols = 0, {}, {}, {}
	add("empty-code", p:bytecode({ debug = false }), "empty code")

	-- A reachable path that falls off the end.
	p = chunkOf("return 1")
	p.ops[lastRet(p)] = { Proto.Op.MOVE, 0, 0, 0 }
	add("no-return", p:bytecode({ debug = false }), "code falls off the end")

	-- Bytes after the root proto.
	p = chunkOf("return 1")
	add("trailing-ljb3", p:bytecode({ debug = false }) .. "\1", "trailing bytes")
	add("trailing-ljb2", p:bytecode() .. "\1", "trailing bytes")

	-- Truncation inside the code array (debug runs are stripped first).
	local img = chunkOf("return 1"):bytecode({ debug = false })
	add("truncated", img:sub(1, -2), "truncated bytecode")

	-- Parameter count that does not fit the declared register window.
	p = chunkOf("return 1")
	p.numParams, p.numRegs = 200, 1
	add("params", p:bytecode({ debug = false }), "register/parameter count inconsistent")

	-- Upvalue index past the proto's upvalue list (P0-2), including 0.
	local upSrc = "local x=1 local function g() return x end return g()"
	p = chunkOf(upSrc)
	local q, i = findOp(p, Proto.Op.GETUPV)
	q.ops[i][3] = 255
	add("upvalue-index", p:bytecode({ debug = false }), "bad upvalue index")
	p = chunkOf(upSrc)
	q, i = findOp(p, Proto.Op.GETUPV)
	q.ops[i][3] = 0
	add("upvalue-zero", p:bytecode({ debug = false }), "bad upvalue index")

	-- CLOSURE descriptor: an outer-upvalue index past the parent's list, and a
	-- register index past the parent frame (P1-19).
	p = chunkOf(upSrc)
	walk(p, function(proto)
		if proto ~= p and proto.upvalues and #proto.upvalues > 0 then
			proto.upvalues[1] = 0x8000
		end
	end)
	add("descriptor-upvalue", p:bytecode({ debug = false }), "bad upvalue descriptor")
	p = chunkOf(upSrc)
	walk(p, function(proto)
		if proto ~= p and proto.upvalues and #proto.upvalues > 0 then
			proto.upvalues[1] = 0x7FFF
		end
	end)
	add("descriptor-register", p:bytecode({ debug = false }), "bad upvalue descriptor")

	-- Register spans and the a+1 forms (P0-3).
	p = chunkOf("local o={m=function() return 1 end} return o:m(2)")
	q, i = findOp(p, Proto.Op.SELF)
	q.ops[i][2] = 250
	add("self-span", p:bytecode({ debug = false }), "register span out of range")

	p = chunkOf("return 1")
	p.ops[lastRet(p)][2] = 250
	p.ops[lastRet(p)][3] = 200
	add("ret-span", p:bytecode({ debug = false }), "register span out of range")

	p = chunkOf("local t={1,2,3} return #t")
	q, i = findOp(p, Proto.Op.SETLISTK)
	q.ops[i][3] = 250
	add("setlistk-span", p:bytecode({ debug = false }), "register span out of range")

	p = chunkOf("local s=0 for k,v in pairs({a=1}) do s=s+v end return s")
	q, i = findOp(p, Proto.Op.TFORCALL)
	q.ops[i][3] = 250
	add("tforcall-span", p:bytecode({ debug = false }), "register span out of range")
	p = chunkOf("local s=0 for k,v in pairs({a=1}) do s=s+v end return s")
	q, i = findOp(p, Proto.Op.TFORCALL)
	q.ops[i][4] = 0
	add("tforcall-zero", p:bytecode({ debug = false }), "register span out of range")

	-- Branch targets: 16-bit, signed byte, and 4-bit forward nibble (P1-18).
	p = chunkOf("local i=0 while i<3 do i=i+1 end return i")
	q, i = findOp(p, Proto.Op.JMP)
	q.ops[i][3] = 0x7FFF
	add("branch-wide", p:bytecode({ debug = false }), "branch target out of range")

	p = chunkOf("local s=0 for i=1,3 do s=s+i end return s")
	q, i = findOp(p, Proto.Op.ADDLOOP)
	q.ops[i][4] = 100
	add("branch-byte", p:bytecode({ debug = false }), "branch target out of range")

	p = chunkOf("local function g(x) if x < 5 then return 1 end return 2 end return g(1)")
	q, i = findOp(p, Proto.Op.LTKJF)
	q.ops[i][4] = 100
	add("branch-ltkjf", p:bytecode({ debug = false }), "branch target out of range")

	p = chunkOf([[local function g(x) if type(x) == "number" then return 1 end return 2 end return g(1)]])
	q, i = findOp(p, Proto.Op.TYPEEQ)
	q.ops[i][4] = (q.ops[i][4] % 16) + 15 * 16
	add("branch-nibble", p:bytecode({ debug = false }), "branch target out of range")

	-- Constants: 16-bit LOADK, a packed nibble pair (P1-17), and a fused
	-- field load's single-byte index.
	p = chunkOf("return 1")
	q, i = findOp(p, Proto.Op.LOADK)
	q.ops[i][3], q.ops[i][4] = 0xFF, 0xFF
	add("const-wide", p:bytecode({ debug = false }), "constant index out of range")

	p = chunkOf("local function g(v) return v % 3 + 4 end return g(10)")
	q, i = findOp(p, Proto.Op.MODKADDK)
	q.ops[i][4] = 0xFF
	add("const-packed", p:bytecode({ debug = false }), "constant index out of range")

	p = chunkOf("local x={y=1} local function g() return x.y end return g()")
	q, i = findOp(p, Proto.Op.GETUPVFIELD)
	q.ops[i][4] = 255
	add("const-upvfield", p:bytecode({ debug = false }), "constant index out of range")

	-- CLOSURE constant that is not a proto, and NEWREC's field-name run.
	p = chunkOf(upSrc)
	q, i = findOp(p, Proto.Op.CLOSURE)
	q.ops[i][3], q.ops[i][4] = 0, 0
	add("closure-const", p:bytecode({ debug = false }), "closure constant out of range")

	p = chunkOf("local function f(t) return t.a end return f{a=1,b=2}")
	q, i = findOp(p, Proto.Op.NEWREC)
	q.ops[i][4] = 200
	add("newrec-list", p:bytecode({ debug = false }), "record field list out of range")

	-- A root proto has no parent to supply upvalue cells.
	p = chunkOf("return 1")
	p.upvalues = { 1 }
	add("root-upvalues", p:bytecode({ debug = false }), "bad upvalue index")

	-- The nesting cap.
	add("deep-nesting", deepImage(300), "proto nesting too deep")

	expectRejected(cases)
end)

test.it("the loader stays usable after hundreds of malformed images", function()
	-- P0-14: every failed load used to leave its bytecode string rooted, so
	-- after 256 failures gcPushRoot itself threw and load was dead for the rest
	-- of the process.  This mirrors that sequence, then loads and runs a valid
	-- image, and finally a too-deep image followed by another valid load.
	local bad = "ljb2" .. string.char(0, 0, 0)
	local badPath = writeImage("rootleak-bad", bad)
	local goodPath = writeImage("rootleak-good", chunkOf("return 'alive'"):bytecode())
	local deepPath = writeImage("rootleak-deep", deepImage(300))

	local script = string.format([[
local function read(path)
	local f = assert(io.open(path, "rb"))
	local bytes = f:read("*a")
	f:close()
	return bytes
end
local bad = read(%q)
for i = 1, 300 do
	local ok, fn, err = pcall(load, bad)
	assert(ok, "load threw on iteration " .. i)
	assert(fn == nil and type(err) == "string", "malformed image accepted on iteration " .. i)
end
local fn, err = load(read(%q))
assert(fn, "valid load failed after malformed ones: " .. tostring(err))
print(fn())
local deepFn, deepErr = load(read(%q))
assert(deepFn == nil, "deep image was accepted")
assert(tostring(deepErr):find("proto nesting too deep", 1, true), tostring(deepErr))
local fn2, err2 = load(read(%q))
assert(fn2, "valid load failed after a deep image: " .. tostring(err2))
print(fn2())
]], badPath, goodPath, deepPath, goodPath)

	local code, stdout, stderr = runProto(chunkOf(script))
	test.equal(code, 0, stderr)
	test.equal(stdout, "alive\nalive")
end)

-- ============================================================================
-- The load() contract around images (P1-21)
-- ============================================================================

test.it("source that starts with the image magic is still compiled as source", function()
	-- `ljb3 = 1` is a valid chunk whose first bytes look like an image.  The
	-- image reader rejects it, the loader falls back to the compiler, and the
	-- chunk runs.
	local script = [[
local f, err = load("ljb3 = 41")
assert(f, err)
f()
local g, gerr = load("ljb2x = 7")
assert(g, gerr)
g()
print(ljb3, ljb2x)
print(load("ljb3") == nil, type(select(2, load("ljb3"))) == "string")
]]
	local code, stdout, stderr = runProto(chunkOf(script))
	test.equal(code, 0, stderr)
	test.equal(stdout, "41\t7\ntrue\ttrue")
end)

test.it("loadbc still returns the image, and a malformed image is nil, err", function()
	local goodPath = writeImage("loadbc-good", chunkOf("return 1"):bytecode())
	local script = string.format([[
local function read(path)
	local f = assert(io.open(path, "rb"))
	local bytes = f:read("*a")
	f:close()
	return bytes
end
local image = read(%q)
local bc = loadbc(image)
print(bc == image, bc:sub(1, 4))
local compiled = loadbc("return 1")
print(compiled:sub(1, 4))
local fn, err = load("ljb2" .. string.char(0))
print(fn == nil, type(err))
]], goodPath)
	local code, stdout, stderr = runProto(chunkOf(script))
	test.equal(code, 0, stderr)
	test.equal(stdout, "true\tljb2\nljb2\ntrue\tstring")
end)

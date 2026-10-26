-- The build target descriptor (src/platform.lua): host defaults, explicit
-- LJ_TARGET_* overrides, and the JIT manifest that selects only the target's
-- assembler and backend.
--
-- Defaults are exercised with stand-ins for LuaJIT's jit table, so the tests
-- do not depend on the machine that runs them.  Mismatch errors are checked
-- with pcall because they are build errors, not returned values.

local test     = require("lde-test")
local platform = require("lj.platform")

local LINUX_X64 = { os = "Linux", arch = "x64" }

--- Resolves a target without consulting the real environment or host.
---@param env? table
---@param host? table
---@return table
local function resolve(env, host)
	return platform.resolve(env or {}, host or LINUX_X64)
end

test.it("host defaults describe a Linux x86-64 SysV build", function()
	local p = platform.host(LINUX_X64)
	test.equal(p.os, "linux")
	test.equal(p.arch, "x86_64")
	test.equal(p.abi, "sysv64")
	test.equal(p.object, "elf")
	test.equal(p.has_jit, true)
	test.equal(p.has_ffi, true)
	test.equal(p.has_dlopen, true)
	test.equal(p.backend, "x86_64")
	test.equal(p.pointer_bits, 64)
	test.equal(p.executable_memory, "mmap")
end)

test.it("host defaults map OSX and arm64", function()
	local p = platform.host({ os = "OSX", arch = "arm64" })
	test.equal(p.os, "macos")
	test.equal(p.arch, "aarch64")
	test.equal(p.abi, "aapcs64")
	test.equal(p.object, "macho")
	test.equal(p.has_jit, true)
	test.equal(p.backend, "aarch64")
	test.equal(p.executable_memory, "mmap")
end)

test.it("host defaults map Windows and use Win64 executables", function()
	local p = platform.host({ os = "Windows", arch = "x64" })
	test.equal(p.os, "windows")
	test.equal(p.abi, "win64")
	test.equal(p.object, "pe")
	test.equal(p.has_dlopen, false)
	test.equal(p.executable_memory, "virtualalloc")
end)

test.it("only x86-64 linux and macos claim an implemented JIT", function()
	-- has_jit is the target-matrix intent; jit_implemented is what this tree
	-- can actually emit (PLAN.md §14).  A stage-0 interpreter target must not
	-- claim a backend even though its row says the matrix will have one.
	local implemented = {
		{ "linux", "x86_64", true },
		{ "macos", "x86_64", true },
		{ "linux", "aarch64", false },
		{ "macos", "aarch64", false },
		{ "linux", "riscv64", false },
		{ "windows", "x86_64", false },
		{ "windows", "aarch64", false },
		{ "android", "aarch64", false },
		{ "wasi", "wasm32", false },
	}
	for _, row in ipairs(implemented) do
		local p = resolve({ os = row[1], arch = row[2] })
		test.equal(p.jit_implemented, row[3], row[1] .. "/" .. row[2])
	end
end)

test.it("an unidentified host is an explicit build error", function()
	local ok, err = pcall(platform.host, { os = "BSD", arch = "x64" })
	test.falsy(ok)
	test.includes(err, "cannot detect the build host")
	test.includes(err, "set LJ_TARGET_OS and LJ_TARGET_ARCH")

	-- aarch64 here means little-endian AArch64; do not silently decode a
	-- big-endian host as that target.
	ok = pcall(platform.host, { os = "Linux", arch = "arm64be" })
	test.falsy(ok)
end)

test.it("LJ_TARGET_* selects a cross target", function()
	local p = platform.resolve({ os = "linux", arch = "aarch64" })
	test.equal(p.os, "linux")
	test.equal(p.arch, "aarch64")
	test.equal(p.abi, "aapcs64")
	test.equal(p.backend, "aarch64")
end)

test.it("partial overrides fall back to the detected host", function()
	local arch = platform.resolve({ arch = "aarch64" }, LINUX_X64)
	test.equal(arch.os, "linux")
	test.equal(arch.arch, "aarch64")

	local osName = platform.resolve({ os = "macos" }, LINUX_X64)
	test.equal(osName.os, "macos")
	test.equal(osName.arch, "x86_64")
	test.equal(osName.abi, "sysv64")
end)

test.it("empty environment values mean unset", function()
	local p = resolve({ os = "", arch = "", abi = "" })
	test.equal(p.os, "linux")
	test.equal(p.arch, "x86_64")
	test.equal(p.abi, "sysv64")
end)

test.it("an explicit ABI is accepted when it matches the target", function()
	local p = platform.resolve({ os = "windows", arch = "x86_64", abi = "win64" })
	test.equal(p.abi, "win64")
	local q = platform.resolve({ os = "linux", arch = "riscv64", abi = "riscv64-lp64d" })
	test.equal(q.abi, "riscv64-lp64d")
	test.equal(q.pointer_bits, 64)
end)

test.it("an ABI that does not match the target is rejected", function()
	local ok, err = pcall(platform.resolve,
		{ os = "windows", arch = "x86_64", abi = "sysv64" })
	test.falsy(ok)
	test.includes(err, "target windows-x86_64 uses ABI \"win64\"")
end)

test.it("unknown OS, arch, and ABI values are rejected", function()
	local ok, err = pcall(resolve, { os = "plan9", arch = "x86_64" })
	test.falsy(ok)
	test.includes(err, "invalid LJ_TARGET_OS")

	ok, err = pcall(resolve, { os = "linux", arch = "amd64" })
	test.falsy(ok)
	test.includes(err, "invalid LJ_TARGET_ARCH")

	ok, err = pcall(resolve, { os = "linux", arch = "x86_64", abi = "ilp32" })
	test.falsy(ok)
	test.includes(err, "invalid LJ_TARGET_ABI")
end)

test.it("an unsupported OS/arch combination is rejected", function()
	local ok, err = pcall(resolve, { os = "windows", arch = "riscv64" })
	test.falsy(ok)
	test.includes(err, "unsupported target windows-riscv64")
	test.includes(err, "linux/x86_64")
end)

test.it("wasm targets are interpreter-only and have no JIT manifest", function()
	for _, osName in ipairs({ "wasi", "web" }) do
		local p = resolve({ os = osName, arch = "wasm32" })
		test.equal(p.abi, "wasm32")
		test.equal(p.object, "wasm")
		test.equal(p.has_jit, false)
		test.equal(p.has_ffi, true)
		test.equal(p.has_dlopen, false)
		test.equal(p.backend, nil)
		test.equal(p.pointer_bits, 32)
		test.equal(p.executable_memory, "none")
		test.equal(platform.jitModules(p), nil)
	end
end)

test.it("a JIT target without an implemented target fails explicitly", function()
	for _, pair in ipairs({
		{ "linux", "aarch64" },
		{ "linux", "riscv64" },
		{ "macos", "aarch64" },
		{ "windows", "x86_64" },
		{ "windows", "aarch64" },
		{ "android", "aarch64" },
	}) do
		local p = resolve({ os = pair[1], arch = pair[2] })
		local ok, err = pcall(platform.jitModules, p)
		test.falsy(ok)
		test.includes(err, "JIT target " .. pair[1] .. "/" .. pair[2] .. " is not implemented")
	end
end)

test.it("the default JIT manifest is the existing x86-64 module order", function()
	local p = resolve()
	test.deepEqual(platform.jitModules(p), {
		{ "lj.asm.buffer",  "src/asm/buffer.lua" },
		{ "lj.asm.encode",  "src/asm/encode.lua" },
		{ "lj.asm.mem",     "src/asm/mem.lua" },
		{ "lj.asm.sse",     "src/asm/sse.lua" },
		{ "lj.asm.control", "src/asm/control.lua" },
		{ "lj.asm",         "src/asm/init.lua" },
		{ "lj.jit.opcode",   "src/jit/opcode.lua" },
		{ "lj.jit.bytecode", "src/jit/bytecode.lua" },
		{ "lj.jit.reflect",  "src/jit/reflect.lua" },
		{ "lj.jit.analysis.support",   "src/jit/analysis/support.lua" },
		{ "lj.jit.analysis.cmpbranch", "src/jit/analysis/cmpbranch.lua" },
		{ "lj.jit.analysis.calls",     "src/jit/analysis/calls.lua" },
		{ "lj.jit.analysis.luainline", "src/jit/analysis/luainline.lua" },
		{ "lj.jit.analysis.facts",     "src/jit/analysis/facts.lua" },
		{ "lj.jit.analysis.sink",      "src/jit/analysis/sink.lua" },
		{ "lj.jit.analysis.frame",     "src/jit/analysis/frame.lua" },
		{ "lj.jit.analysis.region",    "src/jit/analysis/region.lua" },
		{ "lj.jit.analysis",           "src/jit/analysis/init.lua" },
		{ "lj.jit.emit.guards",        "src/jit/emit/guards.lua" },
		{ "lj.jit.emit.upvalues",      "src/jit/emit/upvalues.lua" },
		{ "lj.jit.emit.tables",        "src/jit/emit/tables.lua" },
		{ "lj.jit.emit.calls",         "src/jit/emit/calls.lua" },
		{ "lj.jit.emit.luainline",     "src/jit/emit/luainline.lua" },
		{ "lj.jit.emit.loops",         "src/jit/emit/loops.lua" },
		{ "lj.jit.emit.sink",          "src/jit/emit/sink.lua" },
		{ "lj.jit.emit.ops_core",      "src/jit/emit/ops_core.lua" },
		{ "lj.jit.emit.ops_control",   "src/jit/emit/ops_control.lua" },
		{ "lj.jit.emit.ops_misc",      "src/jit/emit/ops_misc.lua" },
		{ "lj.jit.emit.ops",           "src/jit/emit/ops.lua" },
		{ "lj.jit.emit",               "src/jit/emit/init.lua" },
		{ "lj.jit.codegen",  "src/jit/codegen.lua" },
		{ "lj.jit.expand",   "src/jit/expand.lua" },
		{ "lj.jit.exec",     "src/jit/exec.lua" },
		{ "lj.jit",          "src/jit/init.lua" },
	})
end)

test.it("the manifest contains only the selected target's assembler", function()
	local p = resolve()
	local modules = platform.jitModules(p)
	local asmCount = 0
	for _, mod in ipairs(modules) do
		if mod[1] == "lj.asm" or mod[1]:sub(1, 7) == "lj.asm." then
			asmCount = asmCount + 1
		end
	end
	test.equal(asmCount, 6)
	test.equal(modules[1][1], "lj.asm.buffer")
	test.equal(modules[6][1], "lj.asm")
	test.equal(modules[7][1], "lj.jit.opcode")
end)

---@module "lj.platform"

-- The build/runtime target descriptor.
--
-- A build has a host (the Lua or LuaJIT running src/init.lua) and a target
-- (the machine the generated binary will run on).  They are the same unless
-- LJ_TARGET_OS / LJ_TARGET_ARCH / LJ_TARGET_ABI say otherwise.  The target
-- descriptor is the single source for target-dependent module selection: a
-- bundle never contains code for another target.
--
-- The host supplies defaults through LuaJIT's jit.os and jit.arch.  When
-- those are unavailable (for example on the lj VM itself, whose `jit` table
-- carries no host fields), a cross build must set the target explicitly.
-- This module is build-time only and is not embedded in any bundle.
--
-- Fields:
--   os                linux | macos | windows | android | wasi | web
--   arch              x86_64 | aarch64 | riscv64 | wasm32
--   abi               sysv64 | win64 | aapcs64 | winarm64 |
--                     riscv64-lp64d | wasm32
--   object            elf | macho | pe | wasm
--   has_jit           the target has a JIT in the target matrix
--   jit_implemented   this tree has a backend and emitter for the target;
--                     has_jit is the matrix intent, this is the implementation
--   has_ffi           the target has a foreign-function interface
--   has_dlopen        dynamic loading is dlopen (else LoadLibrary or none)
--   backend           x86_64 | aarch64 | riscv64 | nil for a no-JIT target
--   pointer_bits      64 or 32
--   executable_memory mmap | virtualalloc | none

local M = {}

-- LuaJIT's spellings of the host OS and architecture.  Only hosts that can
-- actually build a supported target are listed; anything else is an explicit
-- error rather than a guess.
local HOST_OS = {
	Linux   = "linux",
	OSX     = "macos",
	Windows = "windows",
}

local HOST_ARCH = {
	x64      = "x86_64",
	arm64    = "aarch64",
	riscv64  = "riscv64",
}

-- The target matrix (PLAN.md section 4).  `abi` is the default ABI for the
-- pair; an explicitly requested ABI must match it exactly.
local TARGETS = {
	["linux/x86_64"] = {
		abi = "sysv64", object = "elf", has_jit = true, has_ffi = true,
		has_dlopen = true, executable_memory = "mmap", pointer_bits = 64,
		backend = "x86_64",
	},
	["linux/aarch64"] = {
		abi = "aapcs64", object = "elf", has_jit = true, has_ffi = true,
		has_dlopen = true, executable_memory = "mmap", pointer_bits = 64,
		backend = "aarch64",
	},
	["linux/riscv64"] = {
		abi = "riscv64-lp64d", object = "elf", has_jit = true, has_ffi = true,
		has_dlopen = true, executable_memory = "mmap", pointer_bits = 64,
		backend = "riscv64",
	},
	["macos/x86_64"] = {
		abi = "sysv64", object = "macho", has_jit = true, has_ffi = true,
		has_dlopen = true, executable_memory = "mmap", pointer_bits = 64,
		backend = "x86_64",
	},
	["macos/aarch64"] = {
		abi = "aapcs64", object = "macho", has_jit = true, has_ffi = true,
		has_dlopen = true, executable_memory = "mmap", pointer_bits = 64,
		backend = "aarch64",
	},
	["windows/x86_64"] = {
		abi = "win64", object = "pe", has_jit = true, has_ffi = true,
		has_dlopen = false, executable_memory = "virtualalloc", pointer_bits = 64,
		backend = "x86_64",
	},
	["windows/aarch64"] = {
		abi = "winarm64", object = "pe", has_jit = true, has_ffi = true,
		has_dlopen = false, executable_memory = "virtualalloc", pointer_bits = 64,
		backend = "aarch64",
	},
	["android/aarch64"] = {
		abi = "aapcs64", object = "elf", has_jit = true, has_ffi = true,
		has_dlopen = true, executable_memory = "mmap", pointer_bits = 64,
		backend = "aarch64",
	},
	["wasi/wasm32"] = {
		abi = "wasm32", object = "wasm", has_jit = false, has_ffi = true,
		has_dlopen = false, executable_memory = "none", pointer_bits = 32,
		backend = nil,
	},
	["web/wasm32"] = {
		abi = "wasm32", object = "wasm", has_jit = false, has_ffi = true,
		has_dlopen = false, executable_memory = "none", pointer_bits = 32,
		backend = nil,
	},
}

-- A stable order for error messages and tests.
local SUPPORTED_TARGETS = {
	"linux/x86_64", "linux/aarch64", "linux/riscv64",
	"macos/x86_64", "macos/aarch64",
	"windows/x86_64", "windows/aarch64",
	"android/aarch64",
	"wasi/wasm32", "web/wasm32",
}

local OS_VALUES  = { "linux", "macos", "windows", "android", "wasi", "web" }
local ARCH_VALUES = { "x86_64", "aarch64", "riscv64", "wasm32" }
local ABI_VALUES = {
	"sysv64", "win64", "aapcs64", "winarm64", "riscv64-lp64d", "wasm32",
}

-- JIT targets with a usable backend in this tree.  The descriptor says what a
-- target would eventually use; this table is deliberately target-specific:
-- Win64 and AArch64 need ABI/frame work that has not landed, so they must not
-- silently embed the x86 SysV emitter just because the ISA matches.
--
-- Stage 0 (PLAN.md §14): only x86-64 Linux/macOS have a JIT.  AArch64, RISC-V,
-- Windows x86-64, and wasm are interpreter-only in this tree, so
-- `jit_implemented` is false for them even where `has_jit` records the matrix
-- intent, and `jitModules` refuses to emit a bundle rather than shipping the
-- x86 backend to another target.
local IMPLEMENTED_TARGETS = {
	["linux/x86_64"] = true,
	["macos/x86_64"] = true,
}

--- The environment inputs a build can set, with unset and empty both nil.
---@return table { os = string?, arch = string?, abi = string? }
function M.env()
	local function read(name)
		local value = os.getenv(name)
		if value == nil or value == "" then return nil end
		return value:lower()
	end
	return {
		os = read("LJ_TARGET_OS"),
		arch = read("LJ_TARGET_ARCH"),
		abi = read("LJ_TARGET_ABI"),
	}
end

--- Validates one descriptor spelling, naming the environment variable and
--- the accepted values on failure.
---@param name string
---@param value string
---@param allowed string[]
---@return string
local function oneOf(name, value, allowed)
	for _, candidate in ipairs(allowed) do
		if value == candidate then return value end
	end
	error(string.format("lj: invalid %s %q (expected %s)", name, tostring(value),
		table.concat(allowed, ", ")), 0)
end

--- Builds the immutable descriptor for one target pair, checking the ABI
--- against the matrix.
---@param osName string
---@param archName string
---@param abi? string
---@return table
local function describe(osName, archName, abi)
	local key = osName .. "/" .. archName
	local target = TARGETS[key]
	if not target then
		error(string.format("lj: unsupported target %s-%s (supported: %s)",
			osName, archName, table.concat(SUPPORTED_TARGETS, ", ")), 0)
	end
	if abi and abi ~= target.abi then
		error(string.format(
			"lj: target %s-%s uses ABI %q, not %q",
			osName, archName, target.abi, abi), 0)
	end
	return {
		os = osName,
		arch = archName,
		abi = target.abi,
		object = target.object,
		has_jit = target.has_jit,
		jit_implemented = IMPLEMENTED_TARGETS[key] == true,
		has_ffi = target.has_ffi,
		has_dlopen = target.has_dlopen,
		backend = target.backend,
		pointer_bits = target.pointer_bits,
		executable_memory = target.executable_memory,
	}
end

--- Describes the host LuaJIT, or raises when it cannot be identified.
--- `host` is normally LuaJIT's global `jit` table; tests pass a stand-in.
---@param host? table  table with LuaJIT-shaped `os` and `arch` fields
---@return table descriptor
function M.host(host)
	host = host or rawget(_G, "jit")
	local hostOs = type(host) == "table" and HOST_OS[host.os] or nil
	local hostArch = type(host) == "table" and HOST_ARCH[host.arch] or nil
	if not hostOs or not hostArch then
		local seen
		if type(host) == "table" then
			seen = string.format("jit.os=%s, jit.arch=%s",
				tostring(host.os), tostring(host.arch))
		else
			seen = "no jit table"
		end
		error("lj: cannot detect the build host (" .. seen ..
			"); set LJ_TARGET_OS and LJ_TARGET_ARCH", 0)
	end
	return describe(hostOs, hostArch)
end

--- Resolves the target descriptor.  Unset or empty environment values fall
--- back to the detected host; an explicit target need not match the host.
---@param env? table  { os, arch, abi }; defaults to M.env()
---@param host? table  stand-in for LuaJIT's jit table; defaults to the host
---@return table descriptor
function M.resolve(env, host)
	env = env or M.env()
	local function field(value)
		if value == nil or value == "" then return nil end
		return tostring(value):lower()
	end
	local osName = field(env.os)
	local archName = field(env.arch)
	local abi = field(env.abi)
	if not osName or not archName then
		local detected = M.host(host)
		osName = osName or detected.os
		archName = archName or detected.arch
	end
	osName = oneOf("LJ_TARGET_OS", osName, OS_VALUES)
	archName = oneOf("LJ_TARGET_ARCH", archName, ARCH_VALUES)
	if abi then abi = oneOf("LJ_TARGET_ABI", abi, ABI_VALUES) end
	return describe(osName, archName, abi)
end

-- The current x86-64 assembler, in dependency order.  It is selected only
-- for a target whose backend is x86_64.
local ASM_MODULES = {
	x86_64 = {
		{ "lj.asm.buffer",  "src/asm/buffer.lua" },
		{ "lj.asm.encode",  "src/asm/encode.lua" },
		{ "lj.asm.mem",     "src/asm/mem.lua" },
		{ "lj.asm.sse",     "src/asm/sse.lua" },
		{ "lj.asm.control", "src/asm/control.lua" },
		{ "lj.asm",         "src/asm/init.lua" },
	},
}

-- Modules the JIT bundle needs on every JIT target, in dependency order.
-- They follow the target's assembler modules, preserving the existing bundle
-- order for the default x86-64 build.
local COMMON_JIT_MODULES = {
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
}

--- The JIT bundle manifest for `target`, in dependency order.
---
--- Returns nil when the target has no JIT.  A target that has a JIT but no
--- backend in this tree is a build error: producing an interpreter-only
--- bundle under a target that promises a JIT would be a silent downgrade.
---@param target? table descriptor; defaults to M.resolve()
---@return table[]? modules  { { module, path }, ... }
function M.jitModules(target)
	target = target or M.resolve()
	if not target.has_jit then return nil end
	local key = target.os .. "/" .. target.arch
	if not IMPLEMENTED_TARGETS[key] then
		error(string.format("lj: JIT target %s is not implemented", key), 0)
	end
	local asm = ASM_MODULES[target.backend]
	if not asm then
		error(string.format("lj: JIT backend %q is not implemented (target %s)",
			tostring(target.backend), key), 0)
	end
	local modules = {}
	for i = 1, #asm do modules[#modules + 1] = asm[i] end
	for i = 1, #COMMON_JIT_MODULES do
		modules[#modules + 1] = COMMON_JIT_MODULES[i]
	end
	return modules
end

return M

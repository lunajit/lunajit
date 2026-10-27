---@module "lj.init"

local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local optimize = require("lj.compiler.optimize")
local platform = require("lj.platform")
local process = require("process")

--- Path to the C interpreter.
local VM = os.getenv("LJ_VM") or "vm/target/lj"

local function usage()
	io.stderr:write([[
usage: lde run -- <command> <file>

commands:
  run <file>       Compile <file> and execute it on the lj VM
  compile <file>   Compile <file> to bytecode (.ljbc)
  dis <file>       Disassemble <file>
  embed <out>      Compile the Lua stdlib into <out>.ljbc and <out>.s
  embed-compiler <out>  Compile the compiler itself into <out>.ljbc and <out>.s
  embed-jit <out>       Compile the JIT compiler into <out>.ljbc and <out>.s
  bundle-compiler <out.lua>  Write the compiler bundle source (traceback lines refer to it)
  bundle-jit <out.lua>       Write the JIT bundle source (traceback lines refer to it)

environment:
  LJ_TARGET_OS=<linux|macos|windows|android|wasi|web>
  LJ_TARGET_ARCH=<x86_64|aarch64|riscv64|wasm32>
  LJ_TARGET_ABI=<sysv64|win64|aapcs64|winarm64|riscv64-lp64d|wasm32>
      Select the build target; defaults come from the LuaJIT host.  A target
      embeds only its own JIT modules, and a no-JIT target embeds no JIT bundle.

]])
	os.exit(1)
end

---@param path string
---@return string
local function readFile(path)
	local f, err = io.open(path, "r")
	if not f then
		io.stderr:write("lj: " .. tostring(err) .. "\n")
		os.exit(1)
	end
	local src = f:read("*a")
	f:close()
	return src
end

---@param path string
---@param content string
local function writeFile(path, content)
	local f, err = io.open(path, "w")
	if not f then
		io.stderr:write("lj: " .. tostring(err) .. "\n")
		os.exit(1)
	end
	f:write(content)
	f:close()
end

---@param src string
---@param path string
---@return lj.Proto
local function compileSource(src, path)
	local ok, proto = pcall(function() return compile(parse(lex(src), src)) end)
	if not ok then
		io.stderr:write("lj: " .. path .. ": " .. tostring(proto) .. "\n")
		os.exit(1)
	end
	if not proto then
		io.stderr:write("lj: " .. path .. ": empty chunk\n")
		os.exit(1)
	end
	return proto
end

---@param path string
---@return lj.Proto
local function protoOf(path)
	return compileSource(readFile(path), path)
end

--- The VM compiles source itself through the embedded compiler, so running a
--- file is just handing the path over.
---@param path string
local function runFile(path)
	local code, stdout, stderr = process.exec(VM, { path })
	io.write(stdout or "")
	io.stderr:write(stderr or "")
	os.exit(code or 1)
end

---@param path string
local function compileFile(path)
	local out = path:gsub("%.lua$", "") .. ".ljbc"
	local f, err = io.open(out, "wb")
	if not f then
		io.stderr:write("lj: " .. out .. ": " .. tostring(err) .. "\n")
		os.exit(1)
	end
	f:write(protoOf(path):bytecode())
	f:close()
	print("wrote " .. out)
end

--- Writes `image` to `<out>.ljbc` as raw bytes, its embeddable form to
--- `<out>.deflate`, and `<out>.s` as an assembly file that embeds the latter
--- with .incbin, so the C compiler never parses it. The VM sees the bytes as
--- `extern const unsigned char NAME[]`, with the length `NAME_END - NAME`,
--- and decodes compressed images when their bundle is loaded.
---
--- The embeddable form starts with a mode byte.  1 means the image itself;
--- otherwise the rest is a bare DEFLATE stream with the uncompressed length
--- prefixed as a little-endian u32 so the decoder allocates once.  The
--- encoder is `gzip -9 -n`, run here at build time: its 10-byte header and
--- 8-byte trailer are stripped.  Writing the encoder in Lua was the
--- alternative and is several hundred lines of match searching and Huffman
--- coding to reach what gzip already does.
---@param name string  C symbol prefix (STDLIB, COMPILER, JIT)
---@param image string
---@param out string  output stem, e.g. "vm/target/stdlib"
---@param target? table  platform descriptor; defaults to the build target
local function writeImage(name, image, out, target)
	target = target or platform.resolve()
	-- LJ_EMBED_RAW selects the bundles to embed uncompressed.  It accepts a
	-- comma/space-separated list of "stdlib", "compiler", and "jit"; "all" and
	-- "none" must be used alone.  Tokens are case-insensitive and unknown
	-- tokens are rejected.  An unset value defaults to "stdlib,compiler"; an
	-- empty value means none.  A raw bundle skips decode entirely and
	-- readProto reads the image straight out of the embedded section, so there is no
	-- decoded buffer, no copy into it, and none of the page faults that
	-- filling it costs.
	--
	-- The default is "stdlib,compiler": those two gate startup.  When they
	-- are compressed, the stdlib is inflated before any chunk runs and the
	-- compiler on the first string of source; together their inflate time is
	-- most of the startup gap to a fully raw build.  Keeping them raw costs
	-- 49,152 bytes of binary over the fully compressed build and recovers
	-- nearly all of that gap.  The JIT is left compressed because it is the
	-- largest image (121.9KB raw against 53.0KB) and is loaded only on the
	-- first hot use or when jit.compile is called; with a low LJ_JIT_HOT it can
	-- load during stdlib startup, but on the common paths its 0.63ms inflate
	-- is off the startup path.  LJ_EMBED_RAW=all embeds everything raw
	-- (+118,784 bytes of binary; fastest when the JIT is used);
	-- LJ_EMBED_RAW="" compresses everything (smallest binary, slowest startup).
	local rawSel = os.getenv("LJ_EMBED_RAW")
	if rawSel == nil then rawSel = "stdlib,compiler" end
	local tokens = {}
	for item in rawSel:gmatch("[^,%s]+") do
		tokens[#tokens + 1] = item:lower()
	end
	local special
	for _, item in ipairs(tokens) do
		if item == "all" or item == "none" then
			if special and special ~= item then
				io.stderr:write("lj: LJ_EMBED_RAW cannot mix 'all' and 'none'\n")
				os.exit(1)
			end
			special = item
		elseif item ~= "stdlib" and item ~= "compiler" and item ~= "jit" then
			io.stderr:write("lj: LJ_EMBED_RAW: unknown bundle '" .. item .. "'\n")
			os.exit(1)
		end
	end
	if special and #tokens > 1 then
		io.stderr:write("lj: LJ_EMBED_RAW: '" .. special .. "' must be used alone\n")
		os.exit(1)
	end
	local rawSet = {}
	if special == "all" then
		rawSet["stdlib"], rawSet["compiler"], rawSet["jit"] = true, true, true
	elseif special ~= "none" then
		for _, item in ipairs(tokens) do rawSet[item] = true end
	end
	local raw = rawSet[name:lower()] or false
	local f, err = io.open(out .. ".ljbc", "wb")
	if not f then
		io.stderr:write("lj: " .. out .. ".ljbc: " .. tostring(err) .. "\n")
		os.exit(1)
	end
	f:write(image)
	f:close()

	local code, gz, why = process.exec("gzip", { "-9", "-n", "-c", out .. ".ljbc" })
	if code ~= 0 or type(gz) ~= "string" or #gz < 18 then
		io.stderr:write("lj: gzip failed on " .. out .. ".ljbc: "
			.. tostring(why or gz) .. "\n")
		os.exit(1)
	end
	local size = #image
	-- The payload is prefixed with a mode byte: 0 means "u32 length then a
	-- bare DEFLATE stream", 1 means "the bytes themselves".
	local deflate
	if raw then
		deflate = "\1" .. image
	else
		deflate = "\0" .. string.char(
			size % 256, math.floor(size / 256) % 256,
			math.floor(size / 65536) % 256, math.floor(size / 16777216) % 256)
			.. gz:sub(11, #gz - 8)
	end

	f, err = io.open(out .. ".deflate", "wb")
	if not f then
		io.stderr:write("lj: " .. out .. ".deflate: " .. tostring(err) .. "\n")
		os.exit(1)
	end
	f:write(deflate)
	f:close()

	-- The C VM reads each image through NAME and NAME_LEN, an explicit u32
	-- length rather than NAME_END - NAME: wasm has no .incbin, and a length
	-- symbol is also what the generated C-array emitter can provide.  ELF,
	-- Mach-O, and PE keep the compact .s embedding, with the length emitted as
	-- a u32 right after the bytes.
	--
	-- .incbin paths are relative to the assembler's working directory (the
	-- project root, per the Justfile).
	local asmPath = out .. ".s"
	if target.object ~= "wasm" then
		local section = os.getenv("LJ_ASM_SECTION")
		if not section then
			if target.object == "elf" then
				section = ".section .rodata"
			elseif target.object == "macho" then
				section = ".section __TEXT,__const"
			elseif target.object == "pe" then
				section = '.section .rdata,"dr"'
			else
				error("lj: image embedding for " .. target.object ..
					" targets is not implemented", 0)
			end
		end
		f, err = io.open(asmPath, "w")
		if not f then
			io.stderr:write("lj: " .. asmPath .. ": " .. tostring(err) .. "\n")
			os.exit(1)
		end
		-- The assembler wants a forward-slash include path on every host; a
		-- Windows caller may pass a backslash path to `embed`.
		local incbinPath = (out .. ".deflate"):gsub("\\", "/")
		f:write(string.format([[
%s
.globl %s
%s:
.incbin "%s"
.globl %s_LEN
.align 4
%s_LEN:
.long %d
]], section, name, name, incbinPath, name, name, #deflate))
		f:close()
	else
		-- wasm has no assembler include path; emit a C translation unit with
		-- the bytes and their length.  This is the portable embedding form
		-- PLAN.md §15.6 asks for, and it carries no host object format.
		local cPath = out .. ".c"
		f, err = io.open(cPath, "w")
		if not f then
			io.stderr:write("lj: " .. cPath .. ": " .. tostring(err) .. "\n")
			os.exit(1)
		end
		f:write("// Generated by src/init.lua: the " .. name ..
			" bundle as a C array, with its length.\n")
		f:write("#include <stdint.h>\n\nconst unsigned char " .. name .. "[] = {\n")
		-- One byte at a time: a single string.byte call over the whole image
		-- exceeds the host Lua's result limit on a real bundle.
		for i = 1, #deflate, 24 do
			local row = {}
			for j = i, math.min(i + 23, #deflate) do
				row[#row + 1] = tostring(deflate:byte(j))
			end
			f:write("\t" .. table.concat(row, ", ") .. ",\n")
		end
		f:write("};\n\nconst uint32_t " .. name .. "_LEN = " .. #deflate .. "u;\n")
		f:close()
	end

	print(string.format("%s: %d bytes of bytecode -> %d embedded%s", out, size, #deflate,
		raw and " (raw)" or ""))
end

--- The modules that make up the standard library, in dependency order.
---
--- The LuaJIT-shaped FFI front-end is build-gated: with LJ_FFI_COMPAT=0 the
--- `ffi_cdef`/`ffi_compat` modules are not bundled, and the VM's low-level
--- `ffi.lib`/`ffi.fn`/`ffi.struct` API is the whole FFI surface.
local STDLIB_MODULES = { "ffi" }
if os.getenv("LJ_FFI_COMPAT") ~= "0" then
	STDLIB_MODULES[#STDLIB_MODULES + 1] = "ffi_cdef"
	STDLIB_MODULES[#STDLIB_MODULES + 1] = "ffi_compat"
end
for _, mod in ipairs({
	"base", "buffer", "table", "math", "os",
	"pattern", "matcher", "string", "match", "format", "bit",
	"stream", "io", "package",
}) do
	STDLIB_MODULES[#STDLIB_MODULES + 1] = mod
end

--- Bundles the standard library into a single chunk that, when run on the lj
--- VM, installs every global: each module goes into package.preload, and
--- src/stdlib/init.lua comes last as the driver that loads them.
---@return string source of the bundle
local function stdlibBundle()
	local parts = { "-- The lj standard library, bundled into one chunk; generated, do not edit.\n" }
	parts[#parts + 1] = "package = { preload = {} }\n"
	for _, mod in ipairs(STDLIB_MODULES) do
		parts[#parts + 1] = "package.preload['lj.stdlib." .. mod .. "'] = function(...)\n"
		parts[#parts + 1] = readFile("src/stdlib/" .. mod .. ".lua")
		parts[#parts + 1] = "\nend\n"
	end
	parts[#parts + 1] = readFile("src/stdlib/init.lua")
	return table.concat(parts)
end

--- Compiles the standard library bundle into a binary image the VM embeds and
--- runs before the user's chunk.
---@param out string
local function embedStdlib(out)
	local target = platform.resolve()
	optimize.enableFusion()
	writeImage("STDLIB", compileSource(stdlibBundle(), "<stdlib>"):bytecode({ debug = false }), out, target)
end

--- The modules that make up the compiler, in dependency order.
local COMPILER_MODULES = {
	"span", "validate", "lexer", "parser",
	"opcodes", "dump", "disasm", "serialize", "opcode",
	"context", "constants", "call", "expr", "loop", "stmt", "optimize", "init", "codegen",
}

--- Bundles the compiler into a single chunk that, when run on the lj VM,
--- returns a `compile(source, name?) -> bytecode | nil, err` function.
---@return string source of the bundle
local function compilerBundle()
	local parts = { "-- The lj compiler, bundled into one chunk; generated, do not edit.\n" }
	for _, mod in ipairs(COMPILER_MODULES) do
		parts[#parts + 1] = "package.preload['lj.compiler." .. mod .. "'] = function()\n"
		parts[#parts + 1] = readFile("src/compiler/" .. mod .. ".lua")
		parts[#parts + 1] = "\nend\n"
	end
	parts[#parts + 1] = [=[
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")

--- Compiles `src` into an ljbc image; returns nil plus a message on failure.
---@param src string
---@param name? string  chunk name used in error messages
---@return string? bytecode
---@return string? err
local function compileSource(src, name)
	name = name or "=(load)"
	local ok, proto = pcall(function() return compile(parse(lex(src), src)) end)
	if not ok then return nil, name .. ": " .. tostring(proto) end
	if not proto then return nil, name .. ": empty chunk" end
	return proto:bytecode()
end

return compileSource
]=]
	return table.concat(parts)
end

--- Compiles the compiler bundle into a binary image the VM embeds; at startup
--- the VM runs it and keeps the returned compile function for load()/loadstring().
---@param out string
local function embedCompiler(out)
	local target = platform.resolve()
	optimize.enableFusion()
	writeImage("COMPILER", compileSource(compilerBundle(), "<compiler>"):bytecode({ debug = false }), out, target)
end

--- Bundles the JIT into a single chunk that publishes the `jit` global.  The
--- module list comes from the target descriptor, so a bundle never carries
--- another target's assembler or backend.
---@param target table  platform descriptor
---@return string source of the bundle
local function jitBundle(target)
	target = target or platform.resolve()
	local modules = platform.jitModules(target)
	if not modules then
		error(string.format("lj: %s-%s has no JIT; there is no JIT bundle",
			target.os, target.arch), 0)
	end
	local parts = { "-- The lj JIT, bundled into one chunk; generated, do not edit.\n" }
	for _, mod in ipairs(modules) do
		parts[#parts + 1] = "package.preload['" .. mod[1] .. "'] = function()\n"
		parts[#parts + 1] = readFile(mod[2])
		parts[#parts + 1] = "\nend\n"
	end
	parts[#parts + 1] = "jit = require('lj.jit')\n"
	return table.concat(parts)
end

--- Compiles the JIT bundle into a binary image the VM embeds and runs at
--- startup.  A target without a JIT gets no image at all; the build's image
--- list then has nothing to embed.  Stale images from an earlier target are
--- removed so a no-JIT build cannot pick one up.
---@param out string
local function embedJit(out)
	local target = platform.resolve()
	if not target.has_jit then
		for _, ext in ipairs({ ".ljbc", ".deflate", ".s" }) do
			os.remove(out .. ext)
		end
		print(string.format("%s: not embedded (%s-%s has no JIT)",
			out, target.os, target.arch))
		return
	end
	optimize.enableFusion()
	writeImage("JIT", compileSource(jitBundle(target), "<jit>"):bytecode({ debug = false }), out, target)
end

local args = { ... }

if #args == 0 then
	usage()
elseif args[1] == "compile" then
	if #args < 2 then usage() end
	compileFile(args[2])
elseif args[1] == "embed" then
	if #args < 2 then usage() end
	embedStdlib(args[2])
elseif args[1] == "embed-compiler" then
	if #args < 2 then usage() end
	embedCompiler(args[2])
elseif args[1] == "embed-jit" then
	if #args < 2 then usage() end
	embedJit(args[2])
elseif args[1] == "bundle-compiler" then
	if #args < 2 then usage() end
	writeFile(args[2], compilerBundle())
elseif args[1] == "bundle-jit" then
	if #args < 2 then usage() end
	writeFile(args[2], jitBundle(platform.resolve()))
elseif args[1] == "dis" then
	if #args < 2 then usage() end
	print(protoOf(args[2]):disasm(args[2]))
elseif args[1] == "run" then
	if #args < 2 then usage() end
	runFile(args[2])
else
	runFile(args[1])
end

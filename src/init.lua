---@module "lj.init"

local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local optimize = require("lj.compiler.optimize")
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
local function writeImage(name, image, out)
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

	-- .incbin paths are relative to the assembler's working directory
	-- (the project root, per the Justfile).
	f, err = io.open(out .. ".s", "w")
	if not f then
		io.stderr:write("lj: " .. out .. ".s: " .. tostring(err) .. "\n")
		os.exit(1)
	end
	-- ELF needs .rodata; Mach-O has no .rodata section, so use __TEXT,__const.
	-- Builds run on LuaJIT, whose jit.os identifies Darwin.  LJ_ASM_SECTION is
	-- an escape hatch for unusual hosts.
	local section = os.getenv("LJ_ASM_SECTION")
	if not section then
		local macho = type(jit) == "table" and jit.os == "OSX"
		section = macho and ".section __TEXT,__const" or ".section .rodata"
	end
	f:write(string.format([[
%s
.globl %s
%s:
.incbin "%s"
.globl %s_END
%s_END:
]], section, name, name, out .. ".deflate", name, name))
	f:close()

	print(string.format("%s: %d bytes of bytecode -> %d embedded%s", out, size, #deflate,
		raw and " (raw)" or ""))
end

--- The modules that make up the standard library, in dependency order.
local STDLIB_MODULES = {
	"ffi", "base", "buffer", "table", "math", "os",
	"pattern", "matcher", "string", "match", "format", "bit",
	"stream", "io", "package",
}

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
	optimize.enableFusion()
	writeImage("STDLIB", compileSource(stdlibBundle(), "<stdlib>"):bytecode({ debug = false }), out)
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
	optimize.enableFusion()
	writeImage("COMPILER", compileSource(compilerBundle(), "<compiler>"):bytecode({ debug = false }), out)
end

--- The modules that make up the JIT, in dependency order.
local JIT_MODULES = {
	{ "lj.asm.buffer",  "src/asm/buffer.lua" },
	{ "lj.asm.encode",  "src/asm/encode.lua" },
	{ "lj.asm.mem",     "src/asm/mem.lua" },
	{ "lj.asm.sse",     "src/asm/sse.lua" },
	{ "lj.asm.control", "src/asm/control.lua" },
	{ "lj.asm", "src/asm/init.lua" },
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
	{ "lj.jit.exec",     "src/jit/exec.lua" },
	{ "lj.jit", "src/jit/init.lua" },
}

--- Bundles the JIT into a single chunk that publishes the `jit` global.
---@return string source of the bundle
local function jitBundle()
	local parts = { "-- The lj JIT, bundled into one chunk; generated, do not edit.\n" }
	for _, mod in ipairs(JIT_MODULES) do
		parts[#parts + 1] = "package.preload['" .. mod[1] .. "'] = function()\n"
		parts[#parts + 1] = readFile(mod[2])
		parts[#parts + 1] = "\nend\n"
	end
	parts[#parts + 1] = "jit = require('lj.jit')\n"
	return table.concat(parts)
end

--- Compiles the JIT bundle into a binary image the VM embeds and runs at startup.
---@param out string
local function embedJit(out)
	optimize.enableFusion()
	writeImage("JIT", compileSource(jitBundle(), "<jit>"):bytecode({ debug = false }), out)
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
	writeFile(args[2], jitBundle())
elseif args[1] == "dis" then
	if #args < 2 then usage() end
	print(protoOf(args[2]):disasm(args[2]))
elseif args[1] == "run" then
	if #args < 2 then usage() end
	runFile(args[2])
else
	runFile(args[1])
end

return {
  id = "ffi/string",
  version = 1,
  group = "ffi",
  tags = { "ffi" },
  title = "pointer to Lua string conversion and native strlen",
  question = "What does ffi.string cost with an explicit length, with NUL termination, and against a bound strlen?",
  use_case = "Log parsing, tokenizers and native APIs that return byte ranges.",
  source_tier = "ffi",
  unit = "call",
  units_per_n = 1,
  default_n = 100000,
  target_ms = 60,
  max_n = 20000000,
  requires = { "ffi" },

  platforms = {
    lj = {
      setup = [=[
        local ffi = require("ffi")
        local root = os.getenv("BENCH_ROOT") or "."
        local path = os.getenv("BENCH_FFI_LIB") or (root .. "/benchmarks/target/bench_ffi.so")

        local libc = ffi.lib("c", {
          malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
          free = ffi.fn({ ffi.ptr }, ffi.void),
        })
        local B = ffi.lib(path, {
          bf_strlen = ffi.fn({ ffi.str }, ffi.u64),
        })
        local byteptr = ffi.ptr(ffi.u8)

        local function alloc_text(bytes)
          local p = ffi.cast(byteptr, libc.malloc(64))
          ffi.gc(p, libc.free)
          ffi.fill(p, 64, 0)
          ffi.copy(p, bytes, #bytes)
          return p
        end

        local buf = alloc_text("hello world")
        local nul = alloc_text("hello" .. string.char(0) .. "world")
        local strlen_c = B.bf_strlen
        local hello_text = "hello"
        local hello_p = ffi.cast(byteptr, hello_text)
      ]=],
    },

    luajit = {
      setup = [=[
        local ffi = require("ffi")
        local root = os.getenv("BENCH_ROOT") or "."
        local path = os.getenv("BENCH_FFI_LIB") or (root .. "/benchmarks/target/bench_ffi.so")
        if not _G.__bench_ffi_string_cdef then
          ffi.cdef[[
            size_t bf_strlen(const char *s);
          ]]
          _G.__bench_ffi_string_cdef = true
        end
        local B = ffi.load(path)

        local function alloc_text(bytes)
          local p = ffi.new("char[64]", 0)
          ffi.copy(p, bytes, #bytes)
          return p
        end

        local buf = alloc_text("hello world")
        local nul = alloc_text("hello" .. string.char(0) .. "world")
        local strlen_c = B.bf_strlen
        local hello_text = "hello"
        local hello_p = ffi.cast("const char *", hello_text)
      ]=],
    },
  },

  variants = {
    {
      id = "fixed-len",
      label = "ffi.string(ptr, 11), explicit length",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + #ffi.string(buf, 11)
        end
        return s > 0 and #ffi.string(buf, 11) or 0
      ]],
    },
    {
      id = "nul-terminated",
      label = "ffi.string(ptr), scan to NUL",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + #ffi.string(buf)
        end
        return s > 0 and #ffi.string(buf) or 0
      ]],
    },
    {
      id = "embedded-nul",
      label = "ffi.string(ptr) on a buffer with an embedded NUL",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + #ffi.string(nul)
        end
        return s > 0 and #ffi.string(nul) or 0
      ]],
    },
    {
      id = "strlen",
      label = "bound bf_strlen(char *)",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + tonumber(strlen_c(buf))
        end
        return s > 0 and tonumber(strlen_c(buf)) or 0
      ]],
    },
    {
      id = "cast-roundtrip",
      label = "ffi.string on a cast Lua string",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + #ffi.string(hello_p, 5)
        end
        return s > 0 and #ffi.string(hello_p, 5) or 0
      ]],
    },
  },
}

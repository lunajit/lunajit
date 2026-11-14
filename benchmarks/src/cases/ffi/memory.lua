return {
  id = "ffi/memory",
  version = 1,
  group = "ffi",
  tags = { "ffi" },
  title = "raw memory operations: copy, fill, memcpy, memset",
  question = "What do ffi.copy/ffi.fill cost against bound memcpy/memset for 8, 64 and 4096-byte blocks?",
  use_case = "Buffer plumbing in parsers, codecs and native bindings.",
  source_tier = "ffi",
  unit = "op",
  units_per_n = 1,
  default_n = 50000,
  target_ms = 60,
  max_n = 5000000,
  requires = { "ffi" },

  platforms = {
    lj = {
      setup = [=[
        local ffi = require("ffi")
        local root = os.getenv("BENCH_ROOT") or "."
        local path = os.getenv("BENCH_FFI_LIB") or (root .. "/benchmarks/target/bench_ffi.so")

        local libc = ffi.lib("c", {
          malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
          aligned_alloc = ffi.fn({ ffi.u64, ffi.u64 }, ffi.ptr),
          free = ffi.fn({ ffi.ptr }, ffi.void),
          memset = ffi.fn({ ffi.ptr, ffi.i32, ffi.u64 }, ffi.ptr),
        })
        local B = ffi.lib(path, {
          bf_memcpy = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.ptr),
        })

        local byteptr = ffi.ptr(ffi.u8)
        local function alloc(n)
          -- A 4096-byte memset swings ~35% with the buffer's alignment
          -- (measured: 52 ns at a 64-byte boundary, 73 ns at offset 8), so
          -- an unaligned malloc measures the heap, not the FFI call.
          local size = math.ceil(n / 64) * 64
          local p = libc.aligned_alloc(64, size)
          ffi.gc(p, libc.free)
          return ffi.cast(byteptr, p)
        end

        local src = alloc(4096)
        local dst = alloc(4096)
        ffi.fill(src, 4096, 90)
        ffi.fill(dst, 4096, 0)

        local memset_c = libc.memset
        local memcpy_c = B.bf_memcpy
      ]=],
    },

    luajit = {
      setup = [=[
        local ffi = require("ffi")
        local root = os.getenv("BENCH_ROOT") or "."
        local path = os.getenv("BENCH_FFI_LIB") or (root .. "/benchmarks/target/bench_ffi.so")
        if not _G.__bench_ffi_memory_cdef then
          ffi.cdef[[
            void *malloc(size_t n);
            void free(void *p);
            void *memset(void *dst, int c, size_t n);
            void *bf_memcpy(void *dst, const void *src, size_t n);
          ]]
          _G.__bench_ffi_memory_cdef = true
        end
        local B = ffi.load(path)

        local src = ffi.new("uint8_t[4096]")
        local dst = ffi.new("uint8_t[4096]")
        ffi.fill(src, 4096, 90)
        ffi.fill(dst, 4096, 0)

        local memset_c = ffi.C.memset
        local memcpy_c = B.bf_memcpy
      ]=],
    },
  },

  variants = {
    {
      id = "copy-8",
      label = "ffi.copy(dst, src, 8)",
      code = [[
        for i = 1, n do
          ffi.copy(dst, src, 8)
        end
        return dst[0] + dst[7]
      ]],
    },
    {
      id = "copy-64",
      label = "ffi.copy(dst, src, 64)",
      code = [[
        for i = 1, n do
          ffi.copy(dst, src, 64)
        end
        return dst[0] + dst[63]
      ]],
    },
    {
      id = "copy-4096",
      label = "ffi.copy(dst, src, 4096)",
      code = [[
        for i = 1, n do
          ffi.copy(dst, src, 4096)
        end
        return dst[0] + dst[4095]
      ]],
    },
    {
      id = "fill-8",
      label = "ffi.fill(dst, 8, 7)",
      code = [[
        for i = 1, n do
          ffi.fill(dst, 8, 7)
        end
        return dst[0] + dst[7]
      ]],
    },
    {
      id = "fill-64",
      label = "ffi.fill(dst, 64, 7)",
      code = [[
        for i = 1, n do
          ffi.fill(dst, 64, 7)
        end
        return dst[0] + dst[63]
      ]],
    },
    {
      id = "fill-4096",
      label = "ffi.fill(dst, 4096, 7)",
      code = [[
        for i = 1, n do
          ffi.fill(dst, 4096, 7)
        end
        return dst[0] + dst[4095]
      ]],
    },
    {
      id = "memcpy-8",
      label = "bound bf_memcpy(dst, src, 8)",
      code = [[
        for i = 1, n do
          memcpy_c(dst, src, 8)
        end
        return dst[0] + dst[7]
      ]],
    },
    {
      id = "memcpy-64",
      label = "bound bf_memcpy(dst, src, 64)",
      code = [[
        for i = 1, n do
          memcpy_c(dst, src, 64)
        end
        return dst[0] + dst[63]
      ]],
    },
    {
      id = "memcpy-4096",
      label = "bound bf_memcpy(dst, src, 4096)",
      code = [[
        for i = 1, n do
          memcpy_c(dst, src, 4096)
        end
        return dst[0] + dst[4095]
      ]],
    },
    {
      id = "memset-8",
      label = "bound memset(dst, 9, 8)",
      code = [[
        for i = 1, n do
          memset_c(dst, 9, 8)
        end
        return dst[0] + dst[7]
      ]],
    },
    {
      id = "memset-64",
      label = "bound memset(dst, 9, 64)",
      code = [[
        for i = 1, n do
          memset_c(dst, 9, 64)
        end
        return dst[0] + dst[63]
      ]],
    },
    {
      id = "memset-4096",
      label = "bound memset(dst, 9, 4096)",
      code = [[
        for i = 1, n do
          memset_c(dst, 9, 4096)
        end
        return dst[0] + dst[4095]
      ]],
    },
  },
}

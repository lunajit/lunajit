return {
  id = "ffi/array",
  version = 1,
  group = "ffi",
  tags = { "ffi" },
  title = "byte arrays: raw pointers versus bounds-checked arrays",
  question = "What do raw pointer indexing and platform array allocation/access cost, and how much does a bounds-checked wrapper add?",
  use_case = "Byte buffers: parsers, image rows and protocol frames.",
  source_tier = "ffi",
  unit = "op",
  units_per_n = 1,
  default_n = 50000,
  target_ms = 60,
  max_n = 2000000,
  requires = { "ffi" },

  platforms = {
    lj = {
      setup = [=[
        local ffi = require("ffi")

        local libc = ffi.lib("c", {
          malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
          free = ffi.fn({ ffi.ptr }, ffi.void),
        })
        local byteptr = ffi.ptr(ffi.u8)
        local LEN = 1024

        -- lj has no ffi.new: raw buffers come from malloc + cast, and the
        -- bounds-checked array is the ffi.array wrapper (a table/metamethod).
        local function alloc_raw(n)
          return ffi.cast(byteptr, libc.malloc(n))
        end
        local function free_raw(p)
          libc.free(p)
        end
        local Byte8 = ffi.array(ffi.u8, 8)
        local function new_array(n)
          if n == 8 then return Byte8() end
          return ffi.array(ffi.u8, n)()
        end

        local raw = alloc_raw(LEN)
        ffi.gc(raw, libc.free)
        for i = 0, LEN - 1 do
          raw[i] = (i * 7) % 251
        end

        local arr = new_array(LEN)
        for i = 0, LEN - 1 do
          arr[i] = (i * 11) % 241
        end
      ]=],
    },

    luajit = {
      setup = [=[
        local ffi = require("ffi")
        if not _G.__bench_ffi_array_cdef then
          ffi.cdef[[
            void *malloc(size_t n);
            void free(void *p);
          ]]
          _G.__bench_ffi_array_cdef = true
        end

        local LEN = 1024

        -- LuaJIT arrays are cdata from ffi.new.  The raw path deliberately
        -- uses malloc + ffi.gc so the two variants differ in allocation
        -- mechanism, not just in spelling.
        local function alloc_raw(n)
          local p = ffi.C.malloc(n)
          if p == nil then error("malloc failed") end
          return ffi.cast("uint8_t *", p)
        end
        local function free_raw(p)
          ffi.C.free(p)
        end
        local function new_array(n)
          return ffi.new("uint8_t[?]", n)
        end

        local raw = ffi.gc(alloc_raw(LEN), ffi.C.free)
        for i = 0, LEN - 1 do
          raw[i] = (i * 7) % 251
        end

        local arr = new_array(LEN)
        for i = 0, LEN - 1 do
          arr[i] = (i * 11) % 241
        end
      ]=],
    },
  },

  variants = {
    {
      id = "raw-read",
      label = "read a raw byte pointer (malloc buffer)",
      code = [[
        local s = 0
        local p = raw
        for i = 1, n do
          s = s + p[i % 1024]
        end
        return s > 0 and raw[7] or 0
      ]],
    },
    {
      id = "raw-write",
      label = "write then read a raw byte pointer",
      code = [[
        local s = 0
        local p = raw
        for i = 1, n do
          local k = i % 1024
          p[k] = i % 251
          s = s + p[k]
        end
        raw[0] = 33
        return s > 0 and raw[0] or 0
      ]],
    },
    {
      id = "array-read",
      label = "read a bounds-checked byte array (lj: ffi.array; LuaJIT: ffi.new)",
      code = [[
        local s = 0
        local a = arr
        for i = 1, n do
          s = s + a[i % 1024]
        end
        return s > 0 and arr[7] or 0
      ]],
    },
    {
      id = "array-write",
      label = "write then read a bounds-checked byte array",
      code = [[
        local s = 0
        local a = arr
        for i = 1, n do
          local k = i % 1024
          a[k] = i % 251
          s = s + a[k]
        end
        arr[0] = 44
        return s > 0 and arr[0] or 0
      ]],
    },
    {
      id = "alloc-raw",
      label = "malloc/free an 8-byte buffer per iteration",
      code = [[
        local s = 0
        for i = 1, n do
          local p = alloc_raw(8)
          p[0] = i % 251
          s = s + p[0]
          free_raw(p)
        end
        local p = alloc_raw(8)
        p[0] = 55
        local v = p[0]
        free_raw(p)
        return s > 0 and v or 0
      ]],
    },
    {
      id = "alloc-array",
      label = "allocate an 8-byte bounds-checked array per iteration (lj: ffi.array; LuaJIT: ffi.new)",
      code = [[
        local s = 0
        for i = 1, n do
          local a = new_array(8)
          a[0] = i % 251
          s = s + a[0]
        end
        local a = new_array(8)
        a[0] = 66
        return s > 0 and a[0] or 0
      ]],
    },
  },
}

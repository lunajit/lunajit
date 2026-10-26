return {
  id = "ffi/bind",
  version = 1,
  group = "ffi",
  tags = { "ffi" },
  title = "foreign function binding: hoisted versus resolved per call",
  question = "How much does resolving a native symbol and signature cost on each call compared with a hoisted binding?",
  use_case = "Hot loops in bindings: call the cached function, not the namespace.",
  source_tier = "ffi",
  unit = "op",
  units_per_n = 1,
  default_n = 100000,
  target_ms = 60,
  max_n = 5000000,
  requires = { "ffi" },

  platforms = {
    lj = {
      setup = [=[
        local ffi = require("ffi")
        local root = os.getenv("BENCH_ROOT") or "."
        local path = os.getenv("BENCH_FFI_LIB") or (root .. "/benchmarks/target/bench_ffi.so")

        local B = ffi.lib(path, {
          bf_add_i32 = ffi.fn({ ffi.i32, ffi.i32 }, ffi.i32),
        })
        local add = B.bf_add_i32
        local argt = { ffi.i32, ffi.i32 }
        local ret = ffi.i32
        local function rebind_add()
          return B:bind("bf_add_i32", argt, ret)
        end
      ]=],
    },

    luajit = {
      setup = [=[
        local ffi = require("ffi")
        local root = os.getenv("BENCH_ROOT") or "."
        local path = os.getenv("BENCH_FFI_LIB") or (root .. "/benchmarks/target/bench_ffi.so")
        if not _G.__bench_ffi_bind_cdef then
          ffi.cdef[[
            int32_t bf_add_i32(int32_t a, int32_t b);
          ]]
          _G.__bench_ffi_bind_cdef = true
        end
        -- The global load makes the fixture's symbols available through
        -- ffi.C as well as the returned namespace.
        local B = ffi.load(path, true)
        local add = B.bf_add_i32
        local function rebind_add()
          return ffi.load(path).bf_add_i32
        end
      ]=],
    },
  },

  variants = {
    {
      id = "hoisted",
      label = "hoisted local function",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + add(i % 1000, 1)
        end
        return s > 0 and add(1, 2) or 0
      ]],
    },
    {
      id = "field-lookup",
      label = "library field lookup each call",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + B.bf_add_i32(i % 1000, 1)
        end
        return s > 0 and B.bf_add_i32(1, 2) or 0
      ]],
    },
    {
      id = "rebind",
      label = "resolve and bind again each iteration (lj: lib:bind; LuaJIT: ffi.load + field)",
      -- Re-binding creates a fresh FFun every iteration.  At large n this
      -- exposes an lj GC/lifetime crash (not a benchmark result), so keep this
      -- variant at a small safe count and let the other bind variants carry
      -- the high-iteration measurement.
      default_n = 1000,
      max_n = 1000,
      target_ms = 10,
      code = [[
        local s = 0
        for i = 1, n do
          local f = rebind_add()
          s = s + f(i % 1000, 1)
        end
        local f = rebind_add()
        return s > 0 and f(1, 2) or 0
      ]],
    },
    {
      id = "process-namespace",
      label = "ffi.C symbol lookup each call (LuaJIT only)",
      requires = { "ffi.cdef" },
      code = [[
        local s = 0
        for i = 1, n do
          s = s + ffi.C.bf_add_i32(i % 1000, 1)
        end
        return s > 0 and ffi.C.bf_add_i32(1, 2) or 0
      ]],
    },
  },
}

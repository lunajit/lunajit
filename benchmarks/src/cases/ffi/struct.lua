return {
  id = "ffi/struct",
  version = 1,
  group = "ffi",
  tags = { "ffi" },
  title = "struct construction, fields and aggregate arguments",
  question = "What do cdata struct construction, field access and nested fields cost, and how do pointer and by-value struct arguments differ?",
  use_case = "Native records: vectors, headers and handles passed across an FFI binding.",
  source_tier = "ffi",
  divergence_platforms = { "lj" },
  unit = "op",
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

        local B = ffi.lib(path, {
          bf_pair_sum_ptr = ffi.fn({ ffi.ptr }, ffi.i32),
          bf_pair_dot_ptr = ffi.fn({ ffi.ptr, ffi.ptr }, ffi.f64),
        })

        local Pair = ffi.cstruct({ { "x", ffi.f64 }, { "y", ffi.f64 } })
        local Nest = ffi.cstruct({ { "p", Pair }, { "tag", ffi.u8 } })
        local function new_pair(x, y) return Pair({ x = x, y = y }) end

        local pair = new_pair(1.5, 2.25)
        local other = new_pair(3, 4)
        local nest = Nest()
        nest.p = pair
        nest.tag = 5
      ]=],
    },

    luajit = {
      setup = [=[
        local ffi = require("ffi")
        local root = os.getenv("BENCH_ROOT") or "."
        local path = os.getenv("BENCH_FFI_LIB") or (root .. "/benchmarks/target/bench_ffi.so")
        if not _G.__bench_ffi_struct_cdef then
          ffi.cdef[[
            typedef struct bf_pair { double x, y; } bf_pair;
            int32_t bf_pair_sum_ptr(const bf_pair *p);
            double bf_pair_dot_ptr(const bf_pair *a, const bf_pair *b);
            int32_t bf_pair_sum_val(bf_pair p);
          ]]
          _G.__bench_ffi_struct_cdef = true
        end
        local B = ffi.load(path)

        local Pair = ffi.typeof("bf_pair")
        local Nest = ffi.typeof("struct { bf_pair p; uint8_t tag; }")
        local function new_pair(x, y) return Pair(x, y) end

        local pair = new_pair(1.5, 2.25)
        local other = new_pair(3, 4)
        local nest = Nest()
        nest.p = pair
        nest.tag = 5
      ]=],
    },
  },

  variants = {
    {
      id = "construct",
      label = "new struct per iteration",
      code = [[
        local s = 0
        for i = 1, n do
          local p = new_pair(i % 17, i % 13)
          s = s + p.x + p.y
        end
        return s > 0 and (pair.x + pair.y) or 0
      ]],
    },
    {
      id = "reuse",
      label = "one struct, fields rewritten",
      code = [[
        local p = new_pair(0, 0)
        local s = 0
        for i = 1, n do
          p.x = i % 17
          p.y = i % 13
          s = s + p.x + p.y
        end
        return s > 0 and (other.x + other.y) or 0
      ]],
    },
    {
      id = "field-read",
      label = "read two scalar fields",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + pair.x + pair.y
        end
        return s > 0 and (pair.x + pair.y) or 0
      ]],
    },
    {
      id = "field-write",
      label = "write two scalar fields, then read them",
      code = [[
        local s = 0
        for i = 1, n do
          pair.x = i % 17
          pair.y = i % 13
          s = s + pair.x + pair.y
        end
        return s > 0 and (other.x + other.y) or 0
      ]],
    },
    {
      id = "nested-assign",
      label = "assign a nested struct, then read through it",
      code = [[
        local s = 0
        for i = 1, n do
          nest.p = new_pair(i % 17, i % 13)
          nest.tag = i % 7
          s = s + nest.p.x + nest.p.y + nest.tag
        end
        return s > 0 and (other.x + other.y) or 0
      ]],
    },
    {
      id = "nested-read",
      label = "read a nested struct field",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + nest.p.x + nest.p.y + nest.tag
        end
        return s > 0 and (nest.p.x + nest.p.y + nest.tag) or 0
      ]],
    },
    {
      id = "nested-direct-write",
      label = "write through a nested field (nest.p.x = ...)",
      conformance = true,
      known_divergence = "lj returns a copy for a nested struct field read, so nest.p.x = ... mutates a temporary and the write is lost; LuaJIT writes through.",
      code = [[
        local s = 0
        for i = 1, n do
          nest.p.x = i % 17
          nest.p.y = i % 13
          s = s + nest.p.x + nest.p.y
        end
        nest.p.x = 7
        nest.p.y = 9
        local wrote = nest.p.x == 7 and nest.p.y == 9
        return (s > 0 and wrote) and 1 or 0
      ]],
    },
    {
      id = "pointer-arg",
      label = "struct passed as a pointer argument",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + B.bf_pair_sum_ptr(pair)
        end
        return s > 0 and B.bf_pair_sum_ptr(pair) or 0
      ]],
    },
    {
      id = "pointer-arg-dot",
      label = "two struct pointers passed to a native call",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + B.bf_pair_dot_ptr(pair, other)
        end
        return s > 0 and B.bf_pair_dot_ptr(pair, other) or 0
      ]],
    },
    {
      id = "by-value",
      label = "struct passed by value (LuaJIT only)",
      requires = { "ffi.cdef" },
      code = [[
        local s = 0
        for i = 1, n do
          s = s + B.bf_pair_sum_val(pair)
        end
        return s > 0 and B.bf_pair_sum_val(pair) or 0
      ]],
    },
  },
}

return {
  id = "ffi/aggregate",
  version = 1,
  group = "ffi",
  tags = { "ffi" },
  title = "fixed arrays, array-of-struct fields and unions",
  question = "What do 0-based fixed-array element access, array-of-struct field access and union field access cost?",
  use_case = "Native buffers and records: vertex arrays, tagged unions and protocol headers.",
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

        local N = 256
        local I32Arr = ffi.arraytype(ffi.i32, N)
        local Pair = ffi.struct({ { "x", ffi.i32 }, { "y", ffi.i32 } })
        local PairArr = ffi.arraytype(Pair, N)
        local U = ffi.union({ { "i", ffi.u32 }, { "f", ffi.f32 } })

        local ints = I32Arr()
        for i = 0, N - 1 do
          ints[i] = (i * 7) % 251
        end

        local pair_arr = PairArr()
        for i = 0, N - 1 do
          pair_arr[i].x = (i * 3) % 127
          pair_arr[i].y = (i * 5) % 113
        end

        local uni = U()
        uni.i = 1078530011   -- the bit pattern of 3.14159274f
      ]=],
    },

    luajit = {
      setup = [=[
        local ffi = require("ffi")
        if not _G.__bench_ffi_aggregate_cdef then
          ffi.cdef[[
            typedef struct bf_agg_pair { int32_t x, y; } bf_agg_pair;
            typedef union bf_agg_union { uint32_t i; float f; } bf_agg_union;
          ]]
          _G.__bench_ffi_aggregate_cdef = true
        end

        local N = 256
        local I32Arr = ffi.typeof("int32_t[256]")
        local Pair = ffi.typeof("bf_agg_pair")
        local PairArr = ffi.typeof("bf_agg_pair[256]")
        local U = ffi.typeof("bf_agg_union")

        local ints = ffi.new(I32Arr)
        for i = 0, N - 1 do
          ints[i] = (i * 7) % 251
        end

        local pair_arr = ffi.new(PairArr)
        for i = 0, N - 1 do
          pair_arr[i].x = (i * 3) % 127
          pair_arr[i].y = (i * 5) % 113
        end

        local uni = ffi.new(U)
        uni.i = 1078530011   -- the bit pattern of 3.14159274f
      ]=],
    },
  },

  variants = {
    {
      id = "array-read",
      label = "read a fixed i32 array element (ints[i % 256])",
      code = [[
        local s = 0
        local a = ints
        for i = 1, n do
          s = s + a[i % 256]
        end
        return s > 0 and a[7] or 0
      ]],
    },
    {
      id = "array-write",
      label = "write then read a fixed i32 array element",
      code = [[
        local s = 0
        local a = ints
        for i = 1, n do
          local k = i % 256
          a[k] = i % 251
          s = s + a[k]
        end
        ints[0] = 33
        return s > 0 and ints[0] or 0
      ]],
    },
    {
      id = "astruct-read",
      label = "read two fields of an array-of-struct element",
      code = [[
        local s = 0
        local a = pair_arr
        for i = 1, n do
          local k = i % 256
          s = s + a[k].x + a[k].y
        end
        return s > 0 and (pair_arr[7].x + pair_arr[7].y) or 0
      ]],
    },
    {
      id = "astruct-write",
      label = "write then read two fields of an array-of-struct element",
      code = [[
        local s = 0
        local a = pair_arr
        for i = 1, n do
          local k = i % 256
          a[k].x = i % 127
          a[k].y = i % 113
          s = s + a[k].x + a[k].y
        end
        pair_arr[0].x, pair_arr[0].y = 3, 4
        return s > 0 and (pair_arr[0].x + pair_arr[0].y) or 0
      ]],
    },
    {
      id = "union-read",
      label = "read a union field (u.i)",
      code = [[
        local s = 0
        local u = uni
        for i = 1, n do
          s = s + u.i
        end
        return s > 0 and u.i or 0
      ]],
    },
    {
      id = "union-write",
      label = "write then read a union field (u.i = ..., u.i)",
      code = [[
        local s = 0
        local u = uni
        for i = 1, n do
          u.i = i % 251
          s = s + u.i
        end
        uni.f = 1.0
        return s > 0 and uni.i or 0
      ]],
    },
  },
}

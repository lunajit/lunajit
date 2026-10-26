return {
  id = "ffi/64bit",
  version = 1,
  group = "ffi",
  tags = { "ffi" },
  title = "uint64 casting, arithmetic, comparison and conversion",
  question = "What do uint64 operations cost, and where does double-backed arithmetic lose exactness?",
  use_case = "File sizes, hashes, timestamps and native counters.",
  source_tier = "ffi",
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
          bf_add_u64 = ffi.fn({ ffi.u64, ffi.u64 }, ffi.u64),
        })

        local function u64(x) return ffi.u64(x) end
        local one = ffi.u64(1)
        local zero = ffi.u64(0)
        local hi_a = ffi.u64("9007199254740993")
        local hi_b = ffi.u64("9007199254740992")
      ]=],
    },

    luajit = {
      setup = [=[
        local ffi = require("ffi")
        local root = os.getenv("BENCH_ROOT") or "."
        local path = os.getenv("BENCH_FFI_LIB") or (root .. "/benchmarks/target/bench_ffi.so")
        if not _G.__bench_ffi_64_cdef then
          ffi.cdef[[
            uint64_t bf_add_u64(uint64_t a, uint64_t b);
          ]]
          _G.__bench_ffi_64_cdef = true
        end
        local B = ffi.load(path)

        local function u64(x) return ffi.new("uint64_t", x) end
        local one = ffi.new("uint64_t", 1)
        local zero = ffi.new("uint64_t", 0)
        local hi_a = ffi.new("uint64_t", 9007199254740993ULL)
        local hi_b = ffi.new("uint64_t", 9007199254740992ULL)
      ]=],
    },
  },

  variants = {
    {
      id = "cast",
      label = "cast a Lua number to uint64",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + tonumber(u64(i % 1000))
        end
        return s > 0 and tonumber(u64(7)) or 0
      ]],
    },
    {
      id = "add",
      label = "uint64 + uint64",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + tonumber(u64(i % 1000) + one)
        end
        return s > 0 and tonumber(u64(2) + one) or 0
      ]],
    },
    {
      id = "compare",
      label = "uint64 comparison in a branch",
      code = [[
        local s = 0
        for i = 1, n do
          if u64(i % 1000) < u64(500) then
            s = s + 1
          end
        end
        return s > 0 and ((u64(1) < u64(2)) and 1 or 0) or 0
      ]],
    },
    {
      id = "tonumber",
      label = "tonumber(uint64)",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + tonumber(u64(42))
        end
        return s > 0 and tonumber(u64(42)) or 0
      ]],
    },
    {
      id = "add-call",
      label = "native uint64 return, converted with tonumber",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + tonumber(B.bf_add_u64(u64(2), u64(3)))
        end
        return s > 0 and tonumber(B.bf_add_u64(u64(2), u64(3))) or 0
      ]],
    },
    {
      id = "exact-compare-high",
      label = "compare 2^53 and 2^53+1 (lossiness check)",
      conformance = true,
      known_divergence = "lj stores uint64 in a double: 9007199254740993 and 9007199254740992 compare equal. LuaJIT keeps both exact, so this checksum is 0 there and 1 on lj.",
      code = [[
        local eq = false
        for i = 1, n do
          eq = (hi_a - hi_b) == zero
        end
        return eq and 1 or 0
      ]],
    },
    {
      id = "exact-add-high",
      label = "add 1 to 2^53 and compare back (lossiness check)",
      conformance = true,
      known_divergence = "lj converts both operands to double, so (2^53 + 1) == 2^53; LuaJIT's uint64 arithmetic keeps the increment, so this checksum is 0 there and 1 on lj.",
      code = [[
        local eq = false
        for i = 1, n do
          local r = hi_a + one
          eq = (r - hi_a) == zero
        end
        return eq and 1 or 0
      ]],
    },
  },
}

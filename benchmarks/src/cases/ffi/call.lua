return {
  id = "ffi/call",
  version = 1,
  group = "ffi",
  tags = { "ffi", "core" },
  title = "native scalar calls: argument and return classes",
  question = "What does one native call cost across integer, double and pointer signatures, and does consuming the result matter?",
  use_case = "Bindings that call small C helpers in a hot loop.",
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
          bf_noop = ffi.fn({}, ffi.void),
          bf_add_i32 = ffi.fn({ ffi.i32, ffi.i32 }, ffi.i32),
          bf_add_u64 = ffi.fn({ ffi.u64, ffi.u64 }, ffi.u64),
          bf_add_f64 = ffi.fn({ ffi.f64, ffi.f64 }, ffi.f64),
          bf_dot_f64 = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.f64),
          bf_strlen = ffi.fn({ ffi.str }, ffi.u64),
          bf_memcpy = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.ptr),
        })

        local byteptr = ffi.ptr(ffi.u8)
        local doubleptr = ffi.ptr(ffi.f64)
        local function alloc(bytes)
          local p = libc.malloc(bytes)
          ffi.gc(p, libc.free)
          return p
        end

        local text = ffi.cast(byteptr, alloc(64))
        ffi.fill(text, 64, 0)
        ffi.copy(text, "hello", 5)

        local dst = ffi.cast(byteptr, alloc(8))
        local src = ffi.cast(byteptr, alloc(8))
        ffi.fill(dst, 8, 0)
        ffi.fill(src, 8, 0)
        src[0] = 7

        local va = ffi.cast(doubleptr, alloc(32))
        local vb = ffi.cast(doubleptr, alloc(32))
        va[0], va[1], va[2], va[3] = 1, 2, 3, 4
        vb[0], vb[1], vb[2], vb[3] = 0.5, 0.5, 0.5, 0.5

        local add = B.bf_add_i32
        local add64 = B.bf_add_u64
        local addf = B.bf_add_f64
        local dot = B.bf_dot_f64
        local strlen = B.bf_strlen
        local memcpy = B.bf_memcpy
        local noop = B.bf_noop
        local function as_bytes(p) return ffi.cast(byteptr, p) end
      ]=],
    },

    luajit = {
      setup = [=[
        local ffi = require("ffi")
        local root = os.getenv("BENCH_ROOT") or "."
        local path = os.getenv("BENCH_FFI_LIB") or (root .. "/benchmarks/target/bench_ffi.so")
        if not _G.__bench_ffi_call_cdef then
          ffi.cdef[[
            void bf_noop(void);
            int32_t bf_add_i32(int32_t a, int32_t b);
            uint64_t bf_add_u64(uint64_t a, uint64_t b);
            double bf_add_f64(double a, double b);
            double bf_dot_f64(const double *a, const double *b, size_t n);
            size_t bf_strlen(const char *s);
            void *bf_memcpy(void *dst, const void *src, size_t n);
            int32_t bf_apply(int32_t (*fn)(int32_t), int32_t x);
          ]]
          _G.__bench_ffi_call_cdef = true
        end
        local B = ffi.load(path)

        local text = ffi.new("uint8_t[64]", 0)
        ffi.copy(text, "hello", 5)

        local dst = ffi.new("uint8_t[8]", 0)
        local src = ffi.new("uint8_t[8]", 0)
        src[0] = 7

        local va = ffi.new("double[4]", 1, 2, 3, 4)
        local vb = ffi.new("double[4]", 0.5, 0.5, 0.5, 0.5)

        local add = B.bf_add_i32
        local add64 = B.bf_add_u64
        local addf = B.bf_add_f64
        local dot = B.bf_dot_f64
        local strlen = B.bf_strlen
        local memcpy = B.bf_memcpy
        local noop = B.bf_noop
        local function as_bytes(p) return ffi.cast("uint8_t *", p) end

        local cb = ffi.cast("int32_t (*)(int32_t)", function(x) return x + 1 end)
      ]=],
    },
  },

  variants = {
    {
      id = "int2",
      label = "bf_add_i32(a, b), result consumed",
      code = [[
        local s = 0
        for i = 1, n do
          local v = add(i % 1000, 1)
          s = s + v
        end
        return s > 0 and add(1, 2) or 0
      ]],
    },
    {
      id = "int2-unused",
      label = "bf_add_i32(a, b), result unused",
      code = [[
        for i = 1, n do
          add(i % 1000, 1)
        end
        return 1
      ]],
    },
    {
      id = "f64",
      label = "bf_add_f64(a, b), result consumed",
      code = [[
        local s = 0
        for i = 1, n do
          local v = addf(i * 0.5, 0.25)
          s = s + v
        end
        return s > 0 and addf(1.5, 2.5) or 0
      ]],
    },
    {
      id = "f64-unused",
      label = "bf_add_f64(a, b), result unused",
      code = [[
        for i = 1, n do
          addf(i * 0.5, 0.25)
        end
        return 1
      ]],
    },
    {
      id = "mixed",
      label = "one int and one double call per iteration",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + add(i % 1000, 1) + addf(1.5, 2.5)
        end
        return s > 0 and add(1, 2) + addf(1.5, 2.5) or 0
      ]],
    },
    {
      id = "arity-0",
      label = "bf_noop(), zero arguments",
      code = [[
        for i = 1, n do
          noop()
        end
        return 1
      ]],
    },
    {
      id = "arity-1",
      label = "bf_strlen(char *), one pointer argument",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + tonumber(strlen(text))
        end
        return s > 0 and tonumber(strlen(text)) or 0
      ]],
    },
    {
      id = "arity-2",
      label = "bf_add_i32, two integer arguments",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + add(i % 1000, 1)
        end
        return s > 0 and add(1, 2) or 0
      ]],
    },
    {
      id = "arity-3",
      label = "bf_dot_f64(a, b, n), three arguments",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + dot(va, vb, 4)
        end
        return s > 0 and dot(va, vb, 4) or 0
      ]],
    },
    {
      id = "return-void",
      label = "void return",
      code = [[
        for i = 1, n do
          noop()
        end
        return 1
      ]],
    },
    {
      id = "return-i32",
      label = "int32_t return",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + add(1, 2)
        end
        return s > 0 and add(1, 2) or 0
      ]],
    },
    {
      id = "return-u64",
      label = "uint64_t return, converted with tonumber",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + tonumber(add64(1, 2))
        end
        return s > 0 and tonumber(add64(1, 2)) or 0
      ]],
    },
    {
      id = "return-f64",
      label = "double return",
      code = [[
        local s = 0
        for i = 1, n do
          s = s + addf(1.5, 2.25)
        end
        return s > 0 and addf(1.5, 2.25) or 0
      ]],
    },
    {
      id = "return-ptr",
      label = "pointer return from bf_memcpy, dereferenced",
      code = [[
        local s = 0
        for i = 1, n do
          local p = as_bytes(memcpy(dst, src, 1))
          s = s + p[0]
        end
        return s > 0 and dst[0] or 0
      ]],
    },
    {
      id = "apply-callback",
      label = "bf_apply with a Lua callback (LuaJIT only)",
      requires = { "ffi.cdef" },
      code = [[
        local s = 0
        for i = 1, n do
          s = s + B.bf_apply(cb, i % 1000)
        end
        return s > 0 and B.bf_apply(cb, 1) or 0
      ]],
    },
  },
}

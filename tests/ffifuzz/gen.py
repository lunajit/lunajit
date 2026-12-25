"""Generate a C library and a Lua program which calls it through the FFI.

Usage: gen.py <seed> <dir>   Writes t.c and t.lua. The program loads ./t.so.

Every C function prints its arguments to a buffer and returns a known value.
The Lua program prints what C received and what it got back.
"""
import random
import sys

CALLS = 80  # Functions of each kind.

FORMAT = {
    "int8_t": "%d", "uint8_t": "%u", "int16_t": "%d", "uint16_t": "%u",
    "int32_t": "%d", "uint32_t": "%u", "int64_t": "%lld", "uint64_t": "%llu",
    "float": "%.9g", "double": "%.17g", "bool": "%d",
}
SCALARS = list(FORMAT)
VECTORS = {"vf4": ("float", 4), "vd2": ("double", 2)}
COMPLEX = {"cf": "float", "cd": "double"}
VARARGS = {"int": "%d", "double": "%.17g", "long long": "%lld", "const char *": "%s"}

C_HEADER = """\
#include <stdint.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdbool.h>
#include <string.h>
#include <complex.h>
"""
C_BUFFER = """
static char buf[65536];
static int pos;
const char *out(void) { buf[pos] = 0; pos = 0; return buf; }
#define O(...) (pos += snprintf(buf+pos, sizeof(buf)-pos, __VA_ARGS__))
"""
TYPEDEFS = """\
typedef float vf4 __attribute__((vector_size(16)));
typedef double vd2 __attribute__((vector_size(16)));
typedef float _Complex cf;
typedef double _Complex cd;
"""
LUA_HEADER = """\
local ffi = require("ffi")
local function P(...)
  local t = {...}
  for i = 1, select("#", ...) do t[i] = tostring(t[i]) end
  print(table.concat(t, " | "))
end
local function args(...)
  local t = {...}
  for i = 1, select("#", ...) do t[i] = tostring(t[i]) end
  return table.concat(t, " ")
end
"""


class Gen:
    def __init__(self, seed):
        self.r = random.Random(seed)
        self.structs = {}
        for i in range(30):
            if self.r.random() < 0.4:  # Homogeneous FP struct.
                fields = [self.r.choice(["float", "double"])] * self.r.randint(1, 4)
            else:
                fields = [self.r.choice(SCALARS[:-1]) for _ in range(self.r.randint(1, 5))]
            self.structs["S%d" % i] = fields
        self.types = SCALARS * 3 + list(self.structs) + list(VECTORS) * 2 + list(COMPLEX) * 2
        self.c, self.decl, self.lua = [], [], []

    def number(self, t):
        """Lua expression with a value of scalar type t."""
        r = self.r
        if t == "bool":
            return r.choice(["true", "false"])
        if t in ("float", "double"):
            return repr(r.choice([r.uniform(-1e6, 1e6), r.randint(-9, 9), 1e-3, 3.25]))
        bits = int("".join(c for c in t if c.isdigit()))
        v = r.choice([r.getrandbits(bits), r.randint(0, 100), 0, 1])
        if bits == 64:
            return "0x%xULL" % v if t[0] == "u" else 'ffi.cast("int64_t", 0x%xULL)' % v
        if t[0] != "u" and v >= 1 << (bits-1):
            v -= 1 << bits
        return str(v)

    def value(self, t):
        """Lua expression with a value of type t."""
        r = self.r
        if t in FORMAT:
            return self.number(t)
        if t in VECTORS:
            return 'ffi.new("%s", %s)' % (t, ", ".join(str(r.randint(-50, 50)) for _ in range(VECTORS[t][1])))
        if t in COMPLEX:
            return 'ffi.new("%s", %d, %d)' % (t, r.randint(-9, 9), r.randint(-9, 9))
        return 'ffi.new("%s", {%s})' % (t, ", ".join(self.number(f) for f in self.structs[t]))

    def show(self, t, e):
        """C statements which print expression e of type t."""
        if t in FORMAT:
            return 'O("%s ", %s%s); ' % (FORMAT[t], "(long long)" if "64" in t else "", e)
        if t in VECTORS:
            ft, n = VECTORS[t]
            return "".join('O("%s ", %s[%d]); ' % (FORMAT[ft], e, k) for k in range(n))
        if t in COMPLEX:
            f, s = FORMAT[COMPLEX[t]], "f" if t == "cf" else ""
            return 'O("%s,%s ", creal%s(%s), cimag%s(%s)); ' % (f, f, s, e, s, e)
        return "".join(self.show(f, "%s.f%d" % (e, j)) for j, f in enumerate(self.structs[t]))

    def result(self, t):
        """C statements which set r of type t."""
        if t in FORMAT:
            return "r = %s;" % self.r.choice(["0", "1", "(%s)100.25" % t])
        if t in VECTORS:
            return " ".join("r[%d] = %g;" % (k, k*2.5+1) for k in range(VECTORS[t][1]))
        if t in COMPLEX:
            return "((%s *)&r)[0] = 1; ((%s *)&r)[1] = 3.5;" % (COMPLEX[t], COMPLEX[t])
        return " ".join("r.f%d = %d;" % (j, j*4+1) for j in range(len(self.structs[t])))

    def lua_show(self, t, e):
        """Lua expression list which describes e of type t."""
        if t in FORMAT:
            return e
        if t in VECTORS:
            return ", ".join("%s[%d]" % (e, k) for k in range(VECTORS[t][1]))
        if t in COMPLEX:
            return "%s.re, %s.im" % (e, e)
        return ", ".join("%s.f%d" % (e, j) for j in range(len(self.structs[t])))

    def function(self, ret, name, params, body):
        self.c.append("%s %s(%s) { %s }" % (ret, name, params, body))
        self.decl.append("%s %s(%s);" % (ret, name, params))

    def call(self, i):
        r = self.r
        pool = self.types if r.random() < 0.6 else SCALARS
        args = [r.choice(pool) for _ in range(r.choice([0, 1, 2, 3, 4, 6, 8, 10, 14, 18]))]
        ret = r.choice(self.types)
        params = ", ".join("%s a%d" % (t, j) for j, t in enumerate(args)) or "void"
        body = "".join(self.show(t, "a%d" % j) for j, t in enumerate(args))
        self.function(ret, "f%d" % i, params,
                      "%s r; memset(&r, 0, sizeof(r)); %s%s return r;" % (ret, body, self.result(ret)))
        for _ in range(3):  # The way to pass the arguments is cached.
            self.lua.append('P("f%d", pcall(function() local r = C.f%d(%s) return ffi.string(C.out()), %s end))' %
                            (i, i, ", ".join(self.value(t) for t in args), self.lua_show(ret, "r")))

    def callback(self, i):
        r = self.r  # Callbacks only support scalar types.
        args = [r.choice(SCALARS) for _ in range(r.choice([0, 1, 3, 5, 7, 9, 12, 15]))]
        ret = r.choice(SCALARS)
        params = ", ".join(args) or "void"
        cargs = ", ".join("(%s)%s" % (t, r.choice(["-7" if t[0] not in "u" else "7", "100", "0.5", "1"]))
                          for t in args)
        self.function(ret, "c%d" % i, "%s (*cb)(%s)" % (ret, params),
                      "%s v = cb(%s); %sreturn v;" % (ret, cargs, self.show(ret, "v")))
        self.lua.append("do local s; local cb = ffi.cast(\"%s (*)(%s)\", function(...) s = args(...) return %s end) "
                        'P("c%d", pcall(function() local v = C.c%d(cb) return s, ffi.string(C.out()), v end)) '
                        "cb:free() end" % (ret, params, self.number(ret), i, i))

    def vararg(self, i):
        r = self.r
        args = [r.choice(list(VARARGS)) for _ in range(r.choice([1, 3, 6, 9, 12]))]
        body = "".join('O("%s ", va_arg(l, %s)); ' % (VARARGS[t], t) for t in args)
        self.function("int", "va%d" % i, "int n, ...",
                      "va_list l; va_start(l, n); %sva_end(l); return n;" % body)
        values = {
            "int": lambda: 'ffi.new("int", %d)' % r.randint(-999, 999),
            "double": lambda: repr(r.uniform(-9, 9)),
            "long long": lambda: "%dLL" % r.randint(-10**12, 10**12),
            "const char *": lambda: '"s%d"' % r.randint(0, 99),
        }
        self.lua.append('P("va%d", pcall(function() local r = C.va%d(%d, %s) return ffi.string(C.out()), r end))' %
                        (i, i, len(args), ", ".join(values[t]() for t in args)))

    def write(self, dir):
        for i in range(CALLS):
            self.call(i)
            self.callback(i)
            self.vararg(i)
        types = TYPEDEFS + "".join(
            "typedef struct { %s } %s;\n" % (" ".join("%s f%d;" % (t, j) for j, t in enumerate(f)), n)
            for n, f in self.structs.items())
        with open(dir + "/t.c", "w") as f:
            f.write(C_HEADER + types + C_BUFFER + "\n".join(self.c) + "\n")
        with open(dir + "/t.lua", "w") as f:
            f.write(LUA_HEADER + "ffi.cdef[[\n" + types + "const char *out(void);\n" + "\n".join(self.decl) +
                    '\n]]\nlocal C = ffi.load("./t.so")\n' +
                    "\n".join("do %s end" % s for s in self.lua) + "\n")


if __name__ == "__main__":
    Gen(int(sys.argv[1])).write(sys.argv[2])

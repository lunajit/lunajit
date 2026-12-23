local ffi = require("ffi")
ffi.cdef[[int t_cxx(int (*cb)(int), int n); int t_cxxstat(void);]]
local ok, err = pcall(ffi.C.t_cxx, function() error("x", 0) end, 1)
assert(not ok and err == "x")
assert(ffi.C.t_cxxstat() == 10)  -- destructors*10 + catches
print("cxx: ok")

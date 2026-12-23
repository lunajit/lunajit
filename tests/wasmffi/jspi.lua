local ffi = require("ffi")
ffi.cdef[[int t_sleep(int ms); int t_call(int (*cb)(int), int n);]]
local C = ffi.C
assert(C.t_sleep(20) == 20)
assert(C.t_call(function(n) return C.t_sleep(n) end, 5) == 6)
local ok, err = pcall(C.t_call, function(n) C.t_sleep(n) error("boom", 0) end, 5)
assert(not ok and err == "boom")
print("jspi: ok")

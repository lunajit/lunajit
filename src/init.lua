local lj = require("lj.api")

local L = lj.new()

L:globals().print = print
L:globals().type = type
L:globals().tostring = tostring
L:globals().tonumber = tonumber
L:globals().pairs = pairs
L:globals().ipairs = ipairs
L:globals().next = next
L:globals().math = math
L:globals().string = string
L:globals().table = table
L:globals().error = error
L:globals().pcall = pcall
L:globals().xpcall = xpcall
L:globals().select = select
L:globals().unpack = unpack
L:globals().setmetatable = setmetatable
L:globals().getmetatable = getmetatable
L:globals().rawget = rawget
L:globals().rawset = rawset
L:globals().rawequal = rawequal
L:globals().rawlen = rawlen

print("Result:", L:dostring("local x = 1 + 2 * 3; return x"))

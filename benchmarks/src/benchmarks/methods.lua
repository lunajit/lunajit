-- Method calls through a metatable: __index chains and self calls.
local Point = {}
Point.__index = Point
function Point.new(x, y) return setmetatable({ x = x, y = y }, Point) end
function Point:add(o) return Point.new(self.x + o.x, self.y + o.y) end
function Point:dot(o) return self.x * o.x + self.y * o.y end

local p = Point.new(1, 2)
local q = Point.new(3, 4)
local acc = 0
for i = 1, 500000 do
    acc = acc + p:add(q):dot(q)
end
print(acc)

-- The compiler bundle is loaded on demand -- the first loadstring() pulls it
-- in.  By then user code may already have shadowed math.floor and math.ceil,
-- so the bundle must capture the unshadowed libc functions the standard
-- library stashed as package.loaded["lj.rawmath"], never the globals.

local test = require("lde-test")
local vm   = require("tests.support.vm")

local out = vm.out

test.it("loadstring ignores shadowed math.floor/math.ceil", function()
	test.equal(out([==[
		local realFloor, realCeil = math.floor, math.ceil
		local ok, err = pcall(function()
			math.floor = function() return 999 end
			math.ceil = function() return 999 end
			print(math.floor(1.5))                     -- the shadow is live
			local f = loadstring("return 1 + 2 * 3")    -- loads the compiler
			print(f())
		end)
		math.floor, math.ceil = realFloor, realCeil
		if not ok then error(err) end
	]==]), "999\n7")
end)

test.it("a shadowed math.floor that raises does not leak into the bundles", function()
	test.equal(out([==[
		local realFloor, realCeil = math.floor, math.ceil
		local ok, err = pcall(function()
			math.floor = function() error("shadowed floor was called") end
			math.ceil = function() error("shadowed ceil was called") end
			local f = loadstring("return 10 // 4")
			print(f())
		end)
		math.floor, math.ceil = realFloor, realCeil
		if not ok then error(err) end
	]==]), "2")
end)

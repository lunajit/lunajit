-- RBO -> JIT instruction objects: operand fields, labels, jump targets.
-- Kept out of init.lua so the emitter stays inside its line budget.
local function run(J, SPEC, newLabel, fail)
		local rbo = J.rbo
		local code = rbo.code
		local nwords = #code
		if type(code) ~= "table" or nwords == 0 then fail("bad rbo code") end
		local ins, labByPos, labByRpc = {}, {}, {}
		local i = 1
		while i <= nwords do
			local w = code[i]
			if type(w) ~= "number" then fail("bad rbo word") end
			local spec = SPEC[w & 0xFF]
			if not spec then fail("bad rbo opcode at " .. (i - 1)) end
			local o = { w = w, spec = spec, name = spec.name, pos = i, rpc = i - 1,
				a = (w >> 8) & 0xFF, hint = rbo.hint[i] or 0 }
			if spec.ad then o.d = (w >> 16) & 0xFFFF
			else o.b = (w >> 16) & 0xFF; o.c = (w >> 24) & 0xFF end
			if spec.flags.wide then
				o.payload = code[i + 1]
				if type(o.payload) ~= "number" then fail("truncated wide op") end
			end
			local lab = newLabel("p" .. (i - 1))
			o.lab = lab
			labByPos[i] = lab
			labByRpc[i - 1] = lab
			ins[#ins + 1] = o
			i = i + (spec.flags.wide and 2 or 1)
		end
		J.ins, J.labByPos, J.labByRpc, J.code, J.nwords = ins, labByPos, labByRpc, code, nwords
		local byPos = {}
		for _, o in ipairs(ins) do byPos[o.pos] = o end
		for _, o in ipairs(ins) do
			if o.spec.c == "jmp" and o.name ~= "LOOP" then
				local lab = labByPos[o.pos + 1 + (o.d - 0x8000)]
				if not lab then fail("jump target out of range at rbo pc " .. o.rpc) end
				o.target = lab
			end
			if o.spec.flags.pairjmp then
				local j = byPos[o.pos + 1]
				if not j or j.name ~= "JMP" or not labByPos[o.pos + 2] then
					fail("compare without JMP at rbo pc " .. o.rpc)
				end
				o.jmp = j
			end
		end
end
return { run = run }

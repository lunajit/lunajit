local util = require("lj.util")

---@param node Node
local function display(node)
	if node.type == "ident" then
		return node.value
	elseif node.type == "bool" or node.type == "number" then
		return tostring(node.value)
	elseif node.type == "string" then
		local esc = node.value:gsub("\\", "\\\\"):gsub("\n", "\\n"):gsub("\t", "\\t"):gsub("\r", "\\r"):gsub('"', '\\"')
		return '"' .. esc .. '"'
	elseif node.type == "break" then
		return "break"
	elseif node.type == "goto" then
		return "goto " .. node.label
	elseif node.type == "label" then
		return "::" .. node.label .. "::"
	elseif node.type == "block" then
		local out = {}
		for _, stmt in ipairs(node.body) do
			out[#out + 1] = display(stmt)
		end

		return table.concat(out, "\n")
	elseif node.type == "if" then
		local indent = function(s)
			return s:gsub("\n", "\n\t")
		end
		local out = string.format("if %s then\n\t%s", display(node.cond), indent(display(node.body)))
		for _, eif in ipairs(node.elseifs) do
			local ebody = indent(display(eif.body))
			if eif.cond then
				out = out .. string.format("\nelseif %s then\n\t%s", display(eif.cond), ebody)
			else
				out = out .. string.format("\nelse\n\t%s", ebody)
			end
		end
		return out .. "\nend"
	elseif node.type == "while" then
		local body = display(node.body):gsub("\n", "\n\t")
		return string.format("while %s do\n\t%s\nend", display(node.cond), body)
	elseif node.type == "local" then
		local names = {}
		for _, v in ipairs(node.vars) do names[#names + 1] = v.value end
		if #node.exprs == 0 then
			return "local " .. table.concat(names, ", ")
		end
		local exprs = util.map(node.exprs, display)
		return string.format("local %s = %s", table.concat(names, ", "), table.concat(exprs, ", "))
	elseif node.type == "assign" then
		if #node.exprs == 1 and node.exprs[1].type == "func" and #node.vars == 1 and node.vars[1].type == "ident" then
			local f = node.exprs[1]
			local parts = {}
			for _, p in ipairs(f.params) do parts[#parts + 1] = p end
			if f.vararg then parts[#parts + 1] = "..." end
			local body = display(f.body):gsub("\n", "\n\t")
			return string.format("function %s(%s)\n\t%s\nend", node.vars[1].value, table.concat(parts, ", "), body)
		end
		local vars = util.map(node.vars, display)
		local exprs = util.map(node.exprs, display)
		return string.format("%s = %s", table.concat(vars, ", "), table.concat(exprs, ", "))
	elseif node.type == "nil" then
		return "nil"
	elseif node.type == "vararg" then
		return "..."
	elseif node.type == "return" then
		if #node.exprs == 0 then
			return "return"
		end
		local exprs = util.map(node.exprs, display)
		return "return " .. table.concat(exprs, ", ")
	elseif node.type == "repeat" then
		local body = display(node.body):gsub("\n", "\n\t")
		return string.format("repeat\n\t%s\nuntil %s", body, display(node.cond))
	elseif node.type == "ifor" then
		local body = display(node.body):gsub("\n", "\n\t")
		local header = string.format("for %s = %s, %s", node.idents[1], display(node.start), display(node.finish))
		if node.step then
			header = header .. ", " .. display(node.step)
		end
		return string.format("%s do\n\t%s\nend", header, body)
	elseif node.type == "tfor" then
		local body = display(node.body):gsub("\n", "\n\t")
		local exprs = util.map(node.exprs, display)
		local header = string.format("for %s in %s", table.concat(node.idents, ", "), table.concat(exprs, ", "))
		return string.format("%s do\n\t%s\nend", header, body)
	elseif node.type == "table" then
		local out = {}
		for _, f in ipairs(node.fields) do
			if f.key then
				out[#out + 1] = string.format("[%s] = %s", display(f.key), display(f.value))
			elseif f.name then
				out[#out + 1] = string.format("%s = %s", f.name, display(f.value))
			else
				out[#out + 1] = display(f.value)
			end
		end
		return "{" .. table.concat(out, ", ") .. "}"
	elseif node.type == "func" then
		local parts = {}
		for _, p in ipairs(node.params) do parts[#parts + 1] = p end
		if node.vararg then parts[#parts + 1] = "..." end
		local body = display(node.body):gsub("\n", "\n\t")
		return string.format("function(%s)\n\t%s\nend", table.concat(parts, ", "), body)
	elseif node.type == "dot" then
		return display(node.prefix) .. "." .. node.field
	elseif node.type == "index" then
		return display(node.prefix) .. "[" .. display(node.key) .. "]"
	elseif node.type == "call" then
		local args = util.map(node.args, display)
		if node.method then
			return display(node.prefix) .. ":" .. node.method .. "(" .. table.concat(args, ", ") .. ")"
		end
		return display(node.prefix) .. "(" .. table.concat(args, ", ") .. ")"
	elseif node.type == "not" then
		return "not " .. display(node.rhs)
	elseif node.type == "unm" then
		return "-" .. display(node.rhs)
	elseif node.type == "len" then
		return "#" .. display(node.rhs)
	end

	error("unexpected node type: " .. node.type)
end

return display

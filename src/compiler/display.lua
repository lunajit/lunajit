local util = require("lj.util")

---@param node Node
local function display(node)
	if node.type == "ident" then
		return node.value
	elseif node.type == "bool" or node.type == "number" then
		return tostring(node.value)
	elseif node.type == "string" then
		return node.value
	elseif node.type == "break" then
		return "break"
	elseif node.type == "goto" then
		return "goto " .. node.label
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
		local exprs = util.map(node.exprs, display)
		return string.format("local %s = %s", table.concat(node.idents, ", "), table.concat(exprs, ", "))
	elseif node.type == "assign" then
		local exprs = util.map(node.exprs, display)
		return string.format("%s = %s", table.concat(node.idents, ", "), table.concat(exprs, ", "))
	end

	error("unexpected node type: " .. node.type)
end

return display

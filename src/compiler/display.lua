local util = require("lj.util")
local sub = string.sub
local concat = table.concat

---@param s string
---@return string
local function indent(s)
	local out = {}
	for i = 1, #s do
		local c = sub(s, i, i)
		out[#out + 1] = c
		if c == "\n" then out[#out + 1] = "\t" end
	end
	return concat(out)
end

---@param funcNode Node.Func
---@return string
local function paramsStr(funcNode)
	local parts = {}
	for _, p in ipairs(funcNode.params) do parts[#parts + 1] = p end
	if funcNode.vararg then
		if funcNode.varargName then
			parts[#parts + 1] = "..." .. funcNode.varargName
		else
			parts[#parts + 1] = "..."
		end
	end
	return table.concat(parts, ", ")
end

---@param node Node
---@return string
local function display(node)
	if node.type == "ident" then
		return node.value
	elseif node.type == "bool" or node.type == "number" then
		return tostring(node.value)
	elseif node.type == "string" then
		local esc = {}
		for i = 1, #node.value do
			local c = sub(node.value, i, i)
			if c == "\\" then
				esc[#esc + 1] = "\\\\"
			elseif c == "\n" then
				esc[#esc + 1] = "\\n"
			elseif c == "\t" then
				esc[#esc + 1] = "\\t"
			elseif c == "\r" then
				esc[#esc + 1] = "\\r"
			elseif c == '"' then
				esc[#esc + 1] = '\\"'
			else
				esc[#esc + 1] = c
			end
		end
		return '"' .. concat(esc) .. '"'
	elseif node.type == "break" then
		return "break"
	elseif node.type == "continue" then
		return "continue"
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
		return string.format("while %s do\n\t%s\nend", display(node.cond), indent(display(node.body)))
	elseif node.type == "local" then
		local prefix = node.isConst and "const " or "local "
		local names = {}
		for _, v in ipairs(node.vars) do names[#names + 1] = v.value end
		if #node.exprs == 0 then
			return prefix .. table.concat(names, ", ")
		end
		local exprs = util.map(node.exprs, display)
		return string.format(prefix .. "%s = %s", table.concat(names, ", "), table.concat(exprs, ", "))
	elseif node.type == "assign" then
		if #node.exprs == 1 and node.exprs[1].type == "func" and #node.vars == 1 and node.vars[1].type == "ident" then
			local f = node.exprs[1]
			return string.format("function %s(%s)\n\t%s\nend", node.vars[1].value, paramsStr(f), indent(display(f.body)))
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
		return string.format("repeat\n\t%s\nuntil %s", indent(display(node.body)), display(node.cond))
	elseif node.type == "ifor" then
		local header = string.format("for %s = %s, %s", node.idents[1], display(node.start), display(node.finish))
		if node.step then
			header = header .. ", " .. display(node.step)
		end
		return string.format("%s do\n\t%s\nend", header, indent(display(node.body)))
	elseif node.type == "tfor" then
		local exprs = util.map(node.exprs, display)
		local header = string.format("for %s in %s", table.concat(node.idents, ", "), table.concat(exprs, ", "))
		return string.format("%s do\n\t%s\nend", header, indent(display(node.body)))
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
		return string.format("function(%s)\n\t%s\nend", paramsStr(node), indent(display(node.body)))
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
	elseif node.lhs and node.rhs then
		return display(node.lhs) .. " " .. node.type .. " " .. display(node.rhs)
	elseif node.type == "?:" then
		return "(" .. display(node.cond) .. " ? " .. display(node.consequent) .. " : " .. display(node.alternate) .. ")"
	elseif node.type == "bnot" then
		return "~" .. display(node.rhs)
	elseif node.type == "??" then
		return display(node.lhs) .. " ?? " .. display(node.rhs)
	elseif node.type == "safedot" then
		return display(node.prefix) .. "?." .. node.field
	elseif node.type == "safeindex" then
		return display(node.prefix) .. "?.[" .. display(node.key) .. "]"
	elseif node.type == "safecall" then
		local args = util.map(node.args, display)
		if node.method then
			return display(node.prefix) .. "?.:" .. node.method .. "?.( " .. table.concat(args, ", ") .. ")"
		end
		return display(node.prefix) .. "?.( " .. table.concat(args, ", ") .. ")"
	end

	error("unexpected node type: " .. node.type)
end

return display

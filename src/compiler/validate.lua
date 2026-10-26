---@param outer table<string, boolean>
---@param inner table<string, boolean>
---@return table<string, boolean>
local function mergeLabels(outer, inner)
	local merged = {}
	for name in pairs(outer) do merged[name] = true end
	for name in pairs(inner) do merged[name] = true end
	return merged
end

---@param stmts Node[]
---@param enclosingLabels table<string, boolean>
---@param enclosingLabelNames table<string, boolean>
---@param params string[]|nil
---@return table<string, boolean>
local function validateStmts(stmts, enclosingLabels, enclosingLabelNames, params)
	local labelNames = {}
	for i = 1, #stmts do
		local stmt = stmts[i]
		if stmt.type == "label" then
			labelNames[stmt.label] = true
		end
	end

	local labels = {}
	--- Gotos that reach no label yet, with the locals they would skip.
	local pendingGotos = {}

	local function trackForwardGoto(name)
		if pendingGotos[name] then return end
		local localsSeen = {}
		if params then
			for i = 1, #params do
				localsSeen[params[i]] = true
			end
		end
		pendingGotos[name] = { localsSeen = localsSeen }
	end

	local function recurse(body, nestedParams)
		local mergedLabels = mergeLabels(enclosingLabels, labels)
		local mergedNames = enclosingLabelNames and mergeLabels(enclosingLabelNames, labelNames) or labelNames
		validateStmts(body, mergedLabels, mergedNames, nestedParams)
	end

	for i = 1, #stmts do
		local stmt = stmts[i]
		if stmt.type == "label" then
			local name = stmt.label
			if labels[name] then
				error(string.format("duplicate label '%s'", name))
			end
			labels[name] = true

			local pending = pendingGotos[name]
			if pending then
				local firstSkipped = next(pending.localsSeen)
				if firstSkipped then
					error(string.format("'goto %s' jumps into the scope of local '%s'", name, firstSkipped))
				end
				pendingGotos[name] = nil
			end
		elseif stmt.type == "goto" then
			local name = stmt.label
			local inEnclosing = enclosingLabels[name] or (enclosingLabelNames and enclosingLabelNames[name])
			if not labels[name] and not inEnclosing then
				trackForwardGoto(name)
			end
		elseif stmt.type == "local" then
			for j = 1, #stmt.vars do
				local localName = stmt.vars[j].value
				for _, pending in pairs(pendingGotos) do
					pending.localsSeen[localName] = true
				end
			end
		elseif stmt.type == "if" then
			recurse(stmt.body.body)
			for j = 1, #stmt.elseifs do
				recurse(stmt.elseifs[j].body.body)
			end
		elseif stmt.type == "while" or stmt.type == "repeat" or stmt.type == "block" then
			recurse(stmt.type == "block" and stmt.body or stmt.body.body)
		elseif stmt.type == "ifor" or stmt.type == "tfor" then
			recurse(stmt.body.body, stmt.idents)
		elseif stmt.type == "func" then
			recurse(stmt.body.body, stmt.params)
		elseif stmt.type == "assign" then
			for j = 1, #stmt.exprs do
				local expr = stmt.exprs[j]
				if expr.type == "func" then
					recurse(expr.body.body, expr.params)
				end
			end
		end
	end

	for name in pairs(pendingGotos) do
		if labels[name] then
			error(string.format("'goto %s' jumps into the scope of a local", name))
		elseif not enclosingLabels[name] and not (enclosingLabelNames and enclosingLabelNames[name]) then
			error(string.format("no visible label '%s'", name))
		end
	end

	return labels
end

---@param node Node
---@return Node
local function validate(node)
	assert(node.type == "block", "validation root must be a block")
	validateStmts(node.body, {}, {})
	return node
end

return validate

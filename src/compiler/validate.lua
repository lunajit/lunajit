---@param a table<string, boolean>
---@param b table<string, boolean>
---@return table<string, boolean>
local function mergeLabels(a, b)
	local out = {}
	for k, v in pairs(a) do out[k] = v end
	for k, v in pairs(b) do out[k] = v end
	return out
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
	local pending = {}

	for i = 1, #stmts do
		local stmt = stmts[i]
		if stmt.type == "label" then
			local name = stmt.label
			if labels[name] then
				error(string.format("duplicate label '%s'", name))
			end
			labels[name] = true

			local p = pending[name]
			if p then
				local v = next(p.localsSeen)
				if v then
					error(string.format("'goto %s' jumps into the scope of local '%s'", name, v))
				end
				pending[name] = nil
			end
		elseif stmt.type == "goto" then
			local name = stmt.label
			-- Valid if: already defined in current scope, OR defined in enclosing scope
			-- (past or future), OR will be defined later in current scope.
			local inEnclosing = enclosingLabels[name] or (enclosingLabelNames and enclosingLabelNames[name])
			if not labels[name] and not inEnclosing and not labelNames[name] then
				-- Label not visible anywhere — track as pending error
				if not pending[name] then
					pending[name] = { localsSeen = {} }
					if params then
						for j = 1, #params do
							pending[name].localsSeen[params[j]] = true
						end
					end
				end
			elseif not labels[name] and not inEnclosing and labelNames[name] then
				-- Forward goto within same scope — track for local-jump check
				if not pending[name] then
					pending[name] = { localsSeen = {} }
					if params then
						for j = 1, #params do
							pending[name].localsSeen[params[j]] = true
						end
					end
				end
			end
		elseif stmt.type == "local" then
			for j = 1, #stmt.vars do
				local vName = stmt.vars[j].value
				for _, p in pairs(pending) do
					p.localsSeen[vName] = true
				end
			end
		elseif stmt.type == "if" then
			local mergedLabels = mergeLabels(enclosingLabels, labels)
			local mergedNames = enclosingLabelNames and mergeLabels(enclosingLabelNames, labelNames) or labelNames
			validateStmts(stmt.body.body, mergedLabels, mergedNames)
			for j = 1, #stmt.elseifs do
				validateStmts(stmt.elseifs[j].body.body, mergedLabels, mergedNames)
			end
		elseif stmt.type == "while" or stmt.type == "repeat" then
			local mergedLabels = mergeLabels(enclosingLabels, labels)
			local mergedNames = enclosingLabelNames and mergeLabels(enclosingLabelNames, labelNames) or labelNames
			validateStmts(stmt.body.body, mergedLabels, mergedNames)
		elseif stmt.type == "ifor" or stmt.type == "tfor" then
			local mergedLabels = mergeLabels(enclosingLabels, labels)
			local mergedNames = enclosingLabelNames and mergeLabels(enclosingLabelNames, labelNames) or labelNames
			validateStmts(stmt.body.body, mergedLabels, mergedNames, stmt.idents)
		elseif stmt.type == "func" then
			local mergedLabels = mergeLabels(enclosingLabels, labels)
			local mergedNames = enclosingLabelNames and mergeLabels(enclosingLabelNames, labelNames) or labelNames
			validateStmts(stmt.body.body, mergedLabels, mergedNames, stmt.params)
		elseif stmt.type == "block" then
			local mergedLabels = mergeLabels(enclosingLabels, labels)
			local mergedNames = enclosingLabelNames and mergeLabels(enclosingLabelNames, labelNames) or labelNames
			validateStmts(stmt.body, mergedLabels, mergedNames)
		elseif stmt.type == "assign" then
			for j = 1, #stmt.exprs do
				local expr = stmt.exprs[j]
				if expr.type == "func" then
					local mergedLabels = mergeLabels(enclosingLabels, labels)
					local mergedNames = enclosingLabelNames and mergeLabels(enclosingLabelNames, labelNames) or
						labelNames
					validateStmts(expr.body.body, mergedLabels, mergedNames, expr.params)
				end
			end
		end
	end

	for name, _ in pairs(pending) do
		if labels[name] or enclosingLabels[name] or (enclosingLabelNames and enclosingLabelNames[name]) then
			if labels[name] then
				error(string.format("'goto %s' jumps into the scope of a local", name))
			end
			-- else: label exists in enclosing scope, valid forward goto — handled by caller
		else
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

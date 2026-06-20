---@param a table<string, boolean>
---@param b table<string, boolean>
---@return table<string, boolean>
local function mergeLabels(a, b)
	local out = {}
	for k, v in pairs(a) do out[k] = v end
	for k, v in pairs(b) do out[k] = v end
	return out
end

local validateWithParams

---@param stmts Node[]
---@param enclosingLabels table<string, boolean>
---@return table<string, boolean>
local function validateStmts(stmts, enclosingLabels)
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
			if not labels[name] and not (enclosingLabels[name] and not labelNames[name]) then
				if not pending[name] then
					pending[name] = { localsSeen = {} }
				end
			end
		elseif stmt.type == "local" then
			for j = 1, #stmt.vars do
				local var = stmt.vars[j]
				local vName = var.value
				for _, p in pairs(pending) do
					p.localsSeen[vName] = true
				end
			end
		elseif stmt.type == "if" then
			local merged = mergeLabels(enclosingLabels, labels)
			validateStmts(stmt.body.body, merged)
			for j = 1, #stmt.elseifs do
				validateStmts(stmt.elseifs[j].body.body, merged)
			end
		elseif stmt.type == "while" then
			validateStmts(stmt.body.body, mergeLabels(enclosingLabels, labels))
		elseif stmt.type == "repeat" then
			validateStmts(stmt.body.body, mergeLabels(enclosingLabels, labels))
		elseif stmt.type == "ifor" then
			local merged = mergeLabels(enclosingLabels, labels)
			validateWithParams(stmt.body.body, merged, stmt.idents)
		elseif stmt.type == "tfor" then
			local merged = mergeLabels(enclosingLabels, labels)
			validateWithParams(stmt.body.body, merged, stmt.idents)
		elseif stmt.type == "func" then
			local merged = mergeLabels(enclosingLabels, labels)
			validateWithParams(stmt.body.body, merged, stmt.params)
		elseif stmt.type == "block" then
			validateStmts(stmt.body, mergeLabels(enclosingLabels, labels))
		elseif stmt.type == "assign" then
			for j = 1, #stmt.exprs do
				local expr = stmt.exprs[j]
				if expr.type == "func" then
					local merged = mergeLabels(enclosingLabels, labels)
					validateWithParams(expr.body.body, merged, expr.params)
				end
			end
		end
	end

	for name, _ in pairs(pending) do
		if labels[name] then
			error(string.format("'goto %s' jumps into the scope of a local", name))
		else
			error(string.format("no visible label '%s'", name))
		end
	end

	return labels
end

---@param stmts Node[]
---@param enclosingLabels table<string, boolean>
---@param params string[]
function validateWithParams(stmts, enclosingLabels, params)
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
			if not labels[name] and not (enclosingLabels[name] and not labelNames[name]) then
				if not pending[name] then
					pending[name] = { localsSeen = {} }
					for j = 1, #params do
						pending[name].localsSeen[params[j]] = true
					end
				end
			end
		elseif stmt.type == "local" then
			for j = 1, #stmt.vars do
				local var = stmt.vars[j]
				local vName = var.value
				for _, p in pairs(pending) do
					p.localsSeen[vName] = true
				end
			end
		elseif stmt.type == "if" then
			local merged = mergeLabels(enclosingLabels, labels)
			validateStmts(stmt.body.body, merged)
			for j = 1, #stmt.elseifs do
				validateStmts(stmt.elseifs[j].body.body, merged)
			end
		elseif stmt.type == "while" then
			validateStmts(stmt.body.body, mergeLabels(enclosingLabels, labels))
		elseif stmt.type == "repeat" then
			validateStmts(stmt.body.body, mergeLabels(enclosingLabels, labels))
		elseif stmt.type == "ifor" then
			local merged = mergeLabels(enclosingLabels, labels)
			validateWithParams(stmt.body.body, merged, stmt.idents)
		elseif stmt.type == "tfor" then
			local merged = mergeLabels(enclosingLabels, labels)
			validateWithParams(stmt.body.body, merged, stmt.idents)
		elseif stmt.type == "func" then
			local merged = mergeLabels(enclosingLabels, labels)
			validateWithParams(stmt.body.body, merged, stmt.params)
		elseif stmt.type == "block" then
			validateStmts(stmt.body, mergeLabels(enclosingLabels, labels))
		elseif stmt.type == "assign" then
			for j = 1, #stmt.exprs do
				local expr = stmt.exprs[j]
				if expr.type == "func" then
					local merged = mergeLabels(enclosingLabels, labels)
					validateWithParams(expr.body.body, merged, expr.params)
				end
			end
		end
	end

	for name, _ in pairs(pending) do
		if labels[name] then
			error(string.format("'goto %s' jumps into the scope of a local", name))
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
	validateStmts(node.body, {})
	return node
end

return validate

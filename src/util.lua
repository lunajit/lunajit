local util = {}

---@generic T, U
---@param tbl T[]
---@param fn fun(T): U
---@return U[]
function util.map(tbl, fn)
	local result = {}
	for i, v in ipairs(tbl) do
		result[i] = fn(v)
	end
	return result
end

return util

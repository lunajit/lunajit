---@alias Span { [1]: integer, [2]: integer }

local span = {}

---@param start integer
---@param finish integer
---@return Span
function span.new(start, finish)
	return { start, finish }
end

---@alias LineCol { line: integer, col: integer }

--- Binary searches source string to resolve span to line, col
---@param sp Span
---@param src string
---@return { start: LineCol, finish: LineCol }
function span.resolve(sp, src)
	-- Build array of line-start byte offsets
	local lines = { 1 }
	for i = 1, #src do
		if string.byte(src, i) == 10 then -- '\n'
			lines[#lines + 1] = i + 1
		end
	end
	lines[#lines + 1] = #src + 1 -- sentinel for last line

	---@param offset integer
	---@return LineCol
	local function resolveOffset(offset)
		local lo, hi = 1, #lines
		while lo < hi do
			local mid = math.floor((lo + hi) / 2)
			if lines[mid + 1] <= offset then
				lo = mid + 1
			else
				hi = mid
			end
		end
		return { line = lo, col = offset - lines[lo] + 1 }
	end

	return {
		start = resolveOffset(sp[1]),
		finish = resolveOffset(sp[2]),
	}
end

return span

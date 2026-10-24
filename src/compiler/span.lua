---@alias Span { [1]: integer, [2]: integer }

local span = {}

--- Line-start offsets per source string.
---@type table<string, integer[]>
local lineStartsBySrc = setmetatable({}, { __mode = "k" })

---@param start integer
---@param finish integer
---@return Span
function span.new(start, finish)
	return { start, finish }
end

---@alias LineCol { line: integer, col: integer }

--- Offsets are 1-based byte positions and `finish` is exclusive.
---@param start integer
---@param finish integer
---@param src string
---@return { start: LineCol, finish: LineCol }
function span.resolve(start, finish, src)
	local lineStarts = lineStartsBySrc[src]
	if not lineStarts then
		lineStarts = { 1 }
		for i = 1, #src do
			if string.byte(src, i) == 10 then
				lineStarts[#lineStarts + 1] = i + 1
			end
		end
		lineStarts[#lineStarts + 1] = #src + 1
		lineStartsBySrc[src] = lineStarts
	end

	local function resolveOffset(offset)
		local lo, hi = 1, #lineStarts
		while lo < hi do
			local mid = math.floor((lo + hi) / 2)
			if lineStarts[mid + 1] <= offset then
				lo = mid + 1
			else
				hi = mid
			end
		end
		return { line = lo, col = offset - lineStarts[lo] + 1 }
	end

	return {
		start = resolveOffset(start),
		finish = resolveOffset(finish),
	}
end

---@type table<string, integer[]>
span.lineStarts = setmetatable({}, { __mode = "k" })

return span

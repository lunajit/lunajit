---@alias Span { [1]: integer, [2]: integer }

local span = {}

-- Captured at load time from the table the standard library stashed before any
-- user code ran: user code can shadow math.floor while the compiler is running
-- (compiling source at run time), and the encoded bytes must not change.
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor, ceil = rawmath.floor, rawmath.ceil

--- Line-start offsets per source string, shared by every consumer (compiler
--- marks and diagnostics).  Weak-keyed, so an entry lives only as long as its
--- source string.  Exported as `span.lineStarts`, the one and only cache.
---@type table<string, integer[]>
local lineStartsBySrc = setmetatable({}, { __mode = "k" })
span.lineStarts = lineStartsBySrc

---@param start integer
---@param finish integer
---@return Span
function span.new(start, finish)
	return { start, finish }
end

---@alias LineCol { line: integer, col: integer }

--- Returns the cached line-start table for `src`, building it on first use.
---@param src string
---@return integer[]
local function lineStarts(src)
	local starts = lineStartsBySrc[src]
	if not starts then
		starts = { 1 }
		for i = 1, #src do
			if string.byte(src, i) == 10 then
				starts[#starts + 1] = i + 1
			end
		end
		starts[#starts + 1] = #src + 1
		lineStartsBySrc[src] = starts
	end
	return starts
end

--- Resolves one offset against an existing line-start table; no allocation.
---@param starts integer[]
---@param offset integer
---@return integer line, integer col
local function resolveOffset(starts, offset)
	local lo, hi = 1, #starts
	while lo < hi do
		local mid = floor((lo + hi) / 2)
		if starts[mid + 1] <= offset then
			lo = mid + 1
		else
			hi = mid
		end
	end
	return lo, offset - starts[lo] + 1
end

--- Offsets are 1-based byte positions.  Returns two numbers (line, col).
---@param offset integer
---@param src string
---@return integer line, integer col
function span.lineCol(offset, src)
	return resolveOffset(lineStarts(src), offset)
end

--- Offsets are 1-based byte positions and `finish` is exclusive.
---@param start integer
---@param finish integer
---@param src string
---@return { start: LineCol, finish: LineCol }
function span.resolve(start, finish, src)
	local starts = lineStarts(src)
	local startLine, startCol = resolveOffset(starts, start)
	local finishLine, finishCol = resolveOffset(starts, finish)
	return {
		start = { line = startLine, col = startCol },
		finish = { line = finishLine, col = finishCol },
	}
end

return span

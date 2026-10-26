-- bench — statistics for small sample sets.
--
-- Times are noisy and the sample count is deliberately small (default 9), so
-- the report leads with the median and the best run, and carries MAD and a
-- normal-approximation 95% interval only as a noise hint.

local M = {}

local function sorted(t)
	local s = {}
	for i = 1, #t do s[i] = t[i] end
	table.sort(s)
	return s
end

function M.median(t)
	local n = #t
	if n == 0 then return nil end
	local s = sorted(t)
	if n % 2 == 1 then return s[(n + 1) / 2] end
	return (s[n / 2] + s[n / 2 + 1]) / 2
end

function M.best(t)
	if #t == 0 then return nil end
	local b = t[1]
	for i = 2, #t do
		if t[i] < b then b = t[i] end
	end
	return b
end

function M.mean(t)
	if #t == 0 then return nil end
	local sum = 0
	for i = 1, #t do sum = sum + t[i] end
	return sum / #t
end

--- Sample standard deviation (n-1).  Returns 0 for a single sample.
function M.stdev(t)
	local n = #t
	if n < 2 then return 0 end
	local mean = M.mean(t)
	local sum = 0
	for i = 1, n do
		local d = t[i] - mean
		sum = sum + d * d
	end
	return math.sqrt(sum / (n - 1))
end

--- Median absolute deviation, unscaled (median(|x - median(x)|)).
function M.mad(t)
	local m = M.median(t)
	if m == nil then return nil end
	local dev = {}
	for i = 1, #t do dev[i] = math.abs(t[i] - m) end
	return M.median(dev) or 0
end

--- 95% confidence interval for the median, using the standard error of the
--- mean derived from the sample standard deviation.  Small n makes this a
--- hint, not a guarantee.
function M.ci95(t)
	local m = M.median(t)
	if m == nil then return nil end
	local n = #t
	if n < 2 then return { m, m } end
	local se = M.stdev(t) / math.sqrt(n)
	local half = 1.96 * se
	return { m - half, m + half }
end

function M.ratio(a, b)
	if a == nil or b == nil or b == 0 then return nil end
	return a / b
end

function M.summarize(samples)
	if samples == nil or #samples == 0 then return nil end
	return {
		median = M.median(samples),
		best = M.best(samples),
		mad = M.mad(samples),
		ci95 = M.ci95(samples),
	}
end

return M

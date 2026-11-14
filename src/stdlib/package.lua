local ffi = ...
package = {
	path = "./?.ljbc;./?/init.ljbc",
	loaded = { bit = bit, ffi = ffi, ["string.buffer"] = string.buffer },
	preload = {},
}

function loadfile(path)
	local image = io.readfile(path)
	if not image then return nil, "cannot open " .. path end
	return load(image, path)
end

function dofile(path)
	local chunk, message = loadfile(path)
	if not chunk then error(message) end
	return chunk()
end

--- Every candidate file for a module name, with LUA_PATH overriding
--- package.path when it is set and non-empty.
local function searchPaths(name)
	local modulePath = string.gsub(name, "%.", "/")
	local path = package.path
	local override = os.getenv and os.getenv("LUA_PATH")
	if override and override ~= "" then path = override end
	local paths = {}
	for template in string.gmatch(path, "[^;]+") do
		paths[#paths + 1] = string.gsub(template, "%?", modulePath)
	end
	return paths
end

function require(name)
	local cached = package.loaded[name]
	if cached ~= nil then return cached end

	local loader = package.preload[name]
	if not loader then
		local tried = {}
		for _, path in ipairs(searchPaths(name)) do
			local image = io.readfile(path)
			if image then
				local chunk, message = load(image, path)
				if not chunk then error("error loading module '" .. name .. "': " .. message) end
				loader = chunk
				break
			end
			tried[#tried + 1] = "no file '" .. path .. "'"
		end
		if not loader then
			error("module '" .. name .. "' not found:\n\t" .. table.concat(tried, "\n\t"))
		end
	end

	local result = loader(name)
	if result == nil then result = true end
	package.loaded[name] = result
	return result
end

local libc = ...

os = {}

local CLOCKS_PER_SEC = ffi.os == "windows" and 1000 or 1000000

-- clock/time return i64 cdata now that FFI integers are exact; the Lua os API
-- returns a number.
function os.clock() return tonumber(libc.clock()) / CLOCKS_PER_SEC end
function os.time() return tonumber(libc.time(nil)) end
function os.exit(code) libc.exit(code ?? 0) end

--- libc's getenv returns a NUL-terminated C string; the copy takes strlen's
--- length, since the value is not known to be NUL-free.
function os.getenv(name)
	local value = libc.getenv(name)
	if not value or value == 0 then return nil end
	return ffi.string(value, libc.strlen(value))
end

function os.remove(path) return libc.remove(path) == 0 end
function os.rename(from, to) return libc.rename(from, to) == 0 end

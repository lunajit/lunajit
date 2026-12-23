-- Sounds with the high-level API of miniaudio.
local ffi = require("ffi")
ffi.cdef[[
typedef struct ma_engine ma_engine;
size_t audio_enginesize(void);
int ma_engine_init(const void *config, ma_engine *engine);
int ma_engine_play_sound(ma_engine *engine, const char *path, void *group);
const char *ma_result_description(int result);
]]
local C = ffi.C
local mem, engine

local function check(res)
  if res ~= 0 then error("miniaudio: " .. ffi.string(C.ma_result_description(res)), 3) end
end

local audio = {}

-- Browsers only allow sound after a click or a key. So start at the first one.
function audio.play(path)
  if not engine then
    mem = ffi.new("double[?]", math.ceil(tonumber(C.audio_enginesize()) / 8))
    engine = ffi.cast("ma_engine *", mem)
    check(C.ma_engine_init(nil, engine))
  end
  check(C.ma_engine_play_sound(engine, path, nil))
end

return audio

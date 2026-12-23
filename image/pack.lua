-- Compress a stripped bytecode dump for src/compile/unpack.c, which describes the format:
--   luajit pack.lua in.bc out.img
-- or as a module: dofile("pack.lua")(dump) returns the image. The caller has to
-- store the size of the dump. The model must match src/compile/unpack.c exactly.
local bit = require("bit")
local band, bor, bxor, tobit = bit.band, bit.bor, bit.bxor, bit.tobit
local lshift, rshift, arshift = bit.lshift, bit.rshift, bit.arshift
local floor = math.floor

local OP, A, C, B, UPVAL, CONST, HEAD = 0, 1, 2, 3, 4, 5, 6

local CONTEXT = {
  [0] = 0x00,0x44,0x18,0x14,
  0x00,0x88,0x01,0x51,
  0x62,0x22,0x00,0x20,
  0x00,0x22,0x30,0x33,
  0x00,0x20,0x00,0x10,
  0x02,0x00,0x01,0x12,
  0x10,0x00,0x00,0x00
}
local OPCLASS = {
  [0] = 0x00,0x50,0x0a,0x00,0x00,0xa0,0xaa,0xaa,0x00,0x40,0x21,0x4c,0x42,0x54,0x04,0x04
}
local K1, K2, K3 = 0x9e3779b1, 0x2f0b4c47, 0x62ce9675

local function mul(a, b)  -- Low 32 bits of a product, signed.
  local hi = floor(a / 65536)
  return tobit(hi * b % 65536 * 65536 + (a - hi * 65536) * b)
end

local PROB = { [0] = 0 }
do
  local p = 0x80000000
  for i = 0, 1023 do
    local j = floor(p / 2 ^ 20)
    PROB[1024 + i] = j
    PROB[1024 - i] = 4096 - j
    p = p + floor(floor(p / 65536) * floor((2 ^ 32 - p) / 65536) / 64)
  end
end

local function pack(dump)
  local n = #dump
  local out = {}
  local byte = { [0] = dump:byte(1) }
  for i = 2, n do byte[i - 1] = dump:byte(i) end
  assert(dump:sub(1, 4) == "\27LJ\2" and band(byte[4], 2) ~= 0, "not a stripped bytecode dump")
  out[1] = dump:sub(5, 5)

  -- Range coder. Bytes are held back while a carry can still reach them.
  local low, range, cache, pending = 0, 2 ^ 24, nil, 0
  local function shift_low()
    if low < 0xff000000 or low >= 2 ^ 32 then
      local carry = low >= 2 ^ 32 and 1 or 0
      if cache then out[#out + 1] = string.char((cache + carry) % 256) end
      for _ = 1, pending do out[#out + 1] = string.char((255 + carry) % 256) end
      pending = 0
      cache = floor(low / 2 ^ 24) % 256
    else
      pending = pending + 1
    end
    low = low % 2 ^ 24 * 256
  end

  local weight = {}
  for i = 0, 3 * 8192 - 1 do weight[i] = 0 end
  local h0, h1, h2, h3
  local function code(add, y)
    while range < 2 ^ 23 do
      range = range * 256
      shift_low()
    end
    local s0 = rshift(h0 + add, 19)
    local s1 = rshift(h1 + add, 19) + 8192
    local s2 = rshift(h2 + add, 19) + 16384
    local sum = weight[s0] + weight[s1] + weight[s2]
    local p = PROB[band(rshift(sum, 5) + 1024, 2047)]
    assert(p > y - 1, "probability out of range")
    local bound = floor(range / 4096) * p
    if y == 1 then
      range = bound
    else
      low = low + bound
      range = range - bound
    end
    local err = y * 4096 - p
    for k = 1, 3 do
      local s = k == 1 and s0 or k == 2 and s1 or s2
      local t = weight[s]
      local r = band(t, 7)
      weight[s] = band(bor(t + band(arshift(err * (23 - 2 * r), 6), -8), 2 * r + 1), 65535)
    end
  end

  local last, pos = {}, {}
  for i = 0, 8191 do last[i] = 0 end
  local next_index = { [0] = 0, 0, 0, 0 }
  local kind, step, val, shift = HEAD, 0, 0, 0
  local rest, left, upvals, from, run = 0, 0, 0, 0, 0

  for i = 5, n - 1 do
    local c = byte[i]
    byte[i] = 0
    local function context(j)
      local d = CONTEXT[kind * 4 + j]
      return mul((kind * 8 + step) * 65536 + byte[i - rshift(d, 4)] * 256 + byte[i - band(d, 15)], K1)
    end
    h0, h1, h2 = context(0), context(1), context(2)
    local slot = rshift(context(3), 19)
    local cls, base = 0, 0
    if kind == A then
      base = byte[i - 4]
    elseif kind == C then
      local op = byte[i - 2]
      if op < 64 then cls = band(rshift(OPCLASS[rshift(op, 2)], band(op, 3) * 2), 3) end
      base = cls ~= 0 and next_index[cls] or byte[i - 1]
    end
    local guess, src = base + last[slot], cls
    if run >= 3 then guess, src = byte[from], run end
    guess = band(guess, 255)

    local old = h0
    h0 = mul(src * 8 + kind, K2)
    code(mul(guess, K3), c == guess and 1 or 0)
    if c ~= guess then
      h0 = old
      local m, first = 1, 7
      if kind == OP then
        assert(c < 128, "bad opcode")
        m, first = 2, 6
      end
      local v = cls ~= 0 and c - base or c
      for b = first, 0, -1 do
        local y = band(rshift(v, b), 1)
        code(lshift(m, 19), y)
        m = m * 2 + y
      end
    end
    byte[i] = c
    last[slot] = band(c - base, 255)

    if run > 0 and byte[from] == c then
      from = from + 1
      if run < 4 then run = run + 1 end
    else
      run = 0
    end
    local key = rshift(mul(byte[i - 1] * 256 + c, K1), 21)
    local at = pos[key]
    if run == 0 and at and at ~= 0 then from, run = at, 1 end
    pos[key] = (i + 1) % 65536

    if step > 0 then rest = tobit(rest - 1) end
    if step > 0 and rest == 0 then
      step, kind = 0, HEAD
    elseif kind == HEAD then
      val = tobit(val + lshift(band(c, 127), band(shift, 31)))
      shift = shift + 7
      if c < 128 or (step >= 1 and step <= 4) then
        if step == 0 then
          rest = val
          next_index[1], next_index[2], next_index[3] = 0, 0, 0
        elseif step == 4 then
          upvals = val * 2
        elseif step == 7 then
          left = val
          kind = OP
        end
        step = step + 1
        val, shift = 0, 0
      end
    elseif kind <= B then
      if kind == C and c >= next_index[cls] then next_index[cls] = (c + 1) % 256 end
      kind = kind + 1
      if kind > B then
        left = tobit(left - 1)
        if left ~= 0 then kind = OP elseif upvals == 0 then kind = CONST end
      end
    elseif kind == UPVAL then
      upvals = upvals - 1
      if upvals == 0 then kind = CONST end
    end
  end

  -- End with a value whose last byte is zero, and leave that out.
  low = floor((low + 255) / 256) * 256
  shift_low()
  shift_low()
  shift_low()
  shift_low()
  -- The first byte of the range coder is always zero, and not stored either.
  table.remove(out, 2)
  return table.concat(out)
end

if arg and arg[0] and arg[0]:find("pack%.lua$") and arg[1] then
  local f = assert(io.open(arg[1], "rb"))
  local dump = f:read("*a")
  f:close()
  local image = pack(dump)
  f = assert(io.open(arg[2], "wb"))
  f:write(image)
  f:close()
  print(("%s: %d -> %d bytes"):format(arg[1], #dump, #image))
end
return pack

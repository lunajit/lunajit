-- The smallest program: one triangle.
local ffi = require("ffi")
local web = require("web")
local wgpu = require("webgpu")
local gpu = require("gpu")
local C = ffi.C

local dev = gpu.open()
local pipeline = dev:pipeline([[
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  let p = array(vec2f(0, 0.7), vec2f(-0.7, -0.6), vec2f(0.7, -0.6));
  return vec4f(p[i], 0, 1);
}
@fragment fn fs() -> @location(0) vec4f { return vec4f(1, 0.5, 0.1, 1); }
]])

local running = true
while running do
  web.poll()
  for name, e in web.events() do
    if name == "resize" then dev:resize(e.x, e.y) end
  end
  dev:frame(function(pass)
    C.wgpuRenderPassEncoderSetPipeline(pass, pipeline)
    C.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0)
  end)
end

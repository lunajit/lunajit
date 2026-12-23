-- A few helpers for WebGPU, written with nothing but ffi.C.
local ffi = require("ffi")
local web = require("web")
local wgpu = require("webgpu")
local C = ffi.C
local new = wgpu.new

local gpu = {}
local Device = {}
Device.__index = Device

-- The message of a callback is a pointer to a string view.
local function str(v) return v.data ~= nil and ffi.string(v.data, v.length) or "" end

-- Start an asynchronous request and wait in the main loop for the result.
local function wait(name, start)
  local done, result, message
  local cb = ffi.cast(name .. "Callback", function(status, obj, msg)
    done, result, message = true, obj, str(msg)
  end)
  start(new(name .. "CallbackInfo", { mode = C.WGPUCallbackMode_AllowSpontaneous, callback = cb }))
  while not done do web.poll() end
  cb:free()
  if result == nil then error(name:match("Request(%w+)") .. " not available: " .. message, 0) end
  return result
end

function gpu.open()
  local instance = C.wgpuCreateInstance(nil)
  local options = new("WGPURequestAdapterOptions")
  local adapter = wait("WGPURequestAdapter", function(info)
    C.wgpuInstanceRequestAdapter(instance, options, info)
  end)
  local desc = new("WGPUDeviceDescriptor")
  desc.uncapturedErrorCallbackInfo.callback = function(device, type, msg)
    error("WebGPU: " .. str(msg), 0)
  end
  local device = wait("WGPURequestDevice", function(info)
    C.wgpuAdapterRequestDevice(adapter, desc, info)
  end)

  local selector = "#canvas"
  local source = new("WGPUEmscriptenSurfaceSourceCanvasHTMLSelector", { selector = selector })
  local surface = C.wgpuInstanceCreateSurface(instance,
    new("WGPUSurfaceDescriptor", { nextInChain = source.chain }))
  local caps = new("WGPUSurfaceCapabilities")
  C.wgpuSurfaceGetCapabilities(surface, adapter, caps)
  local format = caps.formats[0]  -- The preferred one.
  C.wgpuSurfaceCapabilitiesFreeMembers(caps)
  local self = setmetatable({
    device = device, queue = C.wgpuDeviceGetQueue(device), surface = surface,
    format = format,
    color = { 0.05, 0.06, 0.1, 1 },
  }, Device)
  self:resize(web.size())
  return self
end

function Device:resize(width, height)
  if width < 1 or height < 1 then return end
  self.width, self.height = width, height
  C.wgpuSurfaceConfigure(self.surface, new("WGPUSurfaceConfiguration", {
    device = self.device, format = self.format, width = width, height = height,
    usage = wgpu.WGPUTextureUsage_RenderAttachment,
  }))
end

--- Create a render pipeline. attrs: vertex attributes, stride: bytes per instance.
function Device:pipeline(code, attrs, stride)
  local source = new("WGPUShaderSourceWGSL", { code = code })
  local module = C.wgpuDeviceCreateShaderModule(self.device,
    new("WGPUShaderModuleDescriptor", { nextInChain = source.chain }))
  local target = new("WGPUColorTargetState", { format = self.format })
  local fragment = new("WGPUFragmentState", {
    module = module, entryPoint = "fs", targetCount = 1, targets = target })
  local desc = new("WGPURenderPipelineDescriptor", { fragment = fragment })
  desc.vertex.module = module
  local vs = "vs"
  desc.vertex.entryPoint = wgpu.str(vs)
  local attributes, buffer
  if attrs then
    attributes = ffi.new("WGPUVertexAttribute[?]", #attrs)
    for i, a in ipairs(attrs) do
      attributes[i-1] = new("WGPUVertexAttribute",
        { format = a[1], offset = a[2], shaderLocation = i - 1 })
    end
    buffer = new("WGPUVertexBufferLayout", { stepMode = C.WGPUVertexStepMode_Instance,
      arrayStride = stride, attributeCount = #attrs, attributes = attributes })
    desc.vertex.bufferCount, desc.vertex.buffers = 1, buffer
  end
  desc.primitive.topology = C.WGPUPrimitiveTopology_TriangleList
  local pipeline = C.wgpuDeviceCreateRenderPipeline(self.device, desc)
  C.wgpuShaderModuleRelease(module)
  return pipeline
end

function Device:buffer(size, usage)
  return C.wgpuDeviceCreateBuffer(self.device, new("WGPUBufferDescriptor", {
    size = size, usage = bit.bor(usage, wgpu.WGPUBufferUsage_CopyDst) }))
end

--- Bind group 0 of a pipeline with a single uniform buffer.
function Device:bindgroup(pipeline, buffer, size)
  local layout = C.wgpuRenderPipelineGetBindGroupLayout(pipeline, 0)
  local entry = new("WGPUBindGroupEntry", { binding = 0, buffer = buffer, size = size })
  local group = C.wgpuDeviceCreateBindGroup(self.device,
    new("WGPUBindGroupDescriptor", { layout = layout, entryCount = 1, entries = entry }))
  C.wgpuBindGroupLayoutRelease(layout)
  return group
end

-- These are reused for every frame.
local texture = ffi.new("WGPUSurfaceTexture")
local commands = ffi.new("WGPUCommandBuffer[1]")

--- Draw a frame. The browser shows it at the next poll().
function Device:frame(draw)
  local att, pass = self.att, self.pass
  if not att then
    att = new("WGPURenderPassColorAttachment", { loadOp = C.WGPULoadOp_Clear,
      storeOp = C.WGPUStoreOp_Store, clearValue = self.color })
    pass = new("WGPURenderPassDescriptor", { colorAttachmentCount = 1, colorAttachments = att })
    self.att, self.pass = att, pass
  end
  C.wgpuSurfaceGetCurrentTexture(self.surface, texture)
  if texture.texture == nil then return end
  local view = C.wgpuTextureCreateView(texture.texture, nil)
  att.view = view
  local encoder = C.wgpuDeviceCreateCommandEncoder(self.device, nil)
  local rp = C.wgpuCommandEncoderBeginRenderPass(encoder, pass)
  draw(rp)
  C.wgpuRenderPassEncoderEnd(rp)
  commands[0] = C.wgpuCommandEncoderFinish(encoder, nil)
  C.wgpuQueueSubmit(self.queue, 1, commands)
  C.wgpuCommandBufferRelease(commands[0])
  C.wgpuRenderPassEncoderRelease(rp)
  C.wgpuCommandEncoderRelease(encoder)
  C.wgpuTextureViewRelease(view)
  C.wgpuTextureRelease(texture.texture)
end

return gpu

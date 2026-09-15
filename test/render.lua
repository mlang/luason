local def = require("luason.compiler").def
local render = require("luason.dsp").render

local graph = def "arithmetic_test" { freq = 10000, gain = 0.1 } [[
  local v = (gain * 2 + 0.05) / 4
  out{ sine{freq} * v }
]]

local audio = render {
  sample_rate = 48000,
  output_channels = 1,
  duration = 0.0002,

  frames_per_block = 64,
  audio_bus_channels = 8,

  synths = { graph },

  events = {
    { 0.0, "add_synth", "arithmetic_test", id = 1, append_to = 0 },
    { 0.0001, "set", 1, "gain", 0.2 },
  }
}

print(audio)

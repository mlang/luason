-- luason/instruments/default.lua

local def = require("luason.compiler").def

return def "default" {
  freq = 440,
  amp = 0.12,
  gate = 1,
  pan = 0,
} [[
  local brightness = envelope {
    points = {
      { 1, time = 0.055 }, { 0.32, time = 0.38 }, 0
    }
  }

  local upper = sine { freq * 3.003 }
  local modulator = sine {
    freq * 2.001 + upper * freq * 0.65 * brightness
  }
  local carrier = sine {
    freq + modulator * freq * (0.12 + brightness * 2.8)
  }

  local shimmer = sine { freq * 1.004 + upper * freq * 0.16 * brightness }

  local amplitude = adsr {
    gate = gate,
    attack = 0.004,
    decay = 0.095,
    sustain = 0.30,
    release = 0.32,
    on_complete = "remove",
  }

  out {
    pan2 {
      (carrier * 0.82 + shimmer * 0.18) * amplitude * amp,
      position = pan,
    }
  }
]]

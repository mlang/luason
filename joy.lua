local Freewheel = require "luason.freewheel"
local render = require "luason.dsp".render
local joy = require "examples.joy"

local player = Freewheel.new { bpm = 72 }

player:play(joy)

assert(player:finish(), "score generation exceeded its scheduler-step budget")

local buffer = render {
  synths = { player.instrument },
  events = player.events,
  tail = 2.0,
  sample_rate = 48000,
  output_channels = 2,
}
print(buffer)

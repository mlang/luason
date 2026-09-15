-- examples/house-offline.lua

local Freewheel = require "luason.freewheel"
local dsp = require "luason.dsp"
local song = require "examples.house"

local player = Freewheel.new { bpm = song.bpm }

player:play(song.pattern)

assert(player:finish(), "score generation exceeded its scheduler-step budget")

local buffer = dsp.render {
  synths = song.instruments,
  events = player.events,
  tail = 2.0,
  sample_rate = 48000,
  output_channels = 2,
  output_file = "house.wav"
}

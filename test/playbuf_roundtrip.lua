-- test/playbuf_roundtrip.lua
local dsp = require "luason.dsp"
local compiler = require "luason.compiler"

local rate = 8192
local frames = 150             -- Two full 64-frame blocks and a partial block.
local duration = frames / rate -- Exactly representable in binary.

-- Distinct channels make a swap or incorrect planar stride detectable.
local tone = compiler.def "roundtrip_tone" {} [[
  out { sine { 256 } * 0.5, sine { 640 } * 0.25 }
]]

local player = compiler.def "roundtrip_player" {} [[
  out { playbuf { bufnum = 0, channels = 2 } }
]]

local function render(synth, events)
  return dsp.render {
    sample_rate = rate,
    output_channels = 2,
    frames_per_block = 64,
    buffer_capacity = 1,
    duration = duration,
    synths = { synth },
    events = events,
  }
end

-- First offline DSP: render the source.
local source = render(tone, {
  { 0, "add_synth", "roundtrip_tone", id = 1, append_to = 0 }
})

assert(source.frames == frames and source.channels == 2)
assert(source.sample_rate == rate)

-- install_buffer moves source, so save the reference samples BEFORE handoff.
local expected = { {}, {} }
for ch = 1, 2 do
  assert(source:analyze_channel(ch).peak > 0, "source channel is silent")
  for frame = 1, frames do
    expected[ch][frame] = source:get(ch, frame)
  end
end

-- Second offline DSP: install first, then start playback at the same timestamp.
-- playbuf defaults to ratio = 1, start = 0, loop = 0, trigger = 1.
local replay = render(player, {
  { 0, "install_buffer", 0, source },
  { 0, "add_synth", "roundtrip_player", id = 1, append_to = 0 },
})

assert(replay.frames == frames and replay.channels == 2)
assert(replay.sample_rate == rate)
assert(not pcall(function() source:get(1, 1) end),
  "install_buffer did not move the source buffer")

-- Equal sample rates and unit speed give integer source positions:
-- every replayed sample should match exactly, without a tolerance.
for frame = 1, frames do
  for ch = 1, 2 do
    local want = expected[ch][frame]
    local got = replay:get(ch, frame)
    if got ~= want then
      error(("channel %d, frame %d: expected %.9g, got %.9g")
        :format(ch, frame, want, got))
    end
  end
end

print(("PASS: all %d stereo frames match exactly"):format(frames))

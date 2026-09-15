local P = require "luason.pattern"

local events = P.bind {
  [{ "beats", "midi_note" }] = P.seq {
    { 2.0, 60 }, { 1.0, P.REST }, { P.rest(0.5) }, { 1.5, 64 }
  }
}

local play = events:play {
  bpm = 120,

  -- Event pseudo-method: evaluating event.play calls this with
  -- the event and returns its playback routine.
  play = function(event)
    return function(time)
      local line

      if event.is_rest then
        line = string.format(
          "rest beats=%g duration=%g",
          event.beats, event.duration
        )
      else
        line = string.format(
          "note beats=%g midi_note=%g duration=%g",
          event.beats, event.midi_note, event.duration
        )
      end

      print(line)

      return coroutine.yield(event.duration)
    end
  end
}

-- Drive the routine using the same logical-time protocol as the scheduler.
local co = coroutine.create(play)
local time = 0

while true do
  local ok, result = coroutine.resume(co, time)
  assert(ok, result)

  if coroutine.status(co) == "dead" then
    assert(time == result)
    break
  end

  local delay = result or 0
  time = time + delay
end

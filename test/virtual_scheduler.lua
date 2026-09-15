local scheduler = require "luason.virtual_scheduler".new()
local clock = require "luason.tempo_clock".new(scheduler, { bpm = 120 })
local hits = {}

clock:add(function(t)
  for i = 1, 4 do
    hits[i] = t
    if i < 4 then t = coroutine.yield(1) end
  end
end)

assert(scheduler.advance_to(0.25))
clock:set_tempo(60)
assert(scheduler.advance_to(3))

-- At t=0.25, half a beat has elapsed. The remaining half now takes 0.5s.
assert(#hits == 4)
assert(hits[1] == 0 and hits[2] == 0.75)
assert(hits[3] == 1.75 and hits[4] == 2.75)
assert(scheduler.now() == 3)

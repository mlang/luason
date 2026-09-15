-- luason/freewheel.lua
local dsp = require "luason.dsp"
local check = require "luason.check"

local VirtualScheduler = require "luason.virtual_scheduler"
local TempoClock = require "luason.tempo_clock"
local default_instrument = require "luason.instruments.default"

local Freewheel = {}
Freewheel.__index = Freewheel

function Freewheel.new(options)
  options = options or {}
  check.require.table(options, "Freewheel options")

  local scheduler = VirtualScheduler.new(0)
  local clock = TempoClock.new(scheduler, {
    bpm = options.bpm or 120,
  })

  local events = {}
  local sink = {
    send = function(_, message) events[#events + 1] = message end,
    group = dsp.dsp.group,
    synth = dsp.dsp.synth,
  }
  local default_group = sink:group { id = 1, append_to = 0 }
  function sink:default_group() return default_group end

  return setmetatable({
    scheduler = scheduler,
    clock = clock,
    events = events,
    sink = sink,
    instrument = options.instrument or default_instrument,
  }, Freewheel)
end

function Freewheel:play(pattern, quantization)
  return self.clock:add(pattern:play {
    clock = self.clock,
    dsp = self.sink,
    instrument = self.instrument,
    latency = 0,
  }, quantization)
end

-- Run deadlines strictly before end_seconds. Never sleeps.
-- Returns true when that interval is complete, false when more polling
-- is needed. The budget counts scheduler steps, not DSP messages.
function Freewheel:poll_before(end_seconds, budget)
  budget = budget or 1024

  check.require.finite(end_seconds, "freewheel endpoint")
  assert(end_seconds >= self.scheduler.now(),
    "freewheel endpoint must not be in the past")
  check.require.nonnegative_integer(budget, "freewheel budget")

  local steps = 0
  while true do
    local due = self.scheduler.next_deadline()

    if not due or due >= end_seconds then
      return true, steps
    end
    if steps == budget then
      return false, steps
    end

    self.scheduler.step()
    steps = steps + 1
  end
end

function Freewheel:finish(budget)
  budget = budget or 1000000
  check.require.nonnegative_integer(budget, "freewheel budget")

  local steps = 0
  while self.scheduler.next_deadline() ~= nil do
    if steps == budget then
      return false, steps
    end
    self.scheduler.step()
    steps = steps + 1
  end

  return true, steps
end

return Freewheel

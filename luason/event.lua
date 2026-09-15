-- luason/event.lua
--
local check <const> = require "luason.check"

local Event = {}

local RestMT = {}
check.define("rest", function(value)
  return getmetatable(value) == RestMT
end, "a rest value")

function Event.rest(value) return setmetatable({ value = value }, RestMT) end
function Event.unwrapRest(value) return value.value end
Event.REST = Event.rest()

local state = setmetatable({}, { __mode = "k" })
local EventMT = {}

function Event.isEvent(value)
  return type(value) == "table" and state[value] ~= nil
end

local function resolve(event, key)
  local s = assert(state[event], "not an Event")

  local value = s.values[key]
  if value ~= nil then
    return value
  end

  if s.parent ~= nil then
    return resolve(s.parent, key)
  end

  return nil
end

function EventMT:__index(key)
  local value = resolve(self, key)

  -- SCLang-style pseudo-method evaluation
  if type(value) == "function" then
    return value(self)
  end

  return value
end

function EventMT:__newindex(key, value)
  state[self].values[key] = value
end

function EventMT:__pairs()
  return next, state[self].values, nil
end

function Event.new(values, parent)
  local event = setmetatable({}, EventMT)

  state[event] = {
    values = {},
    parent = parent
  }

  for key, value in pairs(values or {}) do
    state[event].values[key] = value
  end

  return event
end

function EventMT:__call(values)
  if values == nil then values = {} end

  check.require.table(values, "Event frame values")

  return Event.new(values, self)
end

-- Retrieve a value without evaluating it.
function Event.rawGet(event, key)
  return resolve(event, key)
end

Event.default = Event.new {
  latency=0.2,
  beats=1.0,
  duration=function(_ENV) return beats end,
  legato=0.8,
  sustain=function(_ENV) return duration * legato end,
  delta=function(_ENV) return duration end,
  midi_note=60,
  is_rest=false,
  freq=function(_ENV)
    if not is_rest then return 440.0 * (2.0 ^ ((midi_note - 69.0) / 12.0)) end
  end,
  gate=1,
  control_defaults = function(self)
    local controls = {}

    for name in pairs(self.instrument.params) do
      local value = self[name]

      -- Missing properties leave the synth's compiled default unchanged.
      if value ~= nil then controls[name] = value end
    end

    return controls
  end,

  play = function(self)
    return function(time)
      if self.is_rest then
        return coroutine.yield(self.delta)
      end

      local start_time = time + self.latency
      local release_time = start_time + self.clock:beats_to_seconds(self.sustain)

      local synth = self.dsp:synth {
        name = self.instrument.name,
        when = start_time,
        controls = self.control_defaults,
      }

      synth:set_at(release_time, "gate", 0)

      return coroutine.yield(self.delta)
    end
  end
}

return Event

-- luason/init.lua

local compiler = require "luason.compiler"
local check = require "luason.check"
local default_instrument = require "luason.instruments.default"
local TempoClock = require "luason.tempo_clock"

local luason = {
  audio = require 'luason.audio',
  def = compiler.def,
  dsp = require 'luason.dsp',
  event = require 'luason.event',
  P = require 'luason.pattern',
  ui = require 'luason.ui'
}

local Session = {}
Session.__index = Session

function luason.start(options)
  options = options or {}
  check.require.table(options, "luason.start options")

  local device = luason.audio.open(options.audio or {})
  local engine = luason.dsp.new { sample_rate = device.sample_rate }
  engine:register_synth(default_instrument)
  device.callback = engine

  local scheduler = options.scheduler or luason.ui.loop.scheduler
  local clock = TempoClock.new(scheduler, options.clock)

  luason.event.default.clock = clock
  luason.event.default.dsp = engine
  luason.event.default.instrument = default_instrument

  local session = setmetatable({
    device = device,
    engine = engine,
    scheduler = scheduler,
    clock = clock,
  }, Session)

  if options.poll_interval ~= false then
    session:start_polling(options.poll_interval)
  end

  local ok, err = pcall(device.start, device)
  if not ok then
    session:stop_polling()
    error(err, 0)
  end

  return session
end

-- Return the names intended for interactive use.
--
-- Keeping this curated prevents every internal module detail from
-- accidentally becoming part of the public language.
function Session:exports()
  local session = self

  return {
    luason = luason,
    session = session,

    clock = session.clock,
    device = session.device,
    engine = session.engine,

    def = luason.def,
    dsp = luason.dsp,
    event = luason.event,
    P = luason.P,
    ui = luason.ui,
  }
end

function Session:environment(options)
  options = options or {}
  check.require.table(options, "environment options")

  local env = self:exports()

  -- Add or replace names for a particular environment.
  if options.values then
    for name, value in pairs(options.values) do
      env[name] = value
    end
  end

  -- Explicit `_G.foo` should remain inside this environment.
  env._G = env

  -- Unqualified reads fall back to ordinary Lua globals. Unqualified writes
  -- still go into `env`.
  local parent = options.parent
  if parent == nil then parent = _G end

  if parent ~= false then setmetatable(env, { __index = parent }) end

  return env
end

function Session:globalize(options)
  options = options or {}
  check.require.table(options, "globalize options")

  local target = options.target or _G
  local exports = self:exports()

  -- Check everything before changing anything.
  if not options.force then
    for name in pairs(exports) do
      if rawget(target, name) ~= nil then
        error(("global %q already exists"):format(name), 2)
      end
    end
  end

  for name, value in pairs(exports) do
    rawset(target, name, value)
  end
end

function Session:start_polling(interval)
  if self._poll_task then return self end

  interval = interval or 0.01
  assert(type(interval) == "number" and interval > 0 and interval < math.huge,
    "poll interval must be finite and positive")

  local task = {}

  task.id = self.scheduler.add(function()
    while self._poll_task == task do
      local ok, err = pcall(self.engine.poll, self.engine)
      if not ok then
        if self._poll_task == task then self._poll_task = nil end
        error(err, 0)
      end

      -- A listener may have stopped polling while this task was running.
      if self._poll_task ~= task then return end
      coroutine.yield(interval)
    end
  end)

  self._poll_task = task
  return self
end

function Session:stop_polling()
  local task = self._poll_task
  if task then
    self._poll_task = nil
    self.scheduler.cancel(task.id)
  end
  return self
end

function luason.globalized(options)
  options = options or {}
  check.require.table(options, "globalized options")
  luason.start(options):globalize(options)
end

return luason

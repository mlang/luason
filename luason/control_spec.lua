-- spec.lua
local check <const> = require "luason.check"

local M = {}

local INF <const> = math.huge

local function option(t, key, fallback)
  if t[key] == nil then return fallback end
  return t[key]
end

local function require_finite(x, name)
  return check.require.finite(x, name, 2)
end

local function clamp(x, low, high)
  if x < low then return low end
  if x > high then return high end
  return x
end

-- Avoid cancellation near zero
local function expm1(x)
  if math.abs(x) < 1e-5 then
    return x * (1 + x * (1/2 + x * (1/6 + x * (1/24 + x/120))))
  end
  return math.exp(x) - 1
end

local function dbamp(db)
  if db == -INF then return 0 end
  return 10 ^ (db / 20)
end

local function ampdb(amp)
  if amp == 0 then return -INF end
  return 20 * math.log(amp) / math.log(10)
end

local function round_step(value, step)
  if step == 0 or value == INF or value == -INF then return value end

  return math.floor(value / step + 0.5) * step
end

local supported = {
  lin = true,
  exp = true,
  sin = true,
  cos = true,
  amp = true,
  db = true,
  pow = true,
}

local function identity(x) return x end

-- Returns a normalized fader curve and its inverse.
local function fader(increasing)
  if increasing then
    return function(t)
      return t * t
    end, function(t)
      return math.sqrt(t)
    end
  end

  return function(t)
    return 1 - (1 - t) ^ 2
  end, function(t)
    return 1 - math.sqrt(1 - t)
  end
end

-- SC CurveWarp: numeric warp, with near-zero curves treated as linear.
local function curve_warp(curve)
  if math.abs(curve) < 0.001 then
    return identity, identity
  end

  if curve > 0 then
    -- Algebraically equivalent to:
    --   (exp(curve * t) - 1) / (exp(curve) - 1)
    -- but does not overflow for large positive curves.
    local denominator = -expm1(-curve)
    local decay = math.exp(-curve)

    return function(t)
      return math.exp(curve * (t - 1))
        * (-expm1(-curve * t))
        / denominator
    end, function(t)
      return 1 + math.log(t + (1 - t) * decay) / curve
    end
  end

  local denominator = expm1(curve)
  local growth = math.exp(curve)

  return function(t)
    return expm1(curve * t) / denominator
  end, function(t)
    return math.log((1 - t) + t * growth) / curve
  end
end

M.defaults = {
  unipolar = { min = 0, max = 1 },
  bipolar  = { min = -1, max = 1, default = 0 },

  freq = { min = 20, max = 20000, warp = "exp", default = 440, units = "Hz", },
  lofreq = { min = 0.1, max = 100, warp = "exp", default = 6, units = "Hz", },
  midfreq = { min = 25, max = 4200, warp = "exp", default = 440, units = "Hz", },
  widefreq = { min = 0.1, max = 20000, warp = "exp", default = 440, units = "Hz", },

  phase = { min = 0, max = 2 * math.pi },
  rq = { min = 0.001, max = 2, warp = "exp", default = 0.707, },

  midi         = { min = 0, max = 127, default = 64 },
  midinote     = { min = 0, max = 127, default = 60 },
  midivelocity = { min = 1, max = 127, default = 64 },

  db = { min = -INF, max = 0, warp = "db", units = "dB", },
  amp = { min = 0, max = 1, warp = "amp", default = 0, },
  boostcut = { min = -20, max = 20, default = 0, units = "dB", },

  pan = { min = -1, max = 1, default = 0 },
  detune = { min = -20, max = 20, default = 0, units = "Hz", },
  rate = { min = 0.125, max = 8, warp = "exp", default = 1, },
  beats = { min = 0, max = 20, units = "Hz", },
  delay = { min = 0.0001, max = 1, warp = "exp", default = 0.3, units = "sec" },

  -- Existing Lua presets.
  unit    = { min = 0, max = 1 },
  percent = { min = 0, max = 100 },
  gain    = { min = 0, max = 1, warp = "pow", power = 2 },
}

-- SC obtains these limits from Server.default.options.
-- Lua has no corresponding server, so make them configurable.
function M.set_bus_channels(audio)
  require_finite(audio, "audio bus channel count")

  M.defaults.audiobus = { min = 1, max = audio, step = 1, }
  M.defaults.controlbus = { min = 1, max = control, step = 1, }
end

function M.new(options)
  if type(options) == "string" then
    local name = options
    options = M.defaults[name]
    assert(options ~= nil, "unknown spec: " .. name)
  end

  if options == nil then options = {} end
  check.require.table(options, "spec options")

  local min = check.require.not_nan_number(option(options, "min", 0), "min")
  local max = check.require.not_nan_number(option(options, "max", 1), "max")
  local warp = option(options, "warp", "lin")
  local step = require_finite(option(options, "step", 0), "step")
  local default = check.require.not_nan_number(
    option(options, "default", min), "default"
  )
  local units = option(options, "units", "")

  assert(min ~= max, "min and max must differ")
  assert(step >= 0, "step must be nonnegative")
  check.require.string(units, "units")

  if type(warp) == "number" then
    require_finite(warp, "curve")
  else
    check.require.string(warp, "warp")
    assert(supported[warp], "unknown warp: " .. warp)
  end

  if warp == "db" then
    assert(min ~= INF and max ~= INF,
      "db endpoints may be finite or -infinity, not +infinity"
    )
  else
    require_finite(min, "min")
    require_finite(max, "max")
  end

  local low, high = math.min(min, max), math.max(min, max)
  local raw_map, raw_unmap
  local power

  if warp == "exp" then
    assert((min > 0 and max > 0) or (min < 0 and max < 0),
      "exponential endpoints must be nonzero and have the same sign"
    )

    local sign = min < 0 and -1 or 1
    local log_min, log_max = math.log(math.abs(min)), math.log(math.abs(max))
    local log_width = log_max - log_min

    assert(log_width ~= 0,
      "exponential endpoints are too close numerically"
    )

    raw_map = function(t)
      return sign * math.exp((1 - t) * log_min + t * log_max)
    end

    raw_unmap = function(value)
      return (math.log(math.abs(value)) - log_min) / log_width
    end

  elseif warp == "db" then
    local amp_min = require_finite(dbamp(min), "minimum amplitude")
    local amp_max = require_finite(dbamp(max), "maximum amplitude")
    local width = require_finite(amp_max - amp_min, "amplitude range width")

    assert(width ~= 0, "db endpoints are indistinguishable in amplitude")

    local forward, inverse = fader(width > 0)

    raw_map = function(t)
      return ampdb(amp_min + width * forward(t))
    end

    raw_unmap = function(value)
      return inverse(clamp((dbamp(value) - amp_min) / width, 0, 1))
    end

  else
    local width = require_finite(max - min, "range width")
    local forward, inverse

    if type(warp) == "number" then
      forward, inverse = curve_warp(warp)

    elseif warp == "lin" then
      forward, inverse = identity, identity

    elseif warp == "sin" then
      forward = function(t) return math.sin(math.pi * 0.5 * t) end
      inverse = function(t) return math.asin(t) / (math.pi * 0.5) end

    elseif warp == "cos" then
      forward = function(t) return 0.5 - 0.5 * math.cos(math.pi * t) end
      inverse = function(t) return math.acos(1 - 2 * t) / math.pi end

    elseif warp == "amp" then
      forward, inverse = fader(width > 0)

    elseif warp == "pow" then
      power = require_finite(option(options, "power", 2), "power")
      assert(power > 0, "power must be positive")

      local inverse_power = require_finite(1 / power, "inverse power")

      forward = function(t) return t ^ power end
      inverse = function(t) return t ^ inverse_power end
    end

    raw_map = function(t)
      return min + width * forward(t)
    end

    raw_unmap = function(value)
      return inverse(clamp((value - min) / width, 0, 1))
    end
  end

  local function map(t)
    t = clamp(check.require.not_nan_number(t, "normalized input"), 0, 1)

    local value
    if t == 0 then value = min
    elseif t == 1 then value = max
    else value = raw_map(t)
    end

    return round_step(value, step)
  end

  local function unmap(value)
    value = check.require.not_nan_number(value, "input")

    value = clamp(round_step(value, step), low, high)

    if value == min then return 0 end
    if value == max then return 1 end

    return clamp(raw_unmap(value), 0, 1)
  end

  local function constrain(value)
    return round_step(clamp(
      check.require.not_nan_number(value, "input"), low, high
    ), step)
  end

  -- Metadata is descriptive; create a new spec to change its behavior.
  return {
    min = min, max = max, warp = warp, step = step, default = default,
    power = power,
    units = units,

    range = max - min,
    ratio = max / min,
    map = map, unmap = unmap, constrain = constrain
  }
end

local function as_spec(value)
  -- Custom specs follow the same dot-call convention.
  if type(value) == "table" and (value.map ~= nil or value.unmap ~= nil) then
    check.require.fn(value.map, "spec map")
    check.require.fn(value.unmap, "spec unmap")
    return value
  end

  assert(type(value) == "string" or type(value) == "table",
    "expected a spec, a default name, or an options table"
  )

  return M.new(value)
end

M.as_spec = as_spec

function M.between(options)
  check.require.table(options, "mapping options")
  assert(options.to ~= nil, "mapping requires 'to'")

  local from = as_spec(option(options, "from", "unit"))
  local to = as_spec(options.to)

  return {
    map = function(value)
      return to.map(from.unmap(value))
    end,
    unmap = function(value)
      return from.map(to.unmap(value))
    end,
  }
end

return setmetatable(M, {
  __call = function(_, options)
    return M.new(options)
  end,
})

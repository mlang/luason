local check <const> = require "luason.check"

local Waveform = {}
Waveform.__index = Waveform

local TAU <const> = 2 * math.pi

local function new(sample)
  return setmetatable({ _sample = sample }, Waveform)
end

check.define("waveform", function(value)
  return getmetatable(value) == Waveform
end, "a Waveform")

--- Arbitrary periodic function; phase is in [0, 1).
function Waveform.draw(sample)
  check.require.fn(sample, "sample")
  return new(sample)
end

--- Sparse partial specification:
---
---   [harmonic] = amplitude
---   [harmonic] = { amplitude, phase_in_cycles }
---
function Waveform.partials(spec)
  local partials = {}

  for harmonic, value in pairs(spec) do
    check.require.positive_integer(harmonic, "partial harmonic")

    local amplitude, phase

    if type(value) == "table" then
      amplitude = value[1]
      phase = value[2] or value.phase or 0
    else
      amplitude = value
      phase = 0
    end

    check.require.number(amplitude, "partial amplitude")
    check.require.number(phase, "partial phase")

    partials[#partials + 1] = {
      harmonic = harmonic, amplitude = amplitude, phase = phase
    }
  end

  -- Stable summation order regardless of table iteration order.
  table.sort(partials, function(a, b) return a.harmonic < b.harmonic end)

  return new(function(position)
    local result = 0

    for _, partial in ipairs(partials) do
      result = result + partial.amplitude * math.sin(
        TAU * (partial.harmonic * position + partial.phase)
      )
    end

    return result
  end)
end

local function harmonic_limit(options)
  check.require.table(options, "options")
  local limit = math.tointeger(options.max_harmonic)
  assert(limit and limit > 0, "max_harmonic must be a positive integer")

  return limit
end

--- Finite Fourier approximation to:
---   +1 for phase in [0, duty)
---   -1 otherwise
---
--- Retains DC by default. Set remove_dc = true to omit it.
function Waveform.pulse(options)
  local limit = harmonic_limit(options)
  local duty = options.duty
  if duty == nil then duty = 0.5 end

  assert(
    check.is.finite(duty) and duty > 0 and duty < 1,
    "duty must be finite and strictly between 0 and 1"
  )

  local partials = {}

  for h = 1, limit do
    -- Fourier term:
    --   4 sin(pi*h*duty)/(pi*h)
    --     * cos(TAU*h*(phase - duty/2))
    --
    -- Express cosine using the sine-based partials API.
    partials[h] = {
      4 * math.sin(math.pi * h * duty) / (math.pi * h),
      0.25 - h * duty / 2,
    }
  end

  local wave = Waveform.partials(partials)

  if options.remove_dc then return wave end

  return wave + (2 * duty - 1)
end

--- Finite Fourier approximation to a symmetric triangle:
---   phase 0   -> -1
---   phase 0.5 -> +1
---
--- max_harmonic is the highest harmonic index, not the
--- number of nonzero partials.
function Waveform.triangle(options)
  local limit = harmonic_limit(options)
  local partials = {}

  for h = 1, limit, 2 do
    partials[h] = {
      8 / (math.pi * math.pi * h * h),
      -0.25, -- sin(theta - pi/2) == -cos(theta)
    }
  end

  return Waveform.partials(partials)
end

function Waveform:sample(phase)
  return self._sample(phase - math.floor(phase))
end

function Waveform:map(fn)
  return new(function(phase) return fn(self:sample(phase)) end)
end

function Waveform:warp(fn)
  return new(function(phase) return self:sample(fn(phase)) end)
end

function Waveform:shift(cycles)
  return self:warp(function(phase) return phase + cycles end)
end

local function lift(value)
  if check.is.waveform(value) then return value end

  check.require.number(value, "value")

  return new(function() return value end)
end

function Waveform.__add(a, b)
  a, b = lift(a), lift(b)

  return new(function(phase) return a:sample(phase) + b:sample(phase) end)
end

function Waveform.__unm(a) return a:map(function(value) return -value end) end
function Waveform.__sub(a, b) return lift(a) + -lift(b) end

--- Scalar gain only.
function Waveform.__mul(a, b)
  if type(a) == "number" then a, b = b, a end

  assert(check.is.waveform(a) and type(b) == "number",
    "waveform multiplication requires a scalar gain"
  )

  return a:map(function(value) return value * b end)
end

function Waveform.__div(a, b)
  assert(check.is.waveform(a) and type(b) == "number",
    "waveform division requires a scalar divisor"
  )
  assert(b ~= 0, "cannot divide a waveform by zero")

  return a:map(function(value) return value / b end)
end

local DEFAULT_SIZE <const> = 4096

local function sample_size(options)
  check.require.table(options, "options")

  local size = options.size
  if size == nil then size = DEFAULT_SIZE end

  size = math.tointeger(size)
  assert(size and size > 0, "size must be a positive integer")

  return size
end

--- Sample one cycle at phases 0, 1/size, ..., (size - 1)/size.
--- The endpoint at phase 1 is deliberately not duplicated.
function Waveform:to_table(options)
  options = options or {}
  local size = sample_size(options)
  local samples = {}

  for i = 1, size do
    local value = self:sample((i - 1) / size)

    check.require.finite(value, "waveform sample")

    samples[i] = value
  end

  return samples
end

local Stats = {}

function Stats:__tostring()
  return string.format(
    "min=%.6g  max=%.6g  peak=%.6g  mean=%.6g  rms=%.6g",
    self.min, self.max, self.peak, self.mean, self.rms
  )
end

--- Sample-based statistics, not exact continuous-waveform measurements.
function Waveform:measure(options)
  local samples = self:to_table(options)
  local size = #samples
  local minimum, maximum = samples[1], samples[1]

  for i = 2, size do
    local value = samples[i]
    minimum = math.min(minimum, value)
    maximum = math.max(maximum, value)
  end

  local peak = math.max(math.abs(minimum), math.abs(maximum))
  local mean, rms = 0, 0

  if peak > 0 then
    local sum, sum_squares = 0, 0

    -- Scale first to avoid overflow when squaring large samples.
    for i = 1, size do
      local scaled = samples[i] / peak
      sum = sum + scaled
      sum_squares = sum_squares + scaled * scaled
    end

    mean = (sum / size) * peak
    rms = math.sqrt(sum_squares / size) * peak
  end

  return setmetatable({
    min = minimum, max = maximum, peak = peak, mean = mean, rms = rms
  }, Stats)
end

--- Scale to a target sampled peak amplitude, defaulting to 1.
--- Measurement happens once, when this method is called.
function Waveform:normalize(options)
  options = options or {}
  check.require.table(options, "options")

  local target = options.peak
  if target == nil then target = 1 end

  check.require.nonnegative(target, "peak")

  local peak = self:measure(options).peak

  return peak == 0 and self or (self / peak) * target
end

--- Subtract the sampled mean.
--- Measurement happens once, when this method is called.
function Waveform:remove_dc(options)
  local mean = self:measure(options).mean

  return mean == 0 and self or self - mean
end

-- Braille dot bits, indexed by row and column within a cell.
local BRAILLE_BITS <const> = {
  { 0x01, 0x08 },
  { 0x02, 0x10 },
  { 0x04, 0x20 },
  { 0x40, 0x80 },
}

function Waveform:to_string(height, width)
  height, width = math.tointeger(height), math.tointeger(width)

  assert(height and height > 0, "height must be a positive integer")
  assert(width and width > 0, "width must be a positive integer")

  local rows, cols = height * 4, width * 2
  local cells = {}

  -- Pixel coordinates are zero-based; y increases downwards.
  local function dot(x, y)
    local index = (y // 4) * width + x // 2 + 1
    local dots = BRAILLE_BITS[y % 4 + 1][x % 2 + 1]
    cells[index] = (cells[index] or 0) | dots
  end

  -- Connect adjacent samples so steep slopes don't leave gaps.
  local function segment(x0, y0, x1, y1)
    local dx, dy = x1 - x0, -math.abs(y1 - y0)
    local sy = y0 < y1 and 1 or -1
    local err = dx + dy

    while true do
      dot(x0, y0)
      if x0 == x1 and y0 == y1 then break end

      local twice = 2 * err
      if twice >= dy then
        err = err + dy
        x0 = x0 + 1
      end
      if twice <= dx then
        err = err + dx
        y0 = y0 + sy
      end
    end
  end

  local previous_y
  for x = 0, cols - 1 do
    local value = self:sample(x / (cols - 1))

    if check.is.finite(value) then
      value = math.max(-1, math.min(1, value))
      local y = math.floor((1 - value) * 0.5 * (rows - 1) + 0.5)

      if previous_y then
        segment(x - 1, previous_y, x, y)
      else
        dot(x, y)
      end

      previous_y = y
    else
      previous_y = nil
    end
  end

  local lines = {}
  for line = 1, height do
    local chars = {}
    local offset = (line - 1) * width

    for char = 1, width do
      chars[char] = utf8.char(0x2800 + (cells[offset + char] or 0))
    end

    lines[line] = table.concat(chars)
  end

  return table.concat(lines, "\n")
end

function Waveform:__tostring()
  return self:to_string(9, 79)
end

return Waveform

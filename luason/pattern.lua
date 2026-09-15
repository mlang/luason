-- luason/pattern.lua

local Event <const> = require "luason.event"
local check <const> = require "luason.check"

local P = {}

P.rest = Event.rest
P.REST = Event.REST

local Pattern = {}
Pattern.__index = Pattern

check.define("pattern", function(value)
  return getmetatable(value) == Pattern
end, "a Pattern")

local function check_count(value)
  value = math.tointeger(value)
  if value == nil or value < 0 then
    error("expected a finite nonnegative integer", 3)
  end

  return value
end

local function copy_sequence(values)
  check.require.table(values, "sequence", 2)

  local result = {}

  for i = 1, #values do
    if values[i] == nil then
      error("pattern sequences cannot contain nil", 3)
    end

    result[i] = values[i]
  end

  return result
end

-- A factory receives an optional context and creates a fresh
-- zero-argument iterator.
function P.new(factory)
  return setmetatable({
    factory = check.require.fn(factory, "factory")
  }, Pattern)
end

function Pattern:iter(context)
  local next_value = self.factory(context)
  check.require.fn(next_value, "pattern iterator")

  local finished = false
  return function()
    if finished then return nil end

    local value = next_value()
    if value == nil then finished = true end

    return value
  end
end

-- Sequences flatten nested patterns.
--
-- A cycle whose entire pass produces no values finishes rather
-- than spinning forever.
local function sequence(values, looping)
  local items = copy_sequence(values)

  return P.new(function(context)
    local index = 1
    local child
    local emitted = false

    return function()
      while true do
        if child ~= nil then
          local value = child()

          if value ~= nil then
            emitted = true
            return value
          end

          child = nil

        elseif index <= #items then
          local item = items[index]
          index = index + 1

          if check.is.pattern(item) then
            child = item:iter(context)
          else
            emitted = true
            return item
          end

        elseif not looping or not emitted then
          return nil

        else
          index = 1
          emitted = false
        end
      end
    end
  end)
end

function P.seq(values) return sequence(values, false) end
function P.cycle(values) return sequence(values, true) end

function Pattern:rep(count)
  count = check_count(count)

  return P.new(function(context)
    local remaining = count
    local child

    return function()
      while true do
        if child == nil then
          if remaining == 0 then return nil end

          child = self:iter(context)
          remaining = remaining - 1
        end

        local value = child()

        if value ~= nil then return value end

        child = nil
      end
    end
  end)
end

function Pattern:loop()
  return P.new(function(context)
    local child = self:iter(context)
    local emitted = false

    return function()
      while true do
        local value = child()

        if value ~= nil then
          emitted = true
          return value
        end

        -- Avoid spinning if a complete iteration produced nothing.
        if not emitted then return nil end

        child = self:iter(context)
        emitted = false
      end
    end
  end)
end

function Pattern:take(count)
  count = check_count(count)

  return P.new(function(context)
    local next_value = self:iter(context)
    local remaining = count

    return function()
      if remaining == 0 then return nil end

      remaining = remaining - 1
      return next_value()
    end
  end)
end

function Pattern:drop(count)
  count = check_count(count)

  return P.new(function(context)
    local next_value = self:iter(context)
    local remaining = count
    local dropped = false

    return function()
      if not dropped then
        while remaining > 0 do
          if next_value() == nil then return nil end
          remaining = remaining - 1
        end

        dropped = true
      end

      return next_value()
    end
  end)
end

function Pattern:map(fn)
  check.require.fn(fn, "fn")

  return P.new(function(context)
    local next_value = self:iter(context)

    return function()
      local value = next_value()
      if value == nil then return nil end

      local mapped = fn(value)

      if mapped == nil then error("pattern map must not return nil", 2) end

      return mapped
    end
  end)
end

function Pattern:__unm() return self:map(function(value) return -value end) end

function P.zipWith(fn, ...)
  check.require.fn(fn, "fn")

  local operands = table.pack(...)

  if operands.n == 0 then
    error("zipWith expects at least one operand", 2)
  end

  local has_pattern = false

  for i = 1, operands.n do
    if operands[i] == nil then
      error("zipWith operands cannot be nil", 2)
    end

    if check.is.pattern(operands[i]) then
      has_pattern = true
    end
  end

  if not has_pattern then
    error("zipWith expects at least one pattern operand", 2)
  end

  return P.new(function(context)
    local iterators = {}

    for i = 1, operands.n do
      local operand = operands[i]

      if check.is.pattern(operand) then
        iterators[i] = operand:iter(context)
      end
    end

    return function()
      local arguments = { n = operands.n }

      for i = 1, operands.n do
        local iterator = iterators[i]

        if iterator ~= nil then
          local value = iterator()

          if value == nil then
            return nil
          end

          arguments[i] = value
        else
          arguments[i] = operands[i]
        end
      end

      local result = fn(table.unpack(arguments, 1, arguments.n))

      if result == nil then
        error("zipWith function must not return nil", 2)
      end

      return result
    end
  end)
end

local function lift_binary(fn)
  return function(a, b) return P.zipWith(fn, a, b) end
end

Pattern.__add = lift_binary(function(a, b) return a + b end)
Pattern.__sub = lift_binary(function(a, b) return a - b end)
Pattern.__mul = lift_binary(function(a, b) return a * b end)
Pattern.__div = lift_binary(function(a, b) return a / b end)
Pattern.__idiv = lift_binary(function(a, b) return a // b end)
Pattern.__mod = lift_binary(function(a, b) return a % b end)
Pattern.__pow = lift_binary(function(a, b) return a ^ b end)

function Pattern:filter(predicate)
  check.require.fn(predicate, "predicate")

  return P.new(function(context)
    local next_value = self:iter(context)

    return function()
      while true do
        local value = next_value()

        if value == nil or predicate(value) then
          return value
        end
      end
    end
  end)
end

function Pattern:scan(initial, fn)
  check.require.fn(fn, "fn")

  return P.new(function(context)
    local next_value = self:iter(context)
    local state = initial

    return function()
      local value = next_value()
      if value == nil then return nil end

      state = fn(state, value)

      if state == nil then error("pattern scan must not return nil", 2) end

      return state
    end
  end)
end

-------------------------------------------------------------------------------
--- Event patterns                                                          ---
-------------------------------------------------------------------------------

local function assign(values, key, value)
  if check.is.rest(value) then
    value = Event.unwrapRest(value)

    if value ~= nil then
      values[key] = value
    end

    return true
  end

  values[key] = value
  return false
end

local function assign_group(values, keys, row)
  check.require.table(row, "grouped pattern result")

  local is_rest = false

  for i = 1, #keys do
    local value = rawget(row, i)

    -- Missing trailing values mean “no field supplied,” not rest.
    if value ~= nil and assign(values, keys[i], value) then
      is_rest = true
    end
  end

  return is_rest
end

local function copy_group_keys(keys)
  local result = {}

  if #keys == 0 then
    error("grouped binding must contain at least one field", 3)
  end

  local seen = {}

  for i = 1, #keys do
    local key = rawget(keys, i)

    if key == nil then
      error("grouped binding fields cannot contain nil", 3)
    end

    if seen[key] then
      error("duplicate field in grouped binding", 3)
    end

    seen[key] = true
    result[i] = key
  end

  return result
end

-- Produce Events.
--
-- A scalar binding assigns one event field:
--
--   P.bind {
--     beats = P.seq { 1, 2 },
--     midi_note = 60,
--   }
--
-- A table key assigns several fields from each produced row:
--
--   P.bind {
--     [{ "beats", "midi_note" }] = P.seq {
--       { 2, 60 },
--       { P.rest(1) },
--       { 1, 64 },
--     }
--   }
--
-- Patterned bindings advance once per event. Other bindings are
-- constants. Production finishes when any patterned binding finishes.
function P.bind(fields)
  check.require.table(fields, "event fields")

  local constants = {}
  local sources = {}
  local claimed = {}

  local function make_binding(key, value)
    local binding = { value = value, grouped = type(key) == "table" }

    if binding.grouped then
      binding.keys = copy_group_keys(key)

      for i = 1, #binding.keys do
        local field = binding.keys[i]

        if claimed[field] then
          error("event field appears in more than one binding", 3)
        end

        claimed[field] = true
      end
    else
      binding.key = key

      if claimed[key] then
        error("event field appears in more than one binding", 3)
      end

      claimed[key] = true
    end

    return binding
  end

  -- Snapshot both the bindings and grouped field lists.
  for key, value in pairs(fields) do
    local binding = make_binding(key, value)

    if check.is.pattern(value) then
      binding.pattern = value
      binding.value = nil
      sources[#sources + 1] = binding
    else
      constants[#constants + 1] = binding
    end
  end

  return P.new(function(context)
    local iters = {}

    for i = 1, #sources do iters[i] = sources[i].pattern:iter(context) end

    return function()
      local values = {}
      local is_rest = false

      local function apply(binding, value)
        local rest

        if binding.grouped then
          rest = assign_group(values, binding.keys, value)
        else
          rest = assign(values, binding.key, value)
        end

        if rest then is_rest = true end
      end

      for i = 1, #constants do
        apply(constants[i], constants[i].value)
      end

      for i = 1, #sources do
        local value = iters[i]()

        if value == nil then return nil end

        apply(sources[i], value)
      end

      -- A rest wrapper wins over an explicit is_rest=false binding,
      -- independently of Lua's table iteration order.
      if is_rest then values.is_rest = true end

      return Event.new(values, Event.default)
    end
  end)
end

local function check_event_delta(value)
  return check.require.nonnegative(value, "event delta", 2)
end

local function event_deadline(time, delta)
  local result = time + delta

  return check.require.finite(result, "event deadline", 2)
end

local function copy_event_patterns(values)
  check.require.table(values, "event pattern sequence", 2)

  local result = {}

  for i = 1, #values do
    local pattern = values[i]

    check.require.pattern(pattern, "event pattern", 2)

    result[i] = pattern
  end

  return result
end

-- Merge event patterns in logical time.
--
-- All children begin at logical time zero. Child event deltas determine
-- their next onset. Equal onsets are handled in queue order; after
-- producing an event, a child goes behind existing children with the
-- same onset.
--
-- Produced events receive a delta to the next event in the merged
-- stream. The final event's delta reaches the latest child completion.
function P.par(values)
  local patterns = copy_event_patterns(values)

  return P.new(function(parent)
    parent = parent or Event.default

    local pending = {}
    local completion = 0

    local function materialize(value)
      check.require.table(value, "parallel event pattern result")

      -- Copies the value's own fields while evaluating inherited event
      -- properties against the playback defaults.
      return Event.new(value, parent)
    end

    -- Prime every child. Their first events all occur at time zero.
    for i = 1, #patterns do
      local iter = patterns[i]:iter(parent)
      local value = iter()

      if value ~= nil then
        pending[#pending + 1] = {
          iter = iter, event = materialize(value), due = 0
        }
      end
    end

    return function()
      if #pending == 0 then return nil end

      -- Select the earliest child. Strict comparison preserves queue
      -- order for equal deadlines.
      local first = 1

      for i = 2, #pending do
        if pending[i].due < pending[first].due then first = i end
      end

      local task = table.remove(pending, first)
      local event = task.event
      local due = task.due

      -- This is the selected child's own advancement, before P.par
      -- rewrites the emitted event's delta.
      local child_delta = check_event_delta(event.delta)
      local child_next = event_deadline(due, child_delta)

      -- Advance this child so its next event can participate in finding
      -- the next merged onset.
      local value = task.iter()

      if value ~= nil then
        task.event = materialize(value)
        task.due = child_next

        -- Reinsertion at the end puts a zero-delta child behind other
        -- children already waiting at the same logical time.
        pending[#pending + 1] = task
      elseif child_next > completion then
        -- The child remains logically active through the final event's
        -- delta even though it has no more values to produce.
        completion = child_next
      end

      local next_time

      if #pending > 0 then
        next_time = pending[1].due

        for i = 2, #pending do
          if pending[i].due < next_time then next_time = pending[i].due end
        end
      else
        -- The final emitted event must advance playback through the
        -- latest child completion.
        next_time = completion
      end

      -- Do not modify the event obtained from the child. Produce a copy
      -- whose delta describes the merged stream instead.
      local result = Event.new(event, parent)
      result.delta = check_event_delta(next_time - due)

      return result
    end
  end)
end

-- Turn an event pattern into a routine.
--
-- Each invocation starts a fresh iter.
--
-- Property precedence:
--   event's own fields > playback defaults > Event.default
--
-- Accepts iterators of Events or ordinary event-field tables.
function Pattern:play(defaults)
  local parent

  if defaults == nil then parent = Event.default
  elseif Event.isEvent(defaults) then parent = defaults
  elseif type(defaults) == "table" then parent = Event.new(defaults, Event.default)
  else error("expected an Event or table of playback defaults", 2)
  end

  return function(time)
    local next_event = self:iter(parent)

    while true do
      local values = next_event()

      if values == nil then return time end

      check.require.table(values, "event pattern result")

      local event = Event.new(values, parent)

      time = event.play(time)
    end
  end
end

return P

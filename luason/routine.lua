-- luason/routine.lua
--
-- Routine protocol:
--
--   * The initial argument is the routine's logical start time.
--   * Yield a finite, nonnegative delay to suspend.
--   * The yield expression receives the next logical time.
--   * Yielding no values is equivalent to yielding zero.
--   * Returning finishes the routine; child return values are ignored.
--   * Combinators return their completion logical time.
--
-- All times and delays use the scheduler's units (currently seconds).

local check <const> = require "luason.check"

local routine = {}

local function check_time(time)
  return check.require.finite(time, "routine logical time", 2)
end

local function check_delay(delay)
  return check.require.nonnegative(delay, "routine delay", 2)
end

local function check_routine(fn)
  return check.require.fn(fn, "routine", 2)
end

local function collect(values)
  check.require.table(values, "routine sequence", 2)

  -- Copy so later changes to the caller's table do not change
  -- the composition.
  local routines = {}

  for i = 1, #values do
    routines[i] = check_routine(values[i])
  end

  return routines
end

local function deadline(time, delay)
  local due = time + delay

  return check.require.finite(due, "routine deadline", 2)
end

-- Resume a child at its scheduled time.
-- Returns nil on completion, otherwise its yielded delay.
local function resume(co, time)
  local results = table.pack(coroutine.resume(co, time))

  if not results[1] then
    error(results[2], 0)
  end

  if coroutine.status(co) == "dead" then return nil end

  -- Match the scheduler: no yielded values means zero delay,
  -- while an explicitly yielded nil is invalid.
  if results.n == 1 then
    return 0
  end

  return check_delay(results[2])
end

-- Run routines one after another.
--
-- Each routine starts at the logical time at which its predecessor
-- finishes. Finishing itself introduces no additional delay.
function routine.sequential(values)
  local routines = collect(values)

  return function(time)
    time = check_time(time)

    for i = 1, #routines do time = check_time(routines[i](time)) end

    return time
  end
end

-- Run routines concurrently in logical time.
--
-- All routines start together. Equal deadlines are handled in queue
-- order; a yielding routine goes behind others with the same deadline.
-- The composition finishes when every child has finished.
function routine.parallel(values)
  local routines = collect(values)

  return function(time)
    time = check_time(time)

    local pending = {}

    for i = 1, #routines do
      pending[i] = {
        co = coroutine.create(routines[i]),
        due = time,
      }
    end

    while #pending > 0 do
      local first = 1

      for i = 2, #pending do
        if pending[i].due < pending[first].due then
          first = i
        end
      end

      local task = table.remove(pending, first)

      if task.due > time then
        time = check_time(coroutine.yield(task.due - time))
      end

      -- Use the child's deadline, not wall-clock execution time.
      local delay = resume(task.co, task.due)

      if delay ~= nil then
        task.due = deadline(task.due, delay)
        pending[#pending + 1] = task
      end
    end

    return time
  end
end

-- Wait before starting a routine.
--
-- With no child, returns a routine that only waits. This also makes
-- delay useful as a standalone step inside sequential().
function routine.delay(seconds, fn)
  check_delay(seconds)
  if fn ~= nil then check_routine(fn) end

  local function wait(time)
    time = check_time(time)

    if seconds > 0 then
      deadline(time, seconds)
      time = check_time(coroutine.yield(seconds))
    end

    return time
  end

  if fn == nil then return wait end

  return routine.sequential { wait, fn }
end

return routine

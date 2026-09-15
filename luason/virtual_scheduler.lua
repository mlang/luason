-- luason/virtual_scheduler.lua
local check <const> = require "luason.check"

local M = {}

function M.new(start_seconds)
  if start_seconds == nil then start_seconds = 0 end
  check.require.finite(start_seconds, "start seconds")

  local now = start_seconds + 0.0
  local queue = {}
  local last_id = 0
  local running = false
  local s = {}

  function s.add(fn)
    check.require.fn(fn, "scheduler callback")
    last_id = last_id + 1
    queue[#queue + 1] = {
      id = last_id, due = now, co = coroutine.create(fn),
    }
    return last_id
  end

  function s.cancel(id)
    for i, task in ipairs(queue) do
      if task.id == id then
        table.remove(queue, i)
        return true
      end
    end
    return false
  end

  function s.now()
    return now
  end

  local function earliest()
    local best
    for i, task in ipairs(queue) do
      -- Strict comparison preserves insertion order on ties.
      if not best or task.due < queue[best].due then best = i end
    end
    return best
  end

  local function resume_one(i)
    local task = table.remove(queue, i)
    now = task.due
    running = true
    local result = table.pack(coroutine.resume(task.co, now))
    running = false

    if not result[1] then
      error(debug.traceback(task.co, tostring(result[2]), 0), 0)
    end

    if coroutine.status(task.co) ~= "dead" then
      local delay = result[2]
      if result.n == 1 then delay = 0 end  -- yield(), not yield(nil)
      check.require.nonnegative(delay, "scheduler delay")
      task.due = now + delay
      check.require.finite(task.due, "scheduler deadline")
      queue[#queue + 1] = task
    end
  end

  function s.step()
    assert(not running, "cannot recursively drive scheduler")
    local i = earliest()
    if not i then return false end
    resume_one(i)
    return true
  end

  function s.advance_to(target, budget)
    assert(not running, "cannot recursively drive scheduler")
    check.require.finite(target, "virtual time target")
    assert(target >= now, "virtual time target must not move backwards")
    if budget == nil then budget = 1024 end
    check.require.nonnegative_integer(budget, "budget")

    local count = 0
    while true do
      local i = earliest()
      if not i or queue[i].due > target then
        now = target + 0.0
        return true, count
      end
      if count == budget then return false, count end
      resume_one(i)
      count = count + 1
    end
  end

  function s.next_deadline()
    local i = earliest()
    return i and queue[i].due or nil
  end

  return s
end

return M

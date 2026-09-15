local check <const> = require "luason.check"

local TempoClock = {}
TempoClock.__index = TempoClock

local EPSILON <const> = 2 ^ -52

local function check_finite(value, name)
  return check.require.finite(value, name, 2)
end

local function check_nonnegative(value, name)
  return check.require.nonnegative(value, name, 2)
end

local function check_bpm(bpm)
  check_finite(bpm, "bpm")

  if bpm <= 0 then error("bpm must be positive", 3) end

  -- Reject tempos whose conversion factors cannot be represented.
  local seconds_per_beat = 60 / bpm
  local beats_per_second = bpm / 60

  if not check.is.positive(seconds_per_beat)
     or not check.is.positive(beats_per_second) then
    error("bpm conversion factors are not representable", 3)
  end

  return bpm
end

local function next_integer(value, name)
  if value == math.maxinteger then error(name .. " exhausted", 3) end
  return value + 1
end

local function parse_quantization(value)
  if value == nil then return nil, 0 end

  local quant_beats, phase_beats

  if type(value) == "table" then
    quant_beats = value.quant
    phase_beats = value.phase
    if phase_beats == nil then phase_beats = 0 end
  else
    quant_beats = value
    phase_beats = 0
  end

  check_finite(quant_beats, "quantization")
  check_finite(phase_beats, "quantization phase")

  if quant_beats <= 0 then
    error("quantization must be positive", 3)
  end

  return quant_beats, phase_beats
end

-- Strict-next quantization.
--
-- Quotients very close to an integer are treated as exactly that integer.
-- Consequently, a request a few floating-point ulps below a boundary can
-- deliberately select the following boundary.
local function quantize_next(current_beat, quant_beats, phase_beats)
  local quotient = check_finite(
    (current_beat - phase_beats) / quant_beats,
    "quantization quotient"
  )

  -- Beyond this range, identifying neighboring musical boundaries with
  -- floating-point arithmetic becomes increasingly unreliable.
  if math.abs(quotient) > 2 ^ 48 then
    error("quantization quotient is too large", 3)
  end

  local nearest_integer = math.floor(quotient + 0.5)
  local tolerance = math.min(
    1e-9,
    8 * EPSILON * math.max(1, math.abs(quotient))
  )

  if math.abs(quotient - nearest_integer) <= tolerance then
    quotient = nearest_integer
  end

  local deadline_beat = check_finite(
    phase_beats + (math.floor(quotient) + 1) * quant_beats,
    "quantized beat deadline"
  )

  if deadline_beat <= current_beat then
    error("strict-next quantization cannot advance at this precision", 3)
  end

  return deadline_beat
end

-- Indexed binary heap -------------------------------------------------------

local function less(left, right)
  return left.deadline_beat < right.deadline_beat
      or (left.deadline_beat == right.deadline_beat and left.sequence < right.sequence)
end

local function heap_swap(heap, left_index, right_index)
  heap[left_index], heap[right_index] = heap[right_index], heap[left_index]

  heap[left_index].heap_index = left_index
  heap[right_index].heap_index = right_index
end

local function heap_up(heap, index)
  while index > 1 do
    local parent_index = index // 2
    if not less(heap[index], heap[parent_index]) then break end
    heap_swap(heap, index, parent_index)
    index = parent_index
  end
end

local function heap_down(heap, index)
  while true do
    local child_index = index * 2
    if child_index > #heap then return end

    if child_index + 1 <= #heap
        and less(heap[child_index + 1], heap[child_index]) then
      child_index = child_index + 1
    end

    if not less(heap[child_index], heap[index]) then return end

    heap_swap(heap, index, child_index)
    index = child_index
  end
end

local function heap_remove(heap, index)
  local removed = heap[index]
  local last = heap[#heap]

  heap[#heap] = nil
  removed.heap_index = nil

  if index <= #heap then
    heap[index] = last
    last.heap_index = index

    local parent_index = index // 2
    if index > 1 and less(last, heap[parent_index])
    then heap_up(heap, index) else heap_down(heap, index) end
  end

  return removed
end

local function heap_push(self, task)
  self._sequence = next_integer(self._sequence, "clock queue sequence")
  task.sequence = self._sequence

  local heap = self._heap
  heap[#heap + 1] = task
  task.heap_index = #heap
  heap_up(heap, #heap)
end

-- Pending-command FIFO ------------------------------------------------------

local function remove_command(self, command)
  local commands = self._commands

  for index, queued in ipairs(commands) do
    if queued == command then
      table.remove(commands, index)
      return
    end
  end
end

local function has_work(self)
  return #self._heap > 0 or #self._commands > 0
end

-- Beat/seconds mapping ------------------------------------------------------

-- Find the last anchor at or before the requested coordinate.
-- Before the first anchor, extrapolate the first segment.
local function find_segment(segments, coordinate, field)
  if #segments == 0 then
    error("TempoClock has not received its initial scheduler timestamp", 3)
  end

  local low, high = 1, #segments
  local selected = 1

  while low <= high do
    local middle = (low + high) // 2

    if segments[middle][field] <= coordinate then
      selected = middle
      low = middle + 1
    else
      high = middle - 1
    end
  end

  return segments[selected]
end

function TempoClock:beat_at(logical_seconds)
  check_finite(logical_seconds, "logical seconds")

  local segment = find_segment(
    self._segments, logical_seconds, "anchor_seconds"
  )

  return check_finite(
    segment.anchor_beat
      + (logical_seconds - segment.anchor_seconds) * (segment.bpm / 60),
    "beat position"
  )
end

function TempoClock:seconds_at(deadline_beat)
  check_finite(deadline_beat, "beat deadline")

  local segment = find_segment(
    self._segments, deadline_beat, "anchor_beat"
  )

  return check_finite(
    segment.anchor_seconds
      + (deadline_beat - segment.anchor_beat) * (60 / segment.bpm),
    "seconds deadline"
  )
end

function TempoClock:get_bpm()
  return self._bpm
end

-- Snapshot conversion at the currently applied tempo.
-- This is a duration conversion, not a prediction of future tempo changes.
function TempoClock:beats_to_seconds(duration_beats)
  check_nonnegative(duration_beats, "duration in beats")

  return check_finite(
    duration_beats * (60 / self._bpm),
    "duration in seconds"
  )
end

local function set_tempo_at(self, bpm, logical_seconds)
  local segments = self._segments
  local previous = segments[#segments]

  if logical_seconds < previous.anchor_seconds
  then error("scheduler logical seconds moved backwards", 0)
  end

  if bpm == self._bpm then return end

  local anchor_beat = self:beat_at(logical_seconds)
  local segment = {
    anchor_seconds = logical_seconds, anchor_beat = anchor_beat, bpm = bpm
  }

  if logical_seconds == previous.anchor_seconds
  then segments[#segments] = segment
  else segments[#segments + 1] = segment
  end

  self._bpm = bpm
end

-- Driver --------------------------------------------------------------------

local function drain_commands(self, logical_seconds)
  while #self._commands > 0 do
    local commands = self._commands
    self._commands = {}

    for _, command in ipairs(commands) do
      if command.kind == "tempo" then
        set_tempo_at(self, command.bpm, logical_seconds)
      else
        command.pending_add = false

        local current_beat = self:beat_at(logical_seconds)
        local deadline_beat = current_beat

        if command.quant_beats then
          deadline_beat = quantize_next(
            current_beat,
            command.quant_beats,
            command.phase_beats
          )
        end

        command.deadline_beat = deadline_beat
        heap_push(self, command)
      end
    end
  end
end

local function child_error(task, message)
  error(("TempoClock child %d: %s"):format(task.id, message), 0)
end

local function run_child(self, task, deadline_seconds)
  local child = task.co
  local results = table.pack(coroutine.resume(child, deadline_seconds))

  if not results[1] then
    child_error(
      task,
      debug.traceback(child, tostring(results[2]), 0)
    )
  end

  -- A child may cancel itself while it is running.
  if self._tasks[task.id] ~= task then
    return
  end

  if coroutine.status(child) == "dead" then
    self._tasks[task.id] = nil
    task.co = nil
    return
  end

  local delay_beats
  if results.n == 1 then
    delay_beats = 0
  else
    delay_beats = results[2]
  end

  if not check.is.nonnegative(delay_beats) then
    child_error(task, "yielded delay must be finite, nonnegative beats")
  end

  local deadline_beat = task.deadline_beat + delay_beats
  if not check.is.finite(deadline_beat) then
    child_error(task, "next beat deadline must be finite")
  end

  task.deadline_beat = deadline_beat
  heap_push(self, task)
end

local function discard_work(self)
  for _, task in pairs(self._tasks) do
    task.co = nil
    task.heap_index = nil
  end

  self._tasks = {}
  self._heap = {}
  self._commands = {}
  self._driver_id = nil
  self._driver_seconds = nil
  self._running = false
end

local function drive(self, logical_seconds)
  while true do
    self._running = true
    self._driver_seconds = check_finite(logical_seconds,
      "scheduler logical seconds"
    )

    if #self._segments == 0 then
      self._segments[1] = {
        anchor_seconds = logical_seconds,
        anchor_beat = self._initial_beat,
        bpm = self._bpm
      }
    end
    drain_commands(self, logical_seconds)

    local task = self._heap[1]

    if task then
      local deadline_seconds = self:seconds_at(task.deadline_beat)

      if deadline_seconds <= logical_seconds then
        heap_remove(self._heap, 1)
        run_child(self, task, deadline_seconds)
      end
    end

    -- Includes additions made by the child just resumed.
    drain_commands(self, logical_seconds)

    if not has_work(self) then
      self._driver_id = nil
      self._driver_seconds = nil
      self._running = false
      return
    end

    local deadline_seconds =
      self:seconds_at(self._heap[1].deadline_beat)

    local delay_seconds = math.max(
      0,
      check_finite(
        deadline_seconds - logical_seconds,
        "driver delay in seconds"
      )
    )

    self._running = false
    self._driver_seconds = nil
    logical_seconds = coroutine.yield(delay_seconds)
  end
end

local function rearm(self)
  -- The C scheduler has temporarily removed this driver from its heap.
  -- Its current invocation will determine the next sleep itself.
  if self._running then return end

  if self._driver_id ~= nil then
    local canceled = self._scheduler.cancel(self._driver_id)

    if not canceled
    then error("TempoClock lost ownership of its sleeping driver", 2)
    end

    self._driver_id = nil
  end

  if not has_work(self) then return end

  -- Like the supplied C scheduler, add() must enqueue, not synchronously
  -- execute the function.
  self._driver_id = self._scheduler.add(function(logical_seconds)
    local ok, message = xpcall(function()
      drive(self, logical_seconds)
    end, debug.traceback)

    if not ok then
      discard_work(self)
      error(message, 0)
    end
  end)
end

-- Public API ----------------------------------------------------------------

function TempoClock.new(scheduler, options)
  if not check.is.table(scheduler)
      or not check.is.fn(scheduler.add)
      or not check.is.fn(scheduler.cancel) then
    error("expected a seconds scheduler with add and cancel functions", 2)
  end

  if options == nil then options = {} end
  check.require.table(options, "TempoClock options")

  local bpm = options.bpm
  if bpm == nil then bpm = 120 end

  local initial_beat = options.beat
  if initial_beat == nil then initial_beat = 0 end

  check_bpm(bpm)
  check_finite(initial_beat, "initial beat")

  return setmetatable({
    _scheduler = scheduler,
    _bpm = bpm,
    _initial_beat = initial_beat,
    _segments = {},

    _tasks = {},
    _heap = {},
    _commands = {},
    _last_id = 0,
    _sequence = 0,

    _running = false,
  }, TempoClock)
end

function TempoClock:add(fn, quantization)
  check.require.fn(fn, "child routine")

  local quant_beats, phase_beats = parse_quantization(quantization)

  self._last_id = next_integer(self._last_id, "clock task IDs")

  local task = {
    kind = "add",
    id = self._last_id,
    co = coroutine.create(fn),
    pending_add = true,
    quant_beats = quant_beats,
    phase_beats = phase_beats,
  }

  self._tasks[task.id] = task
  self._commands[#self._commands + 1] = task
  rearm(self)

  return task.id
end

function TempoClock:cancel(task_id)
  check.require.integer(task_id, "clock task ID")

  local task = self._tasks[task_id]
  if not task then return false end

  self._tasks[task_id] = nil

  if task.pending_add then
    remove_command(self, task)
    task.pending_add = false
  elseif task.heap_index then
    heap_remove(self._heap, task.heap_index)
  end

  -- Also permits collection of a canceled, suspended child.
  -- If running, run_child temporarily holds the coroutine locally.
  task.co = nil

  rearm(self)
  return true
end

function TempoClock:set_tempo(bpm)
  check_bpm(bpm)

  if self._running then
    set_tempo_at(self, bpm, self._driver_seconds)
    return
  end

  self._commands[#self._commands + 1] = { kind = "tempo", bpm = bpm }
  rearm(self)
end

return TempoClock

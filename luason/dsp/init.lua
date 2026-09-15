local core = require "luason.dsp.core"
local check = require "luason.check"

-- The C module exports the DSP userdata metatable here. Adding methods
-- extends every DSP instance through its existing __index function.
local DSP = assert(core.dsp, "DSP metatable is not exported")

local Node = {}
local Group = {}
local Synth = {}

Node.__index = Node
Group.__index = Group
Synth.__index = Synth

setmetatable(Group, { __index = Node })
setmetatable(Synth, { __index = Node })

local PLACEMENT_FIELDS <const> = {
  "append_to", "prepend_to", "before", "after"
}

------------------------------------------------------------------------
-- Per-engine language-side state
------------------------------------------------------------------------

local engine_states = setmetatable({}, { __mode = "k" })

local function engine_state(engine)
  local state = engine_states[engine]

  if state == nil then
    state = {
      next_node_id = 1,
      reserved_node_ids = {
        [0] = true,
      },
      event_handlers = {},
      polling = false,
    }

    engine_states[engine] = state
  end

  return state
end

local function check_node_id(value, description)
  value = math.tointeger(value)

  assert(value and value >= 0,
    (description or "node id") .. " must be a non-negative integer"
  )

  return value
end

local function allocate_node_id(state, requested)
  if requested ~= nil then
    local id = check_node_id(requested)

    assert(id ~= 0, "node id 0 is reserved for the root group")
    assert(not state.reserved_node_ids[id],
      ("node id %d is already reserved"):format(id)
    )
    assert(id < math.maxinteger, "no more node ids are available")

    state.reserved_node_ids[id] = true

    if id >= state.next_node_id then
      state.next_node_id = id + 1
    end

    return id
  end

  local id = state.next_node_id

  while state.reserved_node_ids[id] do
    assert(id < math.maxinteger, "no more node ids are available")
    id = id + 1
  end

  assert(id < math.maxinteger, "no more node ids are available")
  state.reserved_node_ids[id] = true
  state.next_node_id = id + 1

  return id
end

------------------------------------------------------------------------
-- Node construction and placement
------------------------------------------------------------------------

local function placement_target_id(engine, target)
  local target_class = getmetatable(target)

  if target_class == Group or target_class == Synth then
    assert(target.engine == engine,
      "placement target belongs to another DSP engine"
    )

    return target.id
  end

  return check_node_id(target, "placement target")
end

local function new_node(engine, class, options, message)
  local field, target
  for _, placement in ipairs(PLACEMENT_FIELDS) do
    local value = options[placement]
    if value ~= nil then
      assert(field == nil, "node has multiple placement fields")
      field, target = placement, value
    end
  end

  if field == nil then
    field, target = "append_to", engine:default_group()
  end

  message[field] = placement_target_id(engine, target)

  local requested_id = options.id
  local send = engine.send
  local state = engine_state(engine)
  local next_id = state.next_node_id
  local id = allocate_node_id(state, requested_id)
  message.id = id

  local ok, err = pcall(send, engine, message)
  if not ok then
    state.reserved_node_ids[id] = nil
    if state.next_node_id == id + 1 then state.next_node_id = next_id end
    error(err, 0)
  end

  return setmetatable({ engine = engine, id = id, name = message[3] }, class)
end

local function message_time(when)
  if when == nil then return 0 end
  return when
end

------------------------------------------------------------------------
-- DSP convenience constructors
------------------------------------------------------------------------

function DSP:default_group()
  return engine_state(self).default_group
end

function DSP:group(options)
  options = options or {}
  check.require.table(options, "group options")

  return new_node(self, Group, options, {
    message_time(options.when),
    "add_group",
  })
end

function DSP:synth(spec)
  check.require.table(spec, "synth specification")
  check.require.string(spec.name, "synth name")

  local controls = spec.controls or {}
  check.require.table(controls, "synth controls")

  return new_node(self, Synth, spec, {
    message_time(spec.when),
    "add_synth",
    spec.name,
    controls = controls,
  })
end

local native_new = assert(core.new, "native dsp.new function is missing")

function core.new(options)
  local engine = native_new(options)
  engine_state(engine).default_group = engine:group { id = 1, append_to = 0 }
  return engine
end

------------------------------------------------------------------------
-- Node operations
------------------------------------------------------------------------

local function check_message_time(when)
  return check.require.number(message_time(when), "message time", 2)
end

function Node:set_at(when, control, ...)
  assert(getmetatable(self) == Synth,
    "controls can only be set on a synth"
  )

  check.require.string(control, "control name")

  local arguments = table.pack(...)
  local values

  if arguments.n == 1 and type(arguments[1]) == "table" then
    local source = arguments[1]
    local count = rawlen(source)

    assert(count > 0, "control value array must not be empty")

    values = {}

    for i = 1, count do
      assert(rawget(source, i) ~= nil,
        "control value array must be dense"
      )

      values[i] = source[i]
    end
  else
    assert(arguments.n > 0, "set requires at least one value")

    values = {}

    for i = 1, arguments.n do
      assert(arguments[i] ~= nil, "control values must not be nil")
      values[i] = arguments[i]
    end
  end

  local message = {
    check_message_time(when),
    "set",
    self.id,
    control,
  }

  for i = 1, #values do
    message[i + 4] = values[i]
  end

  self.engine:send(message)
  return self
end

function Node:set(control, ...)
  return self:set_at(nil, control, ...)
end

function Node:free_at(when)
  self.engine:send {
    check_message_time(when),
    "remove",
    self.id,
  }

  return self
end

function Node:free()
  return self:free_at(nil)
end

------------------------------------------------------------------------
-- Diagnostics
------------------------------------------------------------------------

function Node:__tostring()
  if getmetatable(self) == Synth then
    return ("Synth(%d, %q)"):format(self.id, self.name)
  end

  return ("Group(%d)"):format(self.id)
end

Group.__tostring = Node.__tostring
Synth.__tostring = Node.__tostring

------------------------------------------------------------------------
-- Engine events
------------------------------------------------------------------------

local native_poll = assert(DSP.poll, "native DSP:poll method is missing")

local EventListener = {}
EventListener.__index = EventListener

local Subscription = {}
Subscription.__index = Subscription

local function check_event_type(event_type)
  assert(
    type(event_type) == "string" and event_type ~= "",
    "event type must be a non-empty string"
  )

  return event_type
end

local function check_event_filter(filter)
  assert(
    filter == nil or
    type(filter) == "table" or
    type(filter) == "function",
    "event filter must be a table, function, or nil"
  )

  return filter
end

local function event_matches(handler, event)
  if handler.event_type ~= "*" and
     handler.event_type ~= event.type then
    return false
  end

  local filter = handler.filter

  if filter == nil then
    return true
  end

  if type(filter) == "function" then
    return not not filter(event)
  end

  for field, expected in pairs(filter) do
    if event[field] ~= expected then
      return false
    end
  end

  return true
end

local function remove_inactive_handlers(state)
  local handlers = state.event_handlers
  local destination = 1

  for source = 1, #handlers do
    local handler = handlers[source]

    if handler.active then
      if destination ~= source then
        handlers[destination] = handler
      end

      destination = destination + 1
    end
  end

  for index = destination, #handlers do
    handlers[index] = nil
  end
end

local function register_event_handler(engine, event_type, filter, callback, subscription)
  event_type = check_event_type(event_type)
  filter = check_event_filter(filter)

  if callback ~= nil then check.require.fn(callback, "event callback") end

  local state = engine_state(engine)

  local handler = {
    engine = engine,
    event_type = event_type,
    filter = filter,
    callback = callback,
    subscription = subscription,
    active = true,
  }

  state.event_handlers[#state.event_handlers + 1] = handler
  return handler
end

------------------------------------------------------------------------
-- Callback listeners
------------------------------------------------------------------------

function EventListener:off()
  local handler = self._handler

  if handler ~= nil then
    handler.active = false
    self._handler = nil
  end

  return self
end

EventListener.close = EventListener.off

function EventListener:is_active()
  local handler = self._handler
  return handler ~= nil and handler.active
end

function DSP:on(event_type, filter, callback)
  -- Supported forms:
  --
  --   engine:on("node_removed", callback)
  --   engine:on("node_removed", { node = 123 }, callback)
  --   engine:on("*", callback)
  if callback == nil then
    callback = filter
    filter = nil
  end

  check.require.fn(callback, "event callback")

  local listener = setmetatable({}, EventListener)

  listener._handler = register_event_handler(
    self, event_type, filter, callback, nil
  )

  return listener
end

------------------------------------------------------------------------
-- Polling subscriptions
------------------------------------------------------------------------

local function subscription_enqueue(subscription, event)
  local tail = subscription._tail + 1

  subscription._tail = tail
  subscription._events[tail] = event
end

function Subscription:receive()
  local head = self._head

  if head > self._tail then
    return nil
  end

  local event = self._events[head]
  self._events[head] = nil
  head = head + 1

  if head > self._tail then
    -- Reset indices so a long-running subscription does not grow them
    -- indefinitely.
    self._head = 1
    self._tail = 0
  else
    self._head = head
  end

  return event
end

function Subscription:pending()
  if self._head > self._tail then
    return 0
  end

  return self._tail - self._head + 1
end

function Subscription:poll()
  -- Pump the engine's native event queue, dispatching events to every
  -- listener and subscription, then return this subscription's next
  -- matching event.
  self.engine:poll()
  return self:receive()
end

function Subscription:close()
  local handler = self._handler

  if handler ~= nil then
    handler.active = false
    self._handler = nil
  end

  return self
end

Subscription.unsubscribe = Subscription.close

function Subscription:is_active()
  local handler = self._handler
  return handler ~= nil and handler.active
end

function Subscription:clear()
  self._events = {}
  self._head = 1
  self._tail = 0
  return self
end

function DSP:subscribe(event_type, filter)
  local subscription = setmetatable({
    engine = self, _events = {}, _head = 1, _tail = 0,
  }, Subscription)

  subscription._handler = register_event_handler(
    self, event_type, filter, nil, subscription
  )

  return subscription
end

------------------------------------------------------------------------
-- Native queue pumping and dispatch
------------------------------------------------------------------------

local function dispatch_event(handler, event)
  if not event_matches(handler, event) then
    return
  end

  if handler.callback ~= nil then
    handler.callback(event)
  else
    subscription_enqueue(handler.subscription, event)
  end
end

function DSP:poll()
  local state = engine_state(self)

  assert(not state.polling, "recursive DSP:poll() is not allowed")

  -- The native method drains the engine-to-language SPSC queue and
  -- returns an array of event tables.
  local events = native_poll(self)

  assert(type(events) == "table", "native DSP:poll() did not return a table")

  state.polling = true

  local handlers = state.event_handlers

  -- Handlers registered by callbacks during this dispatch do not receive
  -- events from the current native batch. Removed handlers stop receiving
  -- events immediately.
  local handler_count = #handlers
  local first_error

  for event_index = 1, #events do
    local event = events[event_index]

    if type(event) ~= "table" then
      if first_error == nil then
        first_error = ("native DSP event %d is not a table"):format(event_index)
      end
    else
      for handler_index = 1, handler_count do
        local handler = handlers[handler_index]

        if handler.active then
          -- Continue dispatching the whole native batch even if a filter
          -- or callback fails. Otherwise later events in this already
          -- drained batch would be silently lost.
          local ok, message = pcall(dispatch_event, handler, event)

          if not ok and first_error == nil then
            first_error = message
          end
        end
      end
    end
  end

  state.polling = false
  remove_inactive_handlers(state)

  if first_error ~= nil then error(first_error, 0) end

  -- Return the native batch as well. Applications may use subscriptions
  -- and callbacks, inspect this raw batch, or both.
  return events
end

local AudioBuffer = assert(core.AudioBuffer)

function AudioBuffer:__tostring()
  local channels, frames, rate = self.channels, self.frames, self.sample_rate
  local lines = {
    ("dsp.audio_buffer(%d channels, %d frames, %d Hz, %.6g s)")
      :format(channels, frames, rate, frames / rate),
  }
  local preview_count = math.min(frames, 8)

  for channel = 1, channels do
    local stats = self:analyze_channel(channel)
    local summary

    if stats.finite_count == 0 then
      summary = "no finite samples"
    else
      summary = ("min=% .6g max=% .6g peak=%.6g rms=%.6g dc=% .6g")
        :format(stats.min, stats.max, stats.peak, stats.rms, stats.mean)
    end

    if stats.nonfinite_count > 0 then
      summary = summary .. (" nonfinite=%d"):format(stats.nonfinite_count)
    end

    local preview = {}
    for frame = 1, preview_count do
      preview[frame] = ("%.6g"):format(self:get(channel, frame))
    end
    if frames > preview_count then
      preview[#preview + 1] = "..."
    end

    lines[#lines + 1] = ("  ch %d: %s samples=[%s]")
      :format(channel, summary, table.concat(preview, ", "))
  end

  return table.concat(lines, "\n")
end

return core

require 'luason'.globalized()

local history = {}
local command_history = {}  -- Complete source blocks, oldest first

local function append(value)
  history[#history + 1] = tostring(value):gsub("\t", "    ")
end

local function display(...)
  local values = {}

  for i = 1, select("#", ...) do
    values[i] = tostring(select(i, ...))
  end

  append(table.concat(values, "\t"))
end

-- Globals persist between submitted chunks. Overriding print here also means
-- functions defined by earlier submissions continue to print into the UI.
local environment = setmetatable({}, { __index = _G })
environment._G = environment
environment.print = display

local function evaluate(source)
  local chunk = load("return " .. source, "=scratch", "t", environment)

  if not chunk then
    local message
    chunk, message = load(source, "=scratch", "t", environment)
    if not chunk then
      append(message)
      return false
    end
  end

  local results = table.pack(pcall(chunk))

  if not results[1] then
    append(results[2])
    return false
  end

  if results.n > 1 then
    display(table.unpack(results, 2, results.n))
  end

  return true
end

local input = ui.entry {
  multiline = true,
  max_rows = 6,

  on_submit = function(self, source)
    if source == "" then return ui.HANDLED end
    if source == ":quit" then return ui.QUIT end

    append(source)  -- append already splits embedded newlines
    if evaluate(source) then
      command_history[#command_history + 1] = source
      self:set_value("")
    end
    return ui.HANDLED
  end
}

local output = ui.scrollable(ui.widget(function()
  local lines = {}

  for _, line in ipairs(history) do lines[#lines + 1] = ui.text(line) end

  return ui.vbox(lines)
end))

local status_text = "CPU --  Groups --  Synths --"

local status_listener = engine:on("status", function(event)
  status_text = ("CPU %.1f%%  Groups %d  Synths %d"):format(
    event.cpu_percent, event.group_count, event.synth_count
  )
end)

local status_ticker = session.scheduler.add(function(now)
  while true do
    local ok, err = pcall(engine.send, engine, { 0, "status" })
    if not ok then status_text = "Status unavailable: " .. tostring(err) end
    now = coroutine.yield(1.0)
  end
end)

local app = ui.widget(
  function()
    return ui.vbox {
      output:render():border():flex(2),
      input:render():border():flex(1),
      ui.text(status_text .. "  |  PgUp/PgDn to scroll; :quit or Ctrl-C to exit"):border(),
      gap = -1
    }
  end,

  nil,

  { output, input }
)

app = app:catch_event(function(_, event)
  if event.control and event.character == "c" then return ui.QUIT end

  local character = event.character
  if event.meta and not event.control
      and character and character:match("^[1-9]$") then
    local rank = tonumber(character)
    local source = command_history[#command_history - rank + 1]

    if source ~= nil then input:set_value(source):move_cursor(0) end

    return ui.HANDLED
  end
end)

clock:add(require 'luason.jingle':play{})
ui.loop(app)
status_listener:off()
session.scheduler.cancel(status_ticker)
device:stop()

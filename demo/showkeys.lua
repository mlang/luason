local ui = require 'luason.ui'

local displayed = "{}"

local function quote(value) return string.format("%q", value) end

local function format_key(event)
  local fields = {}

  if event.key ~= nil then
    fields[#fields + 1] = "key = " .. quote(event.key)
  end

  if event.character ~= nil then
    fields[#fields + 1] = "character = " .. quote(event.character)
  end

  if event.control then
    fields[#fields + 1] = "control = true"
  end

  if event.meta then
    fields[#fields + 1] = "meta = true"
  end

  if event.shift then
    fields[#fields + 1] = "shift = true"
  end

  return "{ " .. table.concat(fields, ", ") .. " }"
end

local component = ui.widget(
  function() return ui.text(displayed):cursor(0, 0) end,

  function(self, event)
    displayed = format_key(event)

    -- Press plain "q" to leave the program.
    if event.character == "q" and not event.control and not event.meta then
      return ui.QUIT
    end

    return ui.HANDLED
  end
)

ui.loop(component)

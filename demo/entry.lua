local ui = require 'luason.ui'

local status = ""

local name = ui.entry {
  value = "Alice",

  on_change = function(self, value)
    status = "changed: " .. value
  end,

  on_submit = function(self, value)
    status = "submitted: " .. value
    return ui.HANDLED
  end,
}

local save = ui.button("Save", function()
  status = "saving:" .. name:get_value()
end)
local form = ui.vertical { name, save }

local root = form:renderer(function(self)
  return ui.vbox { name:render(), ui.text(status), save:render() }
end)
ui.loop(root)

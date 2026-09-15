local ui = require 'ui'

local status = "Activate a button!"

local function action(label)
  return ui.button(label, function()
    status = "Activated: " .. label
  end)
end

local foo = action("Foo")
local bar = action("Bar")
local baz = action("Baz")
local quit = ui.button("Quit", function() return ui.QUIT end)

-- Focus and navigation.
local left = ui.vertical { foo, bar }
local right = ui.vertical { baz, quit }

-- Layout, independent of navigation.
local left_view = left:renderer(function()
  return ui.vbox { foo:render(), bar:render(), gap = -1, }:inset(1):border("Left")
end)

local right_view = right:renderer(function()
  return ui.vbox { baz:render(), quit:render(), gap = -1, }:inset(1):border("Right")
end)

local columns = ui.horizontal { left_view, right_view }

local root = columns:renderer(function()
  return ui.vbox {
    ui.hbox { left_view:render(), right_view:render(), gap = -1 },
    ui.text(status),
    gap = 1,
  }:inset(1)
end)

ui.loop(root)

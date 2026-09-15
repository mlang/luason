local ui = require 'luason.ui'

ui.loop.fps = 20

local task_id
local received_time

local add = ui.button("Add", function()
  if task_id then return end

  task_id = ui.loop.scheduler.add(function(time)
    while true do
      received_time = time
      time = coroutine.yield(0.1)
    end
  end)
end)

local cancel = ui.button("Cancel", function()
  if task_id then
    ui.loop.scheduler.cancel(task_id)
    task_id = nil
  end
end)

local quit = ui.button("Quit", function()
  return ui.QUIT
end)

local buttons = ui.horizontal { add, cancel, quit }

local root = buttons:renderer(function()
  return ui.vbox {
    ui.text(task_id and "Scheduler: running" or "Scheduler: stopped"),
    ui.text(received_time
      and string.format("Received time: %.6f", received_time)
      or "Received time: --"),
    ui.hbox {
      add:render(),
      cancel:render(),
      quit:render(),
      gap = 1,
    },
    gap = 1,
  }:inset(1):border("Scheduler test")
end)

ui.loop(root)

if task_id then
  ui.loop.scheduler.cancel(task_id)
end

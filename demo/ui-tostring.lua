local ui = require 'luason.ui'

--- DEMO ---

local function panel(title, child)
  return ui.border {
    ui.inset(child, 1),
    title = title,
  }
end

local function stat(title, value, detail)
  return panel(title, ui.vbox {
    ui.text(value),
    ui.text(detail),
  })
end

local header = ui.border {
  ui.align(
    ui.text("MINIUI  /  TERMINAL CONTROL CENTER"),
    "center",
    "center"
  ),
  title = " Dashboard ",
}

local sidebar = panel("Navigation", ui.vbox {
  ui.text("> Overview"),
  ui.text("  Activity"),
  ui.text("  Services"),
  ui.text("  Logs"),
  ui.text(""),
  ui.text("  Status: online"),
})

local stats = ui.hbox {
  stat("CPU",  " 18%", "nominal"):flex(1),
  stat("MEM",  "42%", "2.7 GB"):flex(1),
  stat("DISK", "71%", "healthy"):flex(1),
  gap = -1
}

local activity = ui.stack {
  panel("Recent activity", ui.vbox {
    ui.text("09:41  worker-2     completed backup"),
    ui.text("09:38  gateway      accepted connection"),
    ui.text("09:35  scheduler    started maintenance"),
    ui.text("09:31  monitor      all checks passed"),
    ui.text("09:27  worker-1     uploaded report"),
  }),

  -- The stack lets this small status label sit on top of the panel.
  ui.inset(
    ui.align(ui.text("[ LIVE ]"), "end", "start"),
    { top = 1, right = 1 }
  ),
}

local content = ui.vbox {
  ui.text "System overview":align('center'),
  stats,

  -- This flex child receives all remaining vertical space.
  activity:flex(1),
}

local footer = ui.border {
  ui.align(
    ui.text("Everything is operational"),
    "center",
    "center"
  ),
}

local demo = ui.inset(
  ui.vbox {
    header,

    ui.vbox {
      ui.hbox { sidebar, content:flex(1), gap = -1 }:flex(1),

      footer,
      gap = -1
    }
  },
  1
)

-- Explicit dimensions make the flex and alignment behavior visible.
print(demo:to_string(78, 24))

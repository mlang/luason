local check <const> = require "luason.check"

local ui = {}

local Node = {}
Node.__index = Node

function Node:draw(win, x, y, w, h)
  if w <= 0 or h <= 0 then return end

  self:do_draw(win, x, y, w, h)
end

local nodes = {}

local function split(children, available, horizontal)
  local fixed, total_weight = 0, 0
  local preferred = {}

  for i, child in ipairs(children) do
    if getmetatable(child) == nodes.flex then
      total_weight = total_weight + child.weight
    else
      local w, h = child:measure()
      local size = horizontal and w or h

      preferred[i] = size
      fixed = fixed + size
    end
  end

  local flex_space = math.max(0, available - fixed)
  local space_left = math.max(0, available)
  local flex_left = flex_space
  local weight_left = total_weight
  local result = {}

  for i, child in ipairs(children) do
    local size

    if getmetatable(child) == nodes.flex then
      if weight_left <= 0 then
        size = 0
      else
        size = math.floor(flex_left * child.weight / weight_left)
      end

      flex_left = flex_left - size
      weight_left = weight_left - child.weight
    else
      size = preferred[i]
    end

    size = math.min(size, space_left)
    result[i] = size
    space_left = space_left - size
  end

  return result
end

local function defnode(spec)
  local kind = spec[1]

  local proto = {
    measure = spec.measure,
    do_draw = spec.draw,
    __tostring = function(self) return self:to_string() end,
  }

  -- Instance lookup:
  --   instance -> proto -> Node
  proto.__index = proto
  setmetatable(proto, { __index = Node })

  nodes[kind] = proto

  local namespace = spec.wrapper and Node or ui
  namespace[kind] = function(...) return setmetatable(spec[2](...), proto) end
end

defnode { "text",
  function(value, attr)
    value = tostring(value)
    local lines, width = {}, 0

    -- The sentinel newline preserves empty lines, including a trailing one.
    for line in (value .. "\n"):gmatch("(.-)\n") do
      lines[#lines + 1] = line
      width = math.max(width, utf8.len(line) or 0)
    end

    return { value = value, attr = attr, lines = lines, width = width }
  end,

  measure = function(self)
    return self.width, #self.lines
  end,

  draw = function(self, win, x, y, w, h)
    for i = 1, math.min(h, #self.lines) do
      win:put(y + i - 1, x, self.lines[i], w, self.attr)
    end
  end
}

defnode { "border",
  function(child, title) return { child = child, title = title } end,
  wrapper = true,

  measure = function(self)
    local w, h = self.child:measure()
    w = w + 2
    h = h + 2
    if self.title then
      w = math.max(w, (utf8.len(self.title) or 0) + 4)
    end
    return w, h
  end,
  draw = function(self, win, x, y, w, h)
    if w < 2 or h < 2 then return end

    win:hline(y,         x, x + w - 1)
    win:hline(y + h - 1, x, x + w - 1)
    win:vline(x,         y, y + h - 1)
    win:vline(x + w - 1, y, y + h - 1)

    if self.title and w > 4 then
      win:put(y, x + 2, self.title, w - 4)
    end

    self.child:draw(win, x + 1, y + 1, w - 2, h - 2)
  end
}

defnode { "inset",
  function(child, padding)
    if type(padding) == "number" then
      padding = {
        left = padding, right = padding, top = padding, bottom = padding,
      }
    else
      padding = padding or {}
    end

    return {
      child = child,
      left = padding.left or padding[1] or 0,
      top = padding.top or padding[2] or 0,
      right = padding.right or padding[3] or 0,
      bottom = padding.bottom or padding[4] or 0,
    }
  end,
  wrapper = true,

  measure = function(self)
    local w, h = self.child:measure()

    return w + self.left + self.right, h + self.top + self.bottom
  end,

  draw = function(self, win, x, y, w, h)
    local inner_w = math.max(0, w - self.left - self.right)
    local inner_h = math.max(0, h - self.top - self.bottom)

    self.child:draw(win, x + self.left, y + self.top, inner_w, inner_h)
  end
}

defnode { "hbox",
  function(children)
    return {
      children = children,
      gap = children.joined and -1 or children.gap or 0,
    }
  end,

  measure = function(self)
    local w, h = 0, 0

    for _, child in ipairs(self.children) do
      local cw, ch = child:measure()
      w = w + cw
      h = math.max(h, ch)
    end

    w = w + self.gap * math.max(0, #self.children - 1)

    return math.max(0, w), h
  end,

  draw = function(self, win, x, y, w, h)
    local gaps = self.gap * math.max(0, #self.children - 1)

    -- Negative gaps increase the space available to the children.
    local sizes = split(self.children, w - gaps, true)
    local offset = 0

    for i, child in ipairs(self.children) do
      child:draw(win, x + offset, y, sizes[i], h)
      offset = offset + sizes[i] + self.gap
    end
  end,
}

defnode { "vbox",
  function(children)
    return {
      children = children,
      gap = children.joined and -1 or children.gap or 0,
    }
  end,

  measure = function(self)
    local w, h = 0, 0

    for _, child in ipairs(self.children) do
      local cw, ch = child:measure()
      w = math.max(w, cw)
      h = h + ch
    end

    h = h + self.gap * math.max(0, #self.children - 1)

    return w, math.max(0, h)
  end,

  draw = function(self, win, x, y, w, h)
    local gaps = self.gap * math.max(0, #self.children - 1)
    local sizes = split(self.children, h - gaps, false)
    local offset = 0

    for i, child in ipairs(self.children) do
      child:draw(win, x, y + offset, w, sizes[i])
      offset = offset + sizes[i] + self.gap
    end
  end
}

defnode { "stack",
  function(children) return { children = children, } end,

  measure = function(self)
    local w, h = 0, 0

    for _, child in ipairs(self.children) do
      local cw, ch = child:measure()
      w = math.max(w, cw)
      h = math.max(h, ch)
    end

    return w, h
  end,

  draw = function(self, win, x, y, w, h)
    for _, child in ipairs(self.children) do
      child:draw(win, x, y, w, h)
    end
  end
}

defnode { "flex",
  function(child, weight) return { child = child, weight = weight or 1 } end,
  wrapper = true,

  measure = function(self) return self.child:measure() end,
  draw = function(self, win, x, y, w, h) self.child:draw(win, x, y, w, h) end
}

defnode { "align",
  function(child, horizontal, vertical)
    return {
      child = child,
      horizontal = horizontal or "start",
      vertical = vertical or "start",
    }
  end,
  wrapper = true,

  measure = function(self)
    return self.child:measure()
  end,

  draw = function(self, win, x, y, w, h)
    local child_w, child_h = self.child:measure()

    local draw_w = math.min(w, child_w)
    local draw_h = math.min(h, child_h)

    local dx = 0
    local dy = 0

    if self.horizontal == "center" then
      dx = math.floor((w - draw_w) / 2)
    elseif self.horizontal == "end" then
      dx = w - draw_w
    elseif self.horizontal == "stretch" then
      draw_w = w
    end

    if self.vertical == "center" then
      dy = math.floor((h - draw_h) / 2)
    elseif self.vertical == "end" then
      dy = h - draw_h
    elseif self.vertical == "stretch" then
      draw_h = h
    end

    self.child:draw(win, x + dx, y + dy, draw_w, draw_h)
  end
}

defnode { "cursor",
  function(child, column, row, style)
    return {
      child = child,
      column = column or 0,
      row = row or 0,
      style = style or "normal",
    }
  end,
  wrapper = true,

  measure = function(self)
    return self.child:measure()
  end,

  draw = function(self, win, x, y, w, h)
    self.child:draw(win, x, y, w, h)

    local cx = self.column
    local cy = self.row

    -- Respect this node's allocated region.
    if cx >= 0 and cx < w and cy >= 0 and cy < h then
      win:set_cursor(y + cy, x + cx, self.style)
    end
  end
}

local StringBackend = {}
StringBackend.__index = StringBackend

local function utf8_chars(value)
  local chars = {}

  for _, codepoint in utf8.codes(value) do
    chars[#chars + 1] = utf8.char(codepoint)
  end

  return chars
end

function StringBackend:put(y, x, value, available, attr)
  if y < 0 or y >= self.height or available <= 0 then return end

  local chars = utf8_chars(tostring(value))
  local count = math.min(#chars, available)

  for i = 1, count do
    local column = x + i - 1

    if column >= 0 and column < self.width then
      self.rows[y + 1][column + 1] = chars[i]
    end
  end
end

function StringBackend:hide_cursor()
  self.cursor = nil
end

function StringBackend:set_cursor(y, x, style)
  self.cursor = {
    y = y,
    x = x,
    style = style or "normal",
  }
end

local function new_string_backend(width, height)
  local backend = setmetatable({
    width = width, height = height, rows = {}
  }, StringBackend)

  for y = 1, height do
    local row = {}

    for x = 1, width do
      row[x] = " "
    end

    backend.rows[y] = row
  end

  return backend
end

local function string_backend_result(backend)
  local lines = {}

  for y = 1, backend.height do
    lines[y] = table.concat(backend.rows[y])
  end

  return table.concat(lines, "\n")
end

local N, E, S, W = 1, 2, 4, 8

local line_chars = {
  [0] = " ",

  [N] = "╵",
  [E] = "╶",
  [S] = "╷",
  [W] = "╴",

  [N | S] = "│",
  [E | W] = "─",

  [E | S] = "┌",
  [S | W] = "┐",
  [N | E] = "└",
  [N | W] = "┘",

  [N | E | S] = "├",
  [N | S | W] = "┤",
  [E | S | W] = "┬",
  [N | E | W] = "┴",

  [N | E | S | W] = "┼",
}

local function canvas(cols, rows)
  cols = math.max(0, math.floor(cols))
  rows = math.max(0, math.floor(rows))

  local canvas = { width = cols, height = rows, cells = {}, cursor = nil }

  for y = 1, rows do canvas.cells[y] = {} end

  local function in_bounds(y, x)
    if y < 0 or y >= rows or x < 0 or x >= cols then
      return false
    end

    local clip = canvas.clip

    return not clip or (
      x >= clip.left and x < clip.right
      and y >= clip.top and y < clip.bottom
    )
  end

  local function add_line(y, x, directions, attr)
    if not in_bounds(y, x) then return end

    local row = canvas.cells[y + 1]
    local cell = row[x + 1]

    if cell and cell.kind == "line" then
      cell.mask = cell.mask | directions

      if attr ~= nil then
        cell.attr = attr
      end
    else
      row[x + 1] = {
        kind = "line",
        mask = directions,
        attr = attr,
      }
    end
  end

  function canvas:put(y, x, value, available, attr)
    if y < 0 or y >= self.height then
      return
    end

    local chars = utf8_chars(tostring(value))

    available = available or #chars

    if available <= 0 then
      return
    end

    local count = math.min(#chars, available)
    local row = self.cells[y + 1]

    for i = 1, count do
      local column = x + i - 1

      if in_bounds(y, column) then
        row[column + 1] = { kind = "text", value = chars[i], attr = attr }
      end
    end
  end

  function canvas:hline(y, x1, x2, attr)
    for x = x1, x2 - 1 do
      add_line(y, x, E, attr)
      add_line(y, x + 1, W, attr)
    end
  end

  function canvas:vline(x, y1, y2, attr)
    for y = y1, y2 - 1 do
      add_line(y, x, S, attr)
      add_line(y + 1, x, N, attr)
    end
  end

  function canvas:set_cursor(y, x, style)
    y = math.floor(y)
    x = math.floor(x)

    if not in_bounds(y, x) then
      return
    end

    self.cursor = { y = y, x = x, style = style or "normal" }
  end

  function canvas:with_clip(x, y, w, h, draw)
    local previous = self.clip

    local clip = {
      left = x,
      top = y,
      right = x + math.max(0, w),
      bottom = y + math.max(0, h),
    }

    -- Nested clipping can restrict the existing clip, never expand it.
    if previous then
      clip.left = math.max(clip.left, previous.left)
      clip.top = math.max(clip.top, previous.top)
      clip.right = math.min(clip.right, previous.right)
      clip.bottom = math.min(clip.bottom, previous.bottom)
    end

    self.clip = clip

    -- Restore the previous clip even if drawing raises an error.
    local results = table.pack(pcall(draw))

    self.clip = previous

    if not results[1] then
      error(results[2], 0)
    end

    return table.unpack(results, 2, results.n)
  end

  function canvas:flush(backend)
    assert(check.is.table(backend) and check.is.fn(backend.put),
      "canvas:flush requires a backend with put"
    )

    for y = 0, self.height - 1 do
      local row = self.cells[y + 1]

      for x = 0, self.width - 1 do
        local cell = row[x + 1]
        local attr

        if cell then
          local value
          attr = cell.attr

          if cell.kind == "line"
          then value = assert(line_chars[cell.mask])
          else value = cell.value
          end

          backend:put(y, x, value, 1, attr)
        end
      end
    end

    if self.cursor then
      check.require.fn(backend.set_cursor, "backend cursor positioning")

      backend:set_cursor(self.cursor.y, self.cursor.x, self.cursor.style)
    else
      check.require.fn(backend.hide_cursor, "backend cursor visibility")

      backend:hide_cursor()
    end

    return backend
  end

  return canvas
end

function Node:to_string(width, height)
  local preferred_width, preferred_height = self:measure()

  width = math.floor(width or preferred_width)
  height = math.floor(height or preferred_height)

  if width <= 0 or height <= 0 then
    return ""
  end

  local canvas = canvas(width, height)
  local backend = new_string_backend(width, height)

  self:draw(canvas, 0, 0, width, height)
  canvas:flush(backend)

  return string_backend_result(backend)
end

-----------------------------------------------------------------------------
--- Widgets
-----------------------------------------------------------------------------

ui.HANDLED = {}
ui.QUIT = {}

local Widget = {}
Widget.__index = Widget

-- Widgets form a tree, just as nodes do. Parent links let a widget
-- determine whether the complete path to it is focused.
local function adopt(parent)
  for _, child in ipairs(parent.children) do
    assert(child.parent == nil, "widget already has a parent")
    child.parent = parent
  end

  return parent
end

function ui.widget(render_fn, event_fn, children)
  return adopt(setmetatable({
    render_fn = render_fn,
    event_fn = event_fn,
    children = children or {},
  }, Widget))
end

function Widget:render()
  assert(self.render_fn, "this widget needs a renderer")
  return self:render_fn()
end

function Widget:handle(event)
  if not self:focused() then
    return nil
  end

  if self.event_fn then
    local result = self:event_fn(event)

    if result then
      return result
    end
  end

  for _, child in ipairs(self.children) do
    if child:focused() then
      local result = child:handle(event)

      if result then
        return result
      end
    end
  end
end

-- Ordinary widgets are transparent to focus. Containers override this.
function Widget:focuses(child)
  return true
end

function Widget:focused()
  if not self.parent then
    return true
  end

  return self.parent:focuses(self) and self.parent:focused()
end

-- Select this widget along the entire ancestor path.
function Widget:take_focus()
  local child = self
  local parent = self.parent

  while parent do
    parent:focus_child(child)
    child = parent
    parent = parent.parent
  end
end

-- Transparent wrappers have no selection to update.
function Widget:focus_child(child)
end

-----------------------------------------------------------------------------
--- Focus containers
-----------------------------------------------------------------------------

local Container = setmetatable({}, { __index = Widget })
Container.__index = Container

function Container:active_child()
  return self.children[self.active]
end

function Container:focuses(child)
  return child == self:active_child()
end

function Container:focus_child(child)
  for i, candidate in ipairs(self.children) do
    if candidate == child then
      self.active = i
      return
    end
  end
end

function Container:move_focus(direction)
  local next_index = self.active + direction

  if next_index < 1 or next_index > #self.children then
    return false
  end

  self.active = next_index
  return true
end

function Container:render()
  local rendered = {}

  for i, child in ipairs(self.children) do
    rendered[i] = child:render()
  end

  return self.layout(rendered)
end

function Container:handle(event)
  if not self:focused() then
    return nil
  end

  local child = self:active_child()

  -- Let the active child consume navigation keys first.
  if child then
    local result = child:handle(event)

    if result then
      return result
    end
  end

  -- Modified keys remain available for shortcuts.
  if event.control or event.meta then
    return nil
  end

  local key = event.key
  local direction

  if key == "tab" then
    direction = event.shift and -1 or 1
  elseif not event.shift then
    if key == self.previous_key then
      direction = -1
    elseif key == self.next_key then
      direction = 1
    end
  end

  if direction and self:move_focus(direction) then
    return ui.HANDLED
  end

  -- At a boundary, let an enclosing container handle navigation.
end

function ui.vertical(children)
  return adopt(setmetatable({
    children = children,
    active = 1,
    previous_key = "up",
    next_key = "down",
    layout = ui.vbox
  }, Container))
end

function ui.horizontal(children)
  return adopt(setmetatable({
    children = children,
    active = 1,
    previous_key = "left",
    next_key = "right",
    layout = ui.hbox
  }, Container))
end

-----------------------------------------------------------------------------
--- Transparent wrappers
-----------------------------------------------------------------------------

function Widget:renderer(render_fn)
  return ui.widget(render_fn, nil, { self })
end

function Widget:catch_event(handler)
  return ui.widget(function() return self:render() end, handler, { self })
end

function ui.button(label, on_press)
  return ui.widget(
    function(self)
      local prefix = self:focused() and "> " or "  "
      local node = ui.text(prefix .. label):border()
      if self:focused() then node = node:cursor(1, 1) end
      return node
    end,

    function(self, event)
      if event.key == "enter" or event.character == " " then
        return (on_press and on_press(self)) or ui.HANDLED
      end
    end
  )
end

function ui.entry(value, options)
  if type(value) == "table" and options == nil then
    options = value
    value = options.value
  elseif type(options) == "function" then
    options = { on_change = options }
  end

  options = options or {}
  check.require.table(options, "entry options")
  value = tostring(value or "")

  local initial_chars = utf8_chars(value)

  local function characters(self)
    return utf8_chars(self.text)
  end

  local function notify_change(self)
    if self.on_change then
      return self:on_change(self.text) or ui.HANDLED
    end

    return ui.HANDLED
  end

  local function replace_text(self, chars)
    self.text = table.concat(chars)
    self.cursor_position = math.min(self.cursor_position, #chars)

    return notify_change(self)
  end

  local multiline = options.multiline == true
  local max_rows = math.max(1, math.floor(options.max_rows or 6))

  -- Each line stores the cursor offset at its start. Keeping the final
  -- empty line matters: pressing Enter at EOF must create a cursor row.
  local function editor_lines(chars, position)
    local lines = { { start = 0, chars = {} } }
    local row = 1

    for i, ch in ipairs(chars) do
      if ch == "\n" then
        lines[#lines + 1] = { start = i, chars = {} }
        if i <= position then row = #lines end
      else
        local line = lines[#lines].chars
        line[#line + 1] = ch
      end
    end

    return lines, row, position - lines[row].start
  end

  local function render_entry(entry)
    local chars = characters(entry)
    local position = math.max(0, math.min(entry.cursor_position, #chars))
    local lines, row, column

    if multiline then
      lines, row, column = editor_lines(chars, position)
    else
      lines, row, column = { { chars = chars } }, 1, position
    end

    return setmetatable({
      measure = function()
        return 1, math.min(#lines, max_rows)
      end,

      do_draw = function(_, win, x, y, w, h)
        local visible_rows = multiline and h or 1
        local first = math.max(1, math.min(
          entry.first_row or 1, row, math.max(1, #lines - visible_rows + 1)
        ))
        first = math.max(first, row - visible_rows + 1)
        entry.first_row = first

        local left = math.max(0, math.min(entry.scroll, column))
        left = math.max(left, column - w + 1)
        entry.scroll = left

        for dy = 0, visible_rows - 1 do
          local line = lines[first + dy]
          local visible = {}

          for dx = 1, w do
            visible[dx] = line and line.chars[left + dx] or " "
          end

          win:put(y + dy, x, table.concat(visible), w, entry.attr)
        end

        if entry:focused() then
          win:set_cursor(y + row - first, x + column - left, entry.cursor_style)
        end
      end,
    }, Node)
  end

  local entry = ui.widget(
    render_entry,

    function(self, event)
      local key = event.key

      -- This must precede the generic modified-key guard.
      if multiline and key == "enter" and event.meta
          and not event.control and not event.shift then
        if self.on_submit then
          return self:on_submit(self.text) or ui.HANDLED
        end
        return ui.HANDLED
      end

      if event.control or event.meta then return nil end

      local chars = characters(self)
      local count = #chars

      if multiline then
        if key == "enter" then
          table.insert(chars, self.cursor_position + 1, "\n")
          self.cursor_position = self.cursor_position + 1
          return replace_text(self, chars)
        end

        if key == "up" or key == "down" or key == "home" or key == "end" then
          local lines, row, column = editor_lines(chars, self.cursor_position)
          local target = row

          if key == "up" then
            target = row - 1
          elseif key == "down" then
            target = row + 1
          end

          -- Let a surrounding container navigate at the editor boundary.
          if not lines[target] then return nil end

          local line = lines[target]
          if key == "home" then
            column = 0
          elseif key == "end" then
            column = #line.chars
          end

          self.cursor_position = line.start + math.min(column, #line.chars)
          return ui.HANDLED
        end
      end

      if key == "left" then
        if self.cursor_position > 0 then
          self.cursor_position = self.cursor_position - 1
          return ui.HANDLED
        end

        -- Allow an enclosing horizontal container to navigate.
        return nil

      elseif key == "right" then
        if self.cursor_position < count then
          self.cursor_position = self.cursor_position + 1
          return ui.HANDLED
        end

        return nil

      elseif key == "home" then
        self.cursor_position = 0
        return ui.HANDLED

      elseif key == "end" then
        self.cursor_position = count
        return ui.HANDLED

      elseif key == "backspace" then
        if self.cursor_position > 0 then
          table.remove(chars, self.cursor_position)
          self.cursor_position = self.cursor_position - 1
          return replace_text(self, chars)
        end

        return ui.HANDLED

      elseif key == "delete" then
        if self.cursor_position < count then
          table.remove(chars, self.cursor_position + 1)
          return replace_text(self, chars)
        end

        return ui.HANDLED

      elseif key == "enter" then
        if self.on_submit then
          return self:on_submit(self.text) or ui.HANDLED
        end

        return ui.HANDLED
      end

      local character = event.character

      if character and character ~= "" then
        local inserted = utf8_chars(character)

        for _, char in ipairs(inserted) do
          table.insert(chars, self.cursor_position + 1, char)
          self.cursor_position = self.cursor_position + 1
        end

        return replace_text(self, chars)
      end
    end
  )

  entry.text = value
  entry.scroll = 0
  entry.cursor_position = options.cursor or #initial_chars
  entry.cursor_position = math.max(
    0, math.min(entry.cursor_position, #initial_chars)
  )

  entry.attr = options.attr
  entry.cursor_style = options.cursor_style or "normal"
  entry.on_change = options.on_change
  entry.on_submit = options.on_submit

  function entry:get_value()
    return self.text
  end

  function entry:set_value(new_value)
    self.text = tostring(new_value or "")

    local chars = characters(self)
    self.cursor_position = math.min(self.cursor_position, #chars)
    self.scroll = math.min(self.scroll, self.cursor_position)

    return self
  end

  function entry:move_cursor(position)
    local count = #characters(self)

    self.cursor_position = math.max(
      0, math.min(math.floor(position), count)
    )

    return self
  end

  return entry
end

function ui.scrollable(child)
  local scrollable = ui.widget(
    function(self)
      local content = child:render()

      -- This is only this frame's drawing description.
      -- Persistent state lives on `self`, the widget.
      return setmetatable({
        measure = function()
          return 1, 1
        end,

        do_draw = function(_, win, x, y, w, h)
          local _, content_height = content:measure()

          self.view_height = h
          self.max_offset = math.max(0, content_height - h)

          if self.follow_bottom then
            self.offset = self.max_offset
          else
            self.offset = math.max(
              0, math.min(self.offset, self.max_offset)
            )

            if self.offset == self.max_offset then
              self.follow_bottom = true
            end
          end

          win:with_clip(x, y, w, h, function()
            content:draw(
              win,
              x,
              y - self.offset,
              w,
              math.max(h, content_height)
            )
          end)
        end,
      }, Node)
    end,

    function(self, event)
      if event.meta then return nil end

      if event.control then
        if event.key == "home" then
          self:scroll_to_top()
          return ui.HANDLED
        elseif event.key == "end" then
          self:scroll_to_bottom()
          return ui.HANDLED
        end

        return nil
      end

      local page = math.max(1, self.view_height - 1)

      if event.key == "page-up" then
        self:scroll_by(-page)
        return ui.HANDLED
      elseif event.key == "page-down" then
        self:scroll_by(page)
        return ui.HANDLED
      end
    end,

    { child }
  )

  scrollable.offset = 0
  scrollable.max_offset = 0
  scrollable.view_height = 0
  scrollable.follow_bottom = true

  function scrollable:scroll_by(rows)
    self.offset = math.max(
      0, math.min(self.offset + rows, self.max_offset)
    )

    self.follow_bottom = self.offset == self.max_offset

    return self
  end

  function scrollable:scroll_to_top()
    self.offset = 0
    self.follow_bottom = false
    return self
  end

  function scrollable:scroll_to_bottom()
    -- The next draw computes the latest bottom position.
    self.follow_bottom = true
    return self
  end

  return scrollable
end

ui.loop = require 'luason.ui.loop'
ui.loop.canvas = canvas
ui.loop.quit = ui.QUIT

return ui

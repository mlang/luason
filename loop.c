#define _GNU_SOURCE
#define _POSIX_C_SOURCE 200809L
#define _XOPEN_SOURCE_EXTENDED 1

#include <errno.h>
#include <limits.h>
#include <locale.h>
#include <math.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>  /* stdin, fileno */
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wchar.h>

#include <lua.h>
#include <lauxlib.h>

#include <curses.h>

static double monotonic_time()
{
  struct timespec ts;
#if defined(TIME_MONOTONIC)
  timespec_get(&ts, TIME_MONOTONIC);
#elif defined(__linux__) && defined(CLOCK_MONOTONIC)
  clock_gettime(CLOCK_MONOTONIC, &ts);
#else
# error "No monotonic clock available on this platform"
#endif

  return (double)ts.tv_sec + (double)ts.tv_nsec / 1.0e9;
}

typedef struct {
  lua_Integer id;
  double due;
  lua_State *co;
  int reference;
} Task;

typedef struct {
  Task *tasks;
  size_t count;
  size_t capacity;

  lua_Integer last_id;
  double fps;
} Scheduler;

static const char scheduler_registry_key = 0;

static Scheduler *get_scheduler(lua_State *L)
{
  lua_rawgetp(L, LUA_REGISTRYINDEX, &scheduler_registry_key);
  Scheduler *scheduler = lua_touserdata(L, -1);
  lua_pop(L, 1);
  return scheduler;
}

static void swap_tasks(Task *a, Task *b)
{
  Task temporary = *a;
  *a = *b;
  *b = temporary;
}

static void heap_down(Scheduler *s, size_t parent)
{
  while (parent < s->count / 2) {
    size_t child = parent * 2 + 1;

    if (child + 1 < s->count &&
        s->tasks[child + 1].due < s->tasks[child].due)
      ++child;

    if (s->tasks[parent].due <= s->tasks[child].due)
      break;

    swap_tasks(&s->tasks[parent], &s->tasks[child]);
    parent = child;
  }
}

static void heap_reserve(lua_State *L, Scheduler *s)
{
  if (s->count < s->capacity)
    return;

  size_t limit = SIZE_MAX / sizeof(Task);

  if (s->capacity >= limit)
    luaL_error(L, "scheduler capacity exhausted");

  size_t capacity = s->capacity ? s->capacity : 8;

  if (capacity > limit / 2)
    capacity = limit;
  else
    capacity *= 2;

  Task *tasks = realloc(s->tasks, capacity * sizeof(*tasks));

  if (tasks == NULL)
    luaL_error(L, "cannot grow scheduler heap");

  s->tasks = tasks;
  s->capacity = capacity;
}

/* Requires a free slot. */
static void heap_push(Scheduler *s, Task task)
{
  size_t child = s->count++;
  s->tasks[child] = task;

  while (child != 0) {
    size_t parent = (child - 1) / 2;

    if (s->tasks[parent].due <= s->tasks[child].due)
      break;

    swap_tasks(&s->tasks[parent], &s->tasks[child]);
    child = parent;
  }
}

static Task heap_pop(Scheduler *s)
{
  Task task = s->tasks[0];

  if (--s->count != 0) {
    s->tasks[0] = s->tasks[s->count];
    heap_down(s, 0);
  }

  return task;
}

static int scheduler_add(lua_State *L)
{
  luaL_checktype(L, 1, LUA_TFUNCTION);

  Scheduler *s = get_scheduler(L);

  if (s->last_id == LUA_MAXINTEGER)
    return luaL_error(L, "scheduler task IDs exhausted");

  heap_reserve(L, s);

  lua_State *co = lua_newthread(L);
  lua_pushvalue(L, 1);
  lua_xmove(L, co, 1);

  Task task = {
    .id = ++s->last_id,
    .due = monotonic_time(),
    .co = co,
    .reference = luaL_ref(L, LUA_REGISTRYINDEX),
  };

  heap_push(s, task);

  lua_pushinteger(L, task.id);
  return 1;
}

static int scheduler_cancel(lua_State *L)
{
  lua_Integer id = luaL_checkinteger(L, 1);
  Scheduler *s = get_scheduler(L);

  for (size_t i = 0; i < s->count; ++i) {
    if (s->tasks[i].id != id)
      continue;

    luaL_unref(L, LUA_REGISTRYINDEX, s->tasks[i].reference);
    s->tasks[i] = s->tasks[--s->count];

    /* rebuild after removal. */
    for (size_t parent = s->count / 2; parent != 0;)
      heap_down(s, --parent);

    lua_pushboolean(L, true);
    return 1;
  }

  lua_pushboolean(L, false);
  return 1;
}

/*
 * Resume at most one ready task.
 *
 * Returns the time until the next deadline:
 *   INFINITY: no pending tasks
 *   0:        another task is ready
 *   > 0:      seconds until the next task
 *
 * Preserves L's stack on success; raises Lua errors on failure.
 */
static double scheduler_run_once(lua_State *L)
{
  Scheduler *s = get_scheduler(L);

  if (s->count != 0 && s->tasks[0].due <= monotonic_time()) {
    Task task = heap_pop(s);

    /* Running task stays outside the heap during Lua execution. */
    lua_pushnumber(task.co, task.due);

    int results;
    int status = lua_resume(task.co, L, 1, &results);

    if (status != LUA_OK && status != LUA_YIELD) {
      lua_xmove(task.co, L, 1);
      luaL_unref(L, LUA_REGISTRYINDEX, task.reference);
      lua_error(L);
    }

    if (status == LUA_OK) {
      luaL_unref(L, LUA_REGISTRYINDEX, task.reference);
    } else {
      double delay = 0;
      int first = lua_gettop(task.co) - results + 1;

      if (results != 0 && lua_type(task.co, first) != LUA_TNUMBER) {
        luaL_unref(L, LUA_REGISTRYINDEX, task.reference);
        luaL_error(L, "scheduler delay must be a number");
      }

      if (results != 0) delay = lua_tonumber(task.co, first);

      if (!isfinite(delay) || delay < 0 || !isfinite(task.due + delay)) {
        luaL_unref(L, LUA_REGISTRYINDEX, task.reference);
        luaL_error(L, "scheduler delay must be finite and nonnegative");
      }

      lua_settop(task.co, 0);

      /* Preserve the intended schedule, not completion time. */
      task.due += delay;

      /*
       * Lua may have filled the freed slot by adding tasks.
       * Reinsert first, then drop the coroutine reference if growth fails
       * by protecting the allocation separately below.
       *
       * Normally the slot is still available.
       */
      if (s->count == s->capacity) {
        /*
         * Keep the coroutine rooted on L while releasing its registry
         * reference before a potentially throwing allocation.
         */
        lua_rawgeti(L, LUA_REGISTRYINDEX, task.reference);
        luaL_unref(L, LUA_REGISTRYINDEX, task.reference);
        heap_reserve(L, s);
        task.reference = luaL_ref(L, LUA_REGISTRYINDEX);
      }

      heap_push(s, task);
    }
  }

  if (s->count == 0)
    return INFINITY;

  return fmax(0, s->tasks[0].due - monotonic_time());
}

static int scheduler_gc(lua_State *L)
{
  Scheduler *s = lua_touserdata(L, 1);

  for (size_t i = 0; i < s->count; ++i)
    luaL_unref(L, LUA_REGISTRYINDEX, s->tasks[i].reference);

  free(s->tasks);
  s->tasks = NULL;
  s->count = s->capacity = 0;
  return 0;
}

static void initialize_scheduler(lua_State *L)
{
  lua_rawgetp(L, LUA_REGISTRYINDEX, &scheduler_registry_key);
  bool exists = !lua_isnil(L, -1);
  lua_pop(L, 1);

  if (exists) return;

  Scheduler *s = lua_newuserdatauv(L, sizeof(*s), 1);
  *s = (Scheduler) { .fps = 25 };

  if (luaL_newmetatable(L, "ui.loop.scheduler")) {
    lua_pushcfunction(L, scheduler_gc);
    lua_setfield(L, -2, "__gc");
  }
  lua_setmetatable(L, -2);

  lua_createtable(L, 0, 2);

  lua_pushcfunction(L, scheduler_add);
  lua_setfield(L, -2, "add");

  lua_pushcfunction(L, scheduler_cancel);
  lua_setfield(L, -2, "cancel");

  lua_setiuservalue(L, -2, 1);
  lua_rawsetp(L, LUA_REGISTRYINDEX, &scheduler_registry_key);
}

/*
 * Return stable, convenient names for commonly used curses key codes.
 * Unmapped codes fall back to curses' own keyname().
 */
static const char *normalized_key_name(wint_t key)
{
  switch ((int)key) {
  case KEY_UP:        return "up";
  case KEY_DOWN:      return "down";
  case KEY_LEFT:      return "left";
  case KEY_RIGHT:     return "right";

  case KEY_HOME:      return "home";
  case KEY_END:       return "end";
  case KEY_PPAGE:     return "page-up";
  case KEY_NPAGE:     return "page-down";

  case KEY_IC:        return "insert";
  case KEY_DC:        return "delete";
  case KEY_BACKSPACE: return "backspace";
  case KEY_ENTER:     return "enter";

  case KEY_BTAB:      return "tab";
  case KEY_RESIZE:    return "resize";
  case KEY_MOUSE:     return "mouse";

  default:
    return NULL;
  }
}

/*
 * Returns false without changing the Lua stack when no input is available.
 * Otherwise pushes one event table:
 *
 *   { key = "left" }
 *   { key = "tab", shift = true }
 *   { key = "enter", meta = true }
 *   { character = "a" }
 *   { character = "a", control = true }
 *
 * Character strings are always encoded as UTF-8.
 */
static bool read_key(lua_State *L)
{
  wint_t wch = 0;
  int result = get_wch(&wch);
  bool meta = false, control = false;
  const char *key = NULL;

  if (result == KEY_CODE_YES) {
    const char *name = normalized_key_name(wch);

    if (name == NULL) name = keyname((int)wch);

    lua_createtable(L, 0, 2);

    if (name != NULL) {
      lua_pushstring(L, name);
    } else {
      lua_pushfstring(L, "key-%d", (int)wch);
    }

    lua_setfield(L, -2, "key");

    if (wch == KEY_BTAB) {
      lua_pushboolean(L, 1);
      lua_setfield(L, -2, "shift");
    }

    return true;
  }

  if (result != OK) return false;

  /*
   * ESC followed by an immediately available character means Meta.
   * A curses key code is put back and handled on the next call.
   */
  if (wch == L'\x1b') {
    wint_t next = 0;

    result = get_wch(&next);

    if (result == OK) {
      wch = next;
      meta = true;
    } else if (result == KEY_CODE_YES) {
      (void)ungetch((int)next);
    }
  }

  /*
   * Prefer conventional key names for these ambiguous terminal bytes.
   * For example, Tab and Ctrl-I cannot generally be distinguished.
   */
  switch (wch) {
  case L'\t':
    key = "tab";
    break;

  case L'\r':
  case L'\n':
    key = "enter";
    break;

  case L'\b':
  case L'\x7f':
    key = "backspace";
    break;

  case L'\x1b':
    key = "escape";
    break;
  }

  lua_createtable(L, 0, 3);

  if (key != NULL) {
    lua_pushstring(L, key);
    lua_setfield(L, -2, "key");
  } else {
    /*
     * Represent remaining control characters by their printable names.
     * Space remains an ordinary character.
     */
    if (wch == 0) {
      wch = L'@';
      control = true;
    } else if (wch >= 1 && wch <= 26) {
      wch = L'a' + (wch - 1);
      control = true;
    } else if (wch >= 28 && wch <= 31) {
      wch = L'[' + (wch - 27);
      control = true;
    }

    /*
     * Encode a Unicode scalar value directly, independently of the
     * locale's multibyte output encoding.
     */
    unsigned long code = (unsigned long)wch;
    char bytes[4];
    size_t length;

    if (code > 0x10ffffUL ||
        (code >= 0xd800UL && code <= 0xdfffUL)) {
      luaL_error(L, "invalid Unicode input character");
      return false;
    }

    if (code <= 0x7fUL) {
      bytes[0] = (char)code;
      length = 1;
    } else if (code <= 0x7ffUL) {
      bytes[0] = (char)(0xc0UL | (code >> 6));
      bytes[1] = (char)(0x80UL | (code & 0x3fUL));
      length = 2;
    } else if (code <= 0xffffUL) {
      bytes[0] = (char)(0xe0UL | (code >> 12));
      bytes[1] = (char)(0x80UL | ((code >> 6) & 0x3fUL));
      bytes[2] = (char)(0x80UL | (code & 0x3fUL));
      length = 3;
    } else {
      bytes[0] = (char)(0xf0UL | (code >> 18));
      bytes[1] = (char)(0x80UL | ((code >> 12) & 0x3fUL));
      bytes[2] = (char)(0x80UL | ((code >> 6) & 0x3fUL));
      bytes[3] = (char)(0x80UL | (code & 0x3fUL));
      length = 4;
    }

    lua_pushlstring(L, bytes, length);
    lua_setfield(L, -2, "character");

    if (control) {
      lua_pushboolean(L, 1);
      lua_setfield(L, -2, "control");
    }
  }

  if (meta) {
    lua_pushboolean(L, 1);
    lua_setfield(L, -2, "meta");
  }

  return true;
}

/*
 * The address of these variables is used as a registry key. Registry values
 * remain separate for each lua_State.
 */
static const char canvas_registry_key = 0;
static const char quit_registry_key = 0;

/*
 * backend:put(y, x, value, available, attr)
 *
 * The Lua canvas flushes one cell at a time, so value normally contains
 * exactly one UTF-8 character. Attributes are currently ignored.
 */
static int backend_put(lua_State *L)
{
  int y = (int)luaL_checkinteger(L, 2), x = (int)luaL_checkinteger(L, 3);
  size_t length;
  const char *value = luaL_checklstring(L, 4, &length);
  lua_Integer available = luaL_optinteger(L, 5, 1);

  if (available <= 0 || y < 0 || x < 0) return 0;

  /*
   * The canvas passes complete UTF-8 characters, so use the byte length
   * rather than "available", which is measured in terminal cells.
   */
  if (length > (size_t)INT_MAX) {
    length = INT_MAX;
  }

  (void)mvaddnstr(y, x, value, (int)length);
  return 0;
}

static int backend_hide_cursor(lua_State *L)
{
  (void)L;

  /*
   * Some terminals do not support changing cursor visibility.
   * Treat ERR as non-fatal.
   */
  (void)curs_set(0);
  return 0;
}

static int backend_set_cursor(lua_State *L)
{
  int y = (int)luaL_checkinteger(L, 2), x = (int)luaL_checkinteger(L, 3);
  const char *style = luaL_optstring(L, 4, "normal");
  int rows, cols;
  int visibility = 1;

  getmaxyx(stdscr, rows, cols);

  if (y < 0 || y >= rows || x < 0 || x >= cols) {
    (void)curs_set(0);
    return 0;
  }

  /*
   * Curses only standardizes visibility levels, not actual cursor shapes:
   *
   *   0 = invisible
   *   1 = normal
   *   2 = very visible
   */
  if (strcmp(style, "normal") == 0) {
    visibility = 1;
  } else if (strcmp(style, "strong") == 0 || strcmp(style, "block") == 0) {
    visibility = 2;
  } else {
    return luaL_error(L, "unknown cursor style '%s'", style);
  }

  if (move(y, x) == ERR) {
    (void)curs_set(0);
    return 0;
  }

  (void)curs_set(visibility);
  return 0;
}

static void push_backend(lua_State *L)
{
  lua_createtable(L, 0, 3);

  lua_pushcfunction(L, backend_put);
  lua_setfield(L, -2, "put");

  lua_pushcfunction(L, backend_set_cursor);
  lua_setfield(L, -2, "set_cursor");

  lua_pushcfunction(L, backend_hide_cursor);
  lua_setfield(L, -2, "hide_cursor");
}

/*
 * Render one frame. On entry and successful return:
 *   1: widget
 *   2: canvas constructor
 */
static void render_frame(lua_State *L)
{
  int rows, cols;

  erase();
  getmaxyx(stdscr, rows, cols);

  /* canvas = canvas_constructor(cols, rows) */
  lua_pushvalue(L, 2);
  lua_pushinteger(L, cols);
  lua_pushinteger(L, rows);
  lua_call(L, 2, 1);  /* canvas at index 3 */

  /* node = widget:render() */
  lua_getfield(L, 1, "render");
  if (!lua_isfunction(L, -1))
    luaL_error(L, "widget has no render method");

  lua_pushvalue(L, 1);
  lua_call(L, 1, 1);  /* node at index 4 */

  /* node:draw(canvas, 0, 0, cols, rows) */
  lua_getfield(L, 4, "draw");
  if (!lua_isfunction(L, -1))
    luaL_error(L, "render() did not return a drawable node");

  lua_pushvalue(L, 4);
  lua_pushvalue(L, 3);
  lua_pushinteger(L, 0);
  lua_pushinteger(L, 0);
  lua_pushinteger(L, cols);
  lua_pushinteger(L, rows);
  lua_call(L, 6, 0);

  /* canvas:flush(backend) */
  lua_getfield(L, 3, "flush");
  if (!lua_isfunction(L, -1))
    luaL_error(L, "canvas has no flush method");

  lua_pushvalue(L, 3);
  push_backend(L);
  lua_call(L, 2, 0);

  lua_settop(L, 2);
  refresh();
}

/*
 * Takes the event at stack index 3, restores the stack to two entries,
 * and returns true if the handler returned the configured quit sentinel.
 */
static bool dispatch_key(lua_State *L)
{
  lua_getfield(L, 1, "handle");
  if (!lua_isfunction(L, -1))
    luaL_error(L, "widget has no handle method");

  lua_pushvalue(L, 1);
  lua_pushvalue(L, 3);
  lua_call(L, 2, 1);  /* handler result at index 4 */

  lua_rawgetp(L, LUA_REGISTRYINDEX, &quit_registry_key);
  bool quit = !lua_isnil(L, -1) && lua_rawequal(L, 4, 5);

  lua_settop(L, 2);
  return quit;
}

/*
 * Wait for input or a monotonic deadline. Return poll event flags,
 * or zero on timeout or interruption.
 */
static short wait_for_input(lua_State *L, int fd, double deadline)
{
  double remaining = deadline - monotonic_time();
  if (remaining <= 0.0)
    return 0;

  /*
   * Resize can be pending without the input fd becoming readable.
   * Probe ncurses at least every 100 ms while idle, even at low FPS.
   * This cap also keeps the timeout below one second.
   */
  if (remaining > 0.1)
    remaining = 0.1;

  struct timespec timeout = {
    .tv_sec = 0,
    .tv_nsec = (long)ceil(remaining * 1.0e9),
  };

  struct pollfd input = {
    .fd = fd,
    .events = POLLIN,
  };

  int result = ppoll(&input, 1, &timeout, NULL);
  if (result < 0) {
    int error = errno;
    if (error == EINTR)
      return 0;  /* Recheck deadlines and let ncurses process resize. */

    luaL_error(L, "ppoll: %s", strerror(error));
    return 0;
  }

  if (input.revents & POLLNVAL)
    luaL_error(L, "terminal input fd is invalid");

  return input.revents;
}

static int loop_1(lua_State *L)
{
  Scheduler *scheduler = get_scheduler(L);
  int input_fd = fileno(stdin);
  if (input_fd < 0) {
    int error = errno;
    return luaL_error(L, "fileno(stdin): %s", strerror(error));
  }

  lua_settop(L, 2);
  double next_frame = monotonic_time();
  short input_status = 0;

  for (;;) {
    if (monotonic_time() >= next_frame) {
      render_frame(L);

      /* Keep the frame schedule anchored and skip missed redraws. */
      double period = 1.0 / scheduler->fps;
      next_frame += period;

      double now = monotonic_time();
      if (next_frame <= now)
        next_frame +=
          (floor((now - next_frame) / period) + 1.0) * period;
    }

    /* Give ready tasks and queued input a turn even under sustained load. */
    (void)scheduler_run_once(L);

    /*
     * Probe ncurses before blocking. It may have queued a key through
     * ungetch(), or have a resize to report without fd readiness.
     */
    if (read_key(L)) {
      /* Ctrl-L forces a full repaint, even if curses sees no changes. */
      lua_getfield(L, 3, "control");
      bool control = lua_toboolean(L, -1);
      lua_getfield(L, 3, "meta");
      bool meta = lua_toboolean(L, -1);
      lua_getfield(L, 3, "character");
      const char *character = lua_tostring(L, -1);
      bool repaint = control && !meta && character != NULL
                     && strcmp(character, "l") == 0;
      lua_pop(L, 3);

      if (repaint) {
        lua_pop(L, 1);  /* Consume the event without dispatching it. */
        (void)clearok(stdscr, TRUE);
        next_frame = monotonic_time();
        continue;
      }

      if (dispatch_key(L))
        return 0;

      continue;
    }

    /* Report terminal failure after draining any remaining events. */
    if (input_status & (POLLHUP | POLLERR))
      return luaL_error(L, "terminal input closed or failed");

    double wake = next_frame;
    if (scheduler->count != 0)
      wake = fmin(wake, scheduler->tasks[0].due);

    input_status = wait_for_input(L, input_fd, wake);
  }
}

/*
 * Expects:
 *   1: widget
 *   2: canvas constructor
 */
static int run_loop(lua_State *L)
{
  setlocale(LC_CTYPE, "");

  initscr();
  cbreak();
  noecho();
  nonl();
  keypad(stdscr, TRUE);
  nodelay(stdscr, TRUE);
  intrflush(stdscr, FALSE);
  set_escdelay(25);

  lua_pushcfunction(L, loop_1);

  /* [widget, canvas, loop_1] -> [loop_1, widget, canvas] */
  lua_rotate(L, 1, 1);

  int status = lua_pcall(L, 2, LUA_MULTRET, 0);

  endwin();

  if (status != LUA_OK) return lua_error(L);

  return lua_gettop(L);
}

static bool is_option_key(lua_State *L, int index, const char *name)
{
  return lua_type(L, index) == LUA_TSTRING
    && strcmp(lua_tostring(L, index), name) == 0;
}

/* module.canvas / module.quit */
static int module_index(lua_State *L)
{
  if (is_option_key(L, 2, "canvas")) {
    lua_rawgetp(L, LUA_REGISTRYINDEX, (const void *)&canvas_registry_key);
    return 1;
  }

  if (is_option_key(L, 2, "quit")) {
    lua_rawgetp(L, LUA_REGISTRYINDEX, (const void *)&quit_registry_key);
    return 1;
  }

  if (is_option_key(L, 2, "scheduler")) {
    lua_rawgetp(L, LUA_REGISTRYINDEX, &scheduler_registry_key);
    lua_getiuservalue(L, -1, 1);
    return 1;
  }

  if (is_option_key(L, 2, "fps")) {
    lua_pushnumber(L, get_scheduler(L)->fps);
    return 1;
  }

  return luaL_error(L, "unknown ui.loop option '%s'", luaL_tolstring(L, 2, NULL));
}

/* module.canvas = value / module.quit = value */
static int module_newindex(lua_State *L)
{
  if (is_option_key(L, 2, "canvas")) {
    if (!lua_isnil(L, 3)) luaL_checktype(L, 3, LUA_TFUNCTION);

    lua_pushvalue(L, 3);
    lua_rawsetp(L, LUA_REGISTRYINDEX, (const void *)&canvas_registry_key);

    return 0;
  }

  if (is_option_key(L, 2, "quit")) {
    /*
     * The quit value is an identity sentinel, so any Lua value except
     * nil is acceptable.
     */
    lua_pushvalue(L, 3);
    lua_rawsetp(L, LUA_REGISTRYINDEX, (const void *)&quit_registry_key);

    return 0;
  }

  if (is_option_key(L, 2, "fps")) {
    double fps = luaL_checknumber(L, 3);
    double period = 1.0 / fps;

    if (!isfinite(fps) || fps <= 0 ||
        !isfinite(period) || period <= 0)
      return luaL_error(L, "ui.loop.fps must be finite and positive");

    get_scheduler(L)->fps = fps;
    return 0;
  }

  if (is_option_key(L, 2, "scheduler"))
    return luaL_error(L, "ui.loop.scheduler is read-only");

  return luaL_error(L, "unknown ui.loop option '%s'", luaL_tolstring(L, 2, NULL));
}

/* module(widget) */
static int module_call(lua_State *L)
{
  /*
   * __call receives:
   *   1: module
   *   2: widget
   */
  luaL_checkany(L, 2);
  lua_settop(L, 2);

  /* Remove the implicit module argument, leaving the widget at index 1. */
  lua_remove(L, 1);

  lua_rawgetp(L, LUA_REGISTRYINDEX, (const void *)&canvas_registry_key);

  if (!lua_isfunction(L, 2))
    return luaL_error(L, "ui.loop.canvas must be set before starting the main loop");

  return run_loop(L);
}

int luaopen_luason_ui_loop(lua_State *L)
{
  initialize_scheduler(L);

  /* The module itself is the single loop/configuration instance. */
  lua_newtable(L);

  lua_newtable(L);

  lua_pushcfunction(L, module_index);
  lua_setfield(L, -2, "__index");

  lua_pushcfunction(L, module_newindex);
  lua_setfield(L, -2, "__newindex");

  lua_pushcfunction(L, module_call);
  lua_setfield(L, -2, "__call");

  lua_setmetatable(L, -2);

  return 1;
}

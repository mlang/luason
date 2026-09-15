local gccjit = require "luason.jit"

local function build_stats()
  local ctx <close> = gccjit.new {
    optimization_level = 3,
    -- dump_generated_code = true,
  }

  local api = ctx:import_lua()
  local int = api.int_type
  local number = api.number_type

  local fn, entry = api:new_function "jit_stats"

  --------------------------------------------------------------------------
  -- Control-flow graph
  --------------------------------------------------------------------------

  local empty       = fn:new_block "empty"
  local initialize  = fn:new_block "initialize"
  local loop_test   = fn:new_block "loop_test"
  local update      = fn:new_block "update"
  local set_minimum = fn:new_block "set_minimum"
  local test_maximum = fn:new_block "test_maximum"
  local set_maximum = fn:new_block "set_maximum"
  local advance     = fn:new_block "advance"
  local finish      = fn:new_block "finish"

  --------------------------------------------------------------------------
  -- Locals used by the generated function
  --------------------------------------------------------------------------

  local i = fn:new_local(int, "i")

  local sum          = fn:new_local(number, "sum")
  local compensation = fn:new_local(number, "compensation")
  local mean         = fn:new_local(number, "mean")
  local m2           = fn:new_local(number, "m2")
  local minimum      = fn:new_local(number, "minimum")
  local maximum      = fn:new_local(number, "maximum")

  -- Algorithm temporaries. Assignments preserve the necessary sequencing.
  local y      = fn:new_local(number, "y")
  local t      = fn:new_local(number, "t")
  local delta  = fn:new_local(number, "delta")
  local delta2 = fn:new_local(number, "delta2")

  --------------------------------------------------------------------------
  -- Entry: inspect the actual number of Lua arguments.
  --
  -- The current API calls this helper "gettop", not "get_top".
  --------------------------------------------------------------------------

  local n = api:gettop(entry)

  entry:end_with_conditional(
    n:eq(int(0)),
    empty,
    initialize
  )

  --------------------------------------------------------------------------
  -- No arguments: return nil and an explanatory message.
  --------------------------------------------------------------------------

  api:push_nil(empty)
  api:push_string(
    empty,
    ctx:new_string "stats expects at least one numeric argument"
  )
  empty:end_with_return(int(2))

  --------------------------------------------------------------------------
  -- Initialize from the first sample.
  --
  -- check_number emits luaL_checknumber and captures its result in a local.
  --------------------------------------------------------------------------

  local first = api:check_number(initialize, 1)

  initialize:assign(sum, first)
  initialize:assign(compensation, number(0))
  initialize:assign(mean, first)
  initialize:assign(m2, number(0))
  initialize:assign(minimum, first)
  initialize:assign(maximum, first)
  initialize:assign(i, int(2))
  initialize:end_with_jump(loop_test)

  --------------------------------------------------------------------------
  -- for i = 2, n
  --------------------------------------------------------------------------

  loop_test:end_with_conditional(
    i:le(n),
    update,
    finish
  )

  -- Here the stack index is a generated int expression rather than a
  -- Lua numeric constant. The wrapper passes it through unchanged.
  local x = api:check_number(update, i)

  --------------------------------------------------------------------------
  -- Kahan compensated summation:
  --
  --   y = x - compensation
  --   t = sum + y
  --   compensation = (t - sum) - y
  --   sum = t
  --------------------------------------------------------------------------

  update:assign(y, x - compensation)
  update:assign(t, sum + y)
  update:assign(compensation, (t - sum) - y)
  update:assign(sum, t)

  --------------------------------------------------------------------------
  -- Welford's online mean and variance:
  --
  --   delta = x - mean
  --   mean = mean + delta / i
  --   delta2 = x - mean
  --   m2 = m2 + delta * delta2
  --
  -- m2 is the running sum of squared deviations from the mean.
  --------------------------------------------------------------------------

  update:assign(delta, x - mean)
  update:assign(mean, mean + delta / i:cast_to(number))
  update:assign(delta2, x - mean)
  update:assign(m2, m2 + delta * delta2)

  --------------------------------------------------------------------------
  -- Update minimum and maximum using explicit branches.
  --------------------------------------------------------------------------

  update:end_with_conditional(
    x:lt(minimum),
    set_minimum,
    test_maximum
  )

  set_minimum:assign(minimum, x)
  set_minimum:end_with_jump(test_maximum)

  test_maximum:end_with_conditional(
    x:gt(maximum),
    set_maximum,
    advance
  )

  set_maximum:assign(maximum, x)
  set_maximum:end_with_jump(advance)

  --------------------------------------------------------------------------
  -- Next sample.
  --------------------------------------------------------------------------

  advance:assign_op(i, "+=", int(1))
  advance:end_with_jump(loop_test)

  --------------------------------------------------------------------------
  -- Return six Lua results:
  --
  --   count, sum, mean, population_variance, minimum, maximum
  --
  -- n is C int, whereas lua_pushinteger expects lua_Integer.
  --------------------------------------------------------------------------

  api:push_integer(finish, n:cast_to(api.integer_type))
  api:push_number(finish, sum)
  api:push_number(finish, mean)
  api:push_number(finish, m2 / n:cast_to(number))
  api:push_number(finish, minimum)
  api:push_number(finish, maximum)

  finish:end_with_return(int(6))

  --------------------------------------------------------------------------
  -- Optional: inspect the generated IR or control-flow graph.
  --------------------------------------------------------------------------

  -- ctx:dump_to_file("jit_stats.c", false)
  -- fn:dump_to_dot("jit_stats.dot")

  local result = ctx:compile()

  -- The returned Lua closure retains result as an upvalue, keeping the
  -- machine code alive after this function's context is closed.
  return result:get_lua_function "jit_stats"
end

local stats = build_stats()

----------------------------------------------------------------------------
-- Call the generated function directly from Lua.
----------------------------------------------------------------------------

local count, sum, mean, variance, minimum, maximum =
  stats(2, 4, 4, 4, 5, 5, 7, 9)

print(("count    = %d"):format(count))
print(("sum      = %.12g"):format(sum))
print(("mean     = %.12g"):format(mean))
print(("variance = %.12g"):format(variance))
print(("minimum  = %.12g"):format(minimum))
print(("maximum  = %.12g"):format(maximum))

assert(count == 8)
assert(math.abs(sum - 40) < 1e-5)
assert(math.abs(mean - 5) < 1e-5)
assert(math.abs(variance - 4) < 1e-5)
assert(minimum == 2)
assert(maximum == 9)

-- Single-sample input takes the initialization-to-finish path.
local n1, s1, m1, v1, lo1, hi1 = stats(42)
assert(n1 == 1 and s1 == 42 and m1 == 42)
assert(v1 == 0 and lo1 == 42 and hi1 == 42)

-- Empty input takes the separate error-result path.
local value, message = stats()
assert(value == nil)
print(message)

-- Invalid numeric input raises an ordinary Lua error through
-- luaL_checknumber, which Lua's pcall can catch.
local ok, err = pcall(stats, 1, 2, "not a number")
assert(not ok)
print(err)

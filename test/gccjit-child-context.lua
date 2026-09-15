-- This verifies that:
--   * a child can reference functions and types from its parent;
--   * a child can be compiled and released independently;
--   * a second child can subsequently be created and compiled;
--   * gcc_jit_result keeps generated code alive after its context is closed.

local gccjit = require "luason.jit.gccjit"

local first
local second

do
  local parent <close> = gccjit.new {
    optimization_level = 3,
  }

  --------------------------------------------------------------------------
  -- Parent-context types and imported Lua function
  --------------------------------------------------------------------------

  local void_type = parent:get_type "void"
  local int_type = parent:get_type "int"

  local integer_type =
    parent:get_int_type(gccjit.lua_abi.integer_size, 'signed')

  local lua_state_type =
    parent:new_opaque_struct_type("lua_State")

  local lua_state_ptr_type =
    lua_state_type.pointer

  local push_L =
    parent:new_param(lua_state_ptr_type, "L")

  local push_value =
    parent:new_param(integer_type, "value")

  local lua_pushinteger = parent:new_function {
    kind = "imported",
    name = "lua_pushinteger",
    returns = void_type,
    params = { push_L, push_value },
  }

  --------------------------------------------------------------------------
  -- A function defined entirely in the parent context
  --------------------------------------------------------------------------

  local parent_value = parent:new_function {
    kind = "internal",
    name = "parent_value",
    returns = int_type,
    params = {},
  }

  do
    local entry = parent_value:new_block "entry"
    entry:end_with_return(parent:new_int(int_type, 40))
  end

  --------------------------------------------------------------------------
  -- Compile one child context
  --------------------------------------------------------------------------

  local function compile_child(symbol, increment)
    local child <close> = parent:new_child()

    local L = child:new_param(lua_state_ptr_type, "L")

    local lua_function = child:new_function {
      kind = "exported",
      name = symbol,
      returns = int_type,
      params = { L },
    }

    local entry = lua_function:new_block "entry"

    -- This call crosses from the child context into a function declared in
    -- the parent context. Construct the call through the child context.
    local inherited_value = child:new_call(parent_value, {})

    local value = child:new_binary_op(
      "+", int_type, inherited_value, child:new_int(int_type, increment)
    )

    local lua_value = child:new_cast(value, integer_type)

    entry:add_eval(child:new_call(lua_pushinteger, { L, lua_value }))

    -- One Lua result was pushed.
    entry:end_with_return(child:new_int(int_type, 1))

    local result = child:compile()

    -- get_lua_function() keeps result alive as a closure upvalue. The local
    -- child context is closed when this function returns.
    return result:get_lua_function(symbol)
  end

  first = compile_child("first_child_function", 1)

  -- At this point the first child context has been released.
  collectgarbage()
  assert(first() == 41, "first child returned the wrong result")

  -- Create and compile another child of the same parent.
  second = compile_child("second_child_function", 2)

  -- The first compiled result should remain usable after compiling and
  -- releasing the second child.
  collectgarbage()
  assert(first() == 41, "first child stopped working")
  assert(second() == 42, "second child returned the wrong result")
end

-- The top-level parent context has now also been released. Compiled results
-- should remain alive through the hidden result upvalues installed by
-- get_lua_function().
collectgarbage "collect"

assert(first() == 41, "first result did not survive parent release")
assert(second() == 42, "second result did not survive parent release")

print "gccjit child-context test passed"

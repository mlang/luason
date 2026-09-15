--------------------------------------------------------------------------
-- Structured code builder
--------------------------------------------------------------------------

local check <const> = require "luason.check"

local code_mt = {}
code_mt.__index = code_mt

local next_region_id = 0

local function fresh_name(prefix)
  next_region_id = next_region_id + 1
  return ("%s.%d"):format(prefix, next_region_id)
end

local function new_code(fn, block, loop)
  return setmetatable({
    _function = fn,
    _block = block,
    _loop = loop,
    _sealed = false,
  }, code_mt)
end

function code_mt:_require_live()
  assert(not self._sealed, "code region is no longer active")
  assert(self._block, "current control-flow path has terminated")
  return self._block
end

function code_mt:_consume()
  local block = self:_require_live()
  self._block = nil
  return block
end

function code_mt:_finish()
  local block = self._block
  self._block = nil
  self._sealed = true
  return block
end

local function build_region(fn, block, loop, callback)
  local code = new_code(fn, block, loop)

  if callback then
    callback(code)
  end

  return code:_finish()
end

local function evaluate_condition(code, condition)
  if type(condition) == "function" then
    condition = condition(code)
  end

  assert(condition ~= nil, "condition callback did not return a value")
  return condition
end

--------------------------------------------------------------------------
-- Basic statements
--------------------------------------------------------------------------

function code_mt:eval(value)
  self:_require_live():add_eval(value)
end

function code_mt:assign(destination, value)
  self:_require_live():assign(destination, value)
end

function code_mt:assign_op(destination, operation, value)
  self:_require_live():assign_op(destination, operation, value)
end

function code_mt:comment(text)
  self:_require_live():add_comment(text)
end

function code_mt:call(fn, arguments)
  return self:_require_live():add_call(fn, arguments)
end

function code_mt:return_(value)
  self:_consume():end_with_return(value)
end

--------------------------------------------------------------------------
-- Conditional
--------------------------------------------------------------------------

function code_mt:if_(condition, then_body, else_body)
  local fn = self._function
  local name = fresh_name "if"

  -- Evaluating a callback condition may itself add statements or nested
  -- structured control flow.
  condition = evaluate_condition(self, condition)

  local incoming = self:_consume()
  local on_true = fn:new_block(name .. ".true")
  local on_false = fn:new_block(name .. ".false")

  incoming:end_with_conditional(condition, on_true, on_false)

  local true_tail = build_region(
    fn, on_true, self._loop, then_body
  )

  local false_tail = build_region(
    fn, on_false, self._loop, else_body
  )

  if true_tail and false_tail then
    local after = fn:new_block(name .. ".end")

    true_tail:end_with_jump(after)
    false_tail:end_with_jump(after)

    self._block = after
  elseif true_tail then
    -- The false branch terminated, so only the true branch continues.
    self._block = true_tail
  elseif false_tail then
    -- The true branch terminated, so only the false branch continues.
    self._block = false_tail
  else
    -- Both branches terminated.
    self._block = nil
  end
end

--------------------------------------------------------------------------
-- Switch
--------------------------------------------------------------------------

function code_mt:switch_(expression, cases, default_body)
  check.require.table(cases, "switch cases")
  assert(default_body == nil or type(default_body) == "function",
    "switch default body must be a function"
  )

  -- Normalize and validate the specification before consuming the cursor.
  local specs = {}

  for i = 1, rawlen(cases) do
    local case = cases[i]

    check.require.table(case, ("switch case %d"):format(i))
    check.require.fn(case.body, ("switch case %d body"):format(i))

    local minimum, maximum

    if case.value ~= nil then
      assert(case.min == nil and case.max == nil,
        ("switch case %d cannot combine value with min/max"):format(i)
      )

      minimum = case.value
      maximum = case.value
    else
      assert(case.min ~= nil and case.max ~= nil,
        ("switch case %d requires value or min/max"):format(i)
      )

      minimum = case.min
      maximum = case.max
    end

    specs[i] = { minimum = minimum, maximum = maximum, body = case.body }
  end

  local fn = self._function
  local context = fn.context
  local name = fresh_name "switch"

  expression = evaluate_condition(self, expression)

  local incoming = self:_consume()
  local default_entry = fn:new_block(name .. ".default")

  -- Create the continuation lazily. If every branch returns or continues,
  -- there is no continuation, and no unreachable block should be created.
  local after

  local function continuation()
    if not after then after = fn:new_block(name .. ".end") end

    return after
  end

  local enclosing = self._loop

  -- This control context intercepts break but preserves the enclosing
  -- loop's continue target. Nested switches inherit that target too.
  local scope = {
    get_break_target = continuation,
    continue_target = enclosing and enclosing.continue_target,
  }

  local jit_cases = {}
  local entries = {}

  for i, spec in ipairs(specs) do
    local entry = fn:new_block(("%s.case%d"):format(name, i))

    entries[i] = entry
    jit_cases[i] = context:new_case(spec.minimum, spec.maximum, entry)
  end

  incoming:end_with_switch(expression, default_entry, jit_cases)

  for i, spec in ipairs(specs) do
    local tail = build_region(fn, entries[i], scope, spec.body)

    if tail then
      -- Implicit break: cases never fall through.
      tail:end_with_jump(continuation())
    end
  end

  local default_tail = build_region(fn, default_entry, scope, default_body)

  if default_tail then default_tail:end_with_jump(continuation()) end

  self._block = after
end

function code_mt:while_(condition, body)
  local fn = self._function
  local name = fresh_name "while"

  local incoming = self:_consume()

  local test_entry = fn:new_block(name .. ".test")
  local body_entry = fn:new_block(name .. ".body")
  local after = fn:new_block(name .. ".end")

  incoming:end_with_jump(test_entry)

  -- Use a code cursor for the condition as well. This permits:
  --
  --   while_(function(test)
  --     test:assign(x, next_value())
  --     return x:ne(eof)
  --   end, ...)
  --
  local test_code = new_code(fn, test_entry, self._loop)
  local test_value = evaluate_condition(test_code, condition)
  local test_tail = test_code:_finish()

  assert(test_tail, "while condition terminated control flow")

  test_tail:end_with_conditional(test_value, body_entry, after)

  local loop = {
    break_target = after,
    continue_target = test_entry,
  }

  local body_tail = build_region(fn, body_entry, loop, body)

  if body_tail then
    body_tail:end_with_jump(test_entry)
  end

  self._block = after
end

function code_mt:for_(initializer, condition, step, body)
  local fn = self._function
  local name = fresh_name "for"

  if initializer then
    initializer(self)
  end

  local incoming = self:_consume()

  local test_entry = fn:new_block(name .. ".test")
  local body_entry = fn:new_block(name .. ".body")
  local step_entry = fn:new_block(name .. ".step")
  local after = fn:new_block(name .. ".end")

  incoming:end_with_jump(test_entry)

  local test_code = new_code(fn, test_entry, self._loop)
  local test_value = evaluate_condition(test_code, condition)
  local test_tail = test_code:_finish()

  assert(test_tail, "for condition terminated control flow")

  test_tail:end_with_conditional(test_value, body_entry, after)

  local loop = {
    break_target = after,

    -- C-style continue executes the step before testing again.
    continue_target = step_entry,
  }

  local body_tail = build_region(fn, body_entry, loop, body)

  if body_tail then
    body_tail:end_with_jump(step_entry)
  end

  local step_tail = build_region(fn, step_entry, loop, step)

  if step_tail then
    step_tail:end_with_jump(test_entry)
  end

  self._block = after
end

function code_mt:break_()
  local scope = assert(self._loop, "break used outside a loop or switch")
  local target = scope.break_target

  if not target and scope.get_break_target then
    target = scope.get_break_target()
  end

  assert(target, "control scope has no break target")

  self:_consume():end_with_jump(target)
end

function code_mt:continue_()
  local scope = self._loop
  local target = scope and scope.continue_target

  assert(target, "continue used outside a loop")

  self:_consume():end_with_jump(target)
end

return function(gccjit)
  gccjit["function"].body = function(self, callback)
    local entry = self:new_block "entry"
    local code = new_code(self, entry, nil)

    local result = callback(code)

    if code._block then
      -- Returning an expression from the callback is shorthand for a
      -- generated return statement. Returning nil generates a void return.
      code:return_(result)
    elseif result ~= nil then
      error("function body returned a value after terminating control flow")
    end

    code:_finish()
    return self
  end
function gccjit.context:import_lua()
  local abi = gccjit.lua_abi

  assert(
    abi.integer_size,
    "lua_stack.import requires abi.integer_size"
  )

  assert(
    abi.number_type,
    "lua_stack.import requires abi.number_type"
  )

  local api = { context = self }

  --------------------------------------------------------------------------
  -- ABI types
  --------------------------------------------------------------------------

  api.void_type = self:get_type "void"
  api.int_type = self:get_type "int"
  api.size_type = self:get_type "size_t"
  api.void_ptr_type = self:get_type "void *"
  api.string_type = self:get_type "const char *"

  api.integer_type = self:get_int_type(abi.integer_size, "signed")
  api.number_type = self:get_type(abi.number_type)

  api.state_type = self:new_opaque_struct_type "lua_State"
  api.state_ptr_type = api.state_type.pointer

  -- A lua_CFunction returns int.
  api.cfunction_return_type = api.int_type

  --------------------------------------------------------------------------
  -- Constants
  --------------------------------------------------------------------------

  function api:int(value) return self.int_type(value) end
  function api:integer(value) return self.integer_type(value) end
  function api:number(value) return self.number_type(value) end
  function api:size(value) return self.size_type(value) end
  function api:result_count(value) return self.int_type(value) end

  --------------------------------------------------------------------------
  -- Imported Lua API functions
  --------------------------------------------------------------------------

  local next_local = 0

  local function wrap(imported, capture)
    local params = imported.params
    local return_type = imported.return_type

    return function(_, block, ...)
      local fn = block["function"]
      local argc = select("#", ...)

      assert(argc == #params - 1, "wrong number of arguments")

      -- Convention: both functions take lua_State * as parameter 1.
      local args = { fn.params[1], ... }

      for i = 2, argc + 1 do
        local value = args[i]

        -- Convert Lua numeric constants using the declared parameter type.
        -- Other arguments must already be JIT expressions.
        if type(value) == "number" then
          local parameter_type = params[i].type
          args[i] = parameter_type(value)
        end
      end

      local call = self:new_call(imported, args)

      if capture then
        next_local = next_local + 1

        local value = fn:new_local(
          return_type,
          ("lua_result_%d"):format(next_local)
        )

        block:assign(value, call)
        return value
      end

      block:add_eval(call)
    end
  end

  api.functions = {}

  local function import(method, symbol, capture, returns, parameter_types)
    local params = {}

    for i, parameter_type in ipairs(parameter_types) do
      params[i] = self:new_param(parameter_type, ("arg%d"):format(i))
    end

    local imported = self:new_function {
      kind = "imported", name = symbol, returns = returns, params = params
    }

    api.functions[symbol] = imported
    api[method] = wrap(imported, capture)
  end

  -- Stack inspection/conversion.

  import("gettop", "lua_gettop", true, api.int_type, { api.state_ptr_type })
  import("type_of", "lua_type", true, api.int_type, { api.state_ptr_type, api.int_type })
  import("to_boolean", "lua_toboolean", true, api.int_type, { api.state_ptr_type, api.int_type })
  import("to_userdata", "lua_touserdata", true, api.void_ptr_type, { api.state_ptr_type, api.int_type })
  import("check_integer", "luaL_checkinteger",true,  api.integer_type, { api.state_ptr_type, api.int_type })
  import("check_number", "luaL_checknumber", true, api.number_type, { api.state_ptr_type, api.int_type })
  import("check_lstring", "luaL_checklstring", true, api.string_type, { api.state_ptr_type, api.int_type, api.size_type.pointer })

  -- Stack modification.

  import("set_top", "lua_settop", false, api.void_type, { api.state_ptr_type, api.int_type })
  import("push_nil", "lua_pushnil", false, api.void_type, { api.state_ptr_type })
  import("push_boolean", "lua_pushboolean", false, api.void_type, { api.state_ptr_type, api.int_type })
  import("push_integer", "lua_pushinteger", false, api.void_type, { api.state_ptr_type, api.integer_type })
  import("push_number", "lua_pushnumber", false, api.void_type, { api.state_ptr_type, api.number_type })
  import("push_string", "lua_pushstring", false, api.string_type, { api.state_ptr_type, api.string_type })
  import("push_lstring", "lua_pushlstring", false, api.string_type, { api.state_ptr_type, api.string_type, api.size_type })
  import("push_lightuserdata", "lua_pushlightuserdata", false, api.void_type, { api.state_ptr_type, api.void_ptr_type })
  import("push_value", "lua_pushvalue", false, api.void_type, { api.state_ptr_type, api.int_type })
  function api:check_string(block, index)
    return self:check_lstring(
      block, index, self.context:new_null(self.size_type.pointer)
    )
  end

  function api:pop(block, count)
    self:set_top(block, -count - 1)
  end

  function api:new_function(name)
    local fn = self.context:new_function {
      kind = "exported",
      name = name,
      returns = self.int_type,
      params = { self.context:new_param(self.state_ptr_type, "L"), }
    }

    return fn, fn:new_block "entry"
  end

  return api
end
end

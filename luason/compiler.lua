local Waveform = require "luason.waveform"
local check = require "luason.check"

local prim, frontend, Compilation, Graph, Record = {}, {}, {}, {}, {}

Compilation.__index = Compilation
Graph.__index = Graph
Record.__index = Record

--- Register a graph primitive and its frontend constructor.
---
--- `spec[1]` is the unique operation name. `spec[2]`, when non-nil, is
--- installed under that name in each DSL environment; its interface is
--- primitive-defined. Remaining fields form the prototype of the primitive's
--- per-node compilation record.
---
--- Compiler hooks:
---
---   prepare(self)
---     Validate primitive-specific constraints and derive compilation
---     metadata after inputs, ports, rates, and topology have been checked.
---     Called once; producer records are available. Must not emit code.
---
---   declare_state(self, c)
---     Declare persistent state fields. Called once before the state struct
---     is created.
---
---   initial_rvalue(self, port) -> rvalue
---     Build an initialization expression for an output.
---     Resolve inputs through self:init_input(index).
---     Must not emit statements or depend on processing locals/state.
---     Evaluation must be safe to duplicate.
---
---   initialize_state(self, c, code)
---     Emit primitive-specific state initialization after zero-initialization.
---     self.c.controls contains the initializer's creation-control argument.

---   declare_locals(self, c, fn) -> table
---     Declare temporaries for one process entry point. Called independently
---     for each generated process function.
---
---   process_begin(self, c, code)
---     Emit setup before processing this node.
---
---   step(self, c, code, frame)
---     Emit the node computation. Required. `frame` is the current sample
---     index for audio-rate nodes and nil for block/constant-rate nodes.
---
---   process_end(self, c, code)
---     Emit teardown or persistent-state writeback after processing the node.
---
--- `self` is the primitive's per-node compilation record. It contains:
---
---   self.id
---     The node's topological index.
---
---   self.node
---     The frontend graph node.
---
---   self.instance_constant
---     Whether this record's outputs are fixed for the instance's lifetime
---     and can be expressed during initialization.
---     Normally inferred from initial_rvalue and input eligibility.
---     prepare() may explicitly set it, as parameter records do.
---
---   self.c
---     The owning Compilation.
---
--- It also provides during process generation:
---
---   self:producer(index)
---     Return the compilation record producing an input.
---
---   self:input(index, frame)
---     Resolve an input expression.
---
---   self:output(port, frame)
---     Resolve an output lvalue.
---
---   self:write(port, code, frame, value)
---     Assign an output value.
---
--- `c` is the active Compilation context; `code` is a GCC JIT code block.
local function defprim(spec)
  check.require.table(spec, "primitive definition")

  local name = check.require.string(spec[1], "primitive name")
  assert(not prim[name], "duplicate primitive: " .. name)

  local constructor = spec[2]

  local proto = { name = name }
  proto.__index = proto
  setmetatable(proto, Record)

  for key, value in pairs(spec) do
    if check.is.string(key) then proto[key] = value end
  end

  prim[name] = proto

  if constructor ~= nil then frontend[name] = constructor end

  return proto
end

local RATE = { audio = 3, block = 2, const = 1 }
check.define("rate", function(rate) return RATE[rate] end)
local function maxrate(inputs)
  local best = "const"

  for i = 1, #inputs do
    local rate = inputs[i].node.rate
    if RATE[rate] > RATE[best] then best = rate end
  end

  return best
end

local Value = {}
function Value:__index(key)
  if key == "node" then return self.graph.nodes[self.id] end

  return rawget(Value, key)
end

local Sequence = {}
Sequence.__index = Sequence

function Graph:append(op, rate, output_count, inputs, attrs)
  output_count = math.tointeger(output_count)
  assert(output_count and output_count >= 0,
    "output_count must be a non-negative integer"
  )
  rate = check.require.rate(rate)
  inputs = inputs or {}
  attrs = attrs or {}

  local id = #self.nodes + 1
  assert(prim[op], "undefined primitive: " .. op)
  local node = {
    op = op, rate = rate, output_count = output_count, inputs = inputs
  }

  for attr, value in pairs(attrs) do node[attr] = value end
  self.nodes[id] = node

  if output_count == 0 then return nil end

  local outputs = {}
  for port = 1, output_count do
    outputs[port] = setmetatable({ graph = self, id = id, port = port }, Value)
  end
  if #outputs == 1 then return outputs[1] end
  return setmetatable(outputs, Sequence)
end

function Graph:lift(value)
  if getmetatable(value) == Value then
    assert(value.graph == self, "cannot mix values from different graphs")
    return value
  end

  check.require.number(value, "value")
  return self:append("const", "const", 1, {}, { value = value })
end

local active
local function context()
  return assert(active, "DSL operation used outside compiler.def")
end

local function emit(spec)
  check.require.table(spec, "emit specification")

  local g = context()
  local source_inputs = spec.inputs or {}
  local inputs = {}

  check.require.table(source_inputs, "emit inputs")
  assert(spec.attrs == nil or check.is.table(spec.attrs),
    "emit attrs must be a table"
  )

  for i = 1, #source_inputs do inputs[i] = g:lift(source_inputs[i]) end

  return g:append(
    spec[1], spec.rate or maxrate(inputs), spec.outputs, inputs, spec.attrs
  )
end

local function seqlen(value)
  if getmetatable(value) == Value then return nil end
  if check.is.table(value) then return rawlen(value) end

  return nil
end

function Sequence:transpose()
  local rows = rawlen(self)

  if rows == 0 then return setmetatable({}, Sequence) end

  local columns

  for row = 1, rows do
    local n = seqlen(self[row])

    assert(n ~= nil, ("transpose: row %d must be a sequence"):format(row))

    if columns == nil
    then columns = n
    else assert(n == columns, "transpose requires a rectangular sequence")
    end

    for column = 1, n do
      assert(rawget(self[row], column) ~= nil, "transpose requires dense rows")
    end
  end

  local result = {}

  for column = 1, columns do
    local values = {}

    for row = 1, rows do values[row] = self[row][column] end

    result[column] = setmetatable(values, Sequence)
  end

  return setmetatable(result, Sequence)
end

local function expand(fn, ...)
  local args = table.pack(...)
  local found_sequence = false
  local longest = 0

  for i = 1, args.n do
    local n = seqlen(args[i])

    if n == 0 and longest > 0 then
      error("cannot expand an empty sequence with a nonempty sequence")
    end

    if n ~= nil then
      found_sequence = true
      longest = math.max(longest, n)
    end
  end

  if not found_sequence then return fn(table.unpack(args, 1, args.n)) end

  local results = {}

  for i = 1, longest do
    local expanded = {}

    for j = 1, args.n do
      local value = args[j]
      local n = seqlen(value)

      if n == nil then
        -- Scalar broadcasting.
        expanded[j] = value
      else
        -- Shorter sequences wrap to the longest sequence.
        expanded[j] = value[((i - 1) % n) + 1]
      end
    end

    results[i] = expand(fn, table.unpack(expanded, 1, args.n))
  end

  return setmetatable(results, Sequence)
end

-- fn must return an indexable collection of output_count scalar Values.
--
-- Result:
--   result[port] has the same recursive expansion shape as the inputs.
--
-- For scalar inputs, result[port] is a scalar Value.
local function expand_outputs(output_count, fn, ...)
  assert(math.type(output_count) == "integer" and output_count >= 2,
    "expand_outputs requires at least two outputs"
  )

  -- Distinguish invocation results from expansion containers.
  local Leaf = {}

  local tree = expand(function(...)
    local ports = fn(...)

    assert(type(ports) == "table" and rawlen(ports) == output_count,
      "expanded operation returned the wrong number of outputs"
    )

    for port = 1, output_count do
      assert(getmetatable(ports[port]) == Value,
        "expanded operation must return scalar graph outputs"
      )
    end

    return setmetatable({ ports = ports }, Leaf)
  end, ...)

  local function collect(branch, port)
    if getmetatable(branch) == Leaf then
      return branch.ports[port]
    end

    local result = {}

    for i = 1, rawlen(branch) do
      result[i] = collect(branch[i], port)
    end

    return setmetatable(result, Sequence)
  end

  local outputs = {}

  for port = 1, output_count do
    outputs[port] = collect(tree, port)
  end

  return setmetatable(outputs, Sequence)
end

local CreationOnlyControl = {}

local function creation_only(spec)
  check.require.table(spec, "compiler.creation_only argument")
  assert(rawlen(spec) == 1 and type(rawget(spec, 1)) == "number",
    "compiler.creation_only expects exactly one numeric default"
  )

  for key in next, spec do
    assert(key == 1,
      "compiler.creation_only expects only one positional default"
    )
  end

  return setmetatable({ default = spec[1] }, CreationOnlyControl)
end

local function def(name)
  check.require.string(name, "synth name")
  return function(defaults)
    check.require.table(defaults, "parameter defaults")
    return function(source)
      check.require.string(source, "synth source")

      local g = setmetatable({
        name = name, nodes = {}, params = {}, outputs = {}
      }, Graph)

      local previous = active
      active = g

      local ok, err = xpcall(function()
        local env = setmetatable({}, { __index = _G })

        for name, operation in pairs(frontend) do env[name] = operation end

        for name, declaration in pairs(defaults) do
          check.require.string(name, "parameter name")

          local creation_only = false
          local default = declaration

          if getmetatable(declaration) == CreationOnlyControl then
            creation_only = true
            default = declaration.default
          end

          check.require.number(default, "parameter default")

          local value = g:append("param", "block", 1, {}, {
            name = name, default = default, creation_only = creation_only
          })

          g.params[name] = value.id
          env[name] = value
        end

        local chunk, err = load(source, "=" .. name, "t", env)
        assert(chunk, err)
        local results = table.pack(chunk())

        for i = 1, results.n do g.outputs[i] = g:lift(results[i]) end
      end, function(message) return debug.traceback(tostring(message), 2) end)

      active = previous

      if not ok then error(err, 0) end
    
      return g
    end
  end
end

local gccjit = require "luason.jit"

local DEFAULT_OSCILLATOR_SIZE <const> = 4096

local function oscillator_size(size)
  if size == nil then return DEFAULT_OSCILLATOR_SIZE end

  size = math.tointeger(size)
  assert(size and size >= 1 and size <= 0x7ffffffe,
    "oscillator size must be positive, with size + 1 fitting in a C int"
  )
  assert((size & (size - 1)) == 0, "oscillator size must be a power of two")

  return size
end

function Compilation:oscillator_table(wavetable)
  local existing = self.oscillator_tables[wavetable.key]
  if existing then return existing end

  local gcc = self.gcc
  local samples = wavetable.samples
  local size = #samples
  local array_type = gcc:new_array_type(self.float.const, size + 1)

  self.oscillator_table_count = self.oscillator_table_count + 1

  local lut = gcc:new_global {
    linkage = "internal",
    type = array_type,
    name = ("%s__osc_table_%d"):format(
      self.graph.name, self.oscillator_table_count
    )
  }

  local init = {}
  for i = 1, size do init[i] = self:float_constant(samples[i]) end
  init[size + 1] = init[1]
  lut:set_initializer_rvalue(gcc:new_array_constructor(array_type, init))
  self.oscillator_tables[wavetable.key] = lut
  return lut
end

-- Use the double-input constructor even when the Lua value is an integer.
-- This avoids routing float constants through C long.
function Compilation:float_constant(value)
  return self.gcc:new_double(self.float, value)
end

function Compilation:double_constant(value)
  return self.gcc:new_double(self.double, value)
end

-- Float operands and result.
function Compilation:lerp(a, b, t)
  return self:builtin "fmaf"(t, b - a, a)
end

-- Promote operands before subtraction; return a double result.
function Compilation:lerp_double(a, b, t)
  local ad, bd = a:cast_to(self.double), b:cast_to(self.double)
  return self:builtin "fma"(t:cast_to(self.double), bd - ad, ad)
end

-- Common float-valued JIT constants.
--
function Compilation:initialize_constants()
  local sr = check.require.float(self.sample_rate, "sample rate")
  assert(sr > 0, "sample rate must be positive")

  local function f(value) return self:float_constant(value) end

  self.zero = f(0)
  self.one = f(1)
  self.two = f(2)
  self.half = f(0.5)

  self.pi = f(math.pi)
  self.tau = f(2 * math.pi)
  self.half_pi = f(math.pi / 2)
  self.quarter_pi = f(math.pi / 4)

  self.inv_sr = f(1 / sr)
  self.pi_over_sr = f(math.pi / sr)
  self.tau_over_sr = f(2 * math.pi / sr)
  self.inv_tau = f(1 / (2 * math.pi))
end

function Compilation:state_field(type, name)
  local field = self.gcc:new_field(type, name)
  self.fields[#self.fields + 1] = field
  return field
end

function Compilation:builtin(name)
  name = "__builtin_" .. name
  local fn = self.builtins[name]

  if not fn then
    fn = self.gcc:get_builtin_function(name)
    self.builtins[name] = fn
  end

  return fn
end

-- Clamp float expressions using C fminf/fmaxf semantics.
-- The caller must supply lower <= upper.
-- A NaN value maps to lower when the bounds are finite.
function Compilation:clamp(value, lower, upper)
  local fmin, fmax = self:builtin "fminf", self:builtin "fmaxf"

  return fmin(fmax(value, lower), upper)
end

local COMPLETION_RESULTS <const> = { continue = 0, remove = 1 }

local function check_on_complete(value)
  if value == nil then value = "continue" end

  assert(type(value) == "string" and COMPLETION_RESULTS[value] ~= nil,
    "on_complete must be 'continue' or 'remove'"
  )

  return value
end

function Compilation:request_completion(code, behavior)
  if behavior == "remove" then
    code:assign(self.process_result, self.result_t(COMPLETION_RESULTS.remove))
  end
end

function Compilation:plan_audio_buffers()
  local last_use = {}
  local expires = {}
  local free_slots = {}
  local slot_count = 0

  -- An unused output remains allocated through its producer's processing.
  for id, record in ipairs(self.records) do
    record.output_slots = {}

    if record.node.rate == "audio" then
      local ports = {}
      last_use[id] = ports

      for port = 1, record.node.output_count do
        ports[port] = id
      end
    end
  end

  -- Find the last consumer of each audio output.
  for id, record in ipairs(self.records) do
    for _, input in ipairs(record.node.inputs) do
      local ports = last_use[input.id]

      if ports then
        ports[input.port] = id
      end
    end
  end

  -- Group output lifetimes by their final processing node.
  for id, record in ipairs(self.records) do
    local ports = last_use[id]

    if ports then
      for port = 1, record.node.output_count do
        local finish = ports[port]
        local bucket = expires[finish]

        if not bucket then
          bucket = {}
          expires[finish] = bucket
        end

        bucket[#bucket + 1] = {
          record = record,
          port = port,
        }
      end
    end
  end

  -- Simulate the processing schedule.
  for id, record in ipairs(self.records) do
    if record.node.rate == "audio" then
      for port = 1, record.node.output_count do
        local slot

        if #free_slots > 0 then
          slot = free_slots[#free_slots]
          free_slots[#free_slots] = nil
        else
          slot_count = slot_count + 1
          slot = slot_count
        end

        record.output_slots[port] = slot
      end
    end

    -- Release only AFTER assigning this node's output slots.
    --
    -- At runtime, these buffers must remain available through step()
    -- and process_end() for this node.
    local bucket = expires[id]

    if bucket then
      for _, output in ipairs(bucket) do
        local slot = output.record.output_slots[output.port]
        free_slots[#free_slots + 1] = slot
      end
    end
  end

  self.audio_buffer_count = slot_count
end

function Compilation:prepare_bus_write(code, bus_index, clear_frame)
  local generation = self.bus_generation:at(bus_index)
  local first_sample = bus_index * self.size_t(self.frames_per_block)

  code:if_(generation:ne(self.block_generation),

    function(first_write)
      first_write:for_(
        function(init) init:assign(clear_frame, self.size_t.zero) end,
        clear_frame:lt(self.size_t(self.frames_per_block)),
        function(next_frame)
          next_frame:assign_op(clear_frame, "+=", self.size_t.one)
        end,

        function(body)
          body:assign(self.audio_bus:at(first_sample + clear_frame), self.zero)
        end
      )

      first_write:assign(generation, self.block_generation)
    end
  )
end

function Record:check_shape(expected_inputs, expected_outputs)
  local node = self.node
  local actual_inputs = #node.inputs
  local actual_outputs = node.output_count

  assert(actual_inputs == expected_inputs,
    ("%s: expected %d inputs, got %d"):format(node.op, expected_inputs, actual_inputs)
  )

  assert(actual_outputs == expected_outputs,
    ("%s: expected %d outputs, got %d"):format(node.op, expected_outputs, actual_outputs)
  )
end

function Record:declare_field(type, name)
  assert(type ~= nil, "field type is required")
  assert(self.fields[name] == nil, "duplicate state field: " .. tostring(name))

  local field = self.c:state_field(type, ("n%d_%s"):format(self.id, name))
  self.fields[name] = field
  return field
end

function Record:state(name)
  local field = assert(self.fields[name],
    "unknown state field: " .. tostring(name)
  )

  return self.c.state:dereference_field(field)
end

function Record:output(port, frame)
  assert(math.type(port) == "integer"
     and port >= 1 and port <= self.node.output_count,
    ("%s: invalid output port %s"):format(self.node.op, tostring(port))
  )

  if self.node.rate == "audio" then
    assert(frame ~= nil,
      ("%s: audio output used without a sample index"):format(self.node.op)
    )

    local slot = assert(self.output_slots[port],
      "audio output has no assigned buffer slot"
    )

    local buffer = assert(self.c.audio_buffers[slot],
      "audio buffer slot has no process-function local"
    )

    return buffer:at(frame)
  end

  return assert(self.output_locals[port])
end

function Record:producer(index)
  local value = assert(self.node.inputs[index],
    ("%s: missing input %d"):format(self.node.op, index)
  )

  return assert(self.c.records[value.id],
    ("%s: input %d has no producer"):format(self.node.op, index)
  )
end

function Record:init_value(port)
  port = port or 1

  assert(math.type(port) == "integer" and port >= 1 and port <= self.node.output_count,
    ("%s: invalid initialization output port %s")
      :format(self.node.op, tostring(port))
  )

  assert(self.instance_constant,
    self.node.op .. ": value is not available during initialization"
  )

  assert(type(self.initial_rvalue) == "function",
    self.node.op .. ": missing initialization rvalue generator"
  )

  return self:initial_rvalue(port)
end

function Record:init_input(index)
  local input = assert(self.node.inputs[index],
    ("%s: missing input %d"):format(self.node.op, index)
  )

  return self:producer(index):init_value(input.port)
end

function Record:input(index, frame)
  local value = assert(self.node.inputs[index],
    ("%s: missing input %d"):format(self.node.op, index)
  )

  return self:producer(index):output(value.port, frame)
end

function Record:write(port, code, frame, value)
  code:assign(self:output(port, frame), value)
end

------------------------------------------------------------------------
-- Primitive generators
------------------------------------------------------------------------

defprim { "const",
  prepare = function(self)
    self:check_shape(0, 1)
    assert(self.node.rate == "const")
    check.require.float(self.node.value, "constant")
  end,

  initial_rvalue = function(self, port)
    assert(port == 1)
    return self.c:float_constant(self.node.value)
  end,

  step = function(self, c, code, frame)
    self:write(1, code, frame, c:float_constant(self.node.value))
  end
}

defprim { "param",
  prepare = function(self)
    self:check_shape(0, 1)
    assert(self.node.rate == "block")
    assert(type(self.node.name) == "string")
    check.require.float(self.node.default, "parameter default")
    self.instance_constant = self.node.creation_only == true
  end,

  initial_rvalue = function(self, port)
    assert(port == 1)

    return self.c.controls:at(self.c.size_t(self.control_offset))
  end,

  step = function(self, c, code, frame)
    self:write(1, code, frame, c.controls:at(c.size_t(self.control_offset)))
  end
}

defprim { "neg",
  prepare = function(self)
    self:check_shape(1, 1)
  end,

  initial_rvalue = function(self, port)
    assert(port == 1)
    return -self:init_input(1)
  end,

  step = function(self, c, code, frame)
    self:write(1, code, frame, -self:input(1, frame))
  end
}

Value.__unm = function(a)
  return expand(function(x)
    return emit { "neg", outputs = 1, inputs = { x } }
  end, a)
end

Sequence.__unm = Value.__unm

local function binary(name, expression)
  defprim { name,
    prepare = function(self)
      self:check_shape(2, 1)
    end,

    initial_rvalue = function(self, port)
      assert(port == 1)

      return expression(self.c, self:init_input(1), self:init_input(2))
    end,

    step = function(self, c, code, frame)
      local a, b = self:input(1, frame), self:input(2, frame)

      self:write(1, code, frame, expression(c, a, b))
    end,
  }

  local function operation(a, b)
    return expand(function(lhs, rhs)
      return emit { name, outputs = 1, inputs = { lhs, rhs } }
    end, a, b)
  end

  Value["__" .. name] = operation
  Sequence["__" .. name] = operation
end

binary("add", function(c, a, b) return a + b end)
binary("sub", function(c, a, b) return a - b end)
binary("mul", function(c, a, b) return a * b end)
binary("div", function(c, a, b) return a / b end)
binary("idiv", function(c, a, b) return c:builtin "floorf"(a / b) end)

binary("mod", function(c, a, b)
  local quotient = c:builtin "floorf"(a / b)
  return a - quotient * b
end)

binary("pow", function(c, a, b) return c:builtin "powf"(a, b) end)

------------------------------------------------------------------------
-- Signal math, comparisons, and selection
------------------------------------------------------------------------

-- Register a fixed-arity, stateless signal primitive.
--
-- Constructors take positional inputs:
--
--   abs { signal }
--   min { a, b }
--   clamp { signal, lower, upper }
--
-- Each input supports recursive sequence expansion and scalar broadcasting.
local function defsignal(name, input_count, generate)
  return defprim { name,
    function(inputs)
      check.require.table(inputs, name .. " inputs")
      assert(rawlen(inputs) == input_count,
        ("%s expects exactly %d positional inputs"):format(name, input_count)
      )

      for i = 1, input_count do
        assert(inputs[i] ~= nil, ("%s requires input %d"):format(name, i))
      end

      return expand(function(...)
        return emit { name, outputs = 1, inputs = { ... } }
      end, table.unpack(inputs, 1, input_count))
    end,

    prepare = function(self)
      self:check_shape(input_count, 1)
    end,

    step = function(self, c, code, frame)
      local inputs = {}

      for i = 1, input_count do inputs[i] = self:input(i, frame) end

      generate(self, c, code, frame, table.unpack(inputs, 1, input_count))
    end,
  }
end

-- Convenience wrapper for primitives implemented by a single expression.
local function defmath(name, input_count, expression)
  local proto = defsignal(name, input_count, function(self, c, code, frame, ...)
    self:write(1, code, frame, expression(c, ...))
  end)

  proto.initial_rvalue = function(self, port)
    assert(port == 1)

    local inputs = {}

    for i = 1, input_count do inputs[i] = self:init_input(i) end

    return expression(self.c, table.unpack(inputs, 1, input_count))
  end

  return proto
end

-- Per-node declarations override the primitive defaults.
function Value:bounds()
  local node = self.node
  local ranges = node.output_ranges or prim[node.op].output_ranges
  local bounds = ranges and ranges[self.port]

  if bounds then return bounds[1], bounds[2] end
end

local function declare_bounds(value, lo, hi)
  local node = value.node
  node.output_ranges = node.output_ranges or {}
  node.output_ranges[value.port] = { lo, hi }
  return value
end

-- The DSL stores signals as float. Use the same precision for the
-- declared bounds so a later remap uses the actual endpoint values.
local function float_bound(value)
  check.require.float(value, "range bound")
  local rounded = string.unpack("f", string.pack("f", value))
  return rounded
end

function Value:range(lo, hi)
  lo, hi = float_bound(lo), float_bound(hi)
  assert(lo < hi, "range requires lower < upper at float precision")

  return expand(function(value)
    local src_lo, src_hi = value:bounds()
    assert(src_lo ~= nil, "cannot remap a signal with no declared range")
    assert(src_lo < src_hi, "cannot remap a signal with a zero-width range")

    if src_lo == lo and src_hi == hi then return value end

    return declare_bounds(
      frontend.linlin { value, src_lo, src_hi, lo, hi },
      lo, hi
    )
  end, self)
end

function Value:unipolar() return self:range(0, 1) end
function Value:bipolar()  return self:range(-1, 1) end

Sequence.range = Value.range
Sequence.unipolar = Value.unipolar
Sequence.bipolar = Value.bipolar

------------------------------------------------------------------------
-- Unary math
------------------------------------------------------------------------

local function unary_builtin(name, builtin)
  defmath(name, 1, function(c, x)
    return c:builtin(builtin)(x)
  end)
end

unary_builtin("abs",  "fabsf")
unary_builtin("sqrt", "sqrtf")
unary_builtin("exp",  "expf")
unary_builtin("log",  "logf")
unary_builtin("tanh", "tanhf")

------------------------------------------------------------------------
-- Bounds
------------------------------------------------------------------------

defmath("min", 2, function(c, a, b)
  return c:builtin "fminf"(a, b)
end)

defmath("max", 2, function(c, a, b)
  return c:builtin "fmaxf"(a, b)
end)

-- The caller must supply lower <= upper.
defmath("clamp", 3, function(c, x, lower, upper)
  return c:clamp(x, lower, upper)
end)

------------------------------------------------------------------------
-- Additional signal math
------------------------------------------------------------------------

unary_builtin("sin",   "sinf")
unary_builtin("cos",   "cosf")
unary_builtin("tan",   "tanf")
unary_builtin("atan",  "atanf")
unary_builtin("floor", "floorf")
unary_builtin("ceil",  "ceilf")
unary_builtin("exp2",  "exp2f")
unary_builtin("log2",  "log2f")

-- atan2 { y, x }
defmath("atan2", 2, function(c, y, x)
  return c:builtin "atan2f"(y, x)
end)

-- Fractional part in [0, 1) for finite input, including negative input.
defmath("fract", 1, function(c, x)
  return x - c:builtin "floorf"(x)
end)

-- wrap { x, lower, upper }
-- Requires finite operands, upper > lower, and a usable finite width.
defmath("wrap", 3, function(c, x, lower, upper)
  local width = upper - lower
  local relative = x - lower
  local floor = c:builtin "floorf"
  return lower + relative - floor(relative / width) * width
end)

-- blend { a, b, ..., position = index }
--
-- Requires at least two candidates and an explicit position.
-- Position is clamped to [1, candidate_count].
-- Adjacent candidates are linearly interpolated according to position.
--
-- Candidates and position support recursive multichannel expansion.
defprim { "blend",
  function(inputs)
    check.require.table(inputs, "blend inputs")

    local count = rawlen(inputs)
    assert(count >= 2, "blend requires at least two signals")
    assert(inputs.position ~= nil, "blend requires a position")

    local args = {}

    for i = 1, count do
      local signal = rawget(inputs, i)
      assert(signal ~= nil, ("blend requires signal %d"):format(i))
      args[i] = signal
    end

    args[count + 1] = inputs.position

    return expand(function(...)
      return emit { "blend", outputs = 1, inputs = { ... } }
    end, table.unpack(args, 1, count + 1))
  end,

  prepare = function(self)
    local count = #self.node.inputs - 1
    assert(count >= 2, "blend requires at least two signals")
    self:check_shape(count + 1, 1)

    self.candidate_count = count
    self.position_input = count + 1
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_blend_"):format(self.id)

    local locals = {
      amount = fn:new_local(c.float, prefix .. "amount"),
    }

    if self.candidate_count > 2 then
      locals.position = fn:new_local(c.double, prefix .. "position")
      locals.index = fn:new_local(c.size_t, prefix .. "index")
    end

    return locals
  end,

  step = function(self, c, code, frame)
    local l = self.locals
    local count = self.candidate_count

    local function interpolate(block, first)
      local a, b = self:input(first, frame), self:input(first + 1, frame)

      self:write(1, block, frame, c:lerp(a, b, l.amount))
    end

    local position = self:input(self.position_input, frame)

    -- Two candidates need only an interpolation amount.
    if count == 2 then
      code:assign(l.amount, c:clamp(position - c.one, c.zero, c.one))
      interpolate(code, 1)
      return
    end

    -- Use double precision for multi-candidate position/index arithmetic.
    local one, maximum = c.double.one, c:double_constant(count)
    local last_segment = c:double_constant(count - 1)

    local fmin, fmax = c:builtin "fmin", c:builtin "fmax"
    local floor = c:builtin "floor"

    code:assign(l.position, fmin(fmax(position:cast_to(c.double), one), maximum))

    -- At the final candidate, use the last segment with amount = 1.
    code:assign(l.index, fmin(floor(l.position), last_segment):cast_to(c.size_t))

    code:assign(l.amount, (l.position - l.index:cast_to(c.double)):cast_to(c.float))

    local cases = {}

    for i = 1, count - 1 do
      local first = i

      cases[i] = {
        value = c.size_t(first),
        body = function(selected) interpolate(selected, first) end,
      }
    end

    code:switch_(l.index, cases)
  end
}

-- Interpolated sequence indexing
function Sequence:__index(key)
  local mt = getmetatable(key)

  if mt == Value or mt == Sequence then
    local inputs = { position = key }

    for i = 1, rawlen(self) do inputs[i] = rawget(self, i) end

    return frontend.blend(inputs)
  end

  return Sequence[key]
end

-- linlin { x, input_lower, input_upper, output_lower, output_upper }
-- Requires input_lower ~= input_upper. Does not clamp.
defmath("linlin", 5, function(c, x, in_lo, in_hi, out_lo, out_hi)
  return out_lo + (x - in_lo) * ((out_hi - out_lo) / (in_hi - in_lo))
end)

-- MIDI note number to Hz.
defmath("midicps", 1, function(c, note)
  return c:float_constant(440)
    * c:builtin "exp2f"(
        (note - c:float_constant(69)) / c:float_constant(12)
      )
end)

-- Amplitude ratio from dB.
defmath("dbamp", 1, function(c, db)
  return c:builtin "powf"(
    c:float_constant(10), db * c:float_constant(0.05)
  )
end)

------------------------------------------------------------------------
-- Comparisons
--
-- Results are float signals containing exactly 0 or 1.
--
-- These are explicit constructors rather than Lua comparison metamethods:
-- Lua comparisons produce Lua booleans, not symbolic signal values.
------------------------------------------------------------------------

local function comparison(name, predicate)
  defmath(name, 2, function(c, a, b)
    return predicate(a, b):cast_to(c.gcc:get_type "int"):cast_to(c.float)
  end)
end

comparison("eq", function(a, b) return a:eq(b) end)
comparison("ne", function(a, b) return a:ne(b) end)
comparison("lt", function(a, b) return a:lt(b) end)
comparison("le", function(a, b) return a:le(b) end)
comparison("gt", function(a, b) return a:gt(b) end)
comparison("ge", function(a, b) return a:ge(b) end)

------------------------------------------------------------------------
-- Selection
--
--   select { condition, when_true, when_false }
--
-- Zero is false; any nonzero value is true.
-- This selects already-computed values, not graph execution branches.
------------------------------------------------------------------------

defsignal("select", 3, function(self, c, code, frame, condition, when_true, when_false)
  code:if_(condition:eq(c.zero),
    function(zero) self:write(1, zero, frame, when_false) end,
    function(nonzero) self:write(1, nonzero, frame, when_true) end
  )
end)

function frontend.sum(values)
  local n = seqlen(values)
  assert(n ~= nil, "sum expects a table")

  local g = context()
  local result = g:lift(0)

  for i = 1, n do result = result + values[i] end

  return result
end

Sequence.sum = frontend.sum

frontend.waveform = Waveform

local function sample_oscillator_table(waveform, size)
  local samples = waveform:to_table { size = size }
  local packed = {}
  local lo, hi = math.huge, -math.huge

  for i = 1, size do
    local value = check.require.float(samples[i], "oscillator waveform sample")
    packed[i] = string.pack("f", value)
    lo, hi = math.min(lo, value), math.max(hi, value)
  end

  return {
    samples = samples,
    key = table.concat(packed),
    lo = float_bound(lo),
    hi = float_bound(hi),
  }
end

defprim { "oscillator",
  function(inputs)
    check.require.table(inputs, "oscillator inputs")

    local frequency = inputs.frequency
    if frequency == nil then frequency = inputs[1] end
    assert(frequency ~= nil, "oscillator requires a frequency")

    local waveform = inputs.waveform
    assert(getmetatable(waveform) == Waveform, "oscillator requires a Waveform")

    local phase = inputs.phase
    if phase == nil then phase = 0 end

    local size = oscillator_size(inputs.size)
    local wavetable = sample_oscillator_table(waveform, size)

    return expand(function(freq, offset)
      local value = emit { "oscillator", rate = "audio", outputs = 1,
        inputs = { freq, offset },
        attrs = { wavetable = wavetable },
      }

      return declare_bounds(value, wavetable.lo, wavetable.hi)
    end, frequency, phase)
  end,

  prepare = function(self)
    self:check_shape(2, 1)
    assert(self.node.rate == "audio", "oscillator must be audio-rate")
    local wavetable = self.node.wavetable
    self.size = #wavetable.samples
    self.fixed_phase = self:producer(2).instance_constant
    self.lut = self.c:oscillator_table(wavetable)
  end,

  declare_state = function(self, c)
    self:declare_field(c.float, "phase")
  end,

  initialize_state = function(self, c, code)
    -- A fixed offset can be folded into the initial accumulator. A
    -- modulated offset must instead be added at lookup time.
    if self.fixed_phase then
      local phase = self:init_input(2)
      code:assign(self:state "phase", (phase - c:builtin "floorf"(phase)))
    end
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_osc_"):format(self.id)
    return {
      phase = fn:new_local(c.float, prefix .. "phase"),
      position = fn:new_local(c.double, prefix .. "position"),
      whole = fn:new_local(c.double, prefix .. "whole"),
      index = fn:new_local(c.size_t, prefix .. "index"),
    }
  end,

  process_begin = function(self, c, code)
    code:assign(self.locals.phase, self:state "phase")
  end,

  step = function(self, c, code, frame)
    local l = self.locals
    local lookup = l.phase:cast_to(c.double)

    if not self.fixed_phase then
      lookup = lookup + self:input(2, frame):cast_to(c.double)
    end

    code:assign(l.position, lookup * c:double_constant(self.size))
    code:assign(l.whole, c:builtin "floor"(l.position))

    local int64 = c.gcc:get_int_type(8, "signed")
    local base = l.whole:cast_to(int64):cast_to(c.size_t)
    code:assign(l.index, base & c.size_t(self.size - 1))

    local a, b = self.lut:at(l.index), self.lut:at(l.index + c.size_t.one)
    self:write(1, code, frame,
      c:lerp_double(a, b, l.position - l.whole):cast_to(c.float)
    )

    -- Advance after writing, so sample zero uses the initial phase.
    code:assign_op(l.phase, "+=", self:input(1, frame) * c.inv_sr)
  end,

  process_end = function(self, c, code)
    local phase = self.locals.phase
    code:assign(self:state "phase", phase - c:builtin "floorf"(phase))
  end,
}

do
  local sine_wave = Waveform.partials { 1 }
  local inv_tau <const> = 1 / (2 * math.pi)

  frontend.sine = function(inputs)
    check.require.table(inputs, "sine inputs")
    assert(inputs.waveform == nil, "sine has a fixed waveform")

    -- sine takes radians; oscillator takes cycles.
    local phase = inputs.phase
    if phase ~= nil then
      phase = expand(function(radians) return radians * inv_tau end, phase)
    end

    return frontend.oscillator {
      inputs[1],
      frequency = inputs.frequency,
      phase = phase,
      size = inputs.size,
      waveform = sine_wave,
    }
  end
end

defprim { "phasor",
  function(inputs)
    check.require.table(inputs, "phasor inputs")

    local frequency = inputs.frequency
    if frequency == nil then frequency = inputs[1] end
    assert(frequency ~= nil, "phasor requires a frequency")

    local phase = inputs.phase
    if phase == nil then phase = 0 end

    local sync = inputs.sync
    if sync == nil then sync = 0 end

    return expand(function(freq, offset, reset)
      return emit { "phasor", rate = "audio", outputs = 1,
        inputs = { freq, offset, reset },
      }
    end, frequency, phase, sync)
  end,

  output_ranges = { { 0, 1 } },

  prepare = function(self)
    self:check_shape(3, 1)
    assert(self.node.rate == "audio", "phasor must be audio-rate")
  end,

  declare_state = function(self, c)
    self:declare_field(c.float, "phase")
    self:declare_field(c.float, "sync")
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_phasor_"):format(self.id)

    return {
      phase = fn:new_local(c.float, prefix .. "phase_local"),
      sync = fn:new_local(c.float, prefix .. "sync_local"),
    }
  end,

  process_begin = function(self, c, code)
    code:assign(self.locals.phase, self:state "phase")
    code:assign(self.locals.sync, self:state "sync")
  end,

  step = function(self, c, code, frame)
    local frequency = self:input(1, frame)
    local offset = self:input(2, frame)
    local sync = self:input(3, frame)
    local locals = self.locals
    local floor = c:builtin "floorf"

    code:if_(sync:gt(c.zero),
      function(positive)
        positive:if_(locals.sync:le(c.zero),
          function(rising) rising:assign(locals.phase, c.zero) end
        )
      end
    )

    code:assign(locals.sync, sync)

    local output_phase = locals.phase + offset
    self:write(1, code, frame, output_phase - floor(output_phase))

    local next_phase = locals.phase + frequency * c.inv_sr
    code:assign(locals.phase, next_phase - floor(next_phase))
  end,

  process_end = function(self, c, code)
    code:assign(self:state "phase", self.locals.phase)
    code:assign(self:state "sync", self.locals.sync)
  end
}

defprim { "playbuf",
  function(args)
    check.require.table(args, "playbuf inputs")

    local bufnum = args.bufnum
    if bufnum == nil then bufnum = args[1] end
    assert(bufnum ~= nil, "playbuf requires bufnum")

    local channels = args.channels
    if channels == nil then channels = 1 end
    channels = math.tointeger(channels)
    check.require.positive_integer(channels, "playbuf channels")

    local ratio = args.ratio
    if ratio == nil then ratio = 1 end

    local start = args.start
    if start == nil then start = 0 end

    local loop = args.loop
    if loop == nil then loop = 0 end

    local trigger = args.trigger
    if trigger == nil then trigger = 1 end

    local function player(buf, speed, first, looping, trig)
      return emit { "playbuf", rate = "audio", outputs = channels,
        inputs = { buf, speed, first, looping, trig },
      }
    end

    -- output_count already is per-node channel-count metadata.
    -- No need to duplicate it in attrs.channels.
    if channels == 1 then
      return expand(player, bufnum, ratio, start, loop, trigger)
    end

    return expand_outputs(
      channels, player, bufnum, ratio, start, loop, trigger
    )
  end,

  prepare = function(self)
    local channels = self.node.output_count
    check.require.positive_integer(channels, "playbuf channels")
    self:check_shape(5, channels)
    assert(self.node.rate == "audio", "playbuf must be audio-rate")

    local buf = self:producer(1)
    assert(buf.instance_constant, "playbuf bufnum must be instance-constant")

    if buf.node.op == "const" then
      local n = math.tointeger(buf.node.value)
      assert(n and n >= 0 and n < self.c.buffer_capacity,
        "playbuf bufnum is outside buffer_capacity")
      self.literal_slot = n
    end
  end,

  declare_state = function(self, c)
    self:declare_field(c.size_t, "slot")
    self:declare_field(c.double, "position")
    self:declare_field(c.size_t, "playing")
    self:declare_field(c.float, "previous_trigger")
  end,

  initialize_state = function(self, c, code)
    local slot = self:state "slot"

    if self.literal_slot ~= nil then
      code:assign(slot, c.size_t(self.literal_slot))
      return
    end

    -- A creation-only control may contain a fraction or an invalid
    -- computed value. Never cast it to size_t before checking it.
    local n = self:init_input(1):cast_to(c.double)
    local capacity = c.buffer_capacity

    code:assign(slot, c.size_t(capacity))  -- invalid sentinel

    code:if_(n:ge(c.double.zero), function(nonnegative)
      nonnegative:if_(n:lt(c:double_constant(capacity)), function(in_range)
        in_range:if_(n:eq(c:builtin "floor"(n)), function(integer)
          integer:assign(slot, n:cast_to(c.size_t))
        end)
      end)
    end)
  end,

  declare_locals = function(self, c, fn)
    local function var(t, name)
      return fn:new_local(t, ("n%d_playbuf_%s"):format(self.id, name))
    end

    return {
      position = var(c.double, "position"),
      previous = var(c.float, "previous_trigger"),
      playing = var(c.size_t, "playing"),

      -- Valid only for this invocation, never written into synth state.
      samples = var(c.float.const.pointer, "samples"),
      frames = var(c.size_t, "frames"),
      length = var(c.double, "length"),
      rate_scale = var(c.double, "rate_scale"),

      i = var(c.size_t, "i"),
      j = var(c.size_t, "j"),
      frac = var(c.double, "frac"),
    }
  end,

  process_begin = function(self, c, code)
    local l, bf = self.locals, c.buffer_fields
    local slot_index = self:state "slot"

    code:assign(l.position, self:state "position")
    code:assign(l.previous, self:state "previous_trigger")
    code:assign(l.playing, self:state "playing")

    -- frames == 0 is the local "not playable" flag. The host invariant
    -- is that any installed nonempty descriptor has valid samples,
    -- positive sample_rate, and storage for channels * frames floats.
    code:assign(l.frames, c.size_t.zero)

    code:if_(slot_index:lt(c.size_t(c.buffer_capacity)), function(in_range)
      local slot = c.buffers:at(slot_index)
      local channels = slot:access_field(bf.channels)

      in_range:if_(channels:eq(c.size_t(self.node.output_count)), function(match)
        match:assign(l.frames, slot:access_field(bf.frames))
        match:assign(l.length, l.frames:cast_to(c.double))
        match:assign(l.samples, slot:access_field(bf.samples))
        match:assign(l.rate_scale,
          slot:access_field(bf.sample_rate):cast_to(c.double)
            / c:double_constant(c.sample_rate))
      end)
    end)
  end,

  step = function(self, c, code, frame)
    local l = self.locals
    local ratio = self:input(2, frame)
    local start = self:input(3, frame)
    local loop = self:input(4, frame)
    local trig = self:input(5, frame)

    -- Silence is the default on every path, including after completion.
    for port = 1, self.node.output_count do
      self:write(port, code, frame, c.zero)
    end

    code:if_(trig:gt(c.zero), function(positive)
      positive:if_(l.previous:le(c.zero), function(rising)
        rising:assign(l.position, start:cast_to(c.double))
        rising:assign(l.playing, c.size_t.one)
      end)
    end)
    code:assign(l.previous, trig)

    code:if_(l.frames:eq(c.size_t.zero),
      function(empty)
        empty:assign(l.playing, c.size_t.zero)
      end,
      function(valid)
        valid:if_(l.playing:ne(c.size_t.zero), function(active)
          -- Called only when position is out of range. Ordinary playback
          -- doesn't need fmod on every sample.
          local function boundary(block)
            block:if_(loop:gt(c.zero),
              function(wrap)
                wrap:assign(l.position,
                  c:builtin "fmod"(l.position, l.length))

                wrap:if_(l.position:lt(c.double.zero), function(negative)
                  negative:assign_op(l.position, "+=", l.length)
                end)

                -- Adding length to a tiny negative remainder can round
                -- to length itself.
                wrap:if_(l.position:ge(l.length), function(at_end)
                  at_end:assign(l.position, c.double.zero)
                end)
              end,
              function(stop)
                stop:assign(l.playing, c.size_t.zero)
              end)
          end

          active:if_(l.position:lt(c.double.zero), boundary, function(nonnegative)
            nonnegative:if_(l.position:ge(l.length), boundary)
          end)

          -- Positive range tests also reject NaN before the integer cast.
          -- For non-looping out-of-range positions there is no read.
          local function read_frame(read)
            read:assign(l.i, l.position:cast_to(c.size_t))
            read:assign(l.frac, l.position - l.i:cast_to(c.double))
            read:assign(l.j, l.i + c.size_t.one)

            read:if_(l.j:eq(l.frames), function(last)
              last:if_(loop:gt(c.zero),
                function(wrap) wrap:assign(l.j, c.size_t.zero) end,
                function(hold) hold:assign(l.j, l.i) end)
            end)

            for port = 1, self.node.output_count do
              local base = c.size_t(port - 1) * l.frames
              local a, b = l.samples:at(base + l.i), l.samples:at(base + l.j)
              self:write(port, read, frame, c:lerp_double(a, b, l.frac):cast_to(c.float))
            end

            -- Advance ONCE per output frame, after writing all channels.
            read:assign_op(l.position, "+=", ratio:cast_to(c.double) * l.rate_scale)
          end

          local function stop(block)
            block:assign(l.playing, c.size_t.zero)
          end

          active:if_(l.position:ge(c.double.zero), function(nonnegative)
            nonnegative:if_(l.position:lt(l.length), read_frame, stop)
          end, stop)
        end)
      end)
  end,

  process_end = function(self, c, code)
    local l = self.locals
    code:assign(self:state "position", l.position)
    code:assign(self:state "previous_trigger", l.previous)
    code:assign(self:state "playing", l.playing)
  end
}

-- Emit a PolyBLEP correction for one waveform edge. The two quadratic
-- pieces cancel the raw jump and fade to zero away from the edge.
-- t is phase relative to the edge, wrapped into [0, 1).
-- dt is the magnitude of the phase increment: 0 < dt <= 0.5.
-- scale is half the signed jump as phase increases:
--   +1 for a -1 -> +1 edge; -1 for a +1 -> -1 edge.
local function blep_edge(c, code, output, t, dt, scale)
  code:if_(t:lt(dt),
    function(after_edge)
      local u = c.one - t / dt
      after_edge:assign_op(output, "+=", -scale * u * u)
    end,
    function(other)
      other:if_(t:gt(c.one - dt),
        function(before_edge)
          local u = c.one - (c.one - t) / dt
          before_edge:assign_op(output, "+=", scale * u * u)
        end
      )
    end
  )
end

defprim { "saw",
  function(inputs)
    check.require.table(inputs, "saw inputs")

    local frequency = inputs.frequency
    if frequency == nil then frequency = inputs[1] end
    assert(frequency ~= nil, "saw requires a frequency")

    local phase = inputs.phase
    if phase == nil then phase = 0 end

    return expand(function(freq, offset)
      return emit {
        "saw", rate = "audio", outputs = 1, inputs = { freq, offset },
      }
    end, frequency, phase)
  end,

  output_ranges = { { -1, 1 } },

  prepare = function(self)
    self:check_shape(2, 1)
    assert(self.node.rate == "audio", "saw must be audio-rate")
  end,

  declare_state = function(self, c)
    self:declare_field(c.float, "phase")
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_saw_"):format(self.id)
    local function scalar(suffix)
      return fn:new_local(c.float, prefix .. suffix)
    end

    return {
      phase = scalar("phase"),
      t = scalar("t"),
      dt = scalar("dt"),
      value = scalar("value"),
    }
  end,

  process_begin = function(self, c, code)
    code:assign(self.locals.phase, self:state "phase")
  end,

  step = function(self, c, code, frame)
    local l = self.locals
    local freq, offset = self:input(1, frame), self:input(2, frame)
    local floor = c:builtin "floorf"
    local minus_one = -c.one

    -- Limit the magnitude to Nyquist without losing the direction.
    -- clamp() maps a NaN magnitude to zero.
    code:assign(l.dt,
      c:clamp(c:builtin "fabsf"(freq) * c.inv_sr, c.zero, c.half)
    )

    -- Wrap the offset before adding it so large cycle offsets don't
    -- erase the accumulator's fractional phase.
    local shifted = l.phase + (offset - floor(offset))
    code:assign(l.t, shifted - floor(shifted))

    code:assign(l.value, c.two * l.t - c.one)
    code:if_(l.dt:gt(c.zero),
      function(moving)
        blep_edge(c, moving, l.value, l.t, l.dt, minus_one)
      end
    )

    self:write(1, code, frame, l.value)

    code:if_(freq:lt(c.zero),
      function(reverse)
        local phase = l.phase - l.dt
        reverse:assign(l.phase, phase - floor(phase))
      end,
      function(forward)
        local phase = l.phase + l.dt
        forward:assign(l.phase, phase - floor(phase))
      end
    )
  end,

  process_end = function(self, c, code)
    code:assign(self:state "phase", self.locals.phase)
  end,
}

defprim { "pulse",
  function(inputs)
    check.require.table(inputs, "pulse inputs")

    local frequency = inputs.frequency
    if frequency == nil then frequency = inputs[1] end
    assert(frequency ~= nil, "pulse requires a frequency")

    local phase = inputs.phase
    if phase == nil then phase = 0 end

    local width = inputs.width
    if width == nil then width = 0.5 end

    return expand(function(freq, offset, width)
      return emit {
        "pulse", rate = "audio", outputs = 1, inputs = { freq, offset, width },
      }
    end, frequency, phase, width)
  end,

  output_ranges = { { -1, 1 } },

  prepare = function(self)
    self:check_shape(3, 1)
    assert(self.node.rate == "audio", "pulse must be audio-rate")
  end,

  declare_state = function(self, c)
    self:declare_field(c.float, "phase")
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_pulse_"):format(self.id)
    local function scalar(suffix)
      return fn:new_local(c.float, prefix .. suffix)
    end

    return {
      phase = scalar("phase"),
      t = scalar("t"),
      dt = scalar("dt"),
      value = scalar("value"),
      width = scalar("width"),
    }
  end,

  process_begin = function(self, c, code)
    code:assign(self.locals.phase, self:state "phase")
  end,

  step = function(self, c, code, frame)
    local l = self.locals
    local freq = self:input(1, frame)
    local offset = self:input(2, frame)
    local floor = c:builtin "floorf"
    local minus_one = -c.one

    -- Limit the magnitude to Nyquist without losing the direction.
    -- clamp() maps a NaN magnitude to zero.
    code:assign(l.dt,
      c:clamp(c:builtin "fabsf"(freq) * c.inv_sr, c.zero, c.half)
    )

    -- Wrap the offset before adding it so large cycle offsets don't
    -- erase the accumulator's fractional phase.
    local shifted = l.phase + (offset - floor(offset))
    code:assign(l.t, shifted - floor(shifted))

    code:assign(l.width, c:clamp(self:input(3, frame), c.zero, c.one))
    code:if_(l.t:lt(l.width),
      function(high) high:assign(l.value, c.one) end,
      function(low) low:assign(l.value, minus_one) end
    )

    code:if_(l.width:gt(c.zero),
      function(nonzero_width)
        nonzero_width:if_(l.width:lt(c.one),
          function(interior_width)
            interior_width:if_(l.dt:gt(c.zero),
              function(moving)
                blep_edge(c, moving, l.value, l.t, l.dt, c.one)
                local edge = l.t - l.width
                blep_edge(c, moving, l.value, edge - floor(edge),
                  l.dt, minus_one)
              end
            )
          end
        )
      end
    )

    self:write(1, code, frame, l.value)

    code:if_(freq:lt(c.zero),
      function(reverse)
        local phase = l.phase - l.dt
        reverse:assign(l.phase, phase - floor(phase))
      end,
      function(forward)
        local phase = l.phase + l.dt
        forward:assign(l.phase, phase - floor(phase))
      end
    )
  end,

  process_end = function(self, c, code)
    code:assign(self:state "phase", self.locals.phase)
  end,
}

defprim { "noise",
  function(inputs)
    if inputs == nil then inputs = {} end
    check.require.table(inputs, "noise inputs")

    local seed = inputs.seed
    if seed == nil then seed = 1 end

    seed = math.tointeger(seed)
    check.require.uint32(seed, "noise seed")

    return emit { "noise", rate = "audio", outputs = 1,
      inputs = {}, attrs = { seed = seed },
    }
  end,

  output_ranges = { { -1, 1 } },

  prepare = function(self)
    self:check_shape(0, 1)
    assert(self.node.rate == "audio", "noise must be audio-rate")

    local seed = math.tointeger(self.node.seed)
    check.require.uint32(seed, "noise seed")

    self.seed = seed
  end,

  declare_state = function(self, c)
    self:declare_field(c.result_t, "rng")
  end,

  initialize_state = function(self, c, code)
    code:assign(self:state "rng", c.result_t(self.seed))
  end,

  declare_locals = function(self, c, fn)
    return {
      rng = fn:new_local(c.result_t,
        ("n%d_noise_rng_local"):format(self.id)
      ),
    }
  end,

  process_begin = function(self, c, code)
    code:assign(self.locals.rng, self:state "rng")
  end,

  step = function(self, c, code, frame)
    local rng = self.locals.rng

    -- Unsigned 32-bit arithmetic wraps modulo 2^32.
    code:assign(
      rng,
      rng * c.result_t(1664525) + c.result_t(1013904223)
    )

    -- Integer division discards the weakest eight low bits.
    -- The remaining 24-bit integer is exactly representable as float.
    local high = (rng / c.result_t(256)):cast_to(c.float)

    self:write(1, code, frame, high * c:float_constant(1 / 8388608) - c.one)
  end,

  process_end = function(self, c, code)
    code:assign(self:state "rng", self.locals.rng)
  end
}

defprim { "lag",
  function(inputs)
    check.require.table(inputs, "lag inputs")

    local signal = inputs.signal
    if signal == nil then signal = inputs[1] end
    assert(signal ~= nil, "lag requires a signal")
    assert(inputs.time ~= nil, "lag requires a time")

    return expand(function(value, time)
      return emit { "lag", rate = "audio", outputs = 1,
        inputs = { value, time },
      }
    end, signal, inputs.time)
  end,

  prepare = function(self)
    self:check_shape(2, 1)
    assert(self.node.rate == "audio", "lag must be audio-rate")

    self.coefficient_audio_rate = self.node.inputs[2].node.rate == "audio"
  end,

  declare_state = function(self, c)
    -- Initial output is zero.
    self:declare_field(c.float, "value")
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_lag_"):format(self.id)

    return {
      value = fn:new_local(c.float, prefix .. "value"),
      amount = fn:new_local(c.float, prefix .. "amount"),
    }
  end,

  calculate_coefficient = function(self, c, code, frame)
    local time = self:input(2, frame)

    code:if_(time:gt(c.zero),
      function(positive)
        positive:assign(self.locals.amount, -c:builtin "expm1f"(-c.inv_sr / time))
      end,
      function(immediate)
        immediate:assign(self.locals.amount, c.one)
      end
    )
  end,

  process_begin = function(self, c, code)
    code:assign(self.locals.value, self:state "value")

    if not self.coefficient_audio_rate then
      self:calculate_coefficient(c, code, nil)
    end
  end,

  step = function(self, c, code, frame)
    if self.coefficient_audio_rate then
      self:calculate_coefficient(c, code, frame)
    end

    local input = self:input(1, frame)
    local locals = self.locals

    -- Direct assignment preserves exact bypass behavior, including
    -- recovery from a previously non-finite stored value.
    code:if_(locals.amount:eq(c.one),
      function(immediate)
        immediate:assign(locals.value, input)
      end,
      function(smoothed)
        smoothed:assign(locals.value,
          locals.value + locals.amount * (input - locals.value)
        )
      end
    )

    self:write(1, code, frame, locals.value)
  end,

  process_end = function(self, c, code)
    code:assign(self:state "value", self.locals.value)
  end
}

defprim { "latch",
  function(inputs)
    check.require.table(inputs, "latch inputs")

    local signal = inputs.signal
    if signal == nil then signal = inputs[1] end
    assert(signal ~= nil, "latch requires an input signal")

    local trig = inputs.trig
    if trig == nil then trig = inputs[2] end
    assert(trig ~= nil, "latch requires a trigger")

    return expand(function(value, trigger)
      return emit { "latch", outputs = 1, inputs = { value, trigger } }
    end, signal, trig)
  end,

  prepare = function(self)
    self:check_shape(2, 1)
    local rate = self.node.rate
    assert(rate == "audio" or rate == "block",
      "latch must be audio- or block-rate"
    )
  end,

  declare_state = function(self, c)
    self:declare_field(c.float, "held")
    self:declare_field(c.float, "previous_trig")
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_latch_"):format(self.id)

    return {
      held = fn:new_local(c.float, prefix .. "held"),
      previous_trig = fn:new_local(c.float, prefix .. "previous_trig"),
    }
  end,

  process_begin = function(self, c, code)
    local l = self.locals
    code:assign(l.held, self:state "held")
    code:assign(l.previous_trig, self:state "previous_trig")
  end,

  step = function(self, c, code, frame)
    local l = self.locals
    local trig = self:input(2, frame)

    code:if_(trig:gt(c.zero), function(positive)
      positive:if_(l.previous_trig:le(c.zero), function(rising)
        rising:assign(l.held, self:input(1, frame))
      end)
    end)

    code:assign(l.previous_trig, trig)
    self:write(1, code, frame, l.held)
  end,

  process_end = function(self, c, code)
    local l = self.locals
    code:assign(self:state "held", l.held)
    code:assign(self:state "previous_trig", l.previous_trig)
  end
}

defprim { "dcblock",
  function(inputs)
    check.require.table(inputs, "dcblock inputs")
    assert(inputs[1] ~= nil, "dcblock requires a signal")

    local pole = inputs.pole
    if pole == nil then pole = 0.995 end

    return expand(function(signal, coefficient)
      return emit { "dcblock", rate = "audio", outputs = 1,
        inputs = { signal, coefficient },
      }
    end, inputs[1], pole)
  end,

  prepare = function(self)
    self:check_shape(2, 1)
    assert(self.node.rate == "audio", "dcblock must be audio-rate")
  end,

  declare_state = function(self, c)
    self:declare_field(c.float, "x")
    self:declare_field(c.float, "y")
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_dcblock_"):format(self.id)

    return {
      x = fn:new_local(c.float, prefix .. "x_local"),
      y = fn:new_local(c.float, prefix .. "y_local"),
    }
  end,

  process_begin = function(self, c, code)
    code:assign(self.locals.x, self:state "x")
    code:assign(self.locals.y, self:state "y")
  end,

  step = function(self, c, code, frame)
    local input = self:input(1, frame)
    local pole = c:clamp(self:input(2, frame), c.zero, c:float_constant(0.999999))

    code:assign(self.locals.y, input - self.locals.x + pole * self.locals.y)
    code:assign(self.locals.x, input)

    self:write(1, code, frame, self.locals.y)
  end,

  process_end = function(self, c, code)
    code:assign(self:state "x", self.locals.x)
    code:assign(self:state "y", self.locals.y)
  end
}

defprim { "pan2",
  function(inputs)
    check.require.table(inputs, "pan2 inputs")
    assert(inputs[1] ~= nil, "pan2 requires a signal")

    local position = inputs.position
    if position == nil then position = 0 end

    return expand_outputs(2, function(signal, pan)
      return emit { "pan2", outputs = 2, inputs = { signal, pan } }
    end, inputs[1], position)
  end,

  prepare = function(self)
    self:check_shape(2, 2)
  end,

  step = function(self, c, code, frame)
    local signal, position = self:input(1, frame), self:input(2, frame)
    local angle = (position + c.one) * c.quarter_pi

    self:write(1, code, frame, signal * c:builtin "cosf"(angle))
    self:write(2, code, frame, signal * c:builtin "sinf"(angle))
  end
}

function frontend.splay2(inputs)
  check.require.table(inputs, "splay2 inputs")

  local signals = inputs[1]
  local count = seqlen(signals)

  assert(count ~= nil and count > 0,
    "splay2 requires a nonempty sequence of signals"
  )

  local spread = inputs.spread
  if spread == nil then spread = 1 end

  local center = inputs.center
  if center == nil then center = 0 end

  local g = context()
  local voices = {}

  -- Validate that each voice is a scalar and belongs to this graph.
  for i = 1, count do voices[i] = g:lift(signals[i]) end

  spread, center = g:lift(spread), g:lift(center)

  local positions = {}

  if count == 1 then
    positions[1] = center
  else
    for i = 1, count do
      positions[i] = center + spread * (2 * (i - 1) / (count - 1) - 1)
    end
  end

  -- pan2 returns ports × voices.
  -- Transpose to voices × ports, then reduce the voice axis.
  return frontend.pan2{voices, position = positions}:transpose():sum()
end

local function envelope_curves()
  local curves = {
    hold = function(c, a, b, t) return a end,
    step = function(c, a, b, t) return b end,
  }

  local function shape(name, progress)
    curves[name] = function(c, a, b, t)
      return a + (b - a) * progress(c, t)
    end
  end

  shape("linear", function(c, t) return t end)

  shape("smoothstep", function(c, t)
    return t * t * (c:float_constant(3) - c.two * t)
  end)

  shape("smootherstep", function(c, t)
    local six = c:float_constant(6)
    local ten = c:float_constant(10)
    local fifteen = c:float_constant(15)
    return t * t * t * (t * (six * t - fifteen) + ten)
  end)

  shape("sine", function(c, t)
    local s = c:builtin "sinf"(c.half_pi * t)
    return s * s
  end)

  shape("squared", function(c, t)
    return t * t
  end)

  shape("cubed", function(c, t)
    return t * t * t
  end)

  -- Numeric curves use exponential progress:
  --
  --   expm1(k*t) / expm1(k)
  --
  -- Positive k accelerates toward the target.
  -- Negative k decelerates toward the target.
  -- Zero is linear.
  --
  -- env_curve() validates k and normalizes near-zero values.
  return setmetatable(curves, {
    __index = function(_, k)
      if not check.is.number(k) then return nil end

      if math.abs(k) < 1e-7 then return curves.linear end

      return function(c, a, b, t)
        local expm1 = c:builtin "expm1"
        local curvature = c:double_constant(k)
        local position = t:cast_to(c.double)

        local progress = (
          expm1(curvature * position) / expm1(curvature)
        ):cast_to(c.float)

        return a + (b - a) * progress
      end
    end
  })
end

local function env_curve(value, point)
  if value == nil then return "linear" end

  if type(value) == "number" then
    assert(value >= -80 and value <= 80,
      ("envelope point %d: numeric curve must be in [-80, 80]"):format(point)
    )

    -- Avoid a vanishing denominator. At this scale the departure
    -- from linear progress is smaller than float precision near 0.5.
    if math.abs(value) < 1e-7 then return "linear" end
    return value
  end

  assert(prim.envelope.curves[value],
    ("envelope point %d: unknown curve %s"):format(point, value)
  )
  return value
end

defprim { "envelope",
  function(inputs)
    check.require.table(inputs, "envelope inputs")

    local points = check.require.table(inputs.points, "envelope points")
    local point_count = rawlen(points)
    assert(point_count >= 2, "envelope requires at least two points")

    local gate = inputs.gate or inputs[1] or 1

    local release_node = math.tointeger(inputs.release_node or 0)
    assert(release_node and release_node >= 0 and (release_node == 0 or release_node < point_count),
      "envelope release_node must be 0 or a valid point index with a following segment"
    )

    local on_complete = check_on_complete(inputs.on_complete)

    -- Input layout:
    --
    --   1: gate
    --   2: level 1
    --   3: time 1
    --   4: level 2
    --   5: time 2
    --   ...
    --   2 * point_count: final level
    --
    -- Flatten the specification before expansion so every level and time
    -- participates independently in recursive sequence expansion.
    local args = { gate }
    local curves = {}

    for i = 1, point_count - 1 do
      local point = points[i]

      assert(type(point) == "table" and getmetatable(point) ~= Value,
        ("envelope point %d must be a level/time table"):format(i)
      )
      assert(rawget(point, 1) ~= nil,
        ("envelope point %d requires a level at [1]"):format(i)
      )
      assert(point.time ~= nil,
        ("envelope point %d requires a time"):format(i)
      )

      args[#args + 1] = point[1]
      args[#args + 1] = point.time
      curves[i] = env_curve(point.curve, i)
    end

    -- The final point is a level, not a level/time record. It may itself
    -- be a sequence, in which case expand() expands it like other levels.
    args[#args + 1] = points[point_count]

    return expand(function(...)
      return emit { "envelope", rate = "audio", outputs = 1,
        inputs = { ... },
        attrs = {
          point_count = point_count,
          curves = curves,
          release_node = release_node,
          on_complete = on_complete
        }
      }
    end, table.unpack(args, 1, 2 * point_count))
  end,

  curves = envelope_curves(),

  prepare = function(self)
    local node = self.node
    local point_count = math.tointeger(node.point_count)

    assert(point_count and point_count >= 2,
      "envelope requires at least two points"
    )

    self:check_shape(2 * point_count, 1)
    assert(node.rate == "audio", "envelope must be audio-rate")

    self.point_count = point_count
    self.segment_count = point_count - 1

    local curves = node.curves or {}
    self.segment_curves = {}
    for i = 1, self.segment_count do
      self.segment_curves[i] = env_curve(curves[i], i)
    end

    -- No runtime dispatch if every segment uses the same curve.
    local common = self.segment_curves[1]
    for i = 2, self.segment_count do
      if self.segment_curves[i] ~= common then
        common = nil
        break
      end
    end
    self.common_curve = common

    for i = 1, point_count do
      local level = self:producer(2 * i).node

      assert(level.rate == "const" or level.rate == "block",
        ("envelope level %d must be const- or block-rate"):format(i)
      )

      if level.op == "const" then
        check.require.float(level.value, ("envelope level[%d]"):format(i))
      end

      if i < point_count then
        local time = self:producer(2 * i + 1).node

        assert(time.rate == "const" or time.rate == "block",
          ("envelope time %d must be const- or block-rate"):format(i)
        )

        if time.op == "const" then
          local value = check.require.float(time.value,
            ("envelope time[%d]"):format(i)
          )

          assert(value >= 0, "envelope times must be non-negative")
        end
      end
    end

    local release_node = math.tointeger(node.release_node or 0)
    assert(release_node and release_node >= 0 and (release_node == 0 or release_node < point_count),
      "envelope release_node must be 0 or a valid point index with a following segment"
    )

    self.release_node = release_node
    self.on_complete = check_on_complete(node.on_complete)
    self.gate_audio_rate = self:producer(1).node.rate == "audio"
  end,

  declare_state = function(self, c)
    self:declare_field(c.size_t, "segment")
    self:declare_field(c.double, "elapsed")
    self:declare_field(c.size_t, "running")
    self:declare_field(c.float, "previous_gate")
    self:declare_field(c.float, "level")
    self:declare_field(c.float, "start")
    self:declare_field(c.float, "target")
    self:declare_field(c.double, "duration")
    self:declare_field(c.double, "inv_duration")

    -- The initial level can depend on controls, which are unavailable to
    -- state_init. Initialize it on the first process call instead.
    self:declare_field(c.size_t, "initialized")
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_env_"):format(self.id)

    return {
      segment = fn:new_local(c.size_t, prefix .. "segment"),
      elapsed = fn:new_local(c.double, prefix .. "elapsed"),
      running = fn:new_local(c.size_t, prefix .. "running"),
      previous_gate = fn:new_local(c.float, prefix .. "previous_gate"),
      level = fn:new_local(c.float, prefix .. "level"),
      start = fn:new_local(c.float, prefix .. "start"),
      target = fn:new_local(c.float, prefix .. "target"),
      duration = fn:new_local(c.double, prefix .. "duration"),
      inv_duration = fn:new_local(c.double, prefix .. "inv_duration"),
    }
  end,

  process_begin = function(self, c, code)
    local locals = self.locals

    code:assign(locals.segment, self:state "segment")
    code:assign(locals.elapsed, self:state "elapsed")
    code:assign(locals.running, self:state "running")
    code:assign(locals.previous_gate, self:state "previous_gate")
    code:assign(locals.level, self:state "level")
    code:assign(locals.start, self:state "start")
    code:assign(locals.target, self:state "target")
    code:assign(locals.duration, self:state "duration")
    code:assign(locals.inv_duration, self:state "inv_duration")

    local initialized = self:state "initialized"
    code:if_(initialized:eq(c.size_t.zero),
      function(first_process)
        local initial = self:input(2, nil)

        first_process:assign(locals.level, initial)
        first_process:assign(locals.start, initial)
        first_process:assign(initialized, c.size_t.one)
      end
    )
    if not self.gate_audio_rate then
      self:apply_gate(c, code, self:input(1, nil))
    end
  end,

  -- Capture parameters for locals.segment.
  capture_segment = function(self, c, code)
    local locals = self.locals

    local zero, one = c.double.zero, c.double.one
    local half = c:double_constant(0.5)
    local sample_rate = c:double_constant(c.sample_rate)
    local maximum = c:double_constant(9007199254740992)

    local floor = c:builtin "floor"
    local fmin, fmax = c:builtin "fmin", c:builtin "fmax"

    local cases = {}

    for index = 0, self.segment_count - 1 do
      local segment_index = index

      cases[#cases + 1] = {
        value = c.size_t(segment_index),

        body = function(selected)
          -- Segment indices are zero-based:
          --
          --   segment 0: time input 3, target input 4
          --   segment 1: time input 5, target input 6
          --   ...
          local time = self:input(2 * segment_index + 3, nil):cast_to(c.double)
          local target = self:input(2 * segment_index + 4, nil)

          -- Negative and NaN times become one sample. Positive infinity
          -- and excessively large times saturate at 2^53 samples.
          local samples = fmin(fmax(time, zero) * sample_rate, maximum)

          selected:assign(locals.target, target)
          selected:assign(locals.duration, fmax(floor(samples + half), one))
          selected:assign(locals.inv_duration, one / locals.duration)
        end,
      }
    end

    -- No default action: all valid active segment indices are covered.
    code:switch_(locals.segment, cases)
  end,

  apply_gate = function(self, c, code, gate)
    local locals = self.locals
    local segment = locals.segment
    local elapsed = locals.elapsed
    local running = locals.running
    local previous_gate = locals.previous_gate
    local level = locals.level
    local start = locals.start

    local first_value = self:input(2, nil)

    -- release_node is a 1-based point index; segment is zero-based.
    local release_segment
    if self.release_node ~= 0 then release_segment = self.release_node - 1 end

    code:if_(gate:gt(c.zero),
      function(gate_positive)
        gate_positive:if_(previous_gate:le(c.zero),
          function(triggered)
            triggered:assign(segment, c.size_t.zero)
            triggered:assign(elapsed, c.double.zero)
            triggered:assign(start, first_value)
            triggered:assign(level, first_value)

            if release_segment == 0 then
              -- Hold the initial point until gate release.
              triggered:assign(running, c.size_t.zero)
            else
              self:capture_segment(c, triggered)
              triggered:assign(running, c.size_t.one)
            end
          end
        )
      end
    )

    --------------------------------------------------------------------
    -- Falling gate: capture the release segment, starting at the
    -- current level rather than its nominal starting point.
    --------------------------------------------------------------------

    if release_segment ~= nil then
      code:if_(gate:le(c.zero),
        function(gate_nonpositive)
          gate_nonpositive:if_(previous_gate:gt(c.zero),
            function(released)
              released:assign(segment, c.size_t(release_segment))
              released:assign(elapsed, c.double.zero)
              released:assign(start, level)

              self:capture_segment(c, released)

              released:assign(running, c.size_t.one)
            end
          )
        end
      )
    end

    code:assign(previous_gate, gate)
  end,

  step = function(self, c, code, frame)
    local locals = self.locals

    local segment = locals.segment
    local elapsed = locals.elapsed
    local running = locals.running
    local level = locals.level
    local start = locals.start
    local target = locals.target
    local duration = locals.duration

    local zero_size = c.size_t.zero
    local one_size = c.size_t.one

    local zero_elapsed = c:double_constant(0)
    local one_elapsed = c:double_constant(1)

    -- release_node is a 1-based point index; segment is zero-based.
    local release_segment
    if self.release_node ~= 0 then release_segment = self.release_node - 1 end

    local gate = self:input(1, frame)

    if self.gate_audio_rate then
      self:apply_gate(c, code, gate)
    end

    --------------------------------------------------------------------
    -- Process using only the captured segment parameters.
    --------------------------------------------------------------------

    code:if_(running:eq(one_size),
      function(active)
        local position = (elapsed * locals.inv_duration):cast_to(c.float)

        local function interpolate(block, curve)
          local generate = assert(self.curves[curve], "unknown envelope curve")
          block:assign(level, generate(c, start, target, position))
        end

        if self.common_curve then
          interpolate(active, self.common_curve)
        else
          local cases = {}
          for i = 1, self.segment_count do
            local curve = self.segment_curves[i]
            cases[i] = {
              value = c.size_t(i - 1),
              body = function(selected) interpolate(selected, curve) end,
            }
          end
          active:switch_(segment, cases)
        end

        self:write(1, active, frame, level)

        active:assign_op(elapsed, "+=", one_elapsed)

        active:if_(elapsed:ge(duration),
          function(segment_finished)
            -- The endpoint belongs to the segment that just finished.
            -- Do not reread it from the current block's values array.
            segment_finished:assign(start, target)
            segment_finished:assign(elapsed, zero_elapsed)
            segment_finished:assign_op(segment, "+=", one_size)

            segment_finished:if_(segment:ge(c.size_t(self.segment_count)),

              function(envelope_finished)
                envelope_finished:assign(level, start)
                envelope_finished:assign(running, zero_size)
                c:request_completion(envelope_finished, self.on_complete)
              end,

              function(more_segments)
                if release_segment ~= nil then
                  more_segments:if_(segment:eq(c.size_t(release_segment)),

                    function(at_release_node)
                      at_release_node:if_(gate:gt(c.zero),

                        function(sustain)
                          -- Do not capture the release parameters yet.
                          -- They are captured when the gate falls.
                          sustain:assign(level, start)
                          sustain:assign(running, zero_size)
                        end,

                        function(continue_into_release)
                          self:capture_segment(c, continue_into_release)
                        end
                      )
                    end,

                    function(next_segment)
                      self:capture_segment(c, next_segment)
                    end
                  )
                else
                  self:capture_segment(c, more_segments)
                end
              end
            )
          end
        )
      end,

      function(inactive)
        self:write(1, inactive, frame, level)
      end
    )
  end,

  process_end = function(self, c, code)
    code:assign(self:state "segment", self.locals.segment)
    code:assign(self:state "elapsed", self.locals.elapsed)
    code:assign(self:state "running", self.locals.running)
    code:assign(self:state "previous_gate", self.locals.previous_gate)
    code:assign(self:state "level", self.locals.level)
    code:assign(self:state "start", self.locals.start)
    code:assign(self:state "target", self.locals.target)
    code:assign(self:state "duration", self.locals.duration)
    code:assign(self:state "inv_duration", self.locals.inv_duration)
  end
}

function frontend.adsr(inputs)
  check.require.table(inputs, "adsr inputs")

  local function default(value, fallback)
    if value == nil then return fallback end
    return value
  end

  return frontend.envelope {
    gate = inputs.gate or inputs[1],
    points = {
      { 0,                            time = default(inputs.attack, 0.01) },
      { 1,                            time = default(inputs.decay, 0.1) },
      { default(inputs.sustain, 0.7), time = default(inputs.release, 1.0) },
      0
    },
    release_node = 3, on_complete = inputs.on_complete
  }
end

defprim { "out",
  function(inputs)
    check.require.table(inputs, "out inputs")

    local bus = inputs.bus or 1

    local flattened = {}

    local function append(value)
      -- Values are tables internally, but must be treated as scalar signals.
      if getmetatable(value) == Value then
        flattened[#flattened + 1] = value
        return
      end

      -- Sequences and ordinary tables are recursively flattened using only
      -- their numeric array entries.
      if check.is.table(value) then
        for i = 1, rawlen(value) do append(value[i]) end
        return
      end

      assert(type(value) == "number",
        "out signals must be numbers, symbolic values, or tables"
      )

      flattened[#flattened + 1] = value
    end

    for i = 1, rawlen(inputs) do append(inputs[i]) end

    assert(#flattened > 0, "out requires at least one signal")

    local node_inputs = { bus }

    for i = 1, #flattened do node_inputs[#node_inputs + 1] = flattened[i] end

    return emit { "out", rate = "audio", outputs = 0, inputs = node_inputs }
  end,

  prepare = function(self)
    local node = self.node

    assert(node.rate == "audio", "out must be audio-rate")
    assert(node.output_count == 0, "out produces no outputs")
    assert(#node.inputs >= 2, "out needs at least one signal")

    local input_index = 1
    local channel_count = #node.inputs - 1
    local op = self.node.op
    local producer = self:producer(input_index)
    local capacity = self.c.audio_bus_channels

    assert(producer.instance_constant, op .. " bus must be instance-constant")

    check.require.positive_integer(channel_count, op .. " channel count")

    assert(channel_count <= capacity,
      op .. " channel count exceeds audio_bus_channels"
    )

    self.bus_input = input_index
    self.maximum_bus = capacity - channel_count + 1

    -- Diagnose invalid literals rather than silently normalizing them.
    if producer.node.op == "const" then
      local bus = math.tointeger(producer.node.value)

      assert(bus and bus >= 1, op .. " bus must be a positive integer")
      assert(bus <= self.maximum_bus, op .. " bus range exceeds audio_bus_channels")
    end
  end,

  declare_state = function(self, c)
    self:declare_field(c.size_t, "bus")
  end,

  initialize_state = function(self, c, code)
    -- Use double bounds so large integer bus limits are represented exactly.
    local bus = self:init_input(self.bus_input):cast_to(c.double)
    local one = c:double_constant(1)
    local maximum = c:double_constant(self.maximum_bus)
    local fmin, fmax = c:builtin "fmin", c:builtin "fmax"

    local bounded = fmin(fmax(bus, one), maximum)

    -- Cache a zero-based bus index. The cast truncates positive fractions.
    code:assign(self:state "bus", bounded:cast_to(c.size_t) - c.size_t.one)
  end,

  declare_locals = function(self, c, fn)
    return {
      clear_frame = fn:new_local(c.size_t, ("n%d_out_clear_frame"):format(self.id))
    }
  end,

  process_begin = function(self, c, code)
    local first_bus = self:state "bus"

    for input = 2, #self.node.inputs do
      local bus = first_bus + c.size_t(input - 2)

      c:prepare_bus_write(code, bus, self.locals.clear_frame)
    end
  end,

  step = function(self, c, code, frame)
    local first_bus = self:state "bus"

    for input = 2, #self.node.inputs do
      local bus = first_bus + c.size_t(input - 2)
      local index = bus * c.size_t(c.frames_per_block) + frame

      code:assign_op(c.audio_bus:at(index), "+=", self:input(input, frame))
    end
  end
}

defprim { "in",
  function(inputs)
    check.require.table(inputs, "input inputs")

    local bus = inputs.bus or 1
    local channels = math.tointeger(inputs.channels or 1)
    check.require.positive_integer(channels, "input channels")

    return emit { "in", rate = "audio", outputs = channels, inputs = { bus } }
  end,

  prepare = function(self)
    local node = self.node

    assert(node.rate == "audio", "input must be audio-rate")
    assert(#node.inputs == 1, "input expects one bus input")
    assert(node.output_count > 0, "input needs at least one channel")

    local input_index = 1
    local channel_count = node.output_count
    local op = self.node.op
    local producer = self:producer(input_index)
    local capacity = self.c.audio_bus_channels

    assert(producer.instance_constant, op .. " bus must be instance-constant")

    check.require.positive_integer(channel_count, op .. " channel count")

    assert(channel_count <= capacity,
      op .. " channel count exceeds audio_bus_channels"
    )

    self.bus_input = input_index
    self.maximum_bus = capacity - channel_count + 1

    -- Diagnose invalid literals rather than silently normalizing them.
    if producer.node.op == "const" then
      local bus = math.tointeger(producer.node.value)
      check.require.positive_integer(bus, op .. " bus")
      assert(bus <= self.maximum_bus, op .. " bus range exceeds audio_bus_channels")
    end
  end,

  declare_state = function(self, c)
    self:declare_field(c.size_t, "bus")
  end,

  initialize_state = function(self, c, code)
    -- Use double bounds so large integer bus limits are represented exactly.
    local bus = self:init_input(self.bus_input):cast_to(c.double)
    local one = c:double_constant(1)
    local maximum = c:double_constant(self.maximum_bus)
    local fmin, fmax = c:builtin "fmin", c:builtin "fmax"

    local bounded = fmin(fmax(bus, one), maximum)

    -- Cache a zero-based bus index. The cast truncates positive fractions.
    code:assign(self:state "bus", bounded:cast_to(c.size_t) - c.size_t.one)
  end,

  declare_locals = function(self, c, fn)
    local sources, bases = {}, {}

    for port = 1, self.node.output_count do
      sources[port] = fn:new_local(c.float.const.pointer, ("n%d_in_src%d"):format(self.id, port))
      bases[port] = fn:new_local(c.size_t, ("n%d_in_base%d"):format(self.id, port))
    end

    return { sources = sources, bases = bases }
  end,

  process_begin = function(self, c, code)
    local first_bus = self:state "bus"

    for port = 1, self.node.output_count do
      local bus = first_bus + c.size_t(port - 1)
      local generation = c.bus_generation:at(bus)

      local source = self.locals.sources[port]
      local base = self.locals.bases[port]

      code:if_(generation:eq(c.block_generation),

        function(current)
          current:assign(source, c.audio_bus)
          current:assign(base, bus * c.size_t(c.frames_per_block))
        end,

        function(untouched)
          untouched:assign(source, c.zero_bus)
          untouched:assign(base, c.size_t.zero)
        end
      )
    end
  end,

  step = function(self, c, code, frame)
    for port = 1, self.node.output_count do
      local source, base = self.locals.sources[port], self.locals.bases[port]

      self:write(port, code, frame, source:at(base + frame))
    end
  end
}

-- "in" is a Lua keyword; expose a usable DSL spelling.
frontend.input = frontend["in"]

------------------------------------------------------------------------
-- Biquad coefficient designers and shared processing
------------------------------------------------------------------------

local BIQUAD_COEFFICIENTS <const> = { "b0", "b1", "b2", "a1", "a2" }

-- All designers provide normalized coefficients for:
--
-- y  = b0*x + z1
-- z1 = b1*x - a1*y + z2
-- z2 = b2*x - a2*y
--
-- In particular, a1/a2 use the denominator convention, not SC's
-- additive-feedback coefficient convention.
local function biquad_set_targets(self, code, b0, b1, b2, a1, a2)
  local target = self.locals.target

  code:assign(target.b0, b0)
  code:assign(target.b1, b1)
  code:assign(target.b2, b2)
  code:assign(target.a1, a1)
  code:assign(target.a2, a2)
end

local function biquad_designer_locals(self, c, fn, names)
  local prefix = ("n%d_biquad_design_"):format(self.id)
  local result = {}

  for _, name in ipairs(names) do
    result[name] = fn:new_local(c.double, prefix .. name)
  end

  return result
end

local function biquad_double_clamp(c, value, lower, upper)
  lower, upper = c:double_constant(lower), c:double_constant(upper)
  local fmin, fmax = c:builtin "fmin", c:builtin "fmax"
  return fmin(fmax(value, lower), upper)
end

local function biquad_frequency_argument(args)
  local frequency = args.cutoff
  if frequency == nil then frequency = args.frequency end

  assert(frequency ~= nil, "filter requires cutoff/frequency")
  return frequency
end

local function default(value, fallback)
  if value == nil then return fallback end
  return value
end

-- Shared frequency policy for the built-in designers.
--
-- This is not part of the generic biquad contract. Other designers can
-- interpret their inputs differently.
--
-- Required designer locals:
--   omega, cosine
local function biquad_prepare_frequency(self, c, code, frequency)
  local l = self.locals.designer

  code:assign(l.omega,
    biquad_double_clamp(c,
      frequency * c:double_constant(2 * math.pi / c.sample_rate),
      1e-6, 2 * math.pi * 0.499
    )
  )

  code:assign(l.cosine, c:builtin("cos")(l.omega))
end

-- Required designer locals:
--   omega, cosine, q
local function biquad_prepare_frequency_q(self, c, code, frequency, q)
  biquad_prepare_frequency(self, c, code, frequency)

  code:assign(self.locals.designer.q, biquad_double_clamp(c, q, 0.0001, 10000))
end

-- RBJ-specific damping term.
--
-- Required designer locals:
--   omega, cosine, q, alpha
local function rbj_prepare_parameters(self, c, code, frequency, q)
  biquad_prepare_frequency_q(self, c, code, frequency, q)

  local l = self.locals.designer

  code:assign(l.alpha,
    c:builtin "sin"(l.omega) / (c:double_constant(2) * l.q)
  )
end

------------------------------------------------------------------------
-- Common frontend arguments
------------------------------------------------------------------------

------------------------------------------------------------------------
-- RBJ frequency/Q family
--
-- The supplied calculate hook receives:
--   self, c, code, designer_locals, one, two
--
-- omega, q, cosine, alpha, and inv_a0 have already been calculated.
------------------------------------------------------------------------

local function rbj_designer(calculate)
  return {
    input_count = 2,

    inputs = function(args)
      return {
        biquad_frequency_argument(args), default(args.q, 1 / math.sqrt(2))
      }
    end,

    declare_locals = function(self, c, fn)
      return biquad_designer_locals(self, c, fn, {
        "omega", "q", "cosine", "alpha", "inv_a0", "half_wave",
      })
    end,

    calculate = function(self, c, code, frequency, q)
      local l = self.locals.designer
      local one, two = c:double_constant(1), c:double_constant(2)

      rbj_prepare_parameters(self, c, code, frequency, q)
      code:assign(l.inv_a0, one / (one + l.alpha))

      calculate(self, c, code, l, one, two)
    end,
  }
end

------------------------------------------------------------------------
-- RBJ shelving family
--
-- slope is RBJ's shelf slope S, not reciprocal slope.
--
-- Restrict S to (0, 1]:
--   S = 1 gives the steepest monotonic RBJ shelf.
--   Smaller values give gentler transitions.
--
-- gain_db is clamped to [-120, 120].
--
-- Prepared locals:
--   A          = 10^(gain_db/40)
--   plus       = A + 1
--   minus      = A - 1
--   plus_cos   = (A + 1) * cos(omega)
--   minus_cos  = (A - 1) * cos(omega)
--   beta       = 2 * sqrt(A) * alpha
--
-- The supplied hook sets inv_a0 and all five target coefficients.
------------------------------------------------------------------------

local function shelf_designer(calculate)
  return {
    input_count = 3,

    inputs = function(args)
      return {
        biquad_frequency_argument(args),
        default(args.slope, 1),
        default(args.gain_db, 0),
      }
    end,

    declare_locals = function(self, c, fn)
      return biquad_designer_locals(self, c, fn, {
        "omega", "cosine", "slope", "gain_db", "A",
        "plus", "minus", "plus_cos", "minus_cos",
        "beta", "inv_a0",
      })
    end,

    calculate = function(self, c, code, frequency, slope, gain_db)
      local l = self.locals.designer
      local one, two = c:double_constant(1), c:double_constant(2)

      biquad_prepare_frequency(self, c, code, frequency)

      code:assign(l.slope, biquad_double_clamp(c, slope, 0.0001, 1))
      code:assign(l.gain_db, biquad_double_clamp(c, gain_db, -120, 120))

      code:assign(l.A,
        c:builtin "pow"(
          c:double_constant(10), l.gain_db * c:double_constant(0.025)
        )
      )

      code:assign(l.plus, l.A + one)
      code:assign(l.minus, l.A - one)
      code:assign(l.plus_cos, l.plus * l.cosine)
      code:assign(l.minus_cos, l.minus * l.cosine)

      -- alpha = sin(w)/2 * sqrt((A + 1/A)*(1/S - 1) + 2)
      -- beta  = 2*sqrt(A)*alpha
      local sqrt = c:builtin "sqrt"

      code:assign(l.beta,
        c:builtin "sin"(l.omega)
          * sqrt(l.A)
          * sqrt((l.A + one / l.A) * (one / l.slope - one) + two)
      )

      calculate(self, c, code, l, one, two)
    end,
  }
end

------------------------------------------------------------------------
-- SC RLPF/RHPF-style family
--
-- Public input is Q; reciprocal-Q is 1/Q.
--
-- half_wave_builtin:
--   lowpass:  sin(w/2)
--   highpass: cos(w/2)
--
-- middle_sign:
--   lowpass:  +1
--   highpass: -1
--
-- These are designer-construction choices, not runtime branches.
------------------------------------------------------------------------

local function resonant_designer(half_wave_builtin, middle_sign)
  return {
    input_count = 2,

    inputs = function(args)
      return {
        biquad_frequency_argument(args), default(args.q, 1 / math.sqrt(2))
      }
    end,

    declare_locals = function(self, c, fn)
      return biquad_designer_locals(self, c, fn, {
        "omega", "q", "cosine", "D", "C", "half_wave", "b0",
      })
    end,

    calculate = function(self, c, code, frequency, q)
      local l = self.locals.designer
      local one, half = c:double_constant(1), c:double_constant(0.5)

      biquad_prepare_frequency_q(self, c, code, frequency, q)

      -- Avoid crossing the tangent singularity at pi/2.
      local angle = c:builtin "fmin"(
        l.omega * half / l.q, c:double_constant(math.pi * 0.499)
      )

      code:assign(l.D, c:builtin "tan"(angle))
      code:assign(l.C, (one - l.D) / (one + l.D))

      code:assign(l.half_wave,
        c:builtin(half_wave_builtin)(l.omega * half)
      )

      code:assign(l.b0,
        (one + l.C) * half * l.half_wave * l.half_wave
      )

      biquad_set_targets(self, code,
        l.b0,
        c:double_constant(2 * middle_sign) * l.b0,
        l.b0,
        -(one + l.C) * l.cosine,
        l.C
      )
    end,
  }
end

local function check_biquad_designer(filter_types, name)
  check.require.string(name, "biquad filter type")

  local designer = filter_types[name]
  assert(type(designer) == "table", "unknown biquad type: " .. name)

  local count = designer.input_count
  check.require.nonnegative_integer(count, name .. ": input_count")

  check.require.fn(designer.inputs, name .. ": inputs hook")

  check.require.fn(designer.calculate, name .. ": calculate hook")

  assert(designer.prepare == nil or type(designer.prepare) == "function",
    name .. ": prepare must be a function"
  )

  assert(designer.declare_locals == nil or type(designer.declare_locals) == "function",
    name .. ": declare_locals must be a function"
  )

  return designer, count
end

local function check_biquad_parameters(parameters, count, name)
  check.require.table(parameters, name .. ": inputs hook result")

  for i = 1, count do
    assert(rawget(parameters, i) ~= nil,
      ("%s: missing normalized parameter %d"):format(name, i)
    )
  end

  for key in next, parameters do
    assert(math.type(key) == "integer" and key >= 1 and key <= count,
      name .. ": inputs hook must return a dense positional array"
    )
  end

  return parameters
end

-- smooth: coefficient-ramp duration in seconds.
-- Default: one engine block. Zero applies changes immediately.
-- First use initializes directly.
-- Any audio-rate parameter disables coefficient smoothing.
-- This ramps normalized coefficients, not frequency/Q/gain.
defprim { "biquad",
  function(args)
    check.require.table(args, "biquad inputs")

    local filter_type = args.type
    local designer, count = check_biquad_designer(
      prim.biquad.filter_types, filter_type
    )

    local signal = args.signal
    if signal == nil then signal = args[1] end
    assert(signal ~= nil, "biquad requires an input signal")

    local parameters = check_biquad_parameters(
      designer.inputs(args), count, filter_type
    )

    local smooth = args.smooth
    if smooth ~= nil then
      check.require.float(smooth, "biquad smooth")
      assert(smooth >= 0, "biquad smooth must be non-negative")
    end

    local inputs = { signal }
    for i = 1, count do inputs[i + 1] = parameters[i] end

    return expand(function(...)
      return emit { "biquad", rate = "audio", outputs = 1,
        inputs = { ... },
        attrs = { filter_type = filter_type, smooth = smooth }
      }
    end, table.unpack(inputs, 1, count + 1))
  end,

  -- Designer contract:
  --
  -- input_count
  --   Number of parameter inputs, excluding the signal.
  --
  -- inputs(args) -> dense array
  --   Normalize frontend arguments into ordered parameter inputs.
  --   Entries may be numbers, Values, or recursively expanded sequences.
  --   Must not modify args.
  --
  -- prepare(self)                            optional
  --   Validate designer-specific constraints and derive metadata.
  --   Must not emit code.
  --
  -- declare_locals(self, c, fn) -> table      optional
  --   Declare coefficient-calculation temporaries.
  --   Returned table becomes self.locals.designer.
  --   Called independently for each process entry point.
  --
  -- calculate(self, c, code, ...)
  --   Receive resolved double-valued parameter expressions.
  --   Assign all five self.locals.target coefficients.
  --   Must not advance persistent filter state.
  --
  -- Graph input layout:
  --   1: signal
  --   2 onward: designer parameters
  --
  -- Coefficient convention:
  --   H(z) = (b0 + b1*z^-1 + b2*z^-2)
  --        / (1  + a1*z^-1 + a2*z^-2)
  --
  -- Update policy:
  --   Any audio-rate parameter:
  --     Calculate each sample; no additional coefficient smoothing.
  --
  --   Otherwise:
  --     Calculate once per process call.
  --     Initialize directly on first use.
  --     Ramp changed targets over smooth_samples processed samples.
  --     Preserve ramp progress across calls.
  filter_types = {
    ----------------------------------------------------------------------
    -- RBJ lowpass and highpass
    ----------------------------------------------------------------------

    lowpass = rbj_designer(function(self, c, code, l, one, two)
      -- sin(w/2)^2 avoids cancellation in (1-cos(w))/2.
      code:assign(l.half_wave,
        c:builtin "sin"(l.omega * c:double_constant(0.5))
      )

      local b0 = l.half_wave * l.half_wave * l.inv_a0

      biquad_set_targets(self, code,
        b0,
        two * b0,
        b0,
        -two * l.cosine * l.inv_a0,
        (one - l.alpha) * l.inv_a0
      )
    end),

    highpass = rbj_designer(function(self, c, code, l, one, two)
      code:assign(l.half_wave,
        c:builtin "cos"(l.omega * c:double_constant(0.5))
      )

      local b0 = l.half_wave * l.half_wave * l.inv_a0

      biquad_set_targets(self, code,
        b0,
        -two * b0,
        b0,
        -two * l.cosine * l.inv_a0,
        (one - l.alpha) * l.inv_a0
      )
    end),

    ----------------------------------------------------------------------
    -- RBJ bandpass, notch, and allpass
    ----------------------------------------------------------------------

    bandpass = rbj_designer(function(self, c, code, l, one, two)
      -- Constant 0 dB peak gain, independent of Q.
      local b0 = l.alpha * l.inv_a0

      biquad_set_targets(self, code,
        b0,
        c:double_constant(0),
        -b0,
        -two * l.cosine * l.inv_a0,
        (one - l.alpha) * l.inv_a0
      )
    end),

    notch = rbj_designer(function(self, c, code, l, one, two)
      local a1 = -two * l.cosine * l.inv_a0

      biquad_set_targets(self, code,
        l.inv_a0,
        a1,
        l.inv_a0,
        a1,
        (one - l.alpha) * l.inv_a0
      )
    end),

    allpass = rbj_designer(function(self, c, code, l, one, two)
      local a1 = -two * l.cosine * l.inv_a0
      local a2 = (one - l.alpha) * l.inv_a0

      -- Numerator is the reversed normalized denominator.
      biquad_set_targets(self, code,
        a2,
        a1,
        one,
        a1,
        a2
      )
    end),

    ----------------------------------------------------------------------
    -- RBJ peaking EQ
    --
    -- frequency: center frequency in Hz
    -- q:         RBJ peaking-EQ Q
    -- gain_db:   boost/cut at the center frequency
    ----------------------------------------------------------------------

    peak = {
      input_count = 3,

      inputs = function(args)
        return {
          biquad_frequency_argument(args),
          default(args.q, 1 / math.sqrt(2)),
          default(args.gain_db, 0),
        }
      end,

      declare_locals = function(self, c, fn)
        return biquad_designer_locals(self, c, fn, {
          "omega", "q", "cosine", "alpha",
          "gain_db", "A", "inv_a0",
        })
      end,

      calculate = function(self, c, code, frequency, q, gain_db)
        local l = self.locals.designer
        local one, two = c:double_constant(1), c:double_constant(2)

        rbj_prepare_parameters(self, c, code, frequency, q)

        code:assign(l.gain_db,
          biquad_double_clamp(c, gain_db, -120, 120)
        )

        code:assign(l.A,
          c:builtin "pow"(
            c:double_constant(10),
            l.gain_db * c:double_constant(0.025)
          )
        )

        code:assign(l.inv_a0, one / (one + l.alpha / l.A))

        local a1 = -two * l.cosine * l.inv_a0

        biquad_set_targets(self, code,
          (one + l.alpha * l.A) * l.inv_a0,
          a1,
          (one - l.alpha * l.A) * l.inv_a0,
          a1,
          (one - l.alpha / l.A) * l.inv_a0
        )
      end,
    },

    ----------------------------------------------------------------------
    -- RBJ shelves
    --
    -- frequency: shelf midpoint frequency in Hz
    -- slope:     RBJ S, clamped to [0.0001, 1]; default 1
    -- gain_db:   shelf boost/cut; default 0
    ----------------------------------------------------------------------

    lowshelf = shelf_designer(function(self, c, code, l, one, two)
      code:assign(l.inv_a0,
        one / (l.plus + l.minus_cos + l.beta)
      )

      biquad_set_targets(self, code,
        l.A * (l.plus - l.minus_cos + l.beta) * l.inv_a0,
        two * l.A * (l.minus - l.plus_cos) * l.inv_a0,
        l.A * (l.plus - l.minus_cos - l.beta) * l.inv_a0,
        -two * (l.minus + l.plus_cos) * l.inv_a0,
        (l.plus + l.minus_cos - l.beta) * l.inv_a0
      )
    end),

    highshelf = shelf_designer(function(self, c, code, l, one, two)
      code:assign(l.inv_a0,
        one / (l.plus - l.minus_cos + l.beta)
      )

      biquad_set_targets(self, code,
        l.A * (l.plus + l.minus_cos + l.beta) * l.inv_a0,
        -two * l.A * (l.minus + l.plus_cos) * l.inv_a0,
        l.A * (l.plus + l.minus_cos - l.beta) * l.inv_a0,
        two * (l.minus - l.plus_cos) * l.inv_a0,
        (l.plus - l.minus_cos - l.beta) * l.inv_a0
      )
    end),

    ----------------------------------------------------------------------
    -- SC-style resonant lowpass/highpass
    --
    -- These differ from the RBJ designs above. The RBJ lowpass/highpass
    -- also support resonance; "resonant_*" identifies this design family.
    ----------------------------------------------------------------------

    resonant_lowpass = resonant_designer("sin", 1),
    resonant_highpass = resonant_designer("cos", -1),
  },

  prepare = function(self)
    assert(self.node.rate == "audio", "biquad must be audio-rate")

    local designer, count = check_biquad_designer(
      self.filter_types, self.node.filter_type
    )

    self.designer = designer
    self.parameter_count = count
    self:check_shape(1 + count, 1)

    self.coefficients_audio_rate = false

    for i = 1, count do
      if self:producer(i + 1).node.rate == "audio" then
        self.coefficients_audio_rate = true
        break
      end
    end

    local smooth = self.node.smooth

    if smooth == nil then
      self.smooth_samples = self.c.frames_per_block
    else
      check.require.float(smooth, "biquad smooth")
      assert(smooth >= 0, "biquad smooth must be non-negative")

      local samples = smooth * self.c.sample_rate
      assert(samples <= 0x7fffffff, "biquad smooth is too large")

      self.smooth_samples = smooth == 0
        and 0
        or math.max(1, math.floor(samples + 0.5))
    end

    if designer.prepare then designer.prepare(self) end
  end,

  declare_state = function(self, c)
    self:declare_field(c.double, "z1")
    self:declare_field(c.double, "z2")

    if not self.coefficients_audio_rate then
      self:declare_field(c.size_t, "initialized")
      self:declare_field(c.size_t, "remaining")

      for _, name in ipairs(BIQUAD_COEFFICIENTS) do
        self:declare_field(c.double, "current_" .. name)
        self:declare_field(c.double, "target_" .. name)
        self:declare_field(c.double, "delta_" .. name)
      end
    end
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_biquad_"):format(self.id)

    local function scalar(name)
      return fn:new_local(c.double, prefix .. name)
    end

    local l = {
      z1 = scalar("z1"),
      z2 = scalar("z2"),
      y = scalar("y"),

      target = {},
      current = {},
      delta = {},
    }

    for _, name in ipairs(BIQUAD_COEFFICIENTS) do
      l.target[name] = scalar("target_" .. name)

      if not self.coefficients_audio_rate then
        l.current[name] = scalar("current_" .. name)
        l.delta[name] = scalar("delta_" .. name)
      end
    end

    if not self.coefficients_audio_rate then
      l.remaining = fn:new_local(c.size_t, prefix .. "remaining")
      l.changed = fn:new_local(c.result_t, prefix .. "changed")
    end

    if self.designer.declare_locals then
      l.designer = self.designer.declare_locals(self, c, fn)

      assert(type(l.designer) == "table",
        "biquad designer declare_locals must return a table"
      )
    else
      l.designer = {}
    end

    return l
  end,

  calculate_targets = function(self, c, code, frame)
    local parameters = {}

    for i = 1, self.parameter_count do
      parameters[i] = self:input(i + 1, frame):cast_to(c.double)
    end

    self.designer.calculate(self, c, code,
      table.unpack(parameters, 1, self.parameter_count)
    )
  end,

  snap_to_targets = function(self, c, code)
    local l = self.locals
    local zero = c:double_constant(0)

    for _, name in ipairs(BIQUAD_COEFFICIENTS) do
      code:assign(l.current[name], l.target[name])
      code:assign(l.delta[name], zero)
    end

    code:assign(l.remaining, c.size_t.zero)
  end,

  retarget = function(self, c, code)
    if self.smooth_samples == 0 then
      self:snap_to_targets(c, code)
      return
    end

    local duration = c:double_constant(self.smooth_samples)
    local l = self.locals

    for _, name in ipairs(BIQUAD_COEFFICIENTS) do
      code:assign(l.delta[name],
        (l.target[name] - l.current[name]) / duration
      )
    end

    code:assign(l.remaining, c.size_t(self.smooth_samples))
  end,

  process_begin = function(self, c, code)
    local l = self.locals

    code:assign(l.z1, self:state "z1")
    code:assign(l.z2, self:state "z2")

    if self.coefficients_audio_rate then return end

    code:assign(l.remaining, self:state "remaining")

    for _, name in ipairs(BIQUAD_COEFFICIENTS) do
      code:assign(l.current[name], self:state("current_" .. name))
      code:assign(l.delta[name], self:state("delta_" .. name))
    end

    self:calculate_targets(c, code, nil)

    local initialized = self:state "initialized"

    code:if_(initialized:eq(c.size_t.zero),
      function(first)
        self:snap_to_targets(c, first)
        first:assign(initialized, c.size_t.one)
      end,

      function(existing)
        existing:assign(l.changed, c.result_t(0))

        for _, name in ipairs(BIQUAD_COEFFICIENTS) do
          existing:if_(
            l.target[name]:ne(self:state("target_" .. name)),
            function(changed)
              changed:assign(l.changed, c.result_t(1))
            end
          )
        end

        existing:if_(l.changed:ne(c.result_t(0)),
          function(changed)
            self:retarget(c, changed)
          end
        )
      end
    )
  end,

  advance_coefficients = function(self, c, code)
    local l = self.locals

    code:if_(l.remaining:gt(c.size_t.zero),
      function(ramping)
        ramping:assign_op(l.remaining, "-=", c.size_t.one)

        ramping:if_(l.remaining:eq(c.size_t.zero),
          function(finished)
            -- Exact endpoint; avoid accumulated ramp rounding error.
            for _, name in ipairs(BIQUAD_COEFFICIENTS) do
              finished:assign(l.current[name], l.target[name])
            end
          end,

          function(continuing)
            for _, name in ipairs(BIQUAD_COEFFICIENTS) do
              continuing:assign_op(l.current[name], "+=", l.delta[name])
            end
          end
        )
      end
    )
  end,

  step = function(self, c, code, frame)
    local l = self.locals
    local coefficients

    if self.coefficients_audio_rate then
      self:calculate_targets(c, code, frame)
      coefficients = l.target
    else
      self:advance_coefficients(c, code)
      coefficients = l.current
    end

    local x = self:input(1, frame):cast_to(c.double)
    local a = coefficients

    -- Shared Transposed Direct Form II recurrence.
    code:assign(l.y, a.b0 * x + l.z1)
    code:assign(l.z1, a.b1 * x - a.a1 * l.y + l.z2)
    code:assign(l.z2, a.b2 * x - a.a2 * l.y)

    self:write(1, code, frame, l.y:cast_to(c.float))
  end,

  process_end = function(self, c, code)
    local l = self.locals

    code:assign(self:state "z1", l.z1)
    code:assign(self:state "z2", l.z2)

    if self.coefficients_audio_rate then return end

    code:assign(self:state "remaining", l.remaining)

    for _, name in ipairs(BIQUAD_COEFFICIENTS) do
      code:assign(self:state("current_" .. name), l.current[name])
      code:assign(self:state("target_" .. name), l.target[name])
      code:assign(self:state("delta_" .. name), l.delta[name])
    end
  end,
}

local function biquad_alias(name, filter_type)
  frontend[name] = function(inputs)
    check.require.table(inputs, name .. " inputs")
    assert(inputs.type == nil or inputs.type == filter_type,
      name .. " has a fixed filter type"
    )

    local spec = {}
    for key, value in pairs(inputs) do spec[key] = value end
    spec.type = filter_type

    return frontend.biquad(spec)
  end
end

biquad_alias("lpf",    "lowpass")
biquad_alias("hpf",    "highpass")
biquad_alias("bpf",    "bandpass")
biquad_alias("brf",    "notch")
biquad_alias("apf",    "allpass")
biquad_alias("rlpf",   "resonant_lowpass")
biquad_alias("rhpf",   "resonant_highpass")
biquad_alias("peq",    "peak")
biquad_alias("lshelf", "lowshelf")
biquad_alias("hshelf", "highshelf")

defprim { "svf",
  function(inputs)
    check.require.table(inputs, "svf inputs")

    local signal = inputs.signal
    if signal == nil then signal = inputs[1] end
    assert(signal ~= nil, "svf requires an input signal")

    local cutoff = inputs.cutoff
    if cutoff == nil then cutoff = inputs.frequency end
    assert(cutoff ~= nil, "svf requires cutoff/frequency")

    local q = inputs.q
    if q == nil then q = 1 / math.sqrt(2) end

    return expand_outputs(5, function(value, frequency, resonance)
      return emit { "svf", rate = "audio", outputs = 5,
        inputs = { value, frequency, resonance }
      }
    end, signal, cutoff, q)
  end,

  prepare = function(self)
    self:check_shape(3, 5)
    assert(self.node.rate == "audio", "svf must be audio-rate")

    self.coefficients_audio_rate =
      self.node.inputs[2].node.rate == "audio"
      or self.node.inputs[3].node.rate == "audio"
  end,

  declare_state = function(self, c)
    -- Equivalent integrator states; initially zero.
    self:declare_field(c.float, "ic1")
    self:declare_field(c.float, "ic2")
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_svf_"):format(self.id)

    return {
      ic1 = fn:new_local(c.float, prefix .. "ic1"),
      ic2 = fn:new_local(c.float, prefix .. "ic2"),

      cutoff = fn:new_local(c.float, prefix .. "cutoff"),
      q = fn:new_local(c.float, prefix .. "q"),

      g = fn:new_local(c.float, prefix .. "g"),
      k = fn:new_local(c.float, prefix .. "k"),
      a1 = fn:new_local(c.float, prefix .. "a1"),
      a2 = fn:new_local(c.float, prefix .. "a2"),
      a3 = fn:new_local(c.float, prefix .. "a3"),

      v3 = fn:new_local(c.float, prefix .. "v3"),
      band = fn:new_local(c.float, prefix .. "band"),
      low = fn:new_local(c.float, prefix .. "low"),
      damped_band = fn:new_local(c.float, prefix .. "damped_band"),
    }
  end,

  -- TPT state-variable filter coefficients.
  --
  -- frame is nil for block/constant-rate parameters, or the current
  -- sample index when either parameter is audio-rate.
  calculate_coefficients = function(self, c, code, frame)
    local cutoff, q = self:input(2, frame), self:input(3, frame)
    local locals = self.locals

    local max_cutoff = c:float_constant(c.sample_rate * 0.499)
    local min_q = c:float_constant(0.0001)

    local fmax = c:builtin "fmaxf"

    -- Avoid the Nyquist singularity and division by zero.
    -- fmax also maps NaN parameters to the respective lower bounds.
    code:assign(locals.cutoff, c:clamp(cutoff, c.zero, max_cutoff))
    code:assign(locals.q, fmax(q, min_q))

    -- g  = tan(pi * cutoff / sample_rate)
    -- k  = 1 / Q
    -- a1 = 1 / (1 + g * (g + k))
    -- a2 = g * a1
    -- a3 = g * a2
    code:assign(locals.g, c:builtin "tanf"(c.pi_over_sr * locals.cutoff))

    code:assign(locals.k, c.one / locals.q)

    code:assign(locals.a1, c.one / (c.one + locals.g * (locals.g + locals.k)))
    code:assign(locals.a2, locals.g * locals.a1)
    code:assign(locals.a3, locals.g * locals.a2)
  end,

  process_begin = function(self, c, code)
    code:assign(self.locals.ic1, self:state "ic1")
    code:assign(self.locals.ic2, self:state "ic2")

    if not self.coefficients_audio_rate then
      self:calculate_coefficients(c, code, nil)
    end
  end,

  step = function(self, c, code, frame)
    local input = self:input(1, frame)
    local locals = self.locals

    if self.coefficients_audio_rate then
      self:calculate_coefficients(c, code, frame)
    end

    -- Calculate both integrator outputs before updating either state.
    code:assign(locals.v3, input - locals.ic2)

    code:assign(locals.band, locals.a1 * locals.ic1 + locals.a2 * locals.v3)
    code:assign(locals.low, locals.ic2 + locals.a2 * locals.ic1 + locals.a3 * locals.v3)
    code:assign(locals.damped_band, locals.k * locals.band)

    -- Output ports:
    --   1: lowpass
    --   2: bandpass (raw SVF response; peak gain is Q)
    --   3: highpass
    --   4: notch
    --   5: allpass
    self:write(1, code, frame, locals.low)
    self:write(2, code, frame, locals.band)
    self:write(3, code, frame, input - locals.damped_band - locals.low)
    self:write(4, code, frame, input - locals.damped_band)
    self:write(5, code, frame, input - c.two * locals.damped_band)

    -- Update the equivalent integrator states.
    code:assign(locals.ic1, c.two * locals.band - locals.ic1)
    code:assign(locals.ic2, c.two * locals.low - locals.ic2)
  end,

  process_end = function(self, c, code)
    code:assign(self:state "ic1", self.locals.ic1)
    code:assign(self:state "ic2", self.locals.ic2)
  end
}

defprim { "ladder",
  function(args)
    check.require.table(args, "ladder inputs")

    local signal = args.signal
    if signal == nil then signal = args[1] end
    assert(signal ~= nil, "ladder requires a signal")
    assert(args.cutoff ~= nil, "ladder requires cutoff in Hz")

    return expand(function(x, hz, res)
      return emit { "ladder", rate = "audio", outputs = 1,
        inputs = { x, hz, res },
      }
    end, signal, args.cutoff, args.resonance or 0)
  end,

  prepare = function(self)
    self:check_shape(3, 1)
    assert(self.node.rate == "audio", "ladder must be audio-rate")
    self.modulated = self:producer(2).node.rate == "audio"
                  or self:producer(3).node.rate == "audio"
  end,

  declare_state = function(self, c)
    for i = 1, 4 do self:declare_field(c.double, "s" .. i) end
  end,

  declare_locals = function(self, c, fn)
    local function scalar(name)
      return fn:new_local(c.double, ("n%d_ladder_%s"):format(self.id, name))
    end

    local l = { s = {} }
    for i = 1, 4 do l.s[i] = scalar("s" .. i) end
    for _, name in ipairs { "g", "G", "k", "inv_den", "u", "v", "y" } do
      l[name] = scalar(name)
    end
    return l
  end,

  coefficients = function(self, c, code, frame)
    local l = self.locals
    local one = c:double_constant(1)
    local hz = c:clamp(self:input(2, frame), c.zero,
                       c:float_constant(0.499 * c.sample_rate))
    local res = c:clamp(self:input(3, frame), c.zero, c.one)

    code:assign(l.g, c:builtin "tan"(
      hz:cast_to(c.double) * c:double_constant(math.pi / c.sample_rate)
    ))
    code:assign(l.G, l.g / (one + l.g))
    code:assign(l.k, res:cast_to(c.double) * c:double_constant(3.95))

    local G2 = l.G * l.G
    code:assign(l.inv_den, one / (one + l.k * G2 * G2))
  end,

  process_begin = function(self, c, code)
    for i = 1, 4 do
      code:assign(self.locals.s[i], self:state("s" .. i))
    end
    if not self.modulated then self:coefficients(c, code, nil) end
  end,

  step = function(self, c, code, frame)
    if self.modulated then self:coefficients(c, code, frame) end

    local l = self.locals
    local G, s = l.G, l.s
    local x = self:input(1, frame):cast_to(c.double)

    -- Solve the feedback loop BEFORE modifying any stage state.
    local S = (c:double_constant(1) - G)
            * (((s[1] * G + s[2]) * G + s[3]) * G + s[4])
    code:assign(l.u, (x - l.k * S) * l.inv_den)

    for i = 1, 4 do
      code:assign(l.v, G * (l.u - s[i]))
      code:assign(l.y, s[i] + l.v)
      code:assign(s[i], l.y + l.v)
      code:assign(l.u, l.y)
    end

    self:write(1, code, frame, l.y:cast_to(c.float))
  end,

  process_end = function(self, c, code)
    for i = 1, 4 do
      code:assign(self:state("s" .. i), self.locals.s[i])
    end
  end
}

defprim { "delay",
  function(inputs)
    check.require.table(inputs, "delay inputs")

    local signal = inputs.signal
    if signal == nil then signal = inputs[1] end
    assert(signal ~= nil, "delay requires an input signal")

    local time = inputs.time
    assert(time ~= nil, "delay requires a time")

    local max_time = inputs.max_time
    assert(max_time ~= nil, "delay requires max_time")
    check.require.float(max_time, "delay max_time")
    assert(max_time >= 0, "delay max_time must be non-negative")

    return expand(function(value, delay_time)
      return emit { "delay", rate = "audio", outputs = 1,
        inputs = { value, delay_time },
        attrs = { max_time = max_time },
      }
    end, signal, time)
  end,

  prepare = function(self)
    self:check_shape(2, 1)
    assert(self.node.rate == "audio", "delay must be audio-rate")

    self.max_time = check.require.float(self.node.max_time, "delay max_time")

    assert(self.max_time >= 0,
      "delay max_time must be non-negative"
    )
  end,

  declare_state = function(self, c)
    local max_samples = self.max_time * c.sample_rate

    -- Leave room for the extra interpolation sample while keeping the
    -- array length within a positive C int.
    assert(max_samples <= 0x7ffffffe,
      "delay max_time is too large"
    )

    self.buffer_size = math.ceil(max_samples) + 1
    self:declare_field(c.gcc:new_array_type(c.float, self.buffer_size), "buffer")
    self:declare_field(c.size_t, "write_index")
  end,

  declare_locals = function(self, c, fn)
    local prefix = ("n%d_delay_"):format(self.id)
    local double = c.gcc:get_type("double")

    -- Use double precision for delay-position arithmetic so rounding of
    -- float constants cannot push the read offset beyond the allocated
    -- maximum. Audio storage and interpolation remain float.
    return {
      write_index = fn:new_local(c.size_t, prefix .. "write_index"),
      delay_samples = fn:new_local(double, prefix .. "samples"),
      whole_samples = fn:new_local(c.size_t, prefix .. "whole_samples"),
      fraction = fn:new_local(c.float, prefix .. "fraction"),
      recent_index = fn:new_local(c.size_t, prefix .. "recent_index"),
      older_index = fn:new_local(c.size_t, prefix .. "older_index"),
    }
  end,

  process_begin = function(self, c, code)
    code:assign(self.locals.write_index, self:state "write_index")
  end,

  step = function(self, c, code, frame)
    local input, time = self:input(1, frame), self:input(2, frame)
    local locals = self.locals
    local buffer = self:state "buffer"
    local buffer_size = c.size_t(self.buffer_size)
    local double = c.gcc:get_type("double")
    local zero = c.gcc:new_double(double, 0)
    local maximum_time = c.gcc:new_double(double, self.max_time)
    local sample_rate = c.gcc:new_double(double, c.sample_rate)

    local fmin, fmax = c:builtin "fmin", c:builtin "fmax"
    local floor = c:builtin "floor"

    --------------------------------------------------------------------
    -- Store first so zero delay reads the current input.
    --------------------------------------------------------------------

    code:assign(buffer:at(locals.write_index), input)

    --------------------------------------------------------------------
    -- Clamp time, then split the delay into whole and fractional samples.
    -- fmax(time, 0) also maps a NaN time to zero.
    --------------------------------------------------------------------

    code:assign(locals.delay_samples, fmin(fmax(time:cast_to(double), zero), maximum_time) * sample_rate)

    code:assign(locals.whole_samples, floor(locals.delay_samples):cast_to(c.size_t))
    code:assign(locals.fraction,
      (locals.delay_samples - locals.whole_samples:cast_to(double)):cast_to(c.float)
    )

    --------------------------------------------------------------------
    -- recent_index = write_index - whole_samples, modulo buffer_size.
    --
    -- Adding buffer_size first avoids unsigned subtraction underflow.
    --------------------------------------------------------------------

    code:assign(locals.recent_index,
      locals.write_index + buffer_size - locals.whole_samples
    )

    code:if_(locals.recent_index:ge(buffer_size),
      function(wrapped)
        wrapped:assign_op(locals.recent_index, "-=", buffer_size)
      end
    )

    -- older_index = recent_index - 1, modulo buffer_size.
    code:if_(locals.recent_index:eq(c.size_t.zero),

      function(at_start)
        at_start:assign(locals.older_index, buffer_size - c.size_t.one)
      end,

      function(after_start)
        after_start:assign(locals.older_index, locals.recent_index - c.size_t.one)
      end
    )

    --------------------------------------------------------------------
    -- Interpolate between the two surrounding samples.
    --
    -- At an exact integer delay, read only the selected sample. Besides
    -- avoiding unnecessary interpolation, this preserves exact bypass
    -- behavior at zero delay even if neighboring history is non-finite.
    --------------------------------------------------------------------

    local recent = buffer:at(locals.recent_index)
    local older = buffer:at(locals.older_index)

    code:if_(locals.fraction:eq(c.zero),

      function(integer_delay)
        self:write(1, integer_delay, frame, recent)
      end,

      function(fractional_delay)
        self:write(1, fractional_delay, frame, recent + (older - recent) * locals.fraction)
      end
    )

    --------------------------------------------------------------------
    -- Advance the circular-buffer write position.
    --------------------------------------------------------------------

    code:assign_op(locals.write_index, "+=", c.size_t.one)

    code:if_(locals.write_index:ge(buffer_size),
      function(wrapped)
        wrapped:assign(locals.write_index, c.size_t.zero)
      end
    )
  end,

  process_end = function(self, c, code)
    code:assign(self:state "write_index", self.locals.write_index)
  end
}

function Graph:control_metadata()
  local controls = {}
  local offset = 0

  for node_index, node in ipairs(self.nodes) do
    if node.op == "param" then
      assert(not controls[node.name], "duplicate parameter: " .. node.name)

      local control = {
        offset = offset,
        node_index = node_index,
        creation_only = node.creation_only == true
      }

      if type(node.default) == "table" then
        for i = 1, #node.default do
          control[i] = node.default[i]
        end
      else
        control[1] = node.default
      end

      controls[node.name] = control
      offset = offset + rawlen(control)
    end
  end

  return controls
end

------------------------------------------------------------------------
-- Compilation
------------------------------------------------------------------------

function Graph:compile(engine)
  assert(type(self.name) == "string" and self.name:match "^[A-Za-z_][A-Za-z0-9_]*$",
    "synth name must be a C identifier"
  )

  local frames_per_block = engine.frames_per_block

  assert(
    math.type(frames_per_block) == "integer"
      and frames_per_block > 0
      and frames_per_block <= 0x7fffffff,
    "frames_per_block must fit in a positive C int"
  )

  local gcc <close> = gccjit {
    optimization_level = 2, dump_generated_code = true,
  --print_errors_to_stderr = false,
  }

--gcc:add_driver_option("-lm")
--gcc:add_command_line_option("-mcpu=cortex-a76")

  -- Suppress access-related warning analyses.
  for _, option in ipairs {
    "-Wno-complain-wrong-lang",
    "-Wno-stringop-overflow",
    "-Wno-stringop-overread",
    "-Wno-array-bounds",
    "-Wno-restrict",
    "-Wno-free-nonheap-object",
    "-Wno-mismatched-dealloc",
    "-Wno-mismatched-new-delete",
  } do gcc:add_command_line_option(option) end

--gcc:add_command_line_option("-fopt-info-vec-optimized")
--gcc:add_command_line_option("-fopt-info-vec-missed")

  local c = setmetatable({
    gcc = gcc,
    graph = self,

    frames_per_block = frames_per_block,
    sample_rate = engine.sample_rate,
    audio_bus_channels = engine.audio_bus_channels,
    buffer_capacity = engine.buffer_capacity,

    void = gcc:get_type "void",
    void_ptr = gcc:get_type "void *",
    float = gcc:get_type "float",
    double = gcc:get_type "double",
    size_t = gcc:get_type "size_t",
    result_t = gcc:get_int_type(4, 'unsigned'),
    generation_t = gcc:get_int_type(8, "unsigned"),

    records = {},
    fields = {},
    builtins = {},
    oscillator_tables = {},
    oscillator_table_count = 0,
  }, Compilation)

  c:initialize_constants()

  ----------------------------------------------------------------------
  -- Validate the graph and create compilation records.
  --
  -- The frontend appends nodes in topological order. Verify that here
  -- rather than silently accepting a malformed graph.
  ----------------------------------------------------------------------

  for id, node in ipairs(self.nodes) do
    local proto = assert(prim[node.op],
      "no compiler implementation for primitive: " .. tostring(node.op)
    )

    assert(RATE[node.rate], "invalid node rate")

    for _, input in ipairs(node.inputs) do
      assert(input.graph == self, "input belongs to another graph")
      assert(math.type(input.id) == "integer" and input.id >= 1 and input.id < id,
        "graph must be in topological order"
      )

      local producer = self.nodes[input.id]

      assert(math.type(input.port) == "integer" and input.port >= 1 and input.port <= producer.output_count,
        "invalid input port"
      )

      assert(RATE[producer.rate] <= RATE[node.rate],
        "rate reduction requires an explicit primitive"
      )
    end

    local record = setmetatable({
      c = c, id = id, node = node, fields = {}
    }, proto)

    c.records[id] = record

    if record.prepare then record:prepare() end

    if record.instance_constant == nil then
      local instance_constant = type(record.initial_rvalue) == "function"

      if instance_constant then
        for _, input in ipairs(node.inputs) do
          if not c.records[input.id].instance_constant then
            instance_constant = false
            break
          end
        end
      end

      record.instance_constant = instance_constant
    end

    assert(type(record.instance_constant) == "boolean",
      node.op .. ": instance_constant must be boolean"
    )

    if record.instance_constant then
      assert(type(record.initial_rvalue) == "function",
        node.op .. ": instance_constant requires initial_rvalue"
      )
    end
  end

  c:plan_audio_buffers()
--local original_count = 0
--
--for _, record in ipairs(c.records) do
--  if record.node.rate == "audio" then
--    original_count = original_count + record.node.output_count
--  end
--end
--
--io.stderr:write((
--  "audio buffers: %d outputs -> %d reusable slots; %.1f KiB\n"
--):format(
--  original_count,
--  c.audio_buffer_count,
--  c.audio_buffer_count * frames_per_block * 4 / 1024
--))

  ----------------------------------------------------------------------
  -- Assign control offsets.
  ----------------------------------------------------------------------

  local controls = self:control_metadata()

  for _, control in pairs(controls) do
    c.records[control.node_index].control_offset = control.offset
  end

  ----------------------------------------------------------------------
  -- Pass 1: declare primitive-specific state.
  ----------------------------------------------------------------------

  for _, record in ipairs(c.records) do
    if record.declare_state then record:declare_state(c) end
  end

  -- Avoid relying on empty-struct support.
  if #c.fields == 0 then
    c:state_field(c.float, "_unused")
  end

  local prefix = self.name
  c.state_type = gcc:new_struct_type(prefix .. "_state", c.fields)

  gcc:new_global {
    linkage = "exported", type = c.size_t, name = prefix .. "_state_size"
  }:set_initializer_rvalue(c.state_type.sizeof)

  ----------------------------------------------------------------------
  -- Pass 2: initialize state.
  ----------------------------------------------------------------------

  do
    local opaque = gcc:new_param(c.void_ptr.restrict, "opaque_state")
    local controls_arg = gcc:new_param(c.float.const.pointer.restrict, "controls")

    local fn = gcc:new_function {
      kind = "exported",
      returns = c.void,
      name = prefix .. "_state_init",
      params = { opaque, controls_arg },
    }

    -- Bind expressions belonging to this generated function.
    c.fn = fn
    c.state = opaque:cast_to(c.state_type.pointer)
    c.controls = controls_arg

    fn:body(function(code)
      -- Give state_init a complete standalone initialization contract,
      -- even though the current C host also clears the allocation.
      code:assign(c.state:dereference(),
        gcc:new_struct_constructor(c.state_type, {}, {})
      )

      for _, record in ipairs(c.records) do
        if record.initialize_state then record:initialize_state(c, code) end
      end
    end)
  end

  ----------------------------------------------------------------------
  -- Generate both process entry points from the same implementation.
  ----------------------------------------------------------------------

  local bf = {
    samples     = gcc:new_field(c.float.pointer, "samples"),
    frames      = gcc:new_field(c.size_t, "frames"),
    channels    = gcc:new_field(c.size_t, "channels"),
    sample_rate = gcc:new_field(c.size_t, "sample_rate"),
  }

  c.buffer_fields = bf
  c.buffer_type = gcc:new_struct_type("dsp_audio_buffer", {
    bf.samples, bf.frames, bf.channels, bf.sample_rate,
  })

  local function define_process(name, ranged)
    local opaque = gcc:new_param(c.void_ptr.restrict, "opaque_state")
    local controls_arg = gcc:new_param(c.float.const.pointer.restrict, "controls")
    local audio_bus = gcc:new_param(c.float.pointer.restrict, "audio_bus")
    local bus_generation = gcc:new_param(c.generation_t.pointer.restrict, "bus_generation")
    local block_generation = gcc:new_param(c.generation_t, "block_generation")
    local zero_bus = gcc:new_param(c.float.const.pointer.restrict, "zero_bus")
    local buffers = gcc:new_param(c.buffer_type.const.pointer, "buffers")

    local params = {
      opaque, controls_arg,
      audio_bus, bus_generation, block_generation, zero_bus,
      buffers
    }
    local offset, count

    if ranged then
      offset = gcc:new_param(c.size_t, "offset")
      count = gcc:new_param(c.size_t, "count")

      params[#params + 1] = offset
      params[#params + 1] = count
    else
      offset = c.size_t.zero
      count = c.size_t(frames_per_block)
    end

    local fn = gcc:new_function {
      kind = "exported", returns = c.result_t, name = name, params = params
    }

    c.fn = fn
    c.state = opaque:cast_to(c.state_type.pointer)
    c.controls = controls_arg
    c.audio_bus = audio_bus
    c.bus_generation = bus_generation
    c.block_generation = block_generation
    c.zero_bus = zero_bus
    c.buffers = buffers
    c.process_result = fn:new_local(c.result_t, "process_result")

    local frame = fn:new_local(c.size_t, "frame")
    local limit = fn:new_local(c.size_t, "limit")

    local audio_array = gcc:new_array_type(c.float, frames_per_block)

    -- Each generated process entry point gets its own scratch locals.
    -- The slot numbering is shared, but the GCC lvalues are not.
    c.audio_buffers = {}

    for slot = 1, c.audio_buffer_count do
      c.audio_buffers[slot] = fn:new_local(audio_array, ("audio_buffer_%d"):format(slot))
    end

    --------------------------------------------------------------------
    -- Pass 3: declare output locals and primitive-specific locals.
    --
    -- Rebuilt independently for each process function.
    --------------------------------------------------------------------

    for _, record in ipairs(c.records) do
      record.output_locals = {}

      if record.node.rate ~= "audio" then
        for port = 1, record.node.output_count do
          record.output_locals[port] = fn:new_local(
            c.float, ("n%d_out%d"):format(record.id, port)
          )
        end
      end

      if record.declare_locals then
        record.locals = record:declare_locals(c, fn)
        assert(type(record.locals) == "table",
          record.node.op .. ": declare_locals must return a table"
        )
      else
        record.locals = {}
      end
    end

    --------------------------------------------------------------------
    -- Pass 4: emit node processing.
    --------------------------------------------------------------------

    fn:body(function(code)
      code:assign(c.process_result, c.result_t(0))
      code:assign(limit, offset + count)

      for _, record in ipairs(c.records) do
        assert(record.step)

        if record.process_begin then record:process_begin(c, code) end

        if record.node.rate == "audio" then
          code:for_(
            function(init) init:assign(frame, offset) end,
            frame:lt(limit),
            function(next_frame)
              next_frame:assign_op(frame, "+=", c.size_t.one)
            end,

            function(body)
              record:step(c, body, frame)
            end
          )
        else
          record:step(c, code, nil)
        end

        if record.process_end then record:process_end(c, code) end
      end

      return c.process_result
    end)
  end

  define_process(prefix .. "_process_" .. tostring(frames_per_block), false)
  define_process(prefix .. "_process_range", true)

  return {
    name = prefix,
    controls = controls,
    result = gcc:compile(),

    get_code = function(self, name) return self.result:get_code(name) end,
    get_global = function(self, name) return self.result:get_global(name) end,
  }
end

function Graph:__call(engine)
  return self:compile(engine)
end

return { def = def, defprim = defprim, creation_only = creation_only }

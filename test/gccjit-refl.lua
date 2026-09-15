local gccjit = require 'luason.jit.gccjit'
local gcc <close> = gccjit.new{}

local int = gcc:get_type "int"
local float = gcc:get_type "float"
local bool = gcc:get_type "bool"

assert(int.is_integral)
assert(bool.is_bool)

assert(int.pointee == nil)
assert(int.pointer.pointee.is_integral)

assert(int.array_element_type == nil)
local array = gcc:new_array_type(int, 3)
assert(array.array_element_type.is_integral)

assert(int.struct_type == nil)
assert(int.function_type == nil)
assert(int.vector_type == nil)

-- Struct fields.
local field = gcc:new_field(int, "value")
local struct = gcc:new_struct_type("example", { field })

assert(#struct.fields == 1)
assert(struct.fields[1] ~= nil)
assert(struct.fields[0] == nil)
assert(struct.fields[2] == nil)

local reflected = struct.pointer.pointee.struct_type
assert(reflected ~= nil)
assert(#reflected.fields == 1)

-- Function parameters.
local param = gcc:new_param(int, "x")
local fn = gcc:new_function {
  kind = "imported",
  name = "example_function",
  returns = int,
  params = { param },
}

assert(#fn.params == 1)
assert(fn.params[1].type.is_integral)

-- Function signature.
local pointer_type =
  gcc:new_function_ptr_type(int, { int, float }, false)

local signature = assert(pointer_type.function_type)
assert(signature.return_type.is_integral)
assert(#signature.param_types == 2)
assert(signature.param_types[1].is_integral)
assert(signature.param_types[3] == nil)

local seen = 0
for i, parameter_type in ipairs(signature.param_types) do
  seen = seen + 1
  assert(i == seen)
  assert(parameter_type ~= nil)
end
assert(seen == 2)

local empty_signature = gcc:new_function_ptr_type(int, {}, false).function_type
assert(#empty_signature.param_types == 0)
assert(empty_signature.param_types[1] == nil)

-- Sequence indexing and immutability.
local params = fn.params

assert(params[1.0] ~= nil)
assert(params[1.5] == nil)
assert(params["1"] == nil)
assert(params[-1] == nil)

assert(not pcall(function()
  params[1] = param
end))

-- Vector reflection.
local vector = assert(float:vector(4).vector_type)
assert(vector.num_units == 4)
assert(vector.element_type ~= nil)

local original = gcc:new_function_ptr_type(int, { int, float }, false)

local another =
  gcc:new_function_ptr_type(int, original.function_type.param_types, false)

local wrapper = gcc:new_function {
  kind = "exported",
  name = "wrapper",
  returns = int,
  params = {
    gcc:new_param(int, "x"),
    gcc:new_param(int, "y"),
  }
}

do
  local entry = wrapper:new_block "entry"
  entry:end_with_return(gcc:new_call(wrapper, wrapper.params))
end
gcc:compile()

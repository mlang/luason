local gccjit = require "luason.jit.gccjit"
local gcc <close> = gccjit.new()

local int = gcc:get_type "int"
local node = gcc:new_opaque_struct_type "node"

local fields = node.fields

node.fields = {
  gcc:new_field(int, "value"),
  gcc:new_field(node.pointer, "next"),
}

assert(#fields == 2)

for i, field in ipairs(fields) do
  print(i, field)
end

assert(not pcall(function()
  fields[1] = fields[2]
end))

local gccjit = require "luason.jit"
local gcc <close> = gccjit.new { optimization_level = 2 }
local lua = gcc:import_lua()
local fn, entry = lua:new_function("lua_add")
local lhs, rhs = lua:check_integer(entry, 1), lua:check_integer(entry, 2)
lua:push_integer(entry, lhs + rhs)
entry:end_with_return(lua:result_count(1))

local add = gcc:compile():get_lua_function "lua_add"
assert(add(2, 2) == 4, "JIT CFunction failed")
print "ok"

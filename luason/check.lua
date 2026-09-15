-- luason/check.lua
local check = {}
local types = {}

local validators = {}
local predicates = {}

setmetatable(validators, {
  __index = function(_, name)
    error("unknown check type: " .. tostring(name), 2)
  end,
})

setmetatable(predicates, {
  __index = function(_, name)
    error("unknown check type: " .. tostring(name), 2)
  end,
})

check.require = validators
check.is = predicates

function check.define(name, predicate, expected)
  assert(type(name) == "string", "check type name must be a string")
  assert(type(predicate) == "function", "check predicate must be a function")
  assert(types[name] == nil, "duplicate check type: " .. name)

  local spec = { predicate = predicate, expected = expected or name }

  types[name] = spec

  -- check.require.uint32(value, label, level)
  rawset(validators, name, function(value, label, level)
    if not spec.predicate(value) then
      error(("%s must be %s"):format(label or "value", spec.expected),
        (level or 1) + 1
      )
    end

    return value
  end)

  -- check.is.uint32(value)
  rawset(predicates, name, function(value)
    return not not spec.predicate(value)
  end)
end

for _, name in ipairs {
  "nil", "boolean", "number", "string",
  "table", "userdata", "thread",
} do
  local kind = name

  check.define(kind, function(value)
    return type(value) == kind
  end, kind == "nil" and "nil" or ("of type " .. kind))
end

check.define("fn", function(value)
  return type(value) == "function"
end, "of type function")

local function finite(value)
  return type(value) == "number"
     and value == value
     and value ~= math.huge
     and value ~= -math.huge
end

local function integer(value)
  return math.type(value) == "integer"
end

check.define("finite", finite, "finite")

check.define("not_nan_number", function(value)
  return type(value) == "number" and value == value
end, "a number other than NaN")

check.define("nonnegative", function(value)
  return finite(value) and value >= 0
end, "finite and nonnegative")

check.define("positive", function(value)
  return finite(value) and value > 0
end, "finite and positive")

check.define("integer", integer, "an integer")

check.define("positive_integer", function(value)
  return integer(value) and value > 0
end, "a positive integer")

check.define("nonnegative_integer", function(value)
  return integer(value) and value >= 0
end, "a nonnegative integer")

check.define("uint32", function(value)
  return integer(value) and value >= 0 and value <= 0xffffffff
end, "an integer in [0, 2^32 - 1]")

local FLOAT_MAX <const> = 3.4028234663852886e38

check.define("float", function(value)
  return type(value) == "number"
     and value >= -FLOAT_MAX
     and value <= FLOAT_MAX
end, "a finite float")

return check

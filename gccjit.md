# Lua GCC JIT bindings

The `luason.jit` module builds typed intermediate representations with libgccjit, compiles them to native code, and exposes the resulting symbols to Lua.

```lua
local gccjit = require "luason.jit"
```

`luason.jit` re-exports the native binding, which can also be loaded directly with `require "luason.jit.gccjit"`. The examples use `gccjit` as the local name for this module.

This reference describes the API exposed by the Lua binding, not every function available in libgccjit’s C API.

## Conventions

- `arg?` denotes an optional argument.
- `Type`, `Struct`, `RValue`, and similar names denote userdata types.
- A `Struct` can be used wherever a `Type` is accepted.
- An `LValue` can be used wherever an `RValue` is accepted.
- A `Param` can be used wherever an `LValue` or `RValue` is accepted.
- Lua numbers are **not** automatically converted to JIT expressions, except where explicitly documented.
- Reflection sequences use **1-based indexing**. Generated C array accesses use **0-based indexing**.
- Creating an expression does not execute it. Expressions become part of generated code when used in statements, calls, or returns.

Most objects expose:

```lua
object.context -> Context
tostring(object) -> string
```

`context` is a **borrowed view**, not an owning reference. `tostring` returns libgccjit’s human-readable description.

The separate `FunctionType` and `VectorType` reflection views do not expose these common object properties.

---

# 1. Contexts, ownership, and compilation

## Lifetime rules

Keep the owning context reachable until construction and compilation are complete.

Types, fields, functions, blocks, values, and reflection views do **not** retain their context. Using them after the owning context has been closed or collected is invalid.

A compiled `Result` has an independent lifetime:

- Closing the context does not invalidate an existing result.
- Code and global addresses remain valid only while their result is alive.
- A Lua function returned by `result:get_lua_function()` retains its result automatically.

A context can be used as a Lua 5.4 to-be-closed variable:

```lua
local context <close> = gccjit.new()
```

The binding exposes `__close` and `__gc`, but no ordinary `context:close()` method.

## `gccjit.new`

```lua
gccjit.new(opts?) -> Context
gccjit(opts?) -> Context
```

Creates an owning compilation context. Calling the module itself is equivalent to calling `gccjit.new`.

Options:

| Option | Type | Meaning |
|---|---|---|
| `progname` | string | Prefix used in libgccjit error messages |
| `optimization_level` | integer | Optimization level, from `0` through `3`; default `0` |
| `debuginfo` | boolean | Generate debugger information |
| `dump_everything` | boolean | Write extensive compiler diagnostics to temporary files |
| `dump_generated_code` | boolean | Print generated assembly |
| `dump_initial_gimple` | boolean | Print the initial GIMPLE representation |
| `dump_initial_tree` | boolean | Print the initial tree representation |
| `dump_summary` | boolean | Print compilation timing and memory information |
| `keep_intermediates` | boolean | Preserve intermediate files |
| `selfcheck_gc` | boolean | Aggressively exercise libgccjit’s garbage collector |
| `allow_unreachable_blocks` | boolean | Permit unreachable blocks |
| `use_external_driver` | boolean | Invoke an external compiler driver |

Boolean options default to `false`. Unknown options and incorrectly typed values raise Lua errors.

```lua
local context <close> = gccjit {
  optimization_level = 2,
  debuginfo = true,
}
```

## `context:new_child`

```lua
context:new_child() -> Context
```

Creates a child context with a copy of the parent’s options.

A child can reference objects from its parent; a parent cannot reference objects from its child.

**Ownership requirements:**

- Keep the parent alive for the child’s entire lifetime.
- Close the child before closing the parent.
- When the child uses a function from the parent, compile the parent first.
- Keep the parent’s result alive longer than the child’s result when such dependencies exist.

The binding does not automatically retain the parent or its result.

When using a parent’s function declaration in a child’s generated code, use `child:new_call(fn, arguments)` to construct the call in the child context. The shorthand `fn(...)` constructs the call in the function’s own context. Likewise, use the child’s explicit expression constructors when an expression combines parent objects with child objects.

## `context:compile`

```lua
context:compile() -> Result
```

Compiles the context to in-memory machine code.

Compilation failure raises a Lua error containing libgccjit’s first recorded error, when available.

A context can be compiled more than once, producing independent results. Recorded context errors prevent further successful compilation.

## Compiler options

```lua
context:add_command_line_option(option)
context:add_driver_option(option)
```

Adds an option to subsequent compilations.

- `add_command_line_option` — compiler options, typically affecting optimization or code generation.
- `add_driver_option` — driver options, typically affecting assembly or linking.

```lua
context:add_command_line_option("-fno-math-errno")
context:add_driver_option("-lm")
```

Only options meaningful to libgccjit’s compilation pipeline should be used.

## Error behavior

Binding argument errors and most unexpected `NULL` results become Lua errors.

Many libgccjit operations return `void`. Their binding methods generally do not check the context immediately afterward, so an error may only become visible when compiling. Setting `struct.fields` is an exception: it explicitly checks for context errors.

---

# 2. Types and reflection

## Built-in types

### `context:get_type`

```lua
context:get_type(name) -> Type
```

Looks up a built-in type by name.

Accepted names:

```text
void
void *
bool
char
signed char
unsigned char
short
unsigned short
int
unsigned int
long
unsigned long
long long
unsigned long long
float
double
long double
const char *
size_t
FILE *
complex float
complex double
complex long double
```

Fixed-width names such as `"int32_t"` are not included in this binding’s name table. Use `get_int_type` for size-based integer types.

### `context:get_int_type`

```lua
context:get_int_type(bytes, signedness) -> Type
```

Gets an integer type of the requested byte size and signedness.

- `bytes` — integer representable as a C `int`; the requested size must be supported by libgccjit.
- `signedness` — string, one of `"signed"` or `"unsigned"`.

```lua
local i32 = context:get_int_type(4, "signed")
local u64 = context:get_int_type(8, "unsigned")
```

## Derived types

### Type properties

```lua
type.pointer -> Type
type.const -> Type
type.volatile -> Type
type.restrict -> Type
type.unqualified -> Type
```

Constructs or retrieves a related type.

- `pointer` — pointer to this type.
- `const` — const-qualified type.
- `volatile` — volatile-qualified type.
- `restrict` — restrict-qualified type; use on an appropriate pointer type.
- `unqualified` — removes qualifiers documented by libgccjit, including const, volatile, and alignment qualifiers.

Properties can be chained:

```lua
local int_type = context:get_type "int"

local pointer_to_const_int = int_type.const.pointer
local const_pointer_to_int = int_type.pointer.const
```

### `type:aligned`

```lua
type:aligned(bytes) -> Type
```

Gets a type with the requested alignment in bytes.

`bytes` must be a power of two supported by the compiler.

### `type:vector`

```lua
type:vector(num_units) -> Type
```

Creates a vector type.

The element type must be integral or floating-point, and `num_units` must be a power of two.

### `context:new_array_type`

```lua
context:new_array_type(element_type, count) -> Type
```

Creates a fixed-size C array type.

`count` must fit in a C `int`.

### `context:new_function_ptr_type`

```lua
context:new_function_ptr_type(return_type, param_types, variadic?) -> Type
```

Creates a function-pointer type.

- `param_types` — table or compatible reflection sequence of types.
- `variadic` — boolean; defaults to `false`.

```lua
local int_type = context:get_type "int"

local callback_type = context:new_function_ptr_type(
  int_type,
  { int_type, int_type }
)
```

## Type inspection

### Compatibility

```lua
type:is_compatible_with(other_type) -> boolean
```

Tests libgccjit type compatibility.

Use this rather than Lua userdata equality when checking whether separately obtained type handles are compatible.

### Classification and reflection properties

```lua
type.is_bool -> boolean
type.is_integral -> boolean

type.pointee -> Type | nil
type.array_element_type -> Type | nil
type.struct_type -> Struct | nil
type.function_type -> FunctionType | nil
type.vector_type -> VectorType | nil
```

The optional properties return `nil` when the type is not of the requested kind.

`function_type` reflects a **function-pointer type**.

### Size properties

```lua
type.size -> integer | nil
type.sizeof -> RValue

context:new_sizeof(type) -> RValue
```

- `size` — queries libgccjit for a host-side byte count. Returns `nil` if libgccjit reports failure or an unavailable size.
- `sizeof` — constructs a generated size expression.
- `new_sizeof` — explicit-context form of `type.sizeof`.

The binding casts generated size expressions to `size_t`.

Size-query support depends on the linked libgccjit version and type. A failed query may also record a context error.

## Function-pointer reflection

```lua
function_type.return_type -> Type
function_type.param_types -> Sequence<Type>
```

Inspects the signature of a function-pointer type.

```lua
local signature = callback_type.function_type

print(#signature.param_types)
print(tostring(signature.return_type))
```

The reflection view does not expose a variadic flag.

## Vector reflection

```lua
vector_type.element_type -> Type
vector_type.num_units -> integer
```

Inspects a vector type.

```lua
local float_type = context:get_type "float"
local vector = float_type:vector(4)
local info = vector.vector_type

assert(info.num_units == 4)
```

## Reflection sequences

```lua
#sequence -> integer
sequence[index] -> element | nil
```

Reflection sequences are read-only, 1-based userdata views.

They are returned by:

- `function.params`
- `struct.fields`
- `function_type.param_types`

```lua
for i, param in ipairs(fn.params) do
  print(i, tostring(param.type))
end
```

Invalid or out-of-range indices return `nil`. Assignment raises an error.

Methods accepting an array generally accept either a Lua table or a reflection sequence whose elements have the required type. Use dense, 1-based tables without holes.

A sequence retains its immediate owner handle, but does **not** retain the underlying compilation context.

---

# 3. Structs and aggregate values

## Fields

### `context:new_field`

```lua
context:new_field(type, name) -> Field
```

Creates a field for a struct or union.

Field objects cannot be shared between different aggregate definitions.

### `context:new_bitfield`

```lua
context:new_bitfield(type, width, name) -> Field
```

Creates a bit-field.

`width` is an integer number of bits. Type and width restrictions are enforced by libgccjit.

## Struct definitions

### `context:new_struct_type`

```lua
context:new_struct_type(name, fields) -> Struct
```

Creates a struct from an ordered table or sequence of fields.

```lua
local double_type = context:get_type "double"

local x_field = context:new_field(double_type, "x")
local y_field = context:new_field(double_type, "y")

local point_type = context:new_struct_type("Point", {
  x_field,
  y_field,
})
```

A `Struct` supports the same type operations and properties as a `Type`.

### `context:new_opaque_struct_type`

```lua
context:new_opaque_struct_type(name) -> Struct
```

Creates a struct whose layout has not yet been defined.

Useful for forward declarations and recursive types.

### `struct.fields`

```lua
struct.fields -> Sequence<Field>
struct.fields = fields
```

Reads the struct’s fields, or completes an opaque struct by assigning its field list.

Fields can be defined only once.

```lua
local node_type = context:new_opaque_struct_type "Node"

local value_field = context:new_field(
  context:get_type "int",
  "value"
)

local next_field = context:new_field(node_type.pointer, "next")

node_type.fields = { value_field, next_field }
```

## Aggregate constructors

Constructors create aggregate-valued expressions. They do not allocate a Lua object containing the generated values.

### `context:new_struct_constructor`

```lua
context:new_struct_constructor(type, fields, values) -> RValue
```

Constructs a struct value.

- `type` — the struct type.
- `fields` — fields to initialize, in definition order.
- `values` — corresponding expressions.
- Field and value counts must match.
- Unspecified fields are zero-initialized.
- Each field must be the same field object used in the struct definition.

```lua
local point = context:new_struct_constructor(
  point_type,
  { x_field, y_field },
  { double_type(1.0), double_type(2.0) }
)
```

Use two empty tables for zero initialization.

Unlike the underlying C API, this wrapper requires an explicit field collection and does not accept `nil` value elements as zero-initialization shorthand.

### `context:new_array_constructor`

```lua
context:new_array_constructor(array_type, values) -> RValue
```

Constructs an array value.

There must be no more values than elements in the array type. Remaining elements are zero-initialized.

```lua
local int_type = context:get_type "int"
local array_type = context:new_array_type(int_type, 4)

local initial = context:new_array_constructor(array_type, {
  int_type(10),
  int_type(20),
})
```

This initializes the four elements to `10`, `20`, `0`, and `0`.

A string literal cannot directly initialize a character array through this constructor; provide individual character expressions or use a global’s byte initializer.

### `context:new_union_constructor`

```lua
context:new_union_constructor(union_type, field, value) -> RValue
```

Constructs a union value by initializing one field.

This wrapper requires both `field` and `value`; it does not expose the C API’s `NULL` defaults.

**Availability note:** the binding exposes this constructor, but does not expose `context:new_union_type`. Creating union types would require an extension or another source of a compatible type handle.

---

# 4. Constants and expressions

## Numeric constants

### Calling a type

```lua
type(number) -> RValue
```

Creates a numeric constant with the given JIT type.

```lua
local int_type = context:get_type "int"
local double_type = context:get_type "double"

local count = int_type(12)
local scale = double_type(0.5)
```

Lua integers are passed through the C `long` constant API and must fit in a C `long`. Non-integer Lua numbers are passed through C `double`.

### Explicit numeric constructors

```lua
context:new_int(type, value) -> RValue
context:new_long(type, value) -> RValue
context:new_double(type, value) -> RValue
```

Creates a constant using the corresponding C input representation.

- `new_int` — value must fit in C `int`.
- `new_long` — value must fit in C `long`.
- `new_double` — value is converted to C `double`.

The supplied `type` determines the generated constant’s type, subject to libgccjit’s restrictions.

### Zero and one

```lua
type.zero -> RValue
type.one -> RValue

context:zero(type) -> RValue
context:one(type) -> RValue
```

Creates numeric zero or one.

For null pointers, use `new_null` instead.

## Pointer and string constants

```lua
context:new_null(pointer_type) -> RValue
context:new_pointer(pointer_type, address) -> RValue
context:new_string(value) -> RValue
```

- `new_null` — creates a null pointer.
- `new_pointer` — embeds an address supplied as Lua light userdata.
- `new_string` — creates a C string literal.

`new_string` uses a NUL-terminated C string API; embedded NUL bytes do not produce a length-preserving binary literal.

Embedding an address does not retain the object or allocation at that address.

## Vector values

```lua
context:new_vector(vector_type, elements) -> RValue
```

Constructs a vector expression from a table or sequence of element expressions.

```lua
local float_type = context:get_type "float"
local float4 = float_type:vector(4)

local vector = context:new_vector(float4, {
  float_type(1),
  float_type(2),
  float_type(3),
  float_type(4),
})
```

## Expression types and casts

```lua
value.type -> Type

value:cast_to(type) -> RValue
context:new_cast(value, type) -> RValue
```

Inspects an expression’s type or constructs a conversion.

Supported conversions are determined by libgccjit. This binding does not expose `new_bitcast`.

## Arithmetic and bitwise operators

```lua
a + b -> RValue
a - b -> RValue
a * b -> RValue
a / b -> RValue
a % b -> RValue
-a -> RValue

a & b -> RValue
a | b -> RValue
a ~ b -> RValue
a << b -> RValue
a >> b -> RValue
~a -> RValue
```

Builds an expression using Lua metamethods.

Both operands must already be JIT expressions:

```lua
local next_value = current + int_type(1)
```

This does not automatically convert a Lua literal:

```lua
-- Not supported:
-- local next_value = current + 1
```

The binding uses the left operand’s type as the binary result type.

Generated arithmetic follows the selected C operation and types, not necessarily Lua arithmetic semantics. In particular, integer division truncates toward zero, and integer remainder is C `%`, not Lua’s floor-based modulo.

Pointer addition should be expressed using array access followed by taking the element’s address.

### Explicit unary operations

```lua
value:negate() -> RValue
value:logical_negate() -> RValue

context:new_unary_op(operator, result_type, value) -> RValue
```

Accepted explicit operators:

| Operator | Meaning |
|---|---|
| `"-"` | Arithmetic negation |
| `"~"` | Bitwise complement |
| `"!"` | Logical negation |
| `"abs"` | Absolute value |

The convenience methods use the operand’s type as the result type. To explicitly request a boolean result for logical negation:

```lua
local condition = context:new_unary_op(
  "!",
  context:get_type "bool",
  value
)
```

### Explicit binary operations

```lua
context:new_binary_op(operator, result_type, left, right) -> RValue
```

Accepted operators:

```text
+  -  *  /  %
&  ^  |
&&  ||
<<  >>
```

In this string API, `"^"` means bitwise XOR. In Lua expression syntax, bitwise XOR is `~`.

Lua’s `and`, `or`, and `not` cannot be overloaded to construct JIT expressions. Use explicit operations or generated control flow.

## Comparisons

```lua
a:eq(b) -> RValue
a:ne(b) -> RValue
a:lt(b) -> RValue
a:le(b) -> RValue
a:gt(b) -> RValue
a:ge(b) -> RValue

context:new_comparison(operator, left, right) -> RValue
```

Constructs a boolean comparison expression.

Accepted explicit operators:

```text
==  !=  <  <=  >  >=
```

```lua
local condition = index:lt(limit)
```

Comparisons deliberately are **not** Lua comparison metamethods. Lua `a == b` does not construct generated equality, and Lua `<` or `<=` should not be used for JIT expressions.

---

# 5. Variables, pointers, and field access

## Globals

### `context:new_global`

```lua
context:new_global {
  linkage = linkage,
  type = type,
  name = name,
} -> LValue
```

Declares or defines a global variable.

`linkage` is required:

| Linkage | Meaning |
|---|---|
| `"exported"` | Defined here and accessible through `result:get_global` |
| `"internal"` | Defined here but not exported |
| `"imported"` | Declared here, defined externally |

```lua
local counter = context:new_global {
  linkage = "exported",
  type = context:get_type "int",
  name = "counter",
}
```

### Global initializers

```lua
global:set_initializer_rvalue(value) -> LValue
global:set_initializer(bytes) -> LValue
```

Sets a global’s initial contents and returns a handle to that global.

- `set_initializer_rvalue` — accepts a constant expression, including supported aggregate constructors. Imported globals cannot be initialized.
- `set_initializer` — accepts a Lua string as raw bytes. The global must be an array of integral type.

The byte initializer uses the Lua string’s full length, including embedded NUL bytes.

Although these methods are present on lvalue userdata generally, they are intended for globals, not locals or parameters.

## Locals

### `function:new_local`

```lua
fn:new_local(type, name) -> LValue
```

Creates a local variable in a function.

Assign it before reading it on any generated execution path.

```lua
local total = fn:new_local(int_type, "total")
entry:assign(total, int_type.zero)
```

## Addresses and dereferencing

```lua
lvalue.address -> RValue
pointer:dereference() -> LValue
```

Constructs an address-of or dereference expression.

```lua
local pointer = total.address
local same_storage = pointer:dereference()
```

These operations build code; they do not read or write memory during Lua-side construction.

## Array access

```lua
value:at(index) -> LValue
context:new_array_access(pointer, index) -> LValue
```

Constructs a C-style array or pointer subscript.

- `value:at(index)` accepts a JIT expression or a Lua integer that fits in C `int`.
- `context:new_array_access` requires a JIT expression as its index.
- Indices are **0-based**.

```lua
local first = array:at(0)
local next_pointer = pointer:at(1).address
```

There is no automatic bounds checking.

## Field access

```lua
rvalue:access_field(field) -> RValue
lvalue:access_field(field) -> LValue

pointer:dereference_field(field) -> LValue
```

Constructs aggregate field access.

- `access_field` corresponds to `value.field`.
- `dereference_field` corresponds to `pointer->field`.
- Access through an lvalue remains assignable.

```lua
local x = point_local:access_field(x_field)
entry:assign(x, double_type(3.0))
```

---

# 6. Functions and calls

## Parameters

### `context:new_param`

```lua
context:new_param(type, name) -> Param
```

Creates a function parameter.

A parameter can be used as a value or assignment destination within its function.

## Function declarations and definitions

### `context:new_function`

```lua
context:new_function {
  kind = kind,
  returns = return_type,
  name = name,
  params = params,
  variadic = variadic?,
} -> Function
```

Creates a function.

- `kind`, `returns`, `name`, and `params` are required.
- `params` is a table or sequence of parameter objects; use `{}` for no parameters.
- `variadic` defaults to `false`.

Function kinds:

| Kind | Meaning |
|---|---|
| `"exported"` | Defined here and available by name in the compiled result |
| `"internal"` | Defined here, without external visibility |
| `"imported"` | Declared here and resolved externally |
| `"always_inline"` | Internal function intended to be inlined |

`"always_inline"` requires optimization above level `0` for inlining; at level `0` it behaves essentially like an internal function.

```lua
local int_type = context:get_type "int"
local x = context:new_param(int_type, "x")

local square = context:new_function {
  kind = "exported",
  returns = int_type,
  name = "square",
  params = { x },
}
```

Imported functions have no generated body. Their symbols must be resolvable when the generated code is linked or loaded.

## Built-ins

### `context:get_builtin_function`

```lua
context:get_builtin_function(name) -> Function
```

Gets a compiler built-in function declaration.

```lua
local fma = context:get_builtin_function "__builtin_fma"
```

Availability and signatures depend on libgccjit and the target.

## Function properties

```lua
fn.params -> Sequence<Param>
fn.return_type -> Type
fn.address -> RValue
```

Inspects the function’s parameters and return type, or obtains its address as a function-pointer expression.

## Direct calls

```lua
fn(arg1, arg2, ...) -> RValue
context:new_call(fn, arguments?) -> RValue
```

Constructs a call expression.

`arguments` is an optional table or sequence of JIT expressions. Omitting it, or passing `nil`, means no arguments.

```lua
local expression = square(int_type(7))
```

**A call expression is not a computed temporary.** Reusing it in multiple emitted statements can execute the call multiple times. To execute once and reuse its result, assign it to a local variable.

## Indirect calls

```lua
function_pointer(arg1, arg2, ...) -> RValue
context:new_call_through_ptr(function_pointer, arguments?) -> RValue
```

Constructs a call through a function-pointer expression.

```lua
local pointer = square.address
local expression = pointer(int_type(7))
```

---

# 7. Basic blocks and statements

Basic blocks are the low-level control-flow interface.

Every block must end with exactly one terminator. By default, every block must also be reachable from the function’s entry block.

The **first block created in a function is its entry block**, regardless of its name.

## Creating and inspecting blocks

```lua
fn:new_block(name?) -> Block
block["function"] -> Function
```

Creates a block or retrieves its containing function.

`name` is optional and is useful for diagnostics.

Because `function` is a Lua keyword, use bracket notation:

```lua
local owner = block["function"]
```

## Evaluation and assignment

```lua
block:add_eval(value)
block:assign(destination, value)
block:assign_op(destination, operator, value)
block:add_comment(text)
```

Adds a statement to the block.

- `add_eval` — evaluates an expression and discards its result.
- `assign` — stores an expression into an lvalue.
- `assign_op` — performs a compound assignment.
- `add_comment` — adds a diagnostic comment with no runtime effect.

Accepted assignment operators:

```text
+=  -=  *=  /=  %=
&=  ^=  |=
<<=  >>=
```

```lua
entry:assign(total, int_type.zero)
entry:assign_op(total, "+=", int_type(5))
entry:add_comment("total is now five")
```

## `block:add_call`

```lua
block:add_call(fn, arguments?) -> RValue
```

Constructs a direct call, appends an evaluation statement for it, and returns the call expression.

The returned expression is **not** the captured result of that statement. Using it in another statement can execute the call again.

To capture a return value instead:

```lua
block:assign(destination, fn(arg))
```

## Branches and returns

```lua
block:end_with_conditional(condition, on_true, on_false)
block:end_with_jump(destination)
block:end_with_return(value?)
```

Terminates the block.

- `condition` must be a boolean JIT expression.
- `end_with_jump` emits an unconditional branch.
- `end_with_return(value)` returns a value.
- Omitting the value, or passing `nil`, emits a void return and requires a void-returning function.

Do not append statements after a block has been terminated.

## Switch statements

### `context:new_case`

```lua
context:new_case(minimum, maximum, destination) -> Case
```

Creates an inclusive integer case range.

For a single-value case, use the same constant for both bounds.

### `block:end_with_switch`

```lua
block:end_with_switch(expression, default_block, cases)
```

Terminates the block with a multiway branch.

- `expression` must have integer type.
- Case bounds must be integer constant expressions of the same type.
- Case ranges must not overlap.
- `cases` is a table or sequence of `Case` objects.

```lua
local zero = int_type.zero

entry:end_with_switch(value, default_block, {
  context:new_case(zero, zero, zero_block),
  context:new_case(int_type(1), int_type(3), small_block),
})
```

---

# 8. Structured function bodies

The Lua helper layer provides structured control flow on top of basic blocks.

## `function:body`

```lua
fn:body(callback) -> Function
```

Creates an entry block and invokes:

```lua
callback(code) -> RValue | nil
```

The callback receives a code builder.

If the callback leaves a live control-flow path:

- Returning an expression emits a generated return of that expression.
- Returning `nil` emits a void return.

If all paths have already terminated, the callback must not return a value.

```lua
square:body(function(code)
  return x * x
end)
```

Call `body` on a function with no existing blocks. It creates a block named `"entry"`, but libgccjit still treats the first block created as the actual entry.

## Basic builder statements

```lua
code:eval(value)
code:assign(destination, value)
code:assign_op(destination, operator, value)
code:comment(text)
code:call(fn, arguments?) -> RValue
code:return_(value?)
```

These correspond to the basic-block statement methods.

`code:call` has the same behavior as `block:add_call`: it emits an evaluation and returns the original call expression, not a captured temporary.

`return_` terminates the current path. Adding more statements to that terminated path raises a Lua error.

Builder callbacks run while constructing the function, not when the generated function executes.

## Conditionals

### `code:if_`

```lua
code:if_(condition, then_body, else_body?)
```

Builds a conditional.

- `condition` — boolean JIT expression, or a callback receiving a code builder and returning one.
- `then_body` — callback for the true branch.
- `else_body` — optional callback for the false branch.

```lua
fn:body(function(code)
  code:if_(
    x:lt(int_type.zero),
    function(branch)
      branch:return_(-x)
    end,
    function(branch)
      branch:return_(x)
    end
  )
end)
```

A condition callback may emit statements or nested structured control flow before returning its condition.

If both branches terminate, there is no continuing path after the conditional. Otherwise, construction continues from the surviving path or a merge block.

## While loops

### `code:while_`

```lua
code:while_(condition, body)
```

Builds a pre-test loop.

`condition` may be a boolean expression or a callback receiving a test-region builder and returning one.

```lua
code:while_(i:lt(limit), function(loop)
  loop:assign_op(total, "+=", i)
  loop:assign_op(i, "+=", int_type.one)
end)
```

Statements generated by a condition callback execute at each runtime test. The Lua callback itself runs only once during construction.

## For loops

### `code:for_`

```lua
code:for_(initializer, condition, step, body)
```

Builds a C-style loop.

- `initializer` — callback run during construction to emit initialization; may be `nil`.
- `condition` — expression or condition callback; required.
- `step` — callback emitting the step region; may be `nil`.
- `body` — callback emitting the loop body.

```lua
code:for_(
  function(init)
    init:assign(i, int_type.zero)
  end,
  i:lt(limit),
  function(step)
    step:assign_op(i, "+=", int_type.one)
  end,
  function(loop)
    loop:assign_op(total, "+=", i)
  end
)
```

The helper always creates a step block. If every body path returns or breaks and none continues, that block can be unreachable and trigger libgccjit’s default unreachable-block error. Restructure such a loop or enable `allow_unreachable_blocks` when appropriate.

## Loop control

```lua
code:break_()
code:continue_()
```

Terminates the current path by branching within the nearest enclosing loop.

- `break_` — exits the loop.
- `continue_` — goes to a while loop’s test, or a for loop’s step.

Using either outside a loop raises an error.

Code builders are scoped construction cursors. Do not retain and reuse a branch or loop builder after its callback has completed.

---

# 9. Compiled results and symbol access

## `result:get_code`

```lua
result:get_code(name) -> lightuserdata | nil
```

Looks up a compiled function address.

The returned address is not directly callable by ordinary Lua. Use a native bridge with the correct ABI, or `get_lua_function` for a function with the Lua C-function signature.

Keep the result alive while using the address.

## `result:get_global`

```lua
result:get_global(name) -> lightuserdata | nil
```

Looks up the address of an exported global.

For example, an exported C `int` global yields an address corresponding to `int *`, not its numeric value.

Keep the result alive while accessing that memory.

## `result:get_lua_function`

```lua
result:get_lua_function(name) -> function
```

Looks up a generated function and wraps it as a Lua C closure.

The generated function **must** have the ABI:

```c
int function_name(lua_State *L);
```

The wrapper does not verify its signature. Using an incompatible function can crash the process.

The closure retains the result as an upvalue, keeping its machine code loaded while the closure is reachable. The function must follow normal Lua C API conventions, including returning the number of Lua results.

A missing symbol raises a Lua error.

Results are released by garbage collection. The binding does not provide an ordinary `release()` method.

---

# 10. Generating Lua-callable functions

## `context:import_lua`

```lua
context:import_lua() -> LuaAPI
```

Creates JIT declarations for a subset of the Lua C API and returns a helper object.

The helpers:

- Use the Lua ABI information exported by this binding.
- Declare imported Lua symbols.
- Assume generated functions receive `lua_State *` as their first parameter.
- Convert Lua numeric constants to the declared parameter types.
- Emit calls immediately into the supplied basic block.
- Capture selected return values into fresh local variables.

The Lua C API symbols must be resolvable by the generated code.

## ABI types and constants

```lua
api.context -> Context

api.void_type -> Type
api.int_type -> Type
api.size_type -> Type
api.void_ptr_type -> Type
api.string_type -> Type
api.integer_type -> Type
api.number_type -> Type
api.state_type -> Struct
api.state_ptr_type -> Type
api.cfunction_return_type -> Type
```

`integer_type` matches the configured `lua_Integer` size and signedness. `number_type` matches the configured Lua floating-point kind.

Constant helpers:

```lua
api:int(value) -> RValue
api:integer(value) -> RValue
api:number(value) -> RValue
api:size(value) -> RValue
api:result_count(value) -> RValue
```

`result_count` uses C `int`, as required by `lua_CFunction`.

These helpers use the binding’s ordinary numeric constant construction, including its C `long` and C `double` input limitations.

## `api:new_function`

```lua
api:new_function(name) -> Function, Block
```

Creates an exported Lua C function and its entry block.

The generated signature is:

```c
int name(lua_State *L);
```

Because this already creates an entry block, do not subsequently call `fn:body()` on the same function.

## Stack inspection and conversion

```lua
api:gettop(block) -> LValue
api:type_of(block, index) -> LValue
api:to_boolean(block, index) -> LValue
api:to_userdata(block, index) -> LValue

api:check_integer(block, index) -> LValue
api:check_number(block, index) -> LValue
api:check_lstring(block, index, length_pointer) -> LValue
api:check_string(block, index) -> LValue
```

Emits the corresponding Lua C API call and captures its result in a fresh local variable.

| Helper | Imported function |
|---|---|
| `gettop` | `lua_gettop` |
| `type_of` | `lua_type` |
| `to_boolean` | `lua_toboolean` |
| `to_userdata` | `lua_touserdata` |
| `check_integer` | `luaL_checkinteger` |
| `check_number` | `luaL_checknumber` |
| `check_lstring` | `luaL_checklstring` |

`check_string` calls `luaL_checklstring` with a null length pointer.

`to_boolean` produces a C `int` expression, not a Lua boolean or JIT boolean. Compare it with zero when constructing a branch condition.

## Stack modification

```lua
api:set_top(block, index)
api:pop(block, count)

api:push_nil(block)
api:push_boolean(block, value)
api:push_integer(block, value)
api:push_number(block, value)
api:push_string(block, pointer)
api:push_lstring(block, pointer, length)
api:push_lightuserdata(block, pointer)
api:push_value(block, index)
```

Emits the corresponding Lua stack operation.

These helpers do not return captured expressions, including `push_string` and `push_lstring`, whose C return values are discarded.

Lua numeric arguments are converted using each imported parameter’s type. Other arguments must already be JIT expressions.

```lua
api:push_integer(entry, 42)
api:push_string(entry, context:new_string("hello"))
```

Use `0` or `1`, or an appropriate JIT expression, for `push_boolean`; Lua booleans are not automatically converted.

`pop` emits `lua_settop(L, -count - 1)`.

## Imported declarations

```lua
api.functions[symbol_name] -> Function
```

Accesses the imported declaration directly.

```lua
local pushinteger = api.functions.lua_pushinteger
```

Calling a declaration directly constructs an ordinary call expression; it does not use the wrapper’s automatic emission or result capture.

## Complete example

```lua
local gccjit = require "luason.jit"

local function build_square()
  local context <close> = gccjit {
    optimization_level = 2,
  }

  local api = context:import_lua()
  local fn, entry = api:new_function("square")

  local x = api:check_number(entry, 1)
  api:push_number(entry, x * x)
  entry:end_with_return(api:result_count(1))

  local result = context:compile()
  return result:get_lua_function("square")
end

local square = build_square()

-- The context has closed, but the closure retains its compiled result.
print(square(12)) -- 144
```

---

# 11. Diagnostics and module metadata

## Context dumps

```lua
context:dump_to_file(path, update_locations)
context:dump_reproducer_to_file(path)
```

- `dump_to_file` — writes a C-like representation of the context.
- `update_locations` — required boolean; when true, associates generated objects with locations in the dump file.
- `dump_reproducer_to_file` — writes C source that attempts to replay the context’s API calls.

For debugger stepping, enable `debuginfo` and generate locations before compilation:

```lua
context:dump_to_file("generated.c", true)
local result = context:compile()
```

The binding does not otherwise expose source-location construction.

## Function control-flow dumps

```lua
fn:dump_to_dot(path)
```

Writes the function’s control-flow graph in Graphviz DOT format.

## Version information

```lua
gccjit.version.major -> integer
gccjit.version.minor -> integer
gccjit.version.patchlevel -> integer
```

Reports the linked libgccjit version.

## Lua ABI information

```lua
gccjit.lua_abi.integer_size -> integer
gccjit.lua_abi.number_type -> string
```

Reports the Lua configuration used to build the module.

- `integer_size` — `sizeof(lua_Integer)` in bytes.
- `number_type` — `"float"`, `"double"`, or `"long double"`.

## Public metatable tables

```lua
gccjit.context
gccjit.result
gccjit.type
gccjit.struct
gccjit.field
gccjit.rvalue
gccjit.lvalue
gccjit.param
gccjit.case
gccjit["function"]
gccjit.block
gccjit.function_type
gccjit.vector_type
```

These module fields are the userdata metatables themselves. They are not constructors, but can be used to add Lua-side methods.

```lua
function gccjit.context:int_type()
  return self:get_type "int"
end
```

Use bracket notation for `gccjit["function"]`, since `function` is a Lua keyword.


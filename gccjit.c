#include <lua.h>
#include <lauxlib.h>
#include <libgccjit.h>

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define MT_FIELD         "gccjit.field"
#define MT_TYPE          "gccjit.type"
#define MT_STRUCT        "gccjit.struct"
#define MT_RVALUE        "gccjit.rvalue"
#define MT_LVALUE        "gccjit.lvalue"
#define MT_PARAM         "gccjit.param"
#define MT_CASE          "gccjit.case"
#define MT_FUNCTION      "gccjit.function"
#define MT_BLOCK         "gccjit.block"
#define MT_CONTEXT       "gccjit.context"
#define MT_RESULT        "gccjit.result"
#define MT_FUNCTION_TYPE "gccjit.function_type"
#define MT_VECTOR_TYPE   "gccjit.vector_type"

/*
 * Lifetime model
 * --------------
 *
 * All libgccjit objects created by a context (types, fields, values,
 * functions, blocks, and so on) are non-owning handles whose validity is
 * bounded by the lifetime of that context.
 *
 * These userdata values deliberately do not retain the context. Once the
 * owning context has been closed or collected, using any handle created by
 * it is invalid. This is an intentional API contract rather than an attempt
 * to keep an otherwise unusable context alive: after the context is gone it
 * can no longer be compiled, so retaining it solely to permit further
 * manipulation of its handles would not be useful.
 *
 * Callers must therefore keep the context reachable until construction and
 * compilation are complete. A result returned by compile() has its own
 * lifetime and is released independently.
 */
typedef struct {
  gcc_jit_context *ptr;
  int owned;
} context_userdata;

typedef struct {
  const char *name;
  int value;
} named_value;

/* ---------------------------------------------------------------------- */
/* Sequence                                                               */
/* ---------------------------------------------------------------------- */

#define MT_SEQUENCE "gccjit.sequence"

enum sequence_kind {
  SEQUENCE_FUNCTION_PARAMS,
  SEQUENCE_STRUCT_FIELDS,
  SEQUENCE_FUNCTION_PARAM_TYPES
};

typedef struct {
  enum sequence_kind kind;
} sequence_userdata;

static int push_sequence(lua_State *L, enum sequence_kind kind, int owner_index)
{
  sequence_userdata *ud;

  owner_index = lua_absindex(L, owner_index);

  ud = lua_newuserdatauv(L, sizeof *ud, 1);
  ud->kind = kind;
  luaL_setmetatable(L, MT_SEQUENCE);

  lua_pushvalue(L, owner_index);
  lua_setiuservalue(L, -2, 1);

  return 1;
}

/* ---------------------------------------------------------------------- */
/* Userdata                                                               */
/* ---------------------------------------------------------------------- */

static gcc_jit_context * check_context(lua_State *L, int index)
{
  context_userdata *ud = luaL_checkudata(L, index, MT_CONTEXT);

  if (!ud->ptr) luaL_error(L, "gccjit context is closed");

  return ud->ptr;
}

static gcc_jit_result * check_result(lua_State *L, int index)
{
  gcc_jit_result **ud = luaL_checkudata(L, index, MT_RESULT);

  if (!*ud) luaL_error(L, "gccjit result is released");

  return *ud;
}

static gcc_jit_field * check_field(lua_State *L, int index)
{
  gcc_jit_field **ud = luaL_checkudata(L, index, MT_FIELD);
  return *ud;
}

static gcc_jit_type * check_type(lua_State *L, int index)
{
  gcc_jit_type **type = luaL_testudata(L, index, MT_TYPE);
  gcc_jit_struct **structure;

  if (type) return *type;

  structure = luaL_testudata(L, index, MT_STRUCT);
  if (structure) return gcc_jit_struct_as_type(*structure);

  luaL_argerror(L, index, "gccjit type expected");
  return NULL;
}

static gcc_jit_struct * check_struct(lua_State *L, int index)
{
  gcc_jit_struct **structure = luaL_testudata(L, index, MT_STRUCT);

  if (structure) return *structure;

  luaL_argerror(L, index, "gccjit struct expected");
  return NULL;
}

static gcc_jit_param * check_param(lua_State *L, int index)
{
  gcc_jit_param **ud = luaL_checkudata(L, index, MT_PARAM);
  return *ud;
}

static gcc_jit_lvalue * check_lvalue(lua_State *L, int index)
{
  gcc_jit_lvalue **value = luaL_testudata(L, index, MT_LVALUE);
  gcc_jit_param **param;

  if (value) return *value;

  param = luaL_testudata(L, index, MT_PARAM);
  if (param) return gcc_jit_param_as_lvalue(*param);

  luaL_argerror(L, index, "gccjit lvalue expected");
  return NULL;
}

static gcc_jit_rvalue * check_rvalue(lua_State *L, int index)
{
  gcc_jit_rvalue **value = luaL_testudata(L, index, MT_RVALUE);
  gcc_jit_lvalue **lvalue;
  gcc_jit_param **param;

  if (value) return *value;

  lvalue = luaL_testudata(L, index, MT_LVALUE);
  if (lvalue) return gcc_jit_lvalue_as_rvalue(*lvalue);

  param = luaL_testudata(L, index, MT_PARAM);
  if (param) return gcc_jit_param_as_rvalue(*param);

  luaL_argerror(L, index, "gccjit rvalue expected");
  return NULL;
}

static gcc_jit_case * check_case(lua_State *L, int index)
{
  gcc_jit_case **ud = luaL_checkudata(L, index, MT_CASE);
  return *ud;
}

static gcc_jit_function * check_function(lua_State *L, int index)
{
  gcc_jit_function **ud = luaL_checkudata(L, index, MT_FUNCTION);
  return *ud;
}

static gcc_jit_block * check_block(lua_State *L, int index)
{
  gcc_jit_block **ud = luaL_checkudata(L, index, MT_BLOCK);
  return *ud;
}

static gcc_jit_object * check_object(lua_State *L, int index)
{
  gcc_jit_field **field;
  gcc_jit_type **type;
  gcc_jit_struct **structure;
  gcc_jit_rvalue **rvalue;
  gcc_jit_lvalue **lvalue;
  gcc_jit_param **param;
  gcc_jit_case **case_;
  gcc_jit_function **function;
  gcc_jit_block **block;

  field = luaL_testudata(L, index, MT_FIELD);
  if (field) return gcc_jit_field_as_object(*field);

  type = luaL_testudata(L, index, MT_TYPE);
  if (type) return gcc_jit_type_as_object(*type);

  structure = luaL_testudata(L, index, MT_STRUCT);
  if (structure) return gcc_jit_type_as_object(gcc_jit_struct_as_type(*structure));

  rvalue = luaL_testudata(L, index, MT_RVALUE);
  if (rvalue) return gcc_jit_rvalue_as_object(*rvalue);

  lvalue = luaL_testudata(L, index, MT_LVALUE);
  if (lvalue) return gcc_jit_lvalue_as_object(*lvalue);

  param = luaL_testudata(L, index, MT_PARAM);
  if (param) return gcc_jit_param_as_object(*param);

  case_ = luaL_testudata(L, index, MT_CASE);
  if (case_) return gcc_jit_case_as_object(*case_);

  function = luaL_testudata(L, index, MT_FUNCTION);
  if (function) return gcc_jit_function_as_object(*function);

  block = luaL_testudata(L, index, MT_BLOCK);
  if (block) return gcc_jit_block_as_object(*block);

  luaL_argerror(L, index, "gccjit object expected");
  return NULL;
}

static gcc_jit_function_type * check_function_type(lua_State *L, int index)
{
  gcc_jit_function_type **ud = luaL_checkudata(L, index, MT_FUNCTION_TYPE);

  return *ud;
}

static gcc_jit_vector_type * check_vector_type(lua_State *L, int index)
{
  gcc_jit_vector_type **ud = luaL_checkudata(L, index, MT_VECTOR_TYPE);

  return *ud;
}

static int push_context(lua_State *L, gcc_jit_context *ptr, int owned)
{
  context_userdata *ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL context");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  ud->ptr = ptr;
  ud->owned = owned;
  luaL_setmetatable(L, MT_CONTEXT);
  return 1;
}

static int push_field(lua_State *L, gcc_jit_field *ptr)
{
  gcc_jit_field **ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL field");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_FIELD);
  return 1;
}

static int push_type(lua_State *L, gcc_jit_type *ptr)
{
  gcc_jit_type **ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL type");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_TYPE);
  return 1;
}

static int push_optional_type(lua_State *L, gcc_jit_type *ptr)
{
  if (!ptr) {
    lua_pushnil(L);
    return 1;
  }

  return push_type(L, ptr);
}

static int push_optional_function_type(lua_State *L,
                                      gcc_jit_function_type *ptr)
{
  gcc_jit_function_type **ud;

  if (!ptr) {
    lua_pushnil(L);
    return 1;
  }

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_FUNCTION_TYPE);
  return 1;
}

static int push_optional_vector_type(lua_State *L, gcc_jit_vector_type *ptr)
{
  gcc_jit_vector_type **ud;

  if (!ptr) {
    lua_pushnil(L);
    return 1;
  }

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_VECTOR_TYPE);
  return 1;
}

static int push_struct(lua_State *L, gcc_jit_struct *ptr)
{
  gcc_jit_struct **ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL struct");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_STRUCT);
  return 1;
}

static int push_optional_struct(lua_State *L, gcc_jit_struct *ptr)
{
  if (!ptr) {
    lua_pushnil(L);
    return 1;
  }

  return push_struct(L, ptr);
}

static int push_rvalue(lua_State *L, gcc_jit_rvalue *ptr)
{
  gcc_jit_rvalue **ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL rvalue");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_RVALUE);
  return 1;
}

static int push_lvalue(lua_State *L, gcc_jit_lvalue *ptr)
{
  gcc_jit_lvalue **ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL lvalue");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_LVALUE);
  return 1;
}

static int push_param(lua_State *L, gcc_jit_param *ptr)
{
  gcc_jit_param **ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL param");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_PARAM);
  return 1;
}

static int push_case(lua_State *L, gcc_jit_case *ptr)
{
  gcc_jit_case **ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL case");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_CASE);
  return 1;
}

static int push_function(lua_State *L, gcc_jit_function *ptr)
{
  gcc_jit_function **ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL function");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_FUNCTION);
  return 1;
}

static int push_block(lua_State *L, gcc_jit_block *ptr)
{
  gcc_jit_block **ud;

  if (!ptr) return luaL_error(L, "libgccjit returned a NULL block");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = ptr;
  luaL_setmetatable(L, MT_BLOCK);
  return 1;
}

/* The owner must already be on the stack at owner_index. */
static size_t sequence_count(lua_State *L, enum sequence_kind kind, int owner_index)
{
  switch (kind) {
  case SEQUENCE_FUNCTION_PARAMS:
    return gcc_jit_function_get_param_count(check_function(L, owner_index));

  case SEQUENCE_STRUCT_FIELDS:
    return gcc_jit_struct_get_field_count(check_struct(L, owner_index));

  case SEQUENCE_FUNCTION_PARAM_TYPES:
    return gcc_jit_function_type_get_param_count(check_function_type(L, owner_index));
  }

  luaL_error(L, "invalid gccjit sequence kind");
  return 0;
}

/* Push exactly one element, or nil if offset is out of range. */
static int push_sequence_element(lua_State *L, enum sequence_kind kind, int owner_index, size_t offset)
{
  size_t count;

  owner_index = lua_absindex(L, owner_index);
  count = sequence_count(L, kind, owner_index);

  if (offset >= count) {
    lua_pushnil(L);
    return 1;
  }

  switch (kind) {
  case SEQUENCE_FUNCTION_PARAMS:
    if ((uintmax_t)offset > (uintmax_t)INT_MAX)
      return luaL_error(L, "parameter index exceeds the C API range");

    return push_param(
      L,
      gcc_jit_function_get_param(
        check_function(L, owner_index), (int)offset));

  case SEQUENCE_STRUCT_FIELDS:
    return push_field(
      L,
      gcc_jit_struct_get_field(
        check_struct(L, owner_index), offset));

  case SEQUENCE_FUNCTION_PARAM_TYPES:
    return push_type(
      L,
      gcc_jit_function_type_get_param_type(
        check_function_type(L, owner_index), offset));
  }

  return luaL_error(L, "invalid gccjit sequence kind");
}

static int sequence_len(lua_State *L)
{
  sequence_userdata *ud = luaL_checkudata(L, 1, MT_SEQUENCE);
  size_t count;

  lua_getiuservalue(L, 1, 1);
  count = sequence_count(L, ud->kind, -1);

  if ((uintmax_t)count > (uintmax_t)LUA_MAXINTEGER)
    return luaL_error(L, "sequence length exceeds Lua integer range");

  lua_pushinteger(L, (lua_Integer)count);
  return 1;
}

static int sequence_index(lua_State *L)
{
  sequence_userdata *ud = luaL_checkudata(L, 1, MT_SEQUENCE);
  lua_Integer index;
  int is_integer;
  size_t offset;

  if (lua_type(L, 2) != LUA_TNUMBER) {
    lua_pushnil(L);
    return 1;
  }

  index = lua_tointegerx(L, 2, &is_integer);

  if (!is_integer || index < 1) {
    lua_pushnil(L);
    return 1;
  }

  if ((uintmax_t)(index - 1) > (uintmax_t)SIZE_MAX) {
    lua_pushnil(L);
    return 1;
  }

  offset = (size_t)(index - 1);

  lua_getiuservalue(L, 1, 1);
  return push_sequence_element(L, ud->kind, -1, offset);
}

static int sequence_newindex(lua_State *L)
{
  return luaL_error(L, "gccjit sequences are read-only");
}

static const luaL_Reg sequence_methods[] = {
  {"__len",      sequence_len},
  {"__index",    sequence_index},
  {"__newindex", sequence_newindex},
  {NULL, NULL}
};

/* ---------------------------------------------------------------------- */
/* Argument helpers                                                       */
/* ---------------------------------------------------------------------- */

static int check_int(lua_State *L, int index)
{
  lua_Integer value = luaL_checkinteger(L, index);

  if (value < INT_MIN || value > INT_MAX)
    luaL_argerror(L, index, "integer is outside the int range");

  return (int)value;
}

static long check_long(lua_State *L, int index)
{
  lua_Integer value = luaL_checkinteger(L, index);

  if (sizeof(lua_Integer) > sizeof(long) &&
      (value < (lua_Integer)LONG_MIN || value > (lua_Integer)LONG_MAX))
      luaL_argerror(L, index, "integer is outside the long range");

  return (long)value;
}

static size_t check_size(lua_State *L, int index)
{
  lua_Integer value = luaL_checkinteger(L, index);

  if (value < 0 || (uintmax_t)value > SIZE_MAX)
    luaL_argerror(L, index, "nonnegative size_t value expected");

  return (size_t)value;
}

static int check_boolean(lua_State *L, int index)
{
  luaL_checktype(L, index, LUA_TBOOLEAN);
  return lua_toboolean(L, index);
}

static int find_named(const named_value *values, const char *name, int *result)
{
  for (; values->name; ++values) {
    if (strcmp(values->name, name) == 0) {
      *result = values->value;
      return 1;
    }
  }

  return 0;
}

static int check_named(lua_State *L, int index, const named_value *values,
            const char *description)
{
  const char *name = luaL_checkstring(L, index);
  int result;

  if (!find_named(values, name, &result))
    luaL_error(L, "invalid %s '%s'", description, name);

  return result;
}

/*
 * Temporary arrays are Lua-owned userdata. An argument error can therefore
 * unwind without leaking a malloc allocation.
 */
static void * new_array_storage(lua_State *L, size_t count, size_t element_size)
{
  if (count > SIZE_MAX / element_size) luaL_error(L, "array is too large");

  return lua_newuserdatauv(L, count * element_size, 0);
}

static int check_array_length(lua_State *L, int index)
{
  size_t count;

  index = lua_absindex(L, index);

  if (lua_type(L, index) == LUA_TTABLE) {
    count = lua_rawlen(L, index);
  } else {
    sequence_userdata *sequence = luaL_testudata(L, index, MT_SEQUENCE);

    if (!sequence)
      return luaL_argerror(L, index, "table or gccjit sequence expected");

    lua_getiuservalue(L, index, 1);
    count = sequence_count(L, sequence->kind, -1);
    lua_pop(L, 1);
  }

  if ((uintmax_t)count > (uintmax_t)INT_MAX)
    return luaL_argerror(L, index, "array is too large");

  return (int)count;
}

/*
 * Push exactly one array element.
 * Called with item >= 1 by the read_* helpers.
 */
static void array_geti(lua_State *L, int index, int item)
{
  sequence_userdata *sequence;
  int owner_index;

  index = lua_absindex(L, index);

  if (lua_type(L, index) == LUA_TTABLE) {
    lua_rawgeti(L, index, (lua_Integer)item);
    return;
  }

  sequence = luaL_checkudata(L, index, MT_SEQUENCE);

  lua_getiuservalue(L, index, 1);
  owner_index = lua_gettop(L);

  push_sequence_element(L, sequence->kind, owner_index, (size_t)(item - 1));

  /* Keep the element, remove the temporary owner reference. */
  lua_remove(L, owner_index);
}

static gcc_jit_rvalue ** read_rvalues(lua_State *L, int index, int optional, int *count)
{
  gcc_jit_rvalue **values;
  int i;

  if (optional && lua_isnoneornil(L, index)) {
    *count = 0;
    return NULL;
  }

  index = lua_absindex(L, index);
  *count = check_array_length(L, index);
  values = new_array_storage(L, (size_t)*count, sizeof *values);

  for (i = 0; i < *count; ++i) {
    array_geti(L, index, i + 1);
    values[i] = check_rvalue(L, -1);
    lua_pop(L, 1);
  }

  return values;
}

static gcc_jit_field ** read_fields(lua_State *L, int index, int *count)
{
  gcc_jit_field **values;
  int i;

  index = lua_absindex(L, index);
  *count = check_array_length(L, index);
  values = new_array_storage(L, (size_t)*count, sizeof *values);

  for (i = 0; i < *count; ++i) {
    array_geti(L, index, i + 1);
    values[i] = check_field(L, -1);
    lua_pop(L, 1);
  }

  return values;
}

static gcc_jit_param ** read_params(lua_State *L, int index, int *count)
{
  gcc_jit_param **values;
  int i;

  index = lua_absindex(L, index);
  *count = check_array_length(L, index);
  values = new_array_storage(L, (size_t)*count, sizeof *values);

  for (i = 0; i < *count; ++i) {
    array_geti(L, index, i + 1);
    values[i] = check_param(L, -1);
    lua_pop(L, 1);
  }

  return values;
}

static gcc_jit_case ** read_cases(lua_State *L, int index, int *count)
{
  gcc_jit_case **values;
  int i;

  index = lua_absindex(L, index);
  *count = check_array_length(L, index);
  values = new_array_storage(L, (size_t)*count, sizeof *values);

  for (i = 0; i < *count; ++i) {
    array_geti(L, index, i + 1);
    values[i] = check_case(L, -1);
    lua_pop(L, 1);
  }

  return values;
}

static gcc_jit_type ** read_types(lua_State *L, int index, int *count)
{
  gcc_jit_type **values;
  int i;

  index = lua_absindex(L, index);
  *count = check_array_length(L, index);
  values = new_array_storage(L, (size_t)*count, sizeof *values);

  for (i = 0; i < *count; ++i) {
    array_geti(L, index, i + 1);
    values[i] = check_type(L, -1);
    lua_pop(L, 1);
  }

  return values;
}

/* ---------------------------------------------------------------------- */
/* Object properties                                                      */
/* ---------------------------------------------------------------------- */

static int object_context(lua_State *L)
{
  gcc_jit_context *context = gcc_jit_object_get_context(check_object(L, 1));

  /* This is a borrowed view, not another owner of the context. */
  return push_context(L, context, 0);
}

static int object_tostring(lua_State *L)
{
  lua_pushstring(L, gcc_jit_object_get_debug_string(check_object(L, 1)));
  return 1;
}

static int method_lookup(lua_State *L)
{
  lua_getmetatable(L, 1);
  lua_pushvalue(L, 2);
  lua_rawget(L, -2);
  return 1;
}

static int object_index(lua_State *L)
{
  if (lua_type(L, 2) == LUA_TSTRING &&
      strcmp(lua_tostring(L, 2), "context") == 0)
    return object_context(L);

  return method_lookup(L);
}

/* ---------------------------------------------------------------------- */
/* Types                                                                  */
/* ---------------------------------------------------------------------- */

static int type_is_compatible_with(lua_State *L)
{
  gcc_jit_type *left = check_type(L, 1);
  gcc_jit_type *right = check_type(L, 2);

  lua_pushboolean(L, gcc_jit_compatible_types(left, right));
  return 1;
}

static int type_pointer(lua_State *L)
{
  return push_type(L, gcc_jit_type_get_pointer(check_type(L, 1)));
}

static int type_const(lua_State *L)
{
  return push_type(L, gcc_jit_type_get_const(check_type(L, 1)));
}

static int type_volatile(lua_State *L)
{
  return push_type(L, gcc_jit_type_get_volatile(check_type(L, 1)));
}

static int type_restrict(lua_State *L)
{
  return push_type(L, gcc_jit_type_get_restrict(check_type(L, 1)));
}

static int type_aligned(lua_State *L)
{
  return push_type(L, gcc_jit_type_get_aligned(check_type(L, 1), check_size(L, 2)));
}

static int type_vector(lua_State *L)
{
  return push_type(L, gcc_jit_type_get_vector(check_type(L, 1), check_size(L, 2)));
}

static int type_zero(lua_State *L)
{
  gcc_jit_type *type = check_type(L, 1);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_type_as_object(type));

  return push_rvalue(L, gcc_jit_context_zero(context, type));
}

static int type_one(lua_State *L)
{
  gcc_jit_type *type = check_type(L, 1);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_type_as_object(type));

  return push_rvalue(L, gcc_jit_context_one(context, type));
}

static int type_call(lua_State *L)
{
  gcc_jit_type *type = check_type(L, 1);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_type_as_object(type));

  luaL_checktype(L, 2, LUA_TNUMBER);

  if (lua_isinteger(L, 2)) {
    long value = check_long(L, 2);
    return push_rvalue(L,
      gcc_jit_context_new_rvalue_from_long(context, type, value)
    );
  }

  return push_rvalue(L,
    gcc_jit_context_new_rvalue_from_double(
      context, type, (double)lua_tonumber(L, 2)
    )
  );
}

static int type_is_bool(lua_State *L)
{
  lua_pushboolean(L, gcc_jit_type_is_bool(check_type(L, 1)));
  return 1;
}

static int type_is_integral(lua_State *L)
{
  lua_pushboolean(L, gcc_jit_type_is_integral(check_type(L, 1)));
  return 1;
}

static int type_unqualified(lua_State *L)
{
  return push_type(L, gcc_jit_type_unqualified(check_type(L, 1)));
}

static int type_pointee(lua_State *L)
{
  return push_optional_type(L, gcc_jit_type_is_pointer(check_type(L, 1)));
}

static int type_array_element_type(lua_State *L)
{
  return push_optional_type(L, gcc_jit_type_dyncast_array(check_type(L, 1)));
}

static int type_struct_type(lua_State *L)
{
  return push_optional_struct(L, gcc_jit_type_is_struct(check_type(L, 1)));
}

static int type_function_type(lua_State *L)
{
  return push_optional_function_type(L, gcc_jit_type_dyncast_function_ptr_type(check_type(L, 1)));
}

static int type_vector_type(lua_State *L)
{
  return push_optional_vector_type(L, gcc_jit_type_dyncast_vector(check_type(L, 1)));
}

static int context_new_sizeof(lua_State *L);

static int type_sizeof(lua_State *L)
{
  gcc_jit_type *type = check_type(L, 1);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_type_as_object(type));

  lua_settop(L, 1);            /* type */
  push_context(L, context, 0); /* type, borrowed-context */
  lua_rotate(L, 1, 1);            /* borrowed-context, type */

  return context_new_sizeof(L);
}

static int type_size(lua_State *L)
{
  ssize_t size = gcc_jit_type_get_size(check_type(L, 1));

  if (size < 0) {
    lua_pushnil(L); /* incomplete or unsized type */
  } else {
    lua_pushinteger(L, (lua_Integer)size);
  }

  return 1;
}

static int type_index(lua_State *L)
{
  if (lua_type(L, 2) == LUA_TSTRING) {
    const char *key = lua_tostring(L, 2);
    static const luaL_Reg properties[] = {
      { "pointer",            type_pointer },
      { "const",              type_const },
      { "volatile",           type_volatile },
      { "restrict",           type_restrict },
      { "zero",               type_zero },
      { "one",                type_one },
      { "is_bool",            type_is_bool },
      { "is_integral",        type_is_integral },
      { "unqualified",        type_unqualified },
      { "pointee",            type_pointee },
      { "array_element_type", type_array_element_type },
      { "struct_type",        type_struct_type },
      { "function_type",      type_function_type },
      { "vector_type",        type_vector_type },
      { "sizeof",             type_sizeof },
      { "size",               type_size },

      { NULL, NULL }
    };
    for (const luaL_Reg *property = properties; property->name != NULL; ++property)
      if (strcmp(key, property->name) == 0) return property->func(L);
  }

  return object_index(L);
}

/* ---------------------------------------------------------------------- */
/* Struct                                                                 */
/* ---------------------------------------------------------------------- */

static int struct_index(lua_State *L)
{
  if (lua_type(L, 2) == LUA_TSTRING) {
    const char *key = lua_tostring(L, 2);

    if (strcmp(key, "fields") == 0)
      return push_sequence(L, SEQUENCE_STRUCT_FIELDS, 1);
  }

  return type_index(L);
}

static int struct_newindex(lua_State *L)
{
  gcc_jit_struct *structure = check_struct(L, 1);

  if (lua_type(L, 2) == LUA_TSTRING &&
      strcmp(lua_tostring(L, 2), "fields") == 0) {
    gcc_jit_context *context;
    gcc_jit_field **fields;
    const char *error;
    int count;

    /* Stack: 1 = struct, 2 = property name, 3 = assigned value. */
    fields = read_fields(L, 3, &count);

    context = gcc_jit_object_get_context(gcc_jit_type_as_object(gcc_jit_struct_as_type(structure)));

    /*
     * Do not attempt further modification if the context already
     * contains an error.
     */
    error = gcc_jit_context_get_first_error(context);
    if (error)
      return luaL_error(L, "gccjit context has an error: %s", error);

    gcc_jit_struct_set_fields(structure, NULL, count, fields);

    /*
     * The setter returns void, so inspect the context for errors.
     * In particular, defining the fields twice must not silently fail.
     */
    error = gcc_jit_context_get_first_error(context);
    if (error) return luaL_error(L, "setting struct fields failed: %s", error);

    return 0;
  }

  return luaL_error(L, "unknown or read-only gccjit struct property");
}

/* ---------------------------------------------------------------------- */
/* Values                                                                 */
/* ---------------------------------------------------------------------- */

static int rvalue_type(lua_State *L)
{
  return push_type(L, gcc_jit_rvalue_get_type(check_rvalue(L, 1)));
}

static int rvalue_index(lua_State *L)
{
  if (lua_type(L, 2) == LUA_TSTRING &&
      strcmp(lua_tostring(L, 2), "type") == 0)
    return rvalue_type(L);

  return object_index(L);
}

static int rvalue_access_field(lua_State *L)
{
  gcc_jit_rvalue *value = check_rvalue(L, 1);
  gcc_jit_field *field = check_field(L, 2);

  return push_rvalue(L, gcc_jit_rvalue_access_field(value, NULL, field));
}

static int rvalue_dereference_field(lua_State *L)
{
  gcc_jit_rvalue *value = check_rvalue(L, 1);
  gcc_jit_field *field = check_field(L, 2);

  return push_lvalue(L, gcc_jit_rvalue_dereference_field(value, NULL, field));
}

static int rvalue_dereference(lua_State *L)
{
  return push_lvalue(L, gcc_jit_rvalue_dereference(check_rvalue(L, 1), NULL));
}

static int rvalue_cast_to(lua_State *L)
{
  gcc_jit_rvalue *value = check_rvalue(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_rvalue_as_object(value));

  return push_rvalue(L, gcc_jit_context_new_cast(context, NULL, value, type));
}

static int rvalue_at(lua_State *L)
{
  gcc_jit_rvalue *value = check_rvalue(L, 1);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_rvalue_as_object(value));
  gcc_jit_rvalue *index;

  if (lua_type(L, 2) == LUA_TNUMBER) {
    int integer = check_int(L, 2);
    gcc_jit_type *type = gcc_jit_context_get_type(context, GCC_JIT_TYPE_INT);

    index = gcc_jit_context_new_rvalue_from_int(context, type, integer);
  } else {
    index = check_rvalue(L, 2);
  }

  return push_lvalue(L,
    gcc_jit_context_new_array_access(context, NULL, value, index)
  );
}

static int value_unary(lua_State *L, enum gcc_jit_unary_op operation)
{
  gcc_jit_rvalue *value = check_rvalue(L, 1);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_rvalue_as_object(value));

  return push_rvalue(L,
    gcc_jit_context_new_unary_op(
      context, NULL, operation, gcc_jit_rvalue_get_type(value), value
    )
  );
}

static int rvalue_negate(lua_State *L)
{
  return value_unary(L, GCC_JIT_UNARY_OP_MINUS);
}

static int rvalue_bitwise_negate(lua_State *L)
{
  return value_unary(L, GCC_JIT_UNARY_OP_BITWISE_NEGATE);
}

static int rvalue_logical_negate(lua_State *L)
{
  return value_unary(L, GCC_JIT_UNARY_OP_LOGICAL_NEGATE);
}

static int value_binary(lua_State *L, enum gcc_jit_binary_op operation)
{
  gcc_jit_rvalue *left = check_rvalue(L, 1);
  gcc_jit_rvalue *right = check_rvalue(L, 2);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_rvalue_as_object(left));

  return push_rvalue(L,
    gcc_jit_context_new_binary_op(
      context, NULL, operation, gcc_jit_rvalue_get_type(left), left, right
    )
  );
}

static int rvalue_add(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_PLUS);
}

static int rvalue_subtract(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_MINUS);
}

static int rvalue_multiply(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_MULT);
}

static int rvalue_divide(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_DIVIDE);
}

static int rvalue_modulus(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_MODULO);
}

static int rvalue_bitwise_and(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_BITWISE_AND);
}

static int rvalue_bitwise_xor(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_BITWISE_XOR);
}

static int rvalue_bitwise_or(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_BITWISE_OR);
}

static int rvalue_lshift(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_LSHIFT);
}

static int rvalue_rshift(lua_State *L)
{
  return value_binary(L, GCC_JIT_BINARY_OP_RSHIFT);
}

static int value_compare(lua_State *L, enum gcc_jit_comparison comparison)
{
  gcc_jit_rvalue *left = check_rvalue(L, 1);
  gcc_jit_rvalue *right = check_rvalue(L, 2);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_rvalue_as_object(left));

  return push_rvalue(L,
    gcc_jit_context_new_comparison(context, NULL, comparison, left, right)
  );
}

static int rvalue_eq(lua_State *L)
{
  return value_compare(L, GCC_JIT_COMPARISON_EQ);
}

static int rvalue_ne(lua_State *L)
{
  return value_compare(L, GCC_JIT_COMPARISON_NE);
}

static int rvalue_lt(lua_State *L)
{
  return value_compare(L, GCC_JIT_COMPARISON_LT);
}

static int rvalue_le(lua_State *L)
{
  return value_compare(L, GCC_JIT_COMPARISON_LE);
}

static int rvalue_gt(lua_State *L)
{
  return value_compare(L, GCC_JIT_COMPARISON_GT);
}

static int rvalue_ge(lua_State *L)
{
  return value_compare(L, GCC_JIT_COMPARISON_GE);
}

static int rvalue_call(lua_State *L)
{
  gcc_jit_rvalue *pointer = check_rvalue(L, 1);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_rvalue_as_object(pointer));
  int count = lua_gettop(L) - 1;
  gcc_jit_rvalue **arguments = new_array_storage(L, (size_t)count, sizeof *arguments);
  int i;

  for (i = 0; i < count; ++i) arguments[i] = check_rvalue(L, i + 2);

  return push_rvalue(L,
    gcc_jit_context_new_call_through_ptr(
      context, NULL, pointer, count, arguments
    )
  );
}

static int lvalue_access_field(lua_State *L)
{
  gcc_jit_lvalue *value = check_lvalue(L, 1);
  gcc_jit_field *field = check_field(L, 2);

  return push_lvalue(L, gcc_jit_lvalue_access_field(value, NULL, field));
}

static int lvalue_address(lua_State *L)
{
  return push_rvalue(L, gcc_jit_lvalue_get_address(check_lvalue(L, 1), NULL));
}

static int lvalue_set_initializer(lua_State *L)
{
  gcc_jit_lvalue *value = check_lvalue(L, 1);
  size_t size;
  const char *data = luaL_checklstring(L, 2, &size);

  return push_lvalue(L, gcc_jit_global_set_initializer(value, data, size));
}

static int lvalue_set_initializer_rvalue(lua_State *L)
{
  gcc_jit_lvalue *value = check_lvalue(L, 1);
  gcc_jit_rvalue *initializer = check_rvalue(L, 2);

  return push_lvalue(L,
    gcc_jit_global_set_initializer_rvalue(value, initializer)
  );
}

static int lvalue_index(lua_State *L)
{
  if (lua_type(L, 2) == LUA_TSTRING &&
      strcmp(lua_tostring(L, 2), "address") == 0)
    return lvalue_address(L);

  return rvalue_index(L);
}

/* ---------------------------------------------------------------------- */
/* Functions                                                              */
/* ---------------------------------------------------------------------- */

static int function_dump_to_dot(lua_State *L)
{
  gcc_jit_function *function = check_function(L, 1);
  const char *path = luaL_checkstring(L, 2);

  gcc_jit_function_dump_to_dot(function, path);
  return 0;
}

static int function_get_return_type(lua_State *L)
{
  return push_type(L, gcc_jit_function_get_return_type(check_function(L, 1)));
}

static int function_new_block(lua_State *L)
{
  gcc_jit_function *function = check_function(L, 1);
  const char *name = luaL_optstring(L, 2, NULL);

  return push_block(L, gcc_jit_function_new_block(function, name));
}

static int function_new_local(lua_State *L)
{
  gcc_jit_function *function = check_function(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  const char *name = luaL_checkstring(L, 3);

  return push_lvalue(L, gcc_jit_function_new_local(function, NULL, type, name));
}

static int function_address(lua_State *L)
{
  return push_rvalue(L, gcc_jit_function_get_address(check_function(L, 1), NULL));
}

static int function_call(lua_State *L)
{
  gcc_jit_function *function = check_function(L, 1);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_function_as_object(function));
  int count = lua_gettop(L) - 1;
  gcc_jit_rvalue **arguments = new_array_storage(L, (size_t)count, sizeof *arguments);
  int i;

  for (i = 0; i < count; ++i)
    arguments[i] = check_rvalue(L, i + 2);

  return push_rvalue(L,
    gcc_jit_context_new_call(context, NULL, function, count, arguments)
  );
}

static int function_index(lua_State *L)
{
  if (lua_type(L, 2) == LUA_TSTRING) {
    const char *key = lua_tostring(L, 2);

    if (strcmp(key, "address") == 0) return function_address(L);
    if (strcmp(key, "return_type") == 0) return function_get_return_type(L);
    if (strcmp(key, "params") == 0) return push_sequence(L, SEQUENCE_FUNCTION_PARAMS, 1);
  }

  return object_index(L);
}

/* ---------------------------------------------------------------------- */
/* Function types                                                         */
/* ---------------------------------------------------------------------- */

static int function_type_index(lua_State *L)
{
  gcc_jit_function_type *type = check_function_type(L, 1);

  if (lua_type(L, 2) == LUA_TSTRING) {
    const char *key = lua_tostring(L, 2);

    if (strcmp(key, "return_type") == 0)
      return push_type(L, gcc_jit_function_type_get_return_type(type));

    if (strcmp(key, "param_types") == 0)
      return push_sequence(L, SEQUENCE_FUNCTION_PARAM_TYPES, 1);
  }

  return method_lookup(L);
}

/* ---------------------------------------------------------------------- */
/* Vector types                                                           */
/* ---------------------------------------------------------------------- */

static int vector_type_index(lua_State *L)
{
  gcc_jit_vector_type *type = check_vector_type(L, 1);

  if (lua_type(L, 2) == LUA_TSTRING) {
    const char *key = lua_tostring(L, 2);

    if (strcmp(key, "element_type") == 0)
      return push_type(L, gcc_jit_vector_type_get_element_type(type));

    if (strcmp(key, "num_units") == 0) {
      size_t count = gcc_jit_vector_type_get_num_units(type);

      if ((uintmax_t)count > (uintmax_t)LUA_MAXINTEGER)
        return luaL_error(L, "vector length exceeds Lua integer range");

      lua_pushinteger(L, (lua_Integer)count);
      return 1;
    }
  }

  return method_lookup(L);
}

/* ---------------------------------------------------------------------- */
/* Blocks                                                                 */
/* ---------------------------------------------------------------------- */

static int block_function(lua_State *L)
{
  return push_function(L, gcc_jit_block_get_function(check_block(L, 1)));
}

static int block_index(lua_State *L)
{
  if (lua_type(L, 2) == LUA_TSTRING &&
      strcmp(lua_tostring(L, 2), "function") == 0)
    return block_function(L);

  return object_index(L);
}

static int block_add_eval(lua_State *L)
{
  gcc_jit_block *block = check_block(L, 1);
  gcc_jit_rvalue *value = check_rvalue(L, 2);

  gcc_jit_block_add_eval(block, NULL, value);
  return 0;
}

static int block_assign(lua_State *L)
{
  gcc_jit_block *block = check_block(L, 1);
  gcc_jit_lvalue *destination = check_lvalue(L, 2);
  gcc_jit_rvalue *value = check_rvalue(L, 3);

  gcc_jit_block_add_assignment(block, NULL, destination, value);
  return 0;
}

static const named_value assignment_operations[] = {
  {"+=",  GCC_JIT_BINARY_OP_PLUS},
  {"-=",  GCC_JIT_BINARY_OP_MINUS},
  {"*=",  GCC_JIT_BINARY_OP_MULT},
  {"/=",  GCC_JIT_BINARY_OP_DIVIDE},
  {"%=",  GCC_JIT_BINARY_OP_MODULO},
  {"&=",  GCC_JIT_BINARY_OP_BITWISE_AND},
  {"^=",  GCC_JIT_BINARY_OP_BITWISE_XOR},
  {"|=",  GCC_JIT_BINARY_OP_BITWISE_OR},
  {"<<=", GCC_JIT_BINARY_OP_LSHIFT},
  {">>=", GCC_JIT_BINARY_OP_RSHIFT},
  {NULL, 0}
};

static int block_assign_op(lua_State *L)
{
  gcc_jit_block *block = check_block(L, 1);
  gcc_jit_lvalue *destination = check_lvalue(L, 2);
  enum gcc_jit_binary_op operation = (enum gcc_jit_binary_op)
    check_named(L, 3, assignment_operations, "assignment operator");
  gcc_jit_rvalue *value = check_rvalue(L, 4);

  gcc_jit_block_add_assignment_op(block, NULL, destination, operation, value);
  return 0;
}

static int block_add_comment(lua_State *L)
{
  gcc_jit_block *block = check_block(L, 1);
  const char *text = luaL_checkstring(L, 2);

  gcc_jit_block_add_comment(block, NULL, text);
  return 0;
}

static int block_add_call(lua_State *L)
{
  gcc_jit_block *block = check_block(L, 1);
  gcc_jit_function *function = check_function(L, 2);
  gcc_jit_context *context = gcc_jit_object_get_context(gcc_jit_block_as_object(block));
  int count;
  gcc_jit_rvalue **arguments = read_rvalues(L, 3, 1, &count);
  gcc_jit_rvalue *call = gcc_jit_context_new_call(context, NULL, function, count, arguments);

  if (!call) return luaL_error(L, "libgccjit returned a NULL call");

  gcc_jit_block_add_eval(block, NULL, call);
  return push_rvalue(L, call);
}

static int block_end_with_conditional(lua_State *L)
{
  gcc_jit_block *block = check_block(L, 1);
  gcc_jit_rvalue *condition = check_rvalue(L, 2);
  gcc_jit_block *on_true = check_block(L, 3);
  gcc_jit_block *on_false = check_block(L, 4);

  gcc_jit_block_end_with_conditional(block, NULL, condition, on_true, on_false);
  return 0;
}

static int block_end_with_jump(lua_State *L)
{
  gcc_jit_block *block = check_block(L, 1);
  gcc_jit_block *destination = check_block(L, 2);

  gcc_jit_block_end_with_jump(block, NULL, destination);
  return 0;
}

static int block_end_with_return(lua_State *L)
{
  gcc_jit_block *block = check_block(L, 1);

  if (lua_isnoneornil(L, 2))
    gcc_jit_block_end_with_void_return(block, NULL);
  else
    gcc_jit_block_end_with_return(block, NULL, check_rvalue(L, 2));

  return 0;
}

static int block_end_with_switch(lua_State *L)
{
  gcc_jit_block *block = check_block(L, 1);
  gcc_jit_rvalue *expression = check_rvalue(L, 2);
  gcc_jit_block *default_block = check_block(L, 3);
  int count;
  gcc_jit_case **cases = read_cases(L, 4, &count);

  gcc_jit_block_end_with_switch(block, NULL, expression, default_block, count, cases);
  return 0;
}

/* ---------------------------------------------------------------------- */
/* Results                                                                */
/* ---------------------------------------------------------------------- */

static int result_gc(lua_State *L)
{
  gcc_jit_result **ud = luaL_checkudata(L, 1, MT_RESULT);

  if (*ud) {
    gcc_jit_result_release(*ud);
    *ud = NULL;
  }

  return 0;
}

static int result_get_code(lua_State *L)
{
  gcc_jit_result *result = check_result(L, 1);
  const char *name = luaL_checkstring(L, 2);
  void *code = gcc_jit_result_get_code(result, name);

  if (code)
    lua_pushlightuserdata(L, code);
  else
    lua_pushnil(L);

  return 1;
}

static int result_get_global(lua_State *L)
{
  gcc_jit_result *result = check_result(L, 1);
  const char *name = luaL_checkstring(L, 2);
  void *global = gcc_jit_result_get_global(result, name);

  if (global)
    lua_pushlightuserdata(L, global);
  else
    lua_pushnil(L);

  return 1;
}

static int result_get_lua_function(lua_State *L)
{
  gcc_jit_result *result = check_result(L, 1);
  const char *name = luaL_checkstring(L, 2);
  void *code = gcc_jit_result_get_code(result, name);

  if (!code)
    return luaL_error(L, "gccjit.result:get_lua_function: symbol '%s' was not found", name);

  lua_pushvalue(L, 1);
  lua_pushcclosure(L, (lua_CFunction)code, 1);
  return 1;
}

/* ---------------------------------------------------------------------- */
/* Contexts                                                               */
/* ---------------------------------------------------------------------- */

static int context_close(lua_State *L)
{
  context_userdata *ud = luaL_checkudata(L, 1, MT_CONTEXT);

  if (ud->ptr && ud->owned) gcc_jit_context_release(ud->ptr);

  ud->ptr = NULL;
  ud->owned = 0;
  return 0;
}

static int context_new_child(lua_State *L)
{
  gcc_jit_context *parent = check_context(L, 1);
  context_userdata *ud;

  ud = lua_newuserdatauv(L, sizeof *ud, 1);
  ud->ptr = NULL;
  ud->owned = 1;
  luaL_setmetatable(L, MT_CONTEXT);

  ud->ptr = gcc_jit_context_new_child_context(parent);
  if (!ud->ptr) return luaL_error(L, "failed to acquire child gccjit context");

  /* Keep the parent context alive for the lifetime of the child. */
  lua_pushvalue(L, 1);
  lua_setiuservalue(L, -2, 1);

  return 1;
}

static int context_compile(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_result **ud;

  /* Install __gc before compilation produces an owned result. */
  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  *ud = NULL;
  luaL_setmetatable(L, MT_RESULT);

  *ud = gcc_jit_context_compile(context);
  if (!*ud) {
    const char *error = gcc_jit_context_get_first_error(context);
    return luaL_error(L, "gccjit compilation failed: %s", error ? error : "unknown error");
  }

  return 1;
}

static int context_dump_to_file(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  const char *path = luaL_checkstring(L, 2);
  int update_locations = check_boolean(L, 3);

  gcc_jit_context_dump_to_file(context, path, update_locations);
  return 0;
}

static int context_dump_reproducer_to_file(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  const char *path = luaL_checkstring(L, 2);

  gcc_jit_context_dump_reproducer_to_file(context, path);
  return 0;
}

static int context_add_command_line_option(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  const char *option = luaL_checkstring(L, 2);

  gcc_jit_context_add_command_line_option(context, option);
  return 0;
}

static int context_add_driver_option(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  const char *option = luaL_checkstring(L, 2);

  gcc_jit_context_add_driver_option(context, option);
  return 0;
}

static const named_value builtin_types[] = {
  {"void",                GCC_JIT_TYPE_VOID},
  {"void *",              GCC_JIT_TYPE_VOID_PTR},
  {"bool",                GCC_JIT_TYPE_BOOL},
  {"char",                GCC_JIT_TYPE_CHAR},
  {"signed char",         GCC_JIT_TYPE_SIGNED_CHAR},
  {"unsigned char",       GCC_JIT_TYPE_UNSIGNED_CHAR},
  {"short",               GCC_JIT_TYPE_SHORT},
  {"unsigned short",      GCC_JIT_TYPE_UNSIGNED_SHORT},
  {"int",                 GCC_JIT_TYPE_INT},
  {"unsigned int",        GCC_JIT_TYPE_UNSIGNED_INT},
  {"long",                GCC_JIT_TYPE_LONG},
  {"unsigned long",       GCC_JIT_TYPE_UNSIGNED_LONG},
  {"long long",           GCC_JIT_TYPE_LONG_LONG},
  {"unsigned long long",  GCC_JIT_TYPE_UNSIGNED_LONG_LONG},
  {"float",               GCC_JIT_TYPE_FLOAT},
  {"double",              GCC_JIT_TYPE_DOUBLE},
  {"long double",         GCC_JIT_TYPE_LONG_DOUBLE},
  {"const char *",        GCC_JIT_TYPE_CONST_CHAR_PTR},
  {"size_t",              GCC_JIT_TYPE_SIZE_T},
  {"FILE *",              GCC_JIT_TYPE_FILE_PTR},
  {"complex float",       GCC_JIT_TYPE_COMPLEX_FLOAT},
  {"complex double",      GCC_JIT_TYPE_COMPLEX_DOUBLE},
  {"complex long double", GCC_JIT_TYPE_COMPLEX_LONG_DOUBLE},
  {NULL, 0}
};

static int context_get_type(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  enum gcc_jit_types type = (enum gcc_jit_types)
    check_named(L, 2, builtin_types, "type");

  return push_type(L, gcc_jit_context_get_type(context, type));
}

static const named_value signedness_indicators[] = {
  {"unsigned", 0},
  {"signed",   1},
  {NULL, 0}
};

static int context_get_int_type(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  int bytes = check_int(L, 2);
  int is_signed = check_named(L, 3, signedness_indicators, "signedness indicator");

  return push_type(L, gcc_jit_context_get_int_type(context, bytes, is_signed));
}

static int context_new_array_type(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *element_type = check_type(L, 2);
  int element_count = check_int(L, 3);

  return push_type(L,
    gcc_jit_context_new_array_type(context, NULL, element_type, element_count)
  );
}

static int context_new_field(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  const char *name = luaL_checkstring(L, 3);

  return push_field(L, gcc_jit_context_new_field(context, NULL, type, name));
}

static int context_new_bitfield(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  int width = check_int(L, 3);
  const char *name = luaL_checkstring(L, 4);

  return push_field(L,
    gcc_jit_context_new_bitfield(context, NULL, type, width, name)
  );
}

static int context_new_struct_type(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  const char *name = luaL_checkstring(L, 2);
  int count;
  gcc_jit_field **fields = read_fields(L, 3, &count);

  return push_struct(L,
    gcc_jit_context_new_struct_type(context, NULL, name, count, fields)
  );
}

static int context_new_opaque_struct_type(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  const char *name = luaL_checkstring(L, 2);

  return push_struct(L, gcc_jit_context_new_opaque_struct(context, NULL, name));
}

static int context_new_param(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  const char *name = luaL_checkstring(L, 3);

  return push_param(L, gcc_jit_context_new_param(context, NULL, type, name));
}

static const named_value function_kinds[] = {
  {"exported",      GCC_JIT_FUNCTION_EXPORTED},
  {"internal",      GCC_JIT_FUNCTION_INTERNAL},
  {"imported",      GCC_JIT_FUNCTION_IMPORTED},
  {"always_inline", GCC_JIT_FUNCTION_ALWAYS_INLINE},
  {NULL, 0}
};

static int context_new_function(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  enum gcc_jit_function_kind kind;
  gcc_jit_type *returns;
  const char *name;
  gcc_jit_param **params;
  int count;
  int variadic;

  luaL_checktype(L, 2, LUA_TTABLE);

  lua_getfield(L, 2, "kind");
  kind = (enum gcc_jit_function_kind)
    check_named(L, -1, function_kinds, "function kind");

  lua_getfield(L, 2, "returns");
  returns = check_type(L, -1);

  lua_getfield(L, 2, "name");
  name = luaL_checkstring(L, -1);

  lua_getfield(L, 2, "params");
  params = read_params(L, -1, &count);

  lua_getfield(L, 2, "variadic");
  variadic = lua_isnil(L, -1) ? 0 : check_boolean(L, -1);

  return push_function(L,
    gcc_jit_context_new_function(context, NULL, kind, returns, name, count, params, variadic)
  );
}

static int context_get_builtin_function(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  const char *name = luaL_checkstring(L, 2);

  return push_function(L, gcc_jit_context_get_builtin_function(context, name));
}

static const named_value global_linkages[] = {
  {"exported", GCC_JIT_GLOBAL_EXPORTED},
  {"imported", GCC_JIT_GLOBAL_IMPORTED},
  {"internal", GCC_JIT_GLOBAL_INTERNAL},
  {NULL, 0}
};

static int context_new_global(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  enum gcc_jit_global_kind linkage;
  gcc_jit_type *type;
  const char *name;

  luaL_checktype(L, 2, LUA_TTABLE);

  lua_getfield(L, 2, "linkage");
  if (lua_isnil(L, -1))
    return luaL_error(L, "gccjit.context:new_global: missing global linkage");

  linkage = (enum gcc_jit_global_kind)
    check_named(L, -1, global_linkages, "global linkage");

  lua_getfield(L, 2, "type");
  type = check_type(L, -1);

  lua_getfield(L, 2, "name");
  name = luaL_checkstring(L, -1);

  return push_lvalue(L,
    gcc_jit_context_new_global(context, NULL, linkage, type, name)
  );
}

static int context_new_int(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  int value = check_int(L, 3);

  return push_rvalue(L, gcc_jit_context_new_rvalue_from_int(context, type, value));
}

static int context_new_long(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  long value = check_long(L, 3);

  return push_rvalue(L, gcc_jit_context_new_rvalue_from_long(context, type, value));
}

static int context_new_double(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  double value = (double)luaL_checknumber(L, 3);

  return push_rvalue(L, gcc_jit_context_new_rvalue_from_double(context, type, value));
}

static int context_new_null(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);

  return push_rvalue(L, gcc_jit_context_new_rvalue_from_ptr(context, type, NULL));
}

static int context_new_pointer(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);

  luaL_checktype(L, 3, LUA_TLIGHTUSERDATA);

  return push_rvalue(L, gcc_jit_context_new_rvalue_from_ptr(context, type, lua_touserdata(L, 3)));
}

static int context_new_string(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  const char *value = luaL_checkstring(L, 2);

  return push_rvalue(L, gcc_jit_context_new_string_literal(context, value));
}

static int context_new_vector(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  int count;
  gcc_jit_rvalue **values = read_rvalues(L, 3, 0, &count);

  return push_rvalue(L,
    gcc_jit_context_new_rvalue_from_vector(context, NULL, type, (size_t)count, values)
  );
}

static int context_zero(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);

  return push_rvalue(L, gcc_jit_context_zero(context, type));
}

static int context_one(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);

  return push_rvalue(L, gcc_jit_context_one(context, type));
}

static int context_new_struct_constructor(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  int field_count;
  int value_count;
  gcc_jit_field **fields = read_fields(L, 3, &field_count);
  gcc_jit_rvalue **values = read_rvalues(L, 4, 0, &value_count);

  if (field_count != value_count)
    return luaL_error(L, "field and value counts must match");

  return push_rvalue(L,
    gcc_jit_context_new_struct_constructor(context, NULL, type, (size_t)value_count, fields, values)
  );
}

static int context_new_array_constructor(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  int count;
  gcc_jit_rvalue **values = read_rvalues(L, 3, 0, &count);

  return push_rvalue(L,
    gcc_jit_context_new_array_constructor(context, NULL, type, (size_t)count, values)
  );
}

static int context_new_union_constructor(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  gcc_jit_field *field = check_field(L, 3);
  gcc_jit_rvalue *value = check_rvalue(L, 4);

  return push_rvalue(L,
    gcc_jit_context_new_union_constructor(context, NULL, type, field, value)
  );
}

static const named_value unary_operations[] = { {"-",   GCC_JIT_UNARY_OP_MINUS},
  {"~",   GCC_JIT_UNARY_OP_BITWISE_NEGATE},
  {"!",   GCC_JIT_UNARY_OP_LOGICAL_NEGATE},
  {"abs", GCC_JIT_UNARY_OP_ABS},
  {NULL, 0}
};

static int context_new_unary_op(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  enum gcc_jit_unary_op operation = (enum gcc_jit_unary_op)
    check_named(L, 2, unary_operations, "unary operator");
  gcc_jit_type *type = check_type(L, 3);
  gcc_jit_rvalue *value = check_rvalue(L, 4);

  return push_rvalue(L,
    gcc_jit_context_new_unary_op(context, NULL, operation, type, value)
  );
}

static const named_value binary_operations[] = {
  {"+",  GCC_JIT_BINARY_OP_PLUS},
  {"-",  GCC_JIT_BINARY_OP_MINUS},
  {"*",  GCC_JIT_BINARY_OP_MULT},
  {"/",  GCC_JIT_BINARY_OP_DIVIDE},
  {"%",  GCC_JIT_BINARY_OP_MODULO},
  {"&",  GCC_JIT_BINARY_OP_BITWISE_AND},
  {"^",  GCC_JIT_BINARY_OP_BITWISE_XOR},
  {"|",  GCC_JIT_BINARY_OP_BITWISE_OR},
  {"&&", GCC_JIT_BINARY_OP_LOGICAL_AND},
  {"||", GCC_JIT_BINARY_OP_LOGICAL_OR},
  {"<<", GCC_JIT_BINARY_OP_LSHIFT},
  {">>", GCC_JIT_BINARY_OP_RSHIFT},
  {NULL, 0}
};

static int context_new_binary_op(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  enum gcc_jit_binary_op operation = (enum gcc_jit_binary_op)
    check_named(L, 2, binary_operations, "binary operator");
  gcc_jit_type *type = check_type(L, 3);
  gcc_jit_rvalue *left = check_rvalue(L, 4);
  gcc_jit_rvalue *right = check_rvalue(L, 5);

  return push_rvalue(L,
    gcc_jit_context_new_binary_op(context, NULL, operation, type, left, right)
  );
}

static const named_value comparisons[] = {
  {"==", GCC_JIT_COMPARISON_EQ},
  {"!=", GCC_JIT_COMPARISON_NE},
  {"<",  GCC_JIT_COMPARISON_LT},
  {"<=", GCC_JIT_COMPARISON_LE},
  {">",  GCC_JIT_COMPARISON_GT},
  {">=", GCC_JIT_COMPARISON_GE},
  {NULL, 0}
};

static int context_new_comparison(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  enum gcc_jit_comparison comparison = (enum gcc_jit_comparison)
    check_named(L, 2, comparisons, "comparison operator");
  gcc_jit_rvalue *left = check_rvalue(L, 3);
  gcc_jit_rvalue *right = check_rvalue(L, 4);

  return push_rvalue(L,
    gcc_jit_context_new_comparison(context, NULL, comparison, left, right)
  );
}

static int context_new_call(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_function *function = check_function(L, 2);
  int count;
  gcc_jit_rvalue **arguments = read_rvalues(L, 3, 1, &count);

  return push_rvalue(L,
    gcc_jit_context_new_call(context, NULL, function, count, arguments)
  );
}

static int context_new_cast(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_rvalue *expression = check_rvalue(L, 2);
  gcc_jit_type *type = check_type(L, 3);

  return push_rvalue(L,
    gcc_jit_context_new_cast(context, NULL, expression, type)
  );
}

static int context_new_array_access(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_rvalue *pointer = check_rvalue(L, 2);
  gcc_jit_rvalue *index = check_rvalue(L, 3);

  return push_lvalue(L,
    gcc_jit_context_new_array_access(context, NULL, pointer, index)
  );
}

static int context_new_case(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_rvalue *minimum = check_rvalue(L, 2);
  gcc_jit_rvalue *maximum = check_rvalue(L, 3);
  gcc_jit_block *destination = check_block(L, 4);

  return push_case(L,
    gcc_jit_context_new_case(context, minimum, maximum, destination)
  );
}

static int context_new_function_ptr_type(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *return_type = check_type(L, 2);
  int variadic;
  int count;
  gcc_jit_type **param_types;

  /*
   * Read the optional argument before read_types pushes temporary
   * userdata onto the stack.
   */
  variadic = lua_isnoneornil(L, 4) ? 0 : check_boolean(L, 4);
  param_types = read_types(L, 3, &count);

  return push_type(L,
    gcc_jit_context_new_function_ptr_type(
      context, NULL, return_type, count, param_types, variadic
    )
  );
}

static int context_new_call_through_ptr(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_rvalue *pointer = check_rvalue(L, 2);
  int count;
  gcc_jit_rvalue **arguments = read_rvalues(L, 3, 1, &count);

  return push_rvalue(L,
    gcc_jit_context_new_call_through_ptr(
      context, NULL, pointer, count, arguments
    )
  );
}

static int context_new_sizeof(lua_State *L)
{
  gcc_jit_context *context = check_context(L, 1);
  gcc_jit_type *type = check_type(L, 2);
  gcc_jit_type *size_type = gcc_jit_context_get_type(context, GCC_JIT_TYPE_SIZE_T);
  gcc_jit_rvalue *value = gcc_jit_context_new_sizeof(context, type);
  /*
   * libgccjit currently gives gcc_jit_context_new_sizeof an int result type.
   * The C sizeof operator has type size_t, and that is generally the useful
   * type, so cast to size_t by default.
   */
  value = gcc_jit_context_new_cast(context, NULL, value, size_type);

  return push_rvalue(L, value);
}

/* ---------------------------------------------------------------------- */
/* Module constructor and options                                          */
/* ---------------------------------------------------------------------- */

static const named_value boolean_options[] = {
  {"debuginfo",           GCC_JIT_BOOL_OPTION_DEBUGINFO},
  {"dump_everything",     GCC_JIT_BOOL_OPTION_DUMP_EVERYTHING},
  {"dump_generated_code", GCC_JIT_BOOL_OPTION_DUMP_GENERATED_CODE},
  {"dump_initial_gimple", GCC_JIT_BOOL_OPTION_DUMP_INITIAL_GIMPLE},
  {"dump_initial_tree",   GCC_JIT_BOOL_OPTION_DUMP_INITIAL_TREE},
  {"dump_summary",        GCC_JIT_BOOL_OPTION_DUMP_SUMMARY},
  {"keep_intermediates",  GCC_JIT_BOOL_OPTION_KEEP_INTERMEDIATES},
  {"selfcheck_gc",        GCC_JIT_BOOL_OPTION_SELFCHECK_GC},
  {NULL, 0}
};

static void apply_options(lua_State *L, int index, gcc_jit_context *context)
{
  index = lua_absindex(L, index);
  luaL_checktype(L, index, LUA_TTABLE);

  lua_pushnil(L);
  while (lua_next(L, index)) {
    const char *name;
    int option;

    if (lua_type(L, -2) != LUA_TSTRING)
      luaL_error(L, "gccjit.new: option names must be strings");

    name = lua_tostring(L, -2);

    if (strcmp(name, "progname") == 0) {
      if (lua_type(L, -1) != LUA_TSTRING)
        luaL_error(L, "gccjit.new: invalid value for option '%s'", name);

      gcc_jit_context_set_str_option(context,
        GCC_JIT_STR_OPTION_PROGNAME, lua_tostring(L, -1)
      );
    } else if (strcmp(name, "optimization_level") == 0) {
      lua_Number level;

      if (lua_type(L, -1) != LUA_TNUMBER)
        luaL_error(L,
          "gccjit.new: optimization_level must be an integer between 0 and 3"
        );

      level = lua_tonumber(L, -1);

      if (!(level >= 0 && level <= 3) || level != (lua_Number)(int)level)
        luaL_error(L,
          "gccjit.new: optimization_level must be an integer between 0 and 3"
        );

      gcc_jit_context_set_int_option(context,
        GCC_JIT_INT_OPTION_OPTIMIZATION_LEVEL, (int)level
      );
    } else if (strcmp(name, "allow_unreachable_blocks") == 0) {
      if (lua_type(L, -1) != LUA_TBOOLEAN)
        luaL_error(L, "gccjit.new: invalid value for option '%s'", name);

      gcc_jit_context_set_bool_allow_unreachable_blocks(context,
        lua_toboolean(L, -1)
      );
    } else if (strcmp(name, "print_errors_to_stderr") == 0) {
      if (lua_type(L, -1) != LUA_TBOOLEAN)
        luaL_error(L, "gccjit.new: invalid value for option '%s'", name);

      gcc_jit_context_set_bool_print_errors_to_stderr(context,
        lua_toboolean(L, -1)
      );
    } else if (strcmp(name, "use_external_driver") == 0) {
      if (lua_type(L, -1) != LUA_TBOOLEAN)
        luaL_error(L, "gccjit.new: invalid value for option '%s'", name);

      gcc_jit_context_set_bool_use_external_driver(context,
        lua_toboolean(L, -1)
      );
    } else if (find_named(boolean_options, name, &option)) {
      if (lua_type(L, -1) != LUA_TBOOLEAN)
        luaL_error(L, "gccjit.new: invalid value for option '%s'", name);

      gcc_jit_context_set_bool_option(context,
        (enum gcc_jit_bool_option)option, lua_toboolean(L, -1)
      );
    } else {
      luaL_error(L, "gccjit.new: unknown option '%s'", name);
    }

    lua_pop(L, 1);
  }
}

static int module_new(lua_State *L)
{
  context_userdata *ud;
  bool have_options = !lua_isnoneornil(L, 1);

  luaL_checkstack(L, 4, "creating gccjit context");

  ud = lua_newuserdatauv(L, sizeof *ud, 0);
  ud->ptr = NULL;
  ud->owned = 1;
  luaL_setmetatable(L, MT_CONTEXT);

  ud->ptr = gcc_jit_context_acquire();
  if (!ud->ptr) return luaL_error(L, "failed to acquire gccjit context");

  if (have_options) apply_options(L, 1, ud->ptr);

  return 1;
}

static int module_call(lua_State *L)
{
  lua_remove(L, 1);
  return module_new(L);
}

/* ---------------------------------------------------------------------- */
/* Method tables                                                          */
/* ---------------------------------------------------------------------- */

static const luaL_Reg object_methods[] = {
  {"__index",    object_index},
  {"__tostring", object_tostring},
  {NULL, NULL}
};

static const luaL_Reg type_methods[] = {
  {"__index", type_index},
  {"__call",  type_call},
  {"aligned", type_aligned},
  {"vector",  type_vector},
  {"is_compatible_with", type_is_compatible_with},
  {NULL, NULL}
};

static const luaL_Reg struct_methods[] = {
  {"__index",    struct_index},
  {"__newindex", struct_newindex},
  {NULL, NULL}
};

static const luaL_Reg rvalue_methods[] = {
  {"__index",          rvalue_index},
  {"access_field",     rvalue_access_field},
  {"dereference_field",rvalue_dereference_field},
  {"dereference",      rvalue_dereference},
  {"cast_to",          rvalue_cast_to},
  {"at",               rvalue_at},
  {"negate",           rvalue_negate},
  {"logical_negate",   rvalue_logical_negate},
  {"eq",               rvalue_eq},
  {"ne",               rvalue_ne},
  {"lt",               rvalue_lt},
  {"le",               rvalue_le},
  {"gt",               rvalue_gt},
  {"ge",               rvalue_ge},

  /* Comparisons deliberately are not Lua comparison metamethods. */
  {"__add", rvalue_add},
  {"__sub", rvalue_subtract},
  {"__mul", rvalue_multiply},
  {"__div", rvalue_divide},
  {"__mod", rvalue_modulus},
  {"__unm", rvalue_negate},

  {"__band", rvalue_bitwise_and},
  {"__bxor", rvalue_bitwise_xor},
  {"__bor",  rvalue_bitwise_or},
  {"__shl",  rvalue_lshift},
  {"__shr",  rvalue_rshift},
  {"__bnot", rvalue_bitwise_negate},

  {"__call", rvalue_call},

  {NULL, NULL}
};

static const luaL_Reg lvalue_methods[] = {
  {"__index",                lvalue_index},
  {"access_field",           lvalue_access_field},
  {"set_initializer",        lvalue_set_initializer},
  {"set_initializer_rvalue", lvalue_set_initializer_rvalue},
  {NULL, NULL}
};

static const luaL_Reg function_methods[] = {
  {"dump_to_dot", function_dump_to_dot},
  {"new_block",   function_new_block},
  {"new_local",   function_new_local},
  {"__call",      function_call},
  {"__index",     function_index},
  {NULL, NULL}
};

static const luaL_Reg function_type_methods[] = {
  {"__index", function_type_index},
  {NULL, NULL}
};

static const luaL_Reg vector_type_methods[] = {
  {"__index", vector_type_index},
  {NULL, NULL}
};


static const luaL_Reg block_methods[] = {
  {"__index",              block_index},
  {"add_eval",             block_add_eval},
  {"assign",               block_assign},
  {"assign_op",            block_assign_op},
  {"add_comment",          block_add_comment},
  {"add_call",             block_add_call},
  {"end_with_conditional", block_end_with_conditional},
  {"end_with_jump",        block_end_with_jump},
  {"end_with_return",      block_end_with_return},
  {"end_with_switch",      block_end_with_switch},
  {NULL, NULL}
};

static const luaL_Reg result_methods[] = {
  {"__gc",             result_gc},
  {"get_code",         result_get_code},
  {"get_global",       result_get_global},
  {"get_lua_function", result_get_lua_function},
  {NULL, NULL}
};

static const luaL_Reg context_methods[] = {
  {"new_child",                 context_new_child},
  {"__close",                   context_close},
  {"__gc",                      context_close},
  {"compile",                   context_compile},
  {"dump_to_file",              context_dump_to_file},
  {"dump_reproducer_to_file",   context_dump_reproducer_to_file},
  {"add_command_line_option",   context_add_command_line_option},
  {"add_driver_option",         context_add_driver_option},
  {"get_type",                  context_get_type},
  {"get_int_type",              context_get_int_type},
  {"new_array_type",            context_new_array_type},
  {"new_field",                 context_new_field},
  {"new_bitfield",              context_new_bitfield},
  {"new_struct_type",           context_new_struct_type},
  {"new_opaque_struct_type",    context_new_opaque_struct_type},
  {"new_param",                 context_new_param},
  {"new_function",              context_new_function},
  {"get_builtin_function",      context_get_builtin_function},
  {"new_global",                context_new_global},
  {"new_int",                   context_new_int},
  {"new_long",                  context_new_long},
  {"new_double",                context_new_double},
  {"new_null",                  context_new_null},
  {"new_pointer",               context_new_pointer},
  {"new_string",                context_new_string},
  {"new_vector",                context_new_vector},
  {"zero",                      context_zero},
  {"one",                       context_one},
  {"new_struct_constructor",    context_new_struct_constructor},
  {"new_array_constructor",     context_new_array_constructor},
  {"new_union_constructor",     context_new_union_constructor},
  {"new_unary_op",              context_new_unary_op},
  {"new_binary_op",             context_new_binary_op},
  {"new_comparison",            context_new_comparison},
  {"new_call",                  context_new_call},
  {"new_cast",                  context_new_cast},
  {"new_array_access",          context_new_array_access},
  {"new_case",                  context_new_case},
  {"new_function_ptr_type",     context_new_function_ptr_type},
  {"new_call_through_ptr",      context_new_call_through_ptr},
  {"new_sizeof", context_new_sizeof},
  {NULL, NULL}
};

static const luaL_Reg module_functions[] = {
  {"new", module_new},
  {NULL, NULL}
};

/* ---------------------------------------------------------------------- */
/* Module initialization                                                  */
/* ---------------------------------------------------------------------- */

/*
 * Each public type table is its userdata metatable. This also allows the
 * embedded Lua code to define methods on gccjit.context.
 */
static void
register_metatable(lua_State *L, int module, const char *name,
                   const char *metatable, int is_object,
                   const luaL_Reg *methods)
{
  module = lua_absindex(L, module);

  luaL_newmetatable(L, metatable);

  if (is_object) {
    luaL_setfuncs(L, object_methods, 0);
  } else {
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
  }

  if (methods) luaL_setfuncs(L, methods, 0);

  lua_setfield(L, module, name);
}

static void
register_value_metatable(lua_State *L, int module, const char *name,
                         const char *metatable, int is_lvalue)
{
  module = lua_absindex(L, module);

  luaL_newmetatable(L, metatable);
  luaL_setfuncs(L, object_methods, 0);
  luaL_setfuncs(L, rvalue_methods, 0);

  if (is_lvalue) luaL_setfuncs(L, lvalue_methods, 0);

  lua_setfield(L, module, name);
}

int luaopen_luason_jit_gccjit(lua_State *L)
{
  int module;

  luaL_checkversion(L);
  luaL_checkstack(L, 16, "initializing gccjit module");

  lua_newtable(L);
  module = lua_gettop(L);
  luaL_setfuncs(L, module_functions, 0);

  lua_newtable(L);
  lua_pushcfunction(L, module_call);
  lua_setfield(L, -2, "__call");
  lua_setmetatable(L, module);

  register_metatable(L, module, "field", MT_FIELD, 1, NULL);
  register_metatable(L, module, "type", MT_TYPE, 1, type_methods);

  register_metatable(L, module, "struct", MT_STRUCT, 1, type_methods);
  luaL_getmetatable(L, MT_STRUCT);
  luaL_setfuncs(L, struct_methods, 0);
  lua_pop(L, 1);

  register_value_metatable(L, module, "rvalue", MT_RVALUE, 0);
  register_value_metatable(L, module, "lvalue", MT_LVALUE, 1);
  register_value_metatable(L, module, "param", MT_PARAM, 1);

  register_metatable(L, module, "case", MT_CASE, 1, NULL);
  register_metatable(L, module, "function", MT_FUNCTION, 1, function_methods);
  register_metatable(L, module, "block", MT_BLOCK, 1, block_methods);
  register_metatable(L, module, "result", MT_RESULT, 0, result_methods);
  register_metatable(L, module, "context", MT_CONTEXT, 0, context_methods);

  register_metatable(L, module, "function_type", MT_FUNCTION_TYPE, 0, function_type_methods);
  register_metatable( L, module, "vector_type", MT_VECTOR_TYPE, 0, vector_type_methods);

  luaL_newmetatable(L, MT_SEQUENCE);
  luaL_setfuncs(L, sequence_methods, 0);
  lua_pop(L, 1);

  lua_createtable(L, 0, 3);

  lua_pushinteger(L, gcc_jit_version_major());
  lua_setfield(L, -2, "major");

  lua_pushinteger(L, gcc_jit_version_minor());
  lua_setfield(L, -2, "minor");

  lua_pushinteger(L, gcc_jit_version_patchlevel());
  lua_setfield(L, -2, "patchlevel");

  lua_setfield(L, module, "version");

  lua_createtable(L, 0, 2);

  lua_pushinteger(L, (lua_Integer)sizeof(lua_Integer));
  lua_setfield(L, -2, "integer_size");

#if LUA_FLOAT_TYPE == LUA_FLOAT_FLOAT
  lua_pushliteral(L, "float");
#elif LUA_FLOAT_TYPE == LUA_FLOAT_DOUBLE
  lua_pushliteral(L, "double");
#elif LUA_FLOAT_TYPE == LUA_FLOAT_LONGDOUBLE
  lua_pushliteral(L, "long double");
#else
#error Unsupported Lua number type
#endif

  lua_setfield(L, -2, "number_type");
  lua_setfield(L, module, "lua_abi");

  return 1;
}

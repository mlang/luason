#define _POSIX_C_SOURCE 199309L

#include <assert.h>
#include <float.h>
#include <limits.h>
#include <math.h>
#include <time.h>
#include <stdalign.h>
#include <stdatomic.h>
#include <stdbit.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <lua.h>
#include <lauxlib.h>
#include <sndfile.h>

#define SPSC_QUEUE_DEFINE(Name, Type)                                  \
  typedef struct Name {                                               \
    _Atomic size_t head;                                              \
    _Atomic size_t tail;                                              \
    Type *items;                                                      \
    size_t capacity;                                                  \
    size_t mask;                                                      \
  } Name;                                                             \
                                                                      \
  static inline void Name##_init(                                     \
    Name *q, Type *items, size_t capacity                              \
  )                                                                   \
  {                                                                   \
    assert(capacity > 0);                                              \
    assert(stdc_has_single_bit(capacity));                          \
    assert(capacity <= SIZE_MAX / 2);                                 \
                                                                      \
    atomic_init(&q->head, 0);                                         \
    atomic_init(&q->tail, 0);                                         \
    q->items = items;                                                 \
    q->capacity = capacity;                                           \
    q->mask = capacity - 1;                                            \
  }                                                                   \
                                                                      \
  static inline bool Name##_try_push(Name *q, Type value)              \
  {                                                                   \
    size_t tail = atomic_load_explicit(&q->tail, memory_order_relaxed); \
    size_t head = atomic_load_explicit(&q->head, memory_order_acquire); \
                                                                      \
    if (tail - head == q->capacity) return false; /* full */            \
                                                                      \
    q->items[tail & q->mask] = value;                                  \
                                                                      \
    atomic_store_explicit(&q->tail, tail + 1, memory_order_release);    \
    return true;                                                      \
  }                                                                   \
                                                                      \
  static inline bool Name##_try_pop(Name *q, Type *out)                \
  {                                                                   \
    size_t head = atomic_load_explicit(&q->head, memory_order_relaxed); \
    size_t tail = atomic_load_explicit(&q->tail, memory_order_acquire); \
                                                                      \
    if (head == tail) return false; /* empty */                        \
                                                                      \
    *out = q->items[head & q->mask];                                   \
                                                                      \
    atomic_store_explicit(&q->head, head + 1, memory_order_release);    \
    return true;                                                      \
  }

static double monotonic_time()
{
  struct timespec ts;
#if defined(TIME_MONOTONIC)
  timespec_get(&ts, TIME_MONOTONIC);
#elif defined(__linux__) && defined(CLOCK_MONOTONIC)
  clock_gettime(CLOCK_MONOTONIC, &ts);
#else
# error "No monotonic clock available on this platform"
#endif

  return (double)ts.tv_sec + (double)ts.tv_nsec / 1.0e9;
}

#define DSP_MT "dsp.dsp"

typedef enum {
  MSG_ADD_GROUP,
  MSG_ADD_SYNTH,
  MSG_REMOVE,
  MSG_SET_CONTROL,
  MSG_INSTALL_BUFFER, MSG_FREE_BUFFER,
  MSG_STATUS
} message_type;

typedef enum { APPEND, PREPEND, BEFORE, AFTER } placement_type;

typedef uint64_t node_id;
#define NODE_ROOT_ID ((node_id)0)

static node_id check_node_id_value(lua_State *L, int index)
{
  lua_Integer v = luaL_checkinteger(L, index);

  if (v < 0) luaL_error(L, "expected non-negative integer");

  return (node_id)v;
}

static bool get_node_id_field(lua_State *L, int table, const char *field, node_id *out)
{
  lua_getfield(L, table, field);

  if (lua_isnil(L, -1)) {
    lua_pop(L, 1);
    return false;
  }

  *out = check_node_id_value(L, -1);
  lua_pop(L, 1);
  return true;
}

static node_id check_node_id_field(lua_State *L, int table, const char *field)
{
  node_id value;

  if (!get_node_id_field(L, table, field, &value))
    luaL_error(L, "missing required field '%s'", field);

  return value;
}

static void check_target(lua_State *L,
  int table, placement_type *placement, node_id *target
)
{
  unsigned found = 0;
  node_id value;

  if (get_node_id_field(L, table, "append_to", &value)) {
    *placement = APPEND;
    *target = value;
    found++;
  }

  if (get_node_id_field(L, table, "prepend_to", &value)) {
    *placement = PREPEND;
    *target = value;
    found++;
  }

  if (get_node_id_field(L, table, "before", &value)) {
    *placement = BEFORE;
    *target = value;
    found++;
  }

  if (get_node_id_field(L, table, "after", &value)) {
    *placement = AFTER;
    *target = value;
    found++;
  }

  if (found == 0)
    luaL_error(L, "message needs one of append_to, prepend_to, before, after");

  if (found > 1)
    luaL_error(L, "message has multiple placement fields");
}

typedef uint32_t control_id;

#define CONTROL_NONE ((control_id)0)

enum {
  DSP_UV_SYNTHS = 1,
  DSP_UV_CONTROL_NAME_TO_ID = 2,
  DSP_UV_NEXT_CONTROL_ID = 3,
  DSP_UV_INSTANCE_REFS = 4,

  DSP_UV_COUNT = 4
};

static control_id control_id_for(
  lua_State *L, int dsp_index, int string_index, bool create
)
{
  dsp_index = lua_absindex(L, dsp_index);
  string_index = lua_absindex(L, string_index);

  luaL_checkudata(L, dsp_index, DSP_MT);
  luaL_checktype(L, string_index, LUA_TSTRING);

  int top = lua_gettop(L);

  /*
   * Look up existing id:
   *
   *   control_name_to_id[string] -> integer id
   */
  if (lua_getiuservalue(L, dsp_index, DSP_UV_CONTROL_NAME_TO_ID) != LUA_TTABLE)
    luaL_error(L, "corrupt DSP control-name intern table");

  int name_to_id = lua_absindex(L, -1);

  lua_pushvalue(L, string_index);

  if (lua_rawget(L, name_to_id) != LUA_TNIL) {
    if (!lua_isinteger(L, -1))
      luaL_error(L, "corrupt interned control-name id");

    lua_Integer existing = lua_tointeger(L, -1);

    if (existing <= 0 ||
        (uintmax_t)existing > (uintmax_t)UINT32_MAX)
      luaL_error(L, "corrupt interned control-name id");

    lua_settop(L, top);
    return (control_id)existing;
  }

  lua_pop(L, 1); /* nil */

  if (!create) {
    lua_settop(L, top);
    return CONTROL_NONE;
  }

  /*
   * Allocate a new id.
   */
  if (lua_getiuservalue(L, dsp_index, DSP_UV_NEXT_CONTROL_ID) != LUA_TNUMBER)
    luaL_error(L, "corrupt DSP control-name id counter");

  if (!lua_isinteger(L, -1))
    luaL_error(L, "corrupt DSP control-name id counter");

  lua_Integer next = lua_tointeger(L, -1);
  lua_pop(L, 1);

  /*
   * 0 is reserved.
   *
   * Also avoid overflowing Lua's integer when storing next + 1.
   */
  if (next <= 0 ||
      next == LUA_MAXINTEGER ||
      (uintmax_t)next > (uintmax_t)UINT32_MAX)
    luaL_error(L, "too many interned control names");

  control_id id = (control_id)next;

  /*
   * control_name_to_id[string] = id
   *
   * The string key is strongly held by the Lua table, so no extra ref or
   * reverse table is needed.
   */
  lua_pushvalue(L, string_index);
  lua_pushinteger(L, (lua_Integer)id);
  lua_rawset(L, name_to_id);

  /*
   * next_control_id = next + 1
   */
  lua_pushinteger(L, next + 1);
  lua_setiuservalue(L, dsp_index, DSP_UV_NEXT_CONTROL_ID);

  lua_settop(L, top);
  return id;
}

typedef struct {
  control_id id;
  size_t offset;
  size_t size;
  bool creation_only;
} control_descriptor;

typedef void (*synth_state_init_fn)(
  void *state, const float *controls
);

/* JIT ABI. Samples are planar: samples[channel * frames + frame]. */
typedef struct {
  float *samples;       /* NULL means empty slot */
  size_t frames;
  size_t channels;
  size_t sample_rate;
} dsp_audio_buffer;

typedef uint32_t synth_process_result;

enum { SYNTH_PROCESS_CONTINUE = 0, SYNTH_PROCESS_REMOVE = 1 };

typedef uint64_t bus_generation_t;

typedef synth_process_result (*synth_process_fn)(
  void *state, const float *controls,
  float *audio_bus,
  bus_generation_t *bus_generation,
  bus_generation_t block_generation,
  const float *zero_bus,
  const dsp_audio_buffer *buffers
);

typedef synth_process_result (*synth_process_range_fn)(
  void *state, const float *controls,
  float *audio_bus,
  bus_generation_t *bus_generation,
  bus_generation_t block_generation,
  const float *zero_bus,
  const dsp_audio_buffer *buffers,
  size_t offset, size_t count
);

typedef struct {
  void *state;
  synth_process_fn process;
  synth_process_range_fn process_range;

  float *controls;
  size_t control_count;

  const control_descriptor *control_descriptors;
  size_t control_descriptor_count;

  /* Ref to the packet anchoring this instance, or LUA_NOREF offline. */
  int ref;
} synth_instance;

static const control_descriptor *find_control(
  const synth_instance *instance, control_id id
)
{
  for (size_t i = 0; i < instance->control_descriptor_count; ++i) {
    const control_descriptor *control = &instance->control_descriptors[i];

    if (control->id == id) return control;
  }

  return NULL;
}

typedef struct {
  uint64_t request_id;
  message_type type;

  /*
   * Ref to retire immediately after dispatch, or LUA_NOREF.
   * For add_synth and install_buffer the instance or slot owns the
   * packet ref instead. Offline packets are retained by the score.
   */
  int dispatch_ref;
} packet_header;

typedef struct {
  double when;
  uint64_t sequence;
  const packet_header *packet;
} scheduled_packet;

SPSC_QUEUE_DEFINE(incoming_queue, scheduled_packet)

static inline bool scheduled_before(scheduled_packet a, scheduled_packet b)
{
  if (a.when != b.when) return a.when < b.when;
  return a.sequence < b.sequence;
}

static void pending_push(
  scheduled_packet *heap, size_t *count, scheduled_packet entry
)
{
  size_t child = (*count)++;

  while (child != 0) {
    size_t parent = (child - 1) / 2;

    if (!scheduled_before(entry, heap[parent])) break;

    heap[child] = heap[parent];
    child = parent;
  }

  heap[child] = entry;
}

static scheduled_packet pending_pop(scheduled_packet *heap, size_t *count)
{
  assert(*count != 0);

  scheduled_packet result = heap[0];
  size_t n = --*count;

  if (n == 0) return result;

  scheduled_packet value = heap[n];
  size_t parent = 0;

  while (parent < n / 2) {
    size_t child = 2 * parent + 1;
    size_t right = child + 1;

    if (right < n && scheduled_before(heap[right], heap[child]))
      child = right;

    if (!scheduled_before(heap[child], value)) break;

    heap[parent] = heap[child];
    parent = child;
  }

  heap[parent] = value;
  return result;
}


/* The header is always the first member. Status uses just the header. */
typedef struct {
  packet_header header;
  node_id id, target;
  placement_type placement;
} packet_add_group;

typedef struct {
  packet_header header;
  node_id id, target;
  placement_type placement;
  synth_instance *instance;
} packet_add_synth;

typedef struct {
  packet_header header;
  node_id id;
} packet_remove;

typedef struct {
  packet_header header;
  node_id target;
  control_id control;
  size_t count;
  float values[];
} packet_set_control;

typedef struct {
  packet_header header;
  size_t slot;
  dsp_audio_buffer view;
  int ref;
} packet_install_buffer;

typedef struct {
  packet_header header;
  size_t slot;
} packet_free_buffer;

/* Used only for alignof, never as packet storage or as a packet size. */
typedef union {
  packet_header status;
  packet_add_group add_group;
  packet_add_synth add_synth;
  packet_remove remove;
  packet_set_control set_control;
  packet_install_buffer install_buffer;
  packet_free_buffer free_buffer;
} packet_alignment;

SPSC_QUEUE_DEFINE(ref_queue, int)

typedef enum {
  DSP_EVENT_NODE_ADDED,
  DSP_EVENT_NODE_REMOVED,
  DSP_EVENT_COMMAND_DONE,
  DSP_EVENT_COMMAND_FAILED,
  DSP_EVENT_SYNTH_REPLY,
  DSP_EVENT_STATUS,
  DSP_EVENT_QUEUE_OVERFLOW
} dsp_event_type;

#define DSP_EVENT_REPLY_VALUE_CAPACITY 8

enum {
  DSP_EVENT_FAILURE_REJECTED
};

typedef struct {
  dsp_event_type type;

  /*
   * Assigned by the language thread when sending a command.
   * Zero can mean "unsolicited event".
   */
  uint64_t request_id;

  node_id node;

  union {
    struct {
      uint32_t reply_id;
      uint32_t value_count;
      float values[DSP_EVENT_REPLY_VALUE_CAPACITY];
    } synth_reply;

    struct {
      double cpu_percent;
      size_t group_count;
      size_t synth_count;
    } status;

    struct {
      uint32_t reason;
    } failed;
  } as;
} dsp_event;

SPSC_QUEUE_DEFINE(event_queue, dsp_event)

typedef uint32_t node_index;

#define NODE_NONE UINT32_MAX

typedef enum { NODE_GROUP, NODE_SYNTH } node_kind;
typedef struct { node_index first, last; } node_group;
typedef struct { synth_instance *instance; } node_synth;
typedef union { node_group group; node_synth synth; } node_payload;

typedef struct {
  node_id id;
  bool used;

  node_index parent, prev, next;

  node_kind kind;

  node_payload as;
} node;

typedef struct {
  node *nodes;
  size_t capacity;
  node_index free;
} node_tree;

static void node_tree_clear_node(node *n)
{
  n->id = 0;
  n->used = false;

  n->parent = NODE_NONE;
  n->prev = NODE_NONE;
  n->next = NODE_NONE;

  n->kind = NODE_GROUP;
  n->as.group.first = NODE_NONE;
  n->as.group.last = NODE_NONE;
}

static void node_tree_init(node_tree *t, node *nodes, size_t capacity)
{
  assert(capacity > 0);
  assert((uintmax_t)capacity <= (uintmax_t)UINT32_MAX);

  t->nodes = nodes;
  t->capacity = capacity;

  for (size_t i = 0; i < capacity; ++i) node_tree_clear_node(&t->nodes[i]);

  /*
   * Node 0 is the permanent root group.
   * node_tree_clear_node already initialized its links and payload.
   */
  t->nodes[0].id = NODE_ROOT_ID;
  t->nodes[0].used = true;

  /*
   * Build free list from nodes 1 .. capacity - 1.
   */
  t->free = NODE_NONE;

  for (size_t i = capacity; i > 1;) {
    --i;
    t->nodes[i].next = t->free;
    t->free = i;
  }
}

static node_index node_tree_find(const node_tree *t, node_id id)
{
  for (size_t i = 0; i < t->capacity; ++i)
    if (t->nodes[i].used && t->nodes[i].id == id)
      return i;

  return NODE_NONE;
}

static bool node_tree_is_group(const node_tree *t, node_index index)
{
  return index != NODE_NONE &&
         t->nodes[index].used &&
         t->nodes[index].kind == NODE_GROUP;
}

static bool node_tree_insert_node(node_tree *t,
  node_id id, node_kind kind, node_payload payload,
  placement_type placement, node_id target
)
{
  if (t->free == NODE_NONE) return false;
  if (node_tree_find(t, id) != NODE_NONE) return false;

  node_index target_index = node_tree_find(t, target);

  if (target_index == NODE_NONE) return false;

  node_index parent = NODE_NONE, left = NODE_NONE, right = NODE_NONE;

  switch (placement) {
  case PREPEND:
  case APPEND: {
    if (!node_tree_is_group(t, target_index)) return false;

    node_group *target_group = &t->nodes[target_index].as.group;

    parent = target_index;

    if (placement == PREPEND) right = target_group->first;
    else left = target_group->last;

    break;
  }

  case BEFORE:
  case AFTER:
    if (target_index == 0) return false;

    parent = t->nodes[target_index].parent;

    if (parent == NODE_NONE || !node_tree_is_group(t, parent)) return false;

    if (placement == BEFORE) {
      left = t->nodes[target_index].prev;
      right = target_index;
    } else {
      left = target_index;
      right = t->nodes[target_index].next;
    }

    break;

  default:
    return false;
  }

  node_index slot = t->free;
  t->free = t->nodes[slot].next;

  node *n = &t->nodes[slot];

  n->id = id;
  n->used = true;
  n->parent = parent;
  n->prev = left;
  n->next = right;
  n->kind = kind;
  n->as = payload;

  node_group *parent_group = &t->nodes[parent].as.group;

  if (left != NODE_NONE) t->nodes[left].next = slot;
  else parent_group->first = slot;

  if (right != NODE_NONE) t->nodes[right].prev = slot;
  else parent_group->last = slot;

  return true;
}

static void node_tree_unlink(node_tree *t, node_index index)
{
  node *n = &t->nodes[index];

  assert(index != 0);
  assert(n->parent != NODE_NONE);
  assert(t->nodes[n->parent].kind == NODE_GROUP);

  node_group *parent_group = &t->nodes[n->parent].as.group;

  if (n->prev != NODE_NONE) t->nodes[n->prev].next = n->next;
  else parent_group->first = n->next;

  if (n->next != NODE_NONE) t->nodes[n->next].prev = n->prev;
  else parent_group->last = n->prev;
}

static void node_tree_release(node_tree *t, node_index index)
{
  node_tree_clear_node(&t->nodes[index]);

  t->nodes[index].next = t->free;
  t->free = index;
}

typedef struct {
  incoming_queue incoming;

  scheduled_packet *pending;
  size_t pending_size;
  size_t pending_capacity;
  uint64_t next_sequence;

  node_tree nodes;
  ref_queue unref;
  event_queue event;
  uint64_t last_request_id;  /* Lua-thread owned */
  _Atomic uint64_t dropped_events;
  size_t frames_per_block;
  size_t sample_rate;

  /* Audio-thread owned after initialization. */
  double last_cpu_percent;
  size_t group_count;  /* Excludes the permanent root. */
  size_t synth_count;

  size_t audio_bus_channels;
  float *audio_bus;
  bus_generation_t *bus_generation;
  bus_generation_t block_generation;
  const float *zero_bus;

  size_t buffer_capacity;
  dsp_audio_buffer *buffers;  /* Passed to generated code */
  int *buffer_refs;           /* Never passed to generated code */
} dsp;

static void dsp_publish_event(dsp *sp, dsp_event event)
{
  /*
   * The audio thread must never block. A failed push is reported later
   * as a queue_overflow event by dsp_poll().
   */
  if (!event_queue_try_push(&sp->event, event)) {
    atomic_fetch_add_explicit(
      &sp->dropped_events,
      1,
      memory_order_relaxed
    );
  }
}

static void dsp_publish_node_event(
  dsp *sp, dsp_event_type type, node_id id
)
{
  dsp_publish_event(sp, (dsp_event){
    .type = type,
    .request_id = 0,
    .node = id,
  });
}

static void dsp_publish_command_result(
  dsp *sp, uint64_t request_id, bool applied
)
{
  if (request_id == 0) return;

  dsp_event event = {
    .type = applied ? DSP_EVENT_COMMAND_DONE : DSP_EVENT_COMMAND_FAILED,
    .request_id = request_id,
  };

  if (!applied) event.as.failed.reason = DSP_EVENT_FAILURE_REJECTED;

  dsp_publish_event(sp, event);
}

static bool dsp_remove_node(dsp *sp, node_index subtree)
{
  node_tree *tree = &sp->nodes;
  if (subtree == NODE_NONE || subtree == 0) return false;

  node_index current = subtree;

  for (;;) {
    node *n = &tree->nodes[current];

    /*
     * Descend until we reach a leaf.
     */
    if (n->kind == NODE_GROUP && n->as.group.first != NODE_NONE) {
      current = n->as.group.first;
      continue;
    }

    node_index parent = n->parent;
    bool finished = current == subtree;
    node_id removed_id = n->id;

    /* Save the instance-table reference before releasing the node. */
    int ref = LUA_NOREF;

    if (n->kind == NODE_SYNTH && n->as.synth.instance != NULL)
      ref = n->as.synth.instance->ref;

    node_tree_unlink(tree, current);
    if (n->kind == NODE_SYNTH) {
      assert(sp->synth_count != 0);
      --sp->synth_count;
    } else {
      assert(sp->group_count != 0);
      --sp->group_count;
    }
    node_tree_release(tree, current);
    dsp_publish_node_event(sp, DSP_EVENT_NODE_REMOVED, removed_id);

    /*
     * Publish the reference only after the node no longer points at
     * the instance. Once queued, the Lua thread may immediately free
     * the userdata.
     *
     * If the queue is full, intentionally leak the reference
     * rather than delay the scheduled removal.
     */
    if (ref != LUA_NOREF && ref != LUA_REFNIL)
      (void)ref_queue_try_push(&sp->unref, ref);

    if (finished) return true;

    current = parent;
  }
}

static void dsp_replace_buffer(
  dsp *sp, size_t slot, dsp_audio_buffer view, int ref
)
{
  assert(slot < sp->buffer_capacity);

  int old_ref = sp->buffer_refs[slot];

  sp->buffers[slot] = view;
  sp->buffer_refs[slot] = ref;

  if (old_ref != LUA_NOREF && old_ref != LUA_REFNIL)
    (void)ref_queue_try_push(&sp->unref, old_ref);
}

static void drain_incoming(dsp *sp)
{
  scheduled_packet entry;

  while (sp->pending_size < sp->pending_capacity &&
         incoming_queue_try_pop(&sp->incoming, &entry))
    pending_push(sp->pending, &sp->pending_size, entry);
}

static node_index node_tree_next(const node_tree *tree, node_index current)
{
  const node *n = &tree->nodes[current];

  if (n->kind == NODE_GROUP && n->as.group.first != NODE_NONE)
    return n->as.group.first;

  while (current != 0) {
    n = &tree->nodes[current];

    if (n->next != NODE_NONE) return n->next;

    current = n->parent;
  }

  return NODE_NONE;
}

static bool synth_apply_set(
  synth_instance *instance, const packet_set_control *cmd
)
{
  const control_descriptor *d = find_control(instance, cmd->control);

  if (d == NULL || d->creation_only) return false;

  assert(d->offset <= instance->control_count);
  assert(d->size <= instance->control_count - d->offset);

  /* Preserve the existing behavior: an oversized set writes its prefix. */
  size_t n = cmd->count < d->size ? cmd->count : d->size;
  memcpy(instance->controls + d->offset, cmd->values, n * sizeof(float));
  return n == cmd->count;
}

static bool apply_set_packet(dsp *sp, const packet_set_control *cmd)
{

  node_tree *t = &sp->nodes;
  node_index target = node_tree_find(t, cmd->target);

  if (target == NODE_NONE) return false;

  node *root = &t->nodes[target];

  if (root->kind == NODE_SYNTH)
    return synth_apply_set(root->as.synth.instance, cmd);

  /*
   * Find the node immediately after the target subtree. Walk until
   * that sentinel, not through the target group's following siblings.
   */
  node_index ancestor = target;
  while (ancestor != 0 && t->nodes[ancestor].next == NODE_NONE)
    ancestor = t->nodes[ancestor].parent;

  node_index stop = ancestor == 0 ? NODE_NONE : t->nodes[ancestor].next;
  node_index current = root->as.group.first;

  while (current != NODE_NONE && current != stop) {
    node *n = &t->nodes[current];

    if (n->kind == NODE_SYNTH)
      (void)synth_apply_set(n->as.synth.instance, cmd);

    current = node_tree_next(t, current);
  }

  return true;
}

static bool apply_packet(dsp *sp, const packet_header *packet)
{
  switch (packet->type) {
  case MSG_ADD_GROUP: {
    const packet_add_group *p = (const packet_add_group *)packet;
    node_payload payload = {
      .group = { .first = NODE_NONE, .last = NODE_NONE }
    };

    if (!node_tree_insert_node(
          &sp->nodes, p->id, NODE_GROUP, payload, p->placement, p->target))
      return false;

    ++sp->group_count;
    dsp_publish_node_event(sp, DSP_EVENT_NODE_ADDED, p->id);
    return true;
  }

  case MSG_ADD_SYNTH: {
    const packet_add_synth *p = (const packet_add_synth *)packet;
    node_payload payload = { .synth = { .instance = p->instance } };

    if (!node_tree_insert_node(
          &sp->nodes, p->id, NODE_SYNTH, payload, p->placement, p->target)) {
      int ref = p->instance->ref;
      if (ref != LUA_NOREF && ref != LUA_REFNIL)
        (void)ref_queue_try_push(&sp->unref, ref);
      return false;
    }

    ++sp->synth_count;
    dsp_publish_node_event(sp, DSP_EVENT_NODE_ADDED, p->id);
    return true;
  }

  case MSG_REMOVE: {
    const packet_remove *p = (const packet_remove *)packet;
    return dsp_remove_node(sp, node_tree_find(&sp->nodes, p->id));
  }

  case MSG_SET_CONTROL:
    return apply_set_packet(sp, (const packet_set_control *)packet);

  case MSG_INSTALL_BUFFER: {
    const packet_install_buffer *p = (const packet_install_buffer *)packet;
    dsp_replace_buffer(sp, p->slot, p->view, p->ref);
    return true;
  }

  case MSG_FREE_BUFFER: {
    const packet_free_buffer *p = (const packet_free_buffer *)packet;
    dsp_replace_buffer(sp, p->slot, (dsp_audio_buffer){0}, LUA_NOREF);
    return true;
  }

  case MSG_STATUS:
    dsp_publish_event(sp, (dsp_event){
      .type = DSP_EVENT_STATUS,
      .request_id = packet->request_id,
      .as.status = {
        .cpu_percent = sp->last_cpu_percent,
        .group_count = sp->group_count,
        .synth_count = sp->synth_count,
      },
    });
    return true;

  default:
    return false;
  }
}

static void dispatch_scheduled(dsp *sp, scheduled_packet entry)
{
  /*
   * A rejected add_synth can retire its packet inside apply_packet.
   * Save everything we will need before calling it.
   */
  const packet_header h = *entry.packet;
  bool applied = apply_packet(sp, entry.packet);

  if (h.dispatch_ref != LUA_NOREF)
    (void)ref_queue_try_push(&sp->unref, h.dispatch_ref);

  dsp_publish_command_result(sp, h.request_id, applied);
}

static void dsp_begin_audio_block(dsp *sp)
{
  ++sp->block_generation;

  /*
   * Avoid old generation values becoming valid after wraparound.
   * With uint64_t this is practically unreachable, but inexpensive
   * to handle correctly.
   */
  if (sp->block_generation == 0) {
    memset(sp->bus_generation, 0, sp->audio_bus_channels * sizeof(bus_generation_t));

    sp->block_generation = 1;
  }
}

static void render(
  dsp *sp, double now,
  float *output, const float *input,
  size_t sample_rate, size_t frame_count,
  size_t output_channels, size_t input_channels
)
{
  const size_t stride = sp->frames_per_block;
  size_t processed = 0;

  drain_incoming(sp);

  while (processed < frame_count) {
    size_t count = frame_count - processed;
    if (count > stride) count = stride;

    dsp_begin_audio_block(sp);

    /* Input buses follow the output buses. */
    if (input != NULL)
      for (size_t channel = 0; channel < input_channels; ++channel) {
        size_t bus_index = output_channels + channel;
        float *bus = sp->audio_bus + bus_index * stride;

        for (size_t frame = 0; frame < count; ++frame)
          bus[frame] = input[frame * input_channels + channel];

        /* if (count < stride) memset(bus + count, 0, (stride - count) * sizeof(float)); */

        sp->bus_generation[bus_index] = sp->block_generation;
      }

    size_t offset = 0;

    while (offset < count) {
      size_t next_offset = count;

      while (sp->pending_size != 0) {
        /* Sample position relative to this chunk. */
        double position = (sp->pending[0].when - now) * (double)sample_rate - (double)processed;

        if (position >= (double)count) break; /* Outside this chunk. */

        if (position > (double)offset) {
          next_offset = (size_t)ceil(position);
          break;
        }

        scheduled_packet entry = pending_pop(sp->pending, &sp->pending_size);
        dispatch_scheduled(sp, entry);
      }

      const size_t span = next_offset - offset;
      const bool full_block = offset == 0 && span == stride;

      node_tree *tree = &sp->nodes;
      node_index current = tree->nodes[0].as.group.first;

      while (current != NODE_NONE) {
        node *n = &tree->nodes[current];

        /*
         * Compute this before processing/removal.
         * Safe because the only supported mutation is removing this synth.
         */
        node_index next = node_tree_next(tree, current);

        if (n->kind == NODE_SYNTH) {
          synth_instance *instance = n->as.synth.instance;
          synth_process_result result;

          if (full_block) {
            result = instance->process(
              instance->state, instance->controls,
              sp->audio_bus, sp->bus_generation, sp->block_generation,
              sp->zero_bus,
	      sp->buffers
            );
          } else {
            result = instance->process_range(
              instance->state, instance->controls,
	      sp->audio_bus, sp->bus_generation, sp->block_generation,
              sp->zero_bus,
	      sp->buffers,
              offset, span
            );
          }

          switch (result) {
          case SYNTH_PROCESS_CONTINUE:
            break;

          case SYNTH_PROCESS_REMOVE:
            dsp_remove_node(sp, current);
            break;

          default:
            /* Unknown result: leave the tree unchanged. */
            break;
          }
        }

        current = next;
      }

      offset = next_offset;
    }

    for (size_t channel = 0; channel < output_channels; ++channel) {
      const float *bus = sp->bus_generation[channel] == sp->block_generation
                       ? sp->audio_bus + channel * stride
                       : sp->zero_bus;

      for (size_t frame = 0; frame < count; ++frame)
        output[frame * output_channels + channel] = bus[frame];
    }

    output += count * output_channels;

    if (input != NULL) input += count * input_channels;

    processed += count;
  }
}

static void data_callback(
  float *output, const float *input,
  size_t sample_rate, size_t frame_count,
  size_t output_channels, size_t input_channels,
  void *data
)
{
  dsp *sp = data;
  const double start = monotonic_time();

  render(
    sp, start, output, input, sample_rate, frame_count,
    output_channels, input_channels
  );

  if (frame_count != 0 && sample_rate != 0) {
    const double elapsed = monotonic_time() - start;
    sp->last_cpu_percent =
      100.0 * elapsed * (double)sample_rate / (double)frame_count;
  }
}

static void drain_unref(lua_State *L, dsp *sp, int dsp_index)
{
  dsp_index = lua_absindex(L, dsp_index);

  if (lua_getiuservalue(L, dsp_index, DSP_UV_INSTANCE_REFS) != LUA_TTABLE) {
    /*
     * Avoid raising from __gc. Normally this cannot happen because the
     * uservalue is initialized by dsp_new.
     */
    lua_pop(L, 1);
    return;
  }

  int refs = lua_absindex(L, -1);
  int ref;

  while (ref_queue_try_pop(&sp->unref, &ref))
    luaL_unref(L, refs, ref);

  lua_pop(L, 1);
}

static int dsp_gc(lua_State *L)
{
  dsp *sp = luaL_checkudata(L, 1, DSP_MT);
  drain_unref(L, sp, 1);
  return 0;
}

typedef struct {
  size_t state_size;
  synth_state_init_fn state_init;
  synth_process_fn process;
  synth_process_range_fn process_range;

  const control_descriptor *control_descriptors;
  size_t control_descriptor_count;
  const float *control_defaults;
  size_t control_count;
} compiled_synth;

/*
 * Append an aligned array to an allocation layout.
 *
 * *size is the current allocation size.
 * The return value is the array's offset from the allocation base.
 *
 * The allocation base must itself satisfy the requested alignment.
 */
static size_t layout_array(lua_State *L,
  size_t *size, size_t alignment, size_t count, size_t element_size
)
{
  assert(alignment > 0);
  assert(element_size > 0);

  const size_t remainder = *size % alignment;
  const size_t padding = remainder == 0 ? 0 : alignment - remainder;

  if (*size > SIZE_MAX - padding) luaL_error(L, "allocation is too large");

  const size_t offset = *size + padding;

  if (count > (SIZE_MAX - offset) / element_size)
    luaL_error(L, "allocation is too large");

  *size = offset + count * element_size;

  return offset;
}

/* Allow the concrete packet to start aligned inside Lua userdata. */
static size_t packet_backing_size(lua_State *L, size_t bytes)
{
  const size_t slack = alignof(packet_alignment) - 1;

  if (bytes > SIZE_MAX - slack)
    luaL_error(L, "packet storage is too large");

  return bytes + slack;
}

static unsigned char *packet_aligned_start(void *backing)
{
  unsigned char *p = backing;
  const size_t alignment = alignof(packet_alignment);
  const size_t remainder = (uintptr_t)p % alignment;

  return remainder == 0 ? p : p + (alignment - remainder);
}

static size_t check_control_size(lua_State *L, int index, const char *what)
{
  lua_Integer value = luaL_checkinteger(L, index);

  if (value < 0 || (uintmax_t)value > (uintmax_t)SIZE_MAX)
    luaL_error(L, "invalid control %s", what);

  return (size_t)value;
}

static void check_control_descriptor(
  lua_State *L, int descriptor,
  size_t *offset_out, size_t *size_out, bool *creation_only_out
)
{
  descriptor = lua_absindex(L, descriptor);
  luaL_checktype(L, descriptor, LUA_TTABLE);

  lua_pushliteral(L, "offset");
  lua_rawget(L, descriptor);

  if (lua_isnil(L, -1))
    luaL_error(L, "control descriptor is missing 'offset'");

  size_t offset = check_control_size(L, -1, "offset");
  lua_pop(L, 1);

  size_t size = lua_rawlen(L, descriptor);

  if (size == 0)
    luaL_error(L, "control must have at least one default value");

  /*
   * lua_rawgeti takes a lua_Integer index.
   */
  if ((uintmax_t)size > (uintmax_t)LUA_MAXINTEGER)
    luaL_error(L, "control has too many default values");

  if (offset > SIZE_MAX - size)
    luaL_error(L, "control range is too large");

  size_t end = offset + size;

  if (end > SIZE_MAX / sizeof(float))
    luaL_error(L, "control storage is too large");

  lua_pushliteral(L, "creation_only");
  lua_rawget(L, descriptor);

  bool creation_only = false;

  if (!lua_isnil(L, -1)) {
    luaL_checktype(L, -1, LUA_TBOOLEAN);
    creation_only = lua_toboolean(L, -1) != 0;
  }

  lua_pop(L, 1);

  *offset_out = offset;
  *size_out = size;
  *creation_only_out = creation_only;
}

static compiled_synth *new_compiled_synth(
  lua_State *L, int dsp_index, int control_names
)
{
  dsp_index = lua_absindex(L, dsp_index);

  bool has_control_descriptors = !lua_isnoneornil(L, control_names);

  if (has_control_descriptors) {
    control_names = lua_absindex(L, control_names);
    luaL_checktype(L, control_names, LUA_TTABLE);
  }

  size_t control_descriptor_count = 0, control_count = 0;

  /*
   * First pass: validate descriptor layouts and determine allocation
   * sizes.
   */
  if (has_control_descriptors) {
    lua_pushnil(L);

    while (lua_next(L, control_names) != 0) {
      luaL_checktype(L, -2, LUA_TSTRING);
      luaL_checktype(L, -1, LUA_TTABLE);

      size_t offset, size;
      bool creation_only;
      check_control_descriptor(L, -1, &offset, &size, &creation_only);

      if (control_descriptor_count == SIZE_MAX)
        luaL_error(L, "too many control names");

      ++control_descriptor_count;

      size_t end = offset + size;

      if (end > control_count) control_count = end;

      lua_pop(L, 1); /* descriptor; retain key */
    }
  }

  size_t alloc_size = sizeof(compiled_synth);

  size_t control_descriptors_offset = layout_array(
    L, &alloc_size,
    alignof(control_descriptor), control_descriptor_count, sizeof(control_descriptor)
  );

  size_t defaults_offset = layout_array(
    L, &alloc_size, alignof(float), control_count, sizeof(float)
  );

  compiled_synth *synth = lua_newuserdatauv(L, alloc_size, 1);

  *synth = (compiled_synth){0};

  unsigned char *base = (unsigned char *)synth;

  control_descriptor *control_descriptors = (control_descriptor *)(base + control_descriptors_offset);
  float *defaults = (float *)(base + defaults_offset);

  synth->control_descriptors = control_descriptor_count != 0 ? control_descriptors : NULL;
  synth->control_descriptor_count = control_descriptor_count;
  synth->control_defaults = control_count != 0 ? defaults : NULL;
  synth->control_count = control_count;

  /*
   * Control slots not covered by any named control default to zero.
   */
  if (control_count != 0)
    memset(defaults, 0, control_count * sizeof(float));

  /*
   * Second pass: intern names and copy default values.
   */
  size_t index = 0;

  if (has_control_descriptors) {
    lua_pushnil(L);

    while (lua_next(L, control_names) != 0) {
      int name_index = lua_absindex(L, -2);
      int descriptor = lua_absindex(L, -1);

      control_id id = control_id_for(L, dsp_index, name_index, true);

      size_t offset, size;
      bool creation_only;
      check_control_descriptor(L, descriptor, &offset, &size, &creation_only);

      /*
       * Reject overlapping named ranges. Otherwise overlapping defaults
       * would depend on lua_next iteration order.
       *
       * Remove this check if overlapping controls are intentional, but
       * then their default-value semantics must be defined.
       */
      for (size_t i = 0; i < index; ++i) {
        const control_descriptor *other = &control_descriptors[i];

        if (offset < other->offset + other->size &&
            other->offset < offset + size)
          luaL_error(L, "control ranges overlap");
      }

      control_descriptors[index++] = (control_descriptor){
        .id = id, .offset = offset, .size = size, .creation_only = creation_only
      };

      for (size_t i = 0; i < size; ++i) {
        lua_rawgeti(L, descriptor, (lua_Integer)i + 1);
        lua_Number number = luaL_checknumber(L, -1);

        /*
         * Reject NaN, infinities, and values which overflow float.
         */
        if (!(number >= -(lua_Number)FLT_MAX &&
              number <=  (lua_Number)FLT_MAX))
          luaL_error(L, "control default must be a finite float");

        defaults[offset + i] = (float)number;

        lua_pop(L, 1);
      }

      lua_pop(L, 1); /* descriptor; retain key */
    }
  }

  return synth;
}

static void *get_lightuserdata_method(lua_State *L,
  int result, const char *method, int name, const char *suffix
)
{
  result = lua_absindex(L, result);
  name = lua_absindex(L, name);

  lua_getfield(L, result, method);
  if (!lua_isfunction(L, -1))
    luaL_error(L, "compiled synth result has no %s method", method);

  lua_pushvalue(L, result);  /* self */
  lua_pushvalue(L, name);    /* name */
  lua_pushstring(L, suffix);
  lua_concat(L, 2);          /* name .. suffix */

  lua_call(L, 2, 1);

  if (!lua_islightuserdata(L, -1))
    luaL_error(
      L, "compiled synth result:%s must return lightuserdata", method
    );

  void *p = lua_touserdata(L, -1);
  if (p == NULL)
    luaL_error(
      L, "compiled synth result:%s returned null lightuserdata", method
    );

  lua_pop(L, 1);
  return p;
}

static int dsp_register_synth(lua_State *L)
{
  dsp *sp = luaL_checkudata(L, 1, DSP_MT);

  /*
   * Compile the synth for this DSP configuration:
   *
   *   result = factory(dsp)
   *
   * result must provide:
   *
   *   result.name
   *   result:get_global(name)
   *   result:get_code(name)
   *   result.controls
   */
  lua_pushvalue(L, 2);
  lua_pushvalue(L, 1);
  lua_call(L, 1, 1);

  luaL_checktype(L, -1, LUA_TTABLE);
  int result_index = lua_absindex(L, -1);

  lua_getfield(L, result_index, "name");
  luaL_checktype(L, -1, LUA_TSTRING);
  int name_index = lua_absindex(L, -1);

  lua_getfield(L, result_index, "controls");
  luaL_checktype(L, -1, LUA_TTABLE);
  int controls_index = lua_absindex(L, -1);

  compiled_synth *synth = new_compiled_synth(L, 1, controls_index);
  int synth_index = lua_absindex(L, -1);

  synth->state_size = *(const size_t *)get_lightuserdata_method(
    L, result_index, "get_global", name_index, "_state_size"
  );

  synth->state_init = get_lightuserdata_method(
    L, result_index, "get_code", name_index, "_state_init"
  );

  char full_suffix[sizeof(size_t) * CHAR_BIT + sizeof "_process_"];

  snprintf(
    full_suffix, sizeof full_suffix,
    "_process_%zu", sp->frames_per_block
  );

  synth->process = get_lightuserdata_method(
    L, result_index, "get_code", name_index, full_suffix
  );

  synth->process_range = get_lightuserdata_method(
    L, result_index, "get_code", name_index, "_process_range"
  );

  /*
   * Keep the compilation result alive.
   */
  lua_pushvalue(L, result_index);
  lua_setiuservalue(L, synth_index, 1);

  /*
   * Store the compiled synth by its intrinsic name.
   */
  lua_getiuservalue(L, 1, DSP_UV_SYNTHS);
  lua_pushvalue(L, name_index);
  lua_pushvalue(L, synth_index);
  lua_rawset(L, -3);

  return 0;
}

static float check_initial_control_value(lua_State *L,
  int index, const char *name
)
{
  lua_Number value = luaL_checknumber(L, index);

  if (!(value >= -(lua_Number)FLT_MAX && value <=  (lua_Number)FLT_MAX))
    luaL_error(L, "initial value for control '%s' must be a finite float", name);

  return (float)value;
}

static void apply_initial_controls(lua_State *L,
  int dsp_index, int message_table, synth_instance *instance
)
{
  dsp_index = lua_absindex(L, dsp_index);
  message_table = lua_absindex(L, message_table);

  lua_getfield(L, message_table, "controls");

  if (lua_isnil(L, -1)) {
    lua_pop(L, 1);
    return;
  }

  luaL_checktype(L, -1, LUA_TTABLE);
  int controls = lua_absindex(L, -1);

  lua_pushnil(L);

  while (lua_next(L, controls) != 0) {
    /*
     * Stack:
     *   ... controls key value
     */
    luaL_checktype(L, -2, LUA_TSTRING);

    int name_index = lua_absindex(L, -2);
    int value_index = lua_absindex(L, -1);
    const char *name = lua_tostring(L, name_index);

    control_id id = control_id_for(L, dsp_index, name_index, false);

    const control_descriptor *descriptor =
      id != CONTROL_NONE ? find_control(instance, id) : NULL;

    if (descriptor == NULL)
      luaL_error(L, "synth has no control named '%s'", name);

    if (lua_istable(L, value_index)) {
      size_t value_count = lua_rawlen(L, value_index);

      if (value_count == 0)
        luaL_error(L, "initial value array for control '%s' is empty", name);

      if (value_count > descriptor->size)
        luaL_error(L, "too many initial values for control '%s' (got %zu, maximum %zu)", name, value_count, descriptor->size);

      /*
       * descriptor->size originated from lua_rawlen and was previously
       * checked against LUA_MAXINTEGER.
       */
      for (size_t i = 0; i < value_count; ++i) {
        lua_rawgeti(L, value_index, (lua_Integer)i + 1);

        instance->controls[descriptor->offset + i] = check_initial_control_value(L, -1, name);

        lua_pop(L, 1);
      }
    } else {
      /*
       * A scalar overrides the first element. This also permits a
       * convenient partial override of an array-valued control.
       */
      instance->controls[descriptor->offset] = check_initial_control_value(L, value_index, name);
    }

    lua_pop(L, 1); /* value; retain key for lua_next */
  }

  lua_pop(L, 1); /* controls table */
}

#define AUDIO_BUFFER_MT "dsp.audio_buffer"

typedef struct {
  size_t channels, frames, sample_rate;
  bool moved;
  float samples[];
} audio_buffer;

static inline audio_buffer *check_audio_buffer(lua_State *L, int index)
{
  return luaL_checkudata(L, index, AUDIO_BUFFER_MT);
}

static audio_buffer *check_owned_audio_buffer(lua_State *L, int index)
{
  audio_buffer *b = luaL_checkudata(L, index, AUDIO_BUFFER_MT);

  if (b->moved) luaL_argerror(L, index, "audio buffer has been handed off");

  return b;
}

static size_t check_buffer_slot(lua_State *L, int table, const dsp *sp)
{
  lua_rawgeti(L, table, 3);
  lua_Integer n = luaL_checkinteger(L, -1);
  lua_pop(L, 1);

  if (n < 0 || (uintmax_t)n >= (uintmax_t)sp->buffer_capacity)
    luaL_error(L, "buffer number is outside buffer_capacity");

  return (size_t)n;
}

typedef struct {
  message_type type;
  size_t count;  /* Float count for set; zero otherwise. */
  size_t bytes;  /* Entire reservation, including packet_header. */
} encode_plan;

static encode_plan plan_command(lua_State *L, int table)
{
  static const struct {
    const char *name;
    message_type type;
    size_t size;
  } commands[] = {
    { "add_group",      MSG_ADD_GROUP,      sizeof(packet_add_group) },
    { "add_synth",      MSG_ADD_SYNTH,      sizeof(packet_add_synth) },
    { "remove",         MSG_REMOVE,         sizeof(packet_remove) },
    { "set",            MSG_SET_CONTROL,    sizeof(packet_set_control) },
    { "install_buffer", MSG_INSTALL_BUFFER, sizeof(packet_install_buffer) },
    { "free_buffer",    MSG_FREE_BUFFER,    sizeof(packet_free_buffer) },
    { "status",         MSG_STATUS,         sizeof(packet_header) },
  };

  table = lua_absindex(L, table);
  luaL_checktype(L, table, LUA_TTABLE);

  lua_rawgeti(L, table, 2);
  const char *name = luaL_checkstring(L, -1);

  for (size_t i = 0; i < sizeof commands / sizeof commands[0]; ++i) {
    if (strcmp(name, commands[i].name) != 0) continue;

    encode_plan p = { .type = commands[i].type, .bytes = commands[i].size };
    lua_pop(L, 1);

    if (p.type == MSG_SET_CONTROL) {
      size_t length = lua_rawlen(L, table);

      if (length < 5)
        luaL_error(L, "set message needs at least one value");

      if ((uintmax_t)length > (uintmax_t)LUA_MAXINTEGER)
        luaL_error(L, "set message is too large");

      p.count = length - 4;

      if (p.count > (SIZE_MAX - p.bytes) / sizeof(float))
        luaL_error(L, "set message is too large");

      p.bytes += p.count * sizeof(float);
    }

    return p;
  }

  luaL_error(L, "unknown DSP message type '%s'", name);
  return (encode_plan){0};
}

typedef struct {
  packet_header *packet;
  double when;
  audio_buffer *install;  /* Non-NULL only for install_buffer. */
} encoded_command;

/*
 * On success leaves exactly one additional value on the stack: the
 * packet userdata. No refs are taken and no buffer ownership is changed.
 */
static encoded_command encode_command(lua_State *L, int engine, int table)
{
  engine = lua_absindex(L, engine);
  table = lua_absindex(L, table);
  luaL_checkstack(L, LUA_MINSTACK, "encoding DSP command");

  dsp *sp = luaL_checkudata(L, engine, DSP_MT);
  encode_plan plan = plan_command(L, table);
  bool needs_owner =
    plan.type == MSG_ADD_SYNTH || plan.type == MSG_INSTALL_BUFFER;

  void *backing = lua_newuserdatauv(
    L, packet_backing_size(L, plan.bytes), needs_owner ? 1 : 0
  );
  int packet_index = lua_absindex(L, -1);
  void *storage = packet_aligned_start(backing);
  audio_buffer *install = NULL;

  /* Allocation may have run a finalizer that edited the command table. */
  encode_plan p = plan_command(L, table);
  if (p.type != plan.type || p.bytes != plan.bytes)
    luaL_error(L, "command changed while being encoded");

  lua_rawgeti(L, table, 1);
  double when = luaL_checknumber(L, -1);
  lua_pop(L, 1);

  if (!isfinite(when))
    luaL_error(L, "message time must be finite");

  switch (p.type) {
  case MSG_ADD_GROUP: {
    packet_add_group *cmd = storage;
    *cmd = (packet_add_group){ .id = check_node_id_field(L, table, "id") };
    check_target(L, table, &cmd->placement, &cmd->target);
    break;
  }

  case MSG_ADD_SYNTH: {
    packet_add_synth *cmd = storage;
    *cmd = (packet_add_synth){ .id = check_node_id_field(L, table, "id") };
    check_target(L, table, &cmd->placement, &cmd->target);

    if (lua_getiuservalue(L, engine, DSP_UV_SYNTHS) != LUA_TTABLE)
      luaL_error(L, "corrupt DSP synth table");
    int synths = lua_absindex(L, -1);

    lua_rawgeti(L, table, 3);
    const char *name = luaL_checkstring(L, -1);

    lua_pushvalue(L, -1);

    if (lua_gettable(L, synths) != LUA_TUSERDATA)
      luaL_error(L, "unknown synth '%s'", name);

    int compiled_index = lua_absindex(L, -1);
    compiled_synth *compiled = lua_touserdata(L, compiled_index);

    /*
     * Allocate the instance header, control values, and synth state.
     */
    size_t alloc_size = sizeof(synth_instance);

    size_t controls_offset = layout_array(
      L, &alloc_size, alignof(float), compiled->control_count, sizeof(float)
    );

    size_t state_offset = layout_array(
      L, &alloc_size, alignof(max_align_t), compiled->state_size, 1
    );

    synth_instance *instance = lua_newuserdatauv(L, alloc_size, 1);

    int instance_index = lua_absindex(L, -1);
    unsigned char *base = (unsigned char *)instance;

    instance->state = base + state_offset;
    instance->process = compiled->process;
    instance->process_range = compiled->process_range;

    instance->control_count = compiled->control_count;
    instance->controls = compiled->control_count != 0
      ? (float *)(base + controls_offset)
      : NULL;

    instance->control_descriptors = compiled->control_descriptors;
    instance->control_descriptor_count = compiled->control_descriptor_count;

    instance->ref = LUA_NOREF;

    /*
     * Instance -> compiled synth -> JIT result.
     */
    lua_pushvalue(L, compiled_index);
    lua_setiuservalue(L, instance_index, 1);

    if (instance->control_count != 0)
      memcpy(
        instance->controls,
        compiled->control_defaults,
        instance->control_count * sizeof(float)
      );

    /* Apply message-specific values over the compiled defaults. */
    apply_initial_controls(L, engine, table, instance);

    if (compiled->state_size != 0) memset(instance->state, 0, compiled->state_size);
    if (compiled->state_init != NULL)
      compiled->state_init(instance->state, instance->controls);

    /*
     * All parsing and initialization is complete.
     * The instance userdata is on top of the stack.
     */
    assert(lua_absindex(L, -1) == instance_index);

    /* Packet -> instance -> compiled synth -> JIT result. */
    lua_setiuservalue(L, packet_index, 1);  /* pops instance */
    cmd->instance = instance;
    break;
  }

  case MSG_REMOVE: {
    packet_remove *cmd = storage;
    lua_rawgeti(L, table, 3);
    *cmd = (packet_remove){ .id = check_node_id_value(L, -1) };
    lua_pop(L, 1);
    break;
  }

  case MSG_SET_CONTROL: {
    lua_rawgeti(L, table, 3);
    node_id target = check_node_id_value(L, -1);
    lua_pop(L, 1);

    lua_rawgeti(L, table, 4);
    luaL_checktype(L, -1, LUA_TSTRING);
    control_id control = control_id_for(L, engine, -1, false);

    if (control == CONTROL_NONE)
      luaL_error(L, "unknown control name '%s'", lua_tostring(L, -1));

    lua_pop(L, 1);

    packet_set_control *cmd = storage;
    *cmd = (packet_set_control){
      .target = target,
      .control = control,
      .count = p.count,
    };

    for (size_t i = 0; i < p.count; ++i) {
      lua_rawgeti(L, table, (lua_Integer)i + 5);
      lua_Number number = luaL_checknumber(L, -1);

      if (!(number >= -(lua_Number)FLT_MAX &&
            number <=  (lua_Number)FLT_MAX))
        luaL_error(L, "set value must be a finite float");

      cmd->values[i] = (float)number;
      lua_pop(L, 1);
    }
    break;
  }

  case MSG_INSTALL_BUFFER: {
    size_t slot = check_buffer_slot(L, table, sp);

    lua_rawgeti(L, table, 4);
    audio_buffer *b = check_owned_audio_buffer(L, -1);
    lua_setiuservalue(L, packet_index, 1);  /* pops and anchors b */
    install = b;

    packet_install_buffer *cmd = storage;
    *cmd = (packet_install_buffer){
      .slot = slot,
      .view = {
        .samples = b->samples,
        .frames = b->frames,
        .channels = b->channels,
        .sample_rate = b->sample_rate,
      },
      .ref = LUA_NOREF,
    };
    break;
  }

  case MSG_FREE_BUFFER: {
    packet_free_buffer *cmd = storage;
    *cmd = (packet_free_buffer){ .slot = check_buffer_slot(L, table, sp) };
    break;
  }

  case MSG_STATUS:
    break; /* Header only. */
  }

  packet_header *header = storage;
  *header = (packet_header){
    .request_id = 0,
    .type = p.type,
    .dispatch_ref = LUA_NOREF,
  };

  lua_settop(L, packet_index);
  return (encoded_command){
    .packet = header,
    .when = when,
    .install = install,
  };
}

static bool incoming_full(dsp *sp)
{
  size_t tail = atomic_load_explicit(&sp->incoming.tail, memory_order_relaxed);
  size_t head = atomic_load_explicit(&sp->incoming.head, memory_order_acquire);
  return tail - head == sp->incoming.capacity;
}

static int dsp_send(lua_State *L)
{
  dsp *sp = luaL_checkudata(L, 1, DSP_MT);
  luaL_checktype(L, 2, LUA_TTABLE);
  drain_unref(L, sp, 1);

  if (incoming_full(sp))
    return luaL_error(L, "DSP incoming queue is full");

  if (lua_getiuservalue(L, 1, DSP_UV_INSTANCE_REFS) != LUA_TTABLE)
    return luaL_error(L, "corrupt DSP reference table");
  int refs = lua_absindex(L, -1);

  encoded_command cmd = encode_command(L, 1, 2);
  int ref = luaL_ref(L, refs);  /* pops and pins the packet userdata */

  /*
   * Encoding and pinning can run Lua. Recheck producer-owned state
   * before committing. No Lua calls on success until publication.
   */
  const char *error = NULL;
  if (incoming_full(sp))
    error = "DSP incoming queue is full";
  else if (sp->last_request_id >= (uint64_t)LUA_MAXINTEGER)
    error = "DSP request id space exhausted";
  else if (sp->next_sequence == UINT64_MAX)
    error = "DSP sequence space exhausted";
  else if (cmd.install != NULL && cmd.install->moved)
    error = "audio buffer has already been handed off";

  if (error != NULL) {
    luaL_unref(L, refs, ref);
    return luaL_error(L, "%s", error);
  }

  packet_header *packet = cmd.packet;
  uint64_t request_id = ++sp->last_request_id;
  packet->request_id = request_id;

  /*
   * Assign exactly one retirement path for the packet ref. Instances
   * and installed buffers can outlive dispatch, so their existing
   * retirement paths take ownership of it.
   */
  switch (packet->type) {
  case MSG_ADD_SYNTH:
    ((packet_add_synth *)packet)->instance->ref = ref;
    break;
  case MSG_INSTALL_BUFFER:
    ((packet_install_buffer *)packet)->ref = ref;
    cmd.install->moved = true;
    break;
  default:
    packet->dispatch_ref = ref;
    break;
  }

  size_t tail = atomic_load_explicit(&sp->incoming.tail, memory_order_relaxed);
  sp->incoming.items[tail & sp->incoming.mask] = (scheduled_packet){
    .when = cmd.when,
    .sequence = sp->next_sequence++,
    .packet = packet,
  };
  atomic_store_explicit(&sp->incoming.tail, tail + 1, memory_order_release);

  lua_pushinteger(L, (lua_Integer)request_id);
  return 1;
}

static bool event_queue_try_peek(event_queue *q, dsp_event *out)
{
  size_t head = atomic_load_explicit(&q->head, memory_order_relaxed);

  size_t tail = atomic_load_explicit(&q->tail, memory_order_acquire);

  if (head == tail) return false;

  *out = q->items[head & q->mask];
  return true;
}

static void event_queue_commit_pop(event_queue *q)
{
  size_t head = atomic_load_explicit(&q->head, memory_order_relaxed);

  atomic_store_explicit(&q->head, head + 1, memory_order_release);
}

static void push_event_uint64(lua_State *L, uint64_t value)
{
  if (value <= (uint64_t)LUA_MAXINTEGER)
    lua_pushinteger(L, (lua_Integer)value);
  else
    lua_pushnumber(L, (lua_Number)value);
}

static void set_event_uint64_field(
  lua_State *L, int table, const char *field, uint64_t value
)
{
  table = lua_absindex(L, table);

  push_event_uint64(L, value);
  lua_setfield(L, table, field);
}

static void set_event_integer_field(
  lua_State *L, int table, const char *field, lua_Integer value
)
{
  table = lua_absindex(L, table);

  lua_pushinteger(L, value);
  lua_setfield(L, table, field);
}

static void push_dsp_event(lua_State *L, const dsp_event *event)
{
  lua_createtable(L, 0, 5);
  int result = lua_absindex(L, -1);

  /*
   * Fields common to all events.
   */
  if (event->request_id != 0)
    set_event_uint64_field(
      L, result, "request_id", event->request_id
    );

  switch (event->type) {
  case DSP_EVENT_NODE_ADDED:
    lua_pushliteral(L, "node_added");
    lua_setfield(L, result, "type");

    set_event_uint64_field(L, result, "node", event->node);
    break;

  case DSP_EVENT_NODE_REMOVED:
    lua_pushliteral(L, "node_removed");
    lua_setfield(L, result, "type");

    set_event_uint64_field(L, result, "node", event->node);
    break;

  case DSP_EVENT_COMMAND_DONE:
    lua_pushliteral(L, "done");
    lua_setfield(L, result, "type");
    break;

  case DSP_EVENT_COMMAND_FAILED:
    lua_pushliteral(L, "failed");
    lua_setfield(L, result, "type");

    set_event_integer_field(
      L,
      result,
      "reason",
      (lua_Integer)event->as.failed.reason
    );
    break;

  case DSP_EVENT_SYNTH_REPLY: {
    lua_pushliteral(L, "synth_reply");
    lua_setfield(L, result, "type");

    set_event_uint64_field(L, result, "node", event->node);

    set_event_integer_field(
      L,
      result,
      "reply_id",
      (lua_Integer)event->as.synth_reply.reply_id
    );

    size_t value_count =
      (size_t)event->as.synth_reply.value_count;

    bool truncated = false;

    /*
     * Protect the conversion from an invalid producer value.
     */
    if (value_count > DSP_EVENT_REPLY_VALUE_CAPACITY) {
      value_count = DSP_EVENT_REPLY_VALUE_CAPACITY;
      truncated = true;
    }

    lua_createtable(
      L,
      value_count <= (size_t)INT_MAX ? (int)value_count : 0,
      0
    );

    int values = lua_absindex(L, -1);

    for (size_t i = 0; i < value_count; ++i) {
      lua_pushnumber(
        L,
        (lua_Number)event->as.synth_reply.values[i]
      );

      lua_rawseti(L, values, (lua_Integer)i + 1);
    }

    lua_setfield(L, result, "values");

    if (truncated) {
      lua_pushboolean(L, true);
      lua_setfield(L, result, "truncated");
    }

    break;
  }

  case DSP_EVENT_STATUS:
    lua_pushliteral(L, "status");
    lua_setfield(L, result, "type");

    lua_pushnumber(L, (lua_Number)event->as.status.cpu_percent);
    lua_setfield(L, result, "cpu_percent");

    set_event_integer_field(
      L, result, "group_count",
      (lua_Integer)event->as.status.group_count
    );

    set_event_integer_field(
      L, result, "synth_count",
      (lua_Integer)event->as.status.synth_count
    );
    break;

  case DSP_EVENT_QUEUE_OVERFLOW:
    lua_pushliteral(L, "queue_overflow");
    lua_setfield(L, result, "type");
    break;

  default:
    /*
     * Do not raise here. An unknown event would otherwise remain at the
     * front of the queue permanently because poll uses peek/commit.
     */
    lua_pushliteral(L, "unknown");
    lua_setfield(L, result, "type");

    set_event_integer_field(
      L,
      result,
      "code",
      (lua_Integer)event->type
    );

    break;
  }
}

static int dsp_poll(lua_State *L)
{
  dsp *sp = luaL_checkudata(L, 1, DSP_MT);

  /*
   * Polling is also a convenient point to retire synth-instance
   * references returned by the audio thread.
   */
  drain_unref(L, sp, 1);

  /*
   * Use the number currently available as an array-size hint.
   * The producer may enqueue additional events after this snapshot.
   */
  size_t head = atomic_load_explicit(&sp->event.head, memory_order_relaxed);
  size_t tail = atomic_load_explicit(&sp->event.tail, memory_order_acquire);
  size_t available = tail - head;

  assert(available <= sp->event.capacity);

  lua_createtable(L, available, 0);
  int result = lua_absindex(L, -1);

  size_t count = 0;
  dsp_event event;

  while (count < (size_t)LUA_MAXINTEGER &&
         event_queue_try_peek(&sp->event, &event)) {
    /*
     * Conversion may allocate and therefore may raise a Lua error.
     * The queue head is not advanced until conversion and insertion
     * have both completed.
     */
    push_dsp_event(L, &event);

    lua_rawseti(L, result, (lua_Integer)count + 1);

    event_queue_commit_pop(&sp->event);
    ++count;
  }

  return 1;
}

static int dsp_new(lua_State *L)
{
  enum {
    INCOMING,
    PENDING,
    NODES,
    BUFFERS,
    UNREF,
    EVENTS,
    FRAMES_PER_BLOCK,
    SAMPLE_RATE,
    AUDIO_BUS_CHANNELS,

    OPTION_COUNT
  };

  const char *const names[OPTION_COUNT] = {
    "incoming_capacity",
    "pending_capacity",
    "node_capacity",
    "buffer_capacity",
    "unref_capacity",
    "event_capacity",
    "frames_per_block",
    "sample_rate",
    "audio_bus_channels"
  };

  const lua_Integer defaults[OPTION_COUNT] = {
    [INCOMING] = 1024,
    [PENDING] = 1024,
    [NODES] = 4096,
    [BUFFERS] = 1024,
    [UNREF] = 8192,
    [EVENTS] = 8192,
    [FRAMES_PER_BLOCK] = 64,
    [SAMPLE_RATE] = 48000,
    [AUDIO_BUS_CHANNELS] = 1024
  };

  size_t options[OPTION_COUNT];

  bool has_options = !lua_isnoneornil(L, 1);

  if (has_options) luaL_checktype(L, 1, LUA_TTABLE);

  for (size_t i = 0; i < OPTION_COUNT; ++i) {
    lua_Integer value = defaults[i];

    if (has_options) {
      lua_getfield(L, 1, names[i]);
      value = luaL_optinteger(L, -1, defaults[i]);
      lua_pop(L, 1);
    }

    if (value <= 0)
      return luaL_error(L, "option '%s' must be positive", names[i]);

    if ((uintmax_t)value > (uintmax_t)SIZE_MAX)
      return luaL_error(L, "option '%s' is too large", names[i]);

    size_t capacity = (size_t)value;

    if (i == INCOMING || i == UNREF || i == EVENTS) {
      if (!stdc_has_single_bit(capacity))
        return luaL_error(L, "option '%s' must be a power of two", names[i]);

      if (capacity > SIZE_MAX / 2)
        return luaL_error(L, "option '%s' is too large", names[i]);
    }

    if (i == NODES && (uintmax_t)capacity > (uintmax_t)UINT32_MAX)
      return luaL_error(L, "option '%s' is too large", names[i]);

    options[i] = capacity;
  }

  size_t frames_per_block = options[FRAMES_PER_BLOCK];
  size_t sample_rate = options[SAMPLE_RATE];
  size_t audio_bus_channels = options[AUDIO_BUS_CHANNELS];

  if (audio_bus_channels > SIZE_MAX / frames_per_block)
    return luaL_error(L, "audio bus allocation is too large");

  size_t audio_sample_count = audio_bus_channels * frames_per_block;

  size_t alloc_size = sizeof(dsp);

  size_t incoming_offset = layout_array(
    L, &alloc_size, alignof(scheduled_packet),
    options[INCOMING], sizeof(scheduled_packet)
  );

  size_t pending_offset = layout_array(
    L, &alloc_size, alignof(scheduled_packet),
    options[PENDING], sizeof(scheduled_packet)
  );

  size_t nodes_offset = layout_array(
    L, &alloc_size, alignof(node), options[NODES], sizeof(node)
  );

  size_t unref_offset = layout_array(
    L, &alloc_size, alignof(int), options[UNREF], sizeof(int)
  );

  size_t event_offset = layout_array(
    L, &alloc_size, alignof(dsp_event), options[EVENTS], sizeof(dsp_event)
  );

  size_t audio_bus_offset = layout_array(
    L, &alloc_size, alignof(float), audio_sample_count, sizeof(float)
  );

  size_t bus_generation_offset = layout_array(
    L, &alloc_size, alignof(bus_generation_t), audio_bus_channels, sizeof(bus_generation_t)
  );

  size_t zero_bus_offset = layout_array(
    L, &alloc_size, alignof(float), frames_per_block, sizeof(float)
  );

  size_t buffers_offset = layout_array(
    L, &alloc_size, alignof(dsp_audio_buffer), options[BUFFERS], sizeof(dsp_audio_buffer)
  );

  size_t buffer_refs_offset = layout_array(
    L, &alloc_size, alignof(int), options[BUFFERS], sizeof(int)
  );

  dsp *sp = lua_newuserdatauv(L, alloc_size, DSP_UV_COUNT);
  unsigned char *base = (unsigned char *)sp;

  incoming_queue_init(&sp->incoming,
    (scheduled_packet *)(base + incoming_offset), options[INCOMING]
  );

  ref_queue_init(&sp->unref, (int *)(base + unref_offset), options[UNREF]);
  event_queue_init(&sp->event, (dsp_event *)(base + event_offset), options[EVENTS]);
  atomic_init(&sp->dropped_events, 0);

  if (!atomic_is_lock_free(&sp->incoming.head) ||
      !atomic_is_lock_free(&sp->incoming.tail) ||
      !atomic_is_lock_free(&sp->unref.head) ||
      !atomic_is_lock_free(&sp->unref.tail) ||
      !atomic_is_lock_free(&sp->event.head) ||
      !atomic_is_lock_free(&sp->event.tail) ||
      !atomic_is_lock_free(&sp->dropped_events))
    return luaL_error(L, "Atomic operations are not lock-free");

  sp->pending = (scheduled_packet *)(base + pending_offset);
  sp->pending_size = 0;
  sp->pending_capacity = options[PENDING];

  sp->next_sequence = 0;
  sp->last_request_id = 0;

  node_tree_init(&sp->nodes, (node *)(base + nodes_offset), options[NODES]);

  sp->buffer_capacity = options[BUFFERS];
  sp->buffers = (dsp_audio_buffer *)(base + buffers_offset);
  sp->buffer_refs = (int *)(base + buffer_refs_offset);

  for (size_t i = 0; i < sp->buffer_capacity; ++i) {
    sp->buffers[i] = (dsp_audio_buffer){0};
    sp->buffer_refs[i] = LUA_NOREF;
  }

  sp->frames_per_block = frames_per_block;
  sp->sample_rate = sample_rate;

  sp->last_cpu_percent = 0.0;
  sp->group_count = 0;
  sp->synth_count = 0;

  sp->audio_bus_channels = audio_bus_channels;
  sp->audio_bus = (float *)(base + audio_bus_offset);
  sp->bus_generation = (bus_generation_t *)(base + bus_generation_offset);
  sp->block_generation = 0;

  float *zero_bus = (float *)(base + zero_bus_offset);
  sp->zero_bus = zero_bus;

  memset(sp->bus_generation, 0, audio_bus_channels * sizeof(bus_generation_t));
  memset(zero_bus, 0, frames_per_block * sizeof(float));

  luaL_setmetatable(L, DSP_MT);

  lua_createtable(L, 0, 0);
  lua_setiuservalue(L, -2, DSP_UV_SYNTHS);

  lua_createtable(L, 0, 0);
  lua_setiuservalue(L, -2, DSP_UV_CONTROL_NAME_TO_ID);

  lua_pushinteger(L, 1);
  lua_setiuservalue(L, -2, DSP_UV_NEXT_CONTROL_ID);

  lua_createtable(L, 0, 0);
  lua_setiuservalue(L, -2, DSP_UV_INSTANCE_REFS);

  return 1;
}

static int module_time(lua_State *L)
{
  lua_pushnumber(L, monotonic_time());
  return 1;
}

/* Audio buffers */

static inline float *audio_buffer_channel(audio_buffer *buffer, size_t channel)
{
  assert(channel < buffer->channels);
  return buffer->samples + channel * buffer->frames;
}

static inline const float *audio_buffer_const_channel(const audio_buffer *buffer, size_t channel)
{
  assert(channel < buffer->channels);
  return buffer->samples + channel * buffer->frames;
}

static audio_buffer *push_audio_buffer(lua_State *L, size_t channels, size_t frames, size_t sample_rate)
{
  if (channels == 0)
    luaL_error(L, "audio buffer must have at least one channel");

  if (sample_rate == 0)
    luaL_error(L, "audio buffer sample rate must be positive");

  if (frames != 0 && channels > SIZE_MAX / frames)
    luaL_error(L, "audio buffer is too large");

  const size_t sample_count = channels * frames;
  const size_t samples_offset = offsetof(audio_buffer, samples);

  if (sample_count > (SIZE_MAX - samples_offset) / sizeof(float))
    luaL_error(L, "audio buffer is too large");

  size_t alloc_size = samples_offset + sample_count * sizeof(float);

  /*
   * In principle sizeof(audio_buffer) may include more trailing padding
   * than offsetof(audio_buffer, samples).
   */
  if (alloc_size < sizeof(audio_buffer)) alloc_size = sizeof(audio_buffer);

  audio_buffer *buffer = lua_newuserdatauv(L, alloc_size, 0);

  buffer->channels = channels;
  buffer->frames = frames;
  buffer->sample_rate = sample_rate;
  buffer->moved = false;

  if (sample_count != 0)
    memset(buffer->samples, 0, sample_count * sizeof(float));

  luaL_setmetatable(L, AUDIO_BUFFER_MT);

  return buffer;
}

static size_t check_size_argument(lua_State *L,
  int index, const char *name, bool allow_zero
)
{
  lua_Integer value = luaL_checkinteger(L, index);

  if (value < 0 || (!allow_zero && value == 0))
    luaL_error(
      L,
      allow_zero
        ? "%s must be non-negative"
        : "%s must be positive",
      name
    );

  if ((uintmax_t)value > (uintmax_t)SIZE_MAX)
    luaL_error(L, "%s is too large", name);

  return (size_t)value;
}

static int audio_buffer_load_file(lua_State *L, const char *filename)
{
  SF_INFO info = {0};
  SNDFILE *file = sf_open(filename, SFM_READ, &info);

  if (file == NULL)
    return luaL_error(
      L, "could not open audio file '%s': %s",
      filename, sf_strerror(NULL)
    );

  /*
   * Obtain the metadata, then close the file before performing any Lua
   * allocation. Lua allocation errors use longjmp and must not leave an
   * open SNDFILE behind.
   */
  if (info.channels <= 0) {
    sf_close(file);
    return luaL_error(L, "audio file '%s' has no channels", filename);
  }

  if (info.samplerate <= 0) {
    sf_close(file);
    return luaL_error(L, "audio file '%s' has an invalid sample rate", filename);
  }

  if (info.frames < 0) {
    sf_close(file);
    return luaL_error(L, "audio file '%s' has an invalid frame count", filename);
  }

  if ((uintmax_t)info.frames > (uintmax_t)SIZE_MAX ||
      (uintmax_t)info.frames > (uintmax_t)LUA_MAXINTEGER) {
    sf_close(file);
    return luaL_error(L, "audio file '%s' is too large", filename);
  }

  size_t channels = (size_t)info.channels;
  size_t frames = (size_t)info.frames;
  size_t sample_rate = (size_t)info.samplerate;

  if (frames != 0 && channels > SIZE_MAX / frames) {
    sf_close(file);
    return luaL_error(L, "audio file '%s' is too large", filename);
  }

  sf_close(file);

  audio_buffer *buffer = push_audio_buffer(
    L, channels, frames, sample_rate
  );

  int buffer_index = lua_absindex(L, -1);

  if (frames == 0)
    return 1;

  /*
   * Use a bounded interleaved scratch buffer. The audio_buffer itself is
   * planar, while libsndfile returns interleaved frames.
   */
  const size_t maximum_chunk_frames = 4096;
  size_t chunk_frames =
    frames < maximum_chunk_frames ? frames : maximum_chunk_frames;

  if (channels > SIZE_MAX / chunk_frames ||
      channels * chunk_frames > SIZE_MAX / sizeof(float))
    return luaL_error(L, "audio file '%s' is too large", filename);

  float *interleaved = lua_newuserdatauv(
    L,
    channels * chunk_frames * sizeof(float),
    0
  );

  /*
   * Reopen after all Lua allocations have completed. No Lua API calls are
   * made while this handle is open.
   */
  SF_INFO reopened_info = {0};
  file = sf_open(filename, SFM_READ, &reopened_info);

  if (file == NULL)
    return luaL_error(
      L, "could not reopen audio file '%s': %s",
      filename, sf_strerror(NULL)
    );

  const char *error = NULL;

  if (reopened_info.channels != info.channels ||
      reopened_info.samplerate != info.samplerate ||
      reopened_info.frames != info.frames) {
    error = "audio file changed while it was being loaded";
  }

  size_t first_frame = 0;

  while (error == NULL && first_frame < frames) {
    size_t count = frames - first_frame;

    if (count > chunk_frames)
      count = chunk_frames;

    sf_count_t read_count = sf_readf_float(
      file, interleaved, (sf_count_t)count
    );

    if (sf_error(file) != SF_ERR_NO_ERROR) {
      error = "could not read audio file";
      break;
    }

    if (read_count != (sf_count_t)count) {
      error = "audio file ended before its declared frame count";
      break;
    }

    for (size_t channel = 0; channel < channels; ++channel) {
      float *destination =
        audio_buffer_channel(buffer, channel) + first_frame;

      for (size_t frame = 0; frame < count; ++frame)
        destination[frame] =
          interleaved[frame * channels + channel];
    }

    first_frame += count;
  }

  if (sf_close(file) != 0 && error == NULL)
    error = "could not close audio file";

  if (error != NULL)
    return luaL_error(L, "%s '%s'", error, filename);

  lua_pushvalue(L, buffer_index);
  return 1;
}

static int audio_buffer_new(lua_State *L)
{
  luaL_checktype(L, 1, LUA_TTABLE);

  /*
   * File constructor:
   *
   *   dsp.audio_buffer {
   *     filename = "something.foo"
   *   }
   */
  lua_getfield(L, 1, "filename");

  if (!lua_isnil(L, -1)) {
    const char *filename = luaL_checkstring(L, -1);
    return audio_buffer_load_file(L, filename);
  }

  lua_pop(L, 1);

  /*
   * Empty-buffer constructor:
   *
   *   dsp.audio_buffer {
   *     channels = 1,       -- optional, defaults to 1
   *     frames = 4,
   *     sample_rate = 48000
   *   }
   */
  size_t channels = 1;

  lua_getfield(L, 1, "channels");

  if (!lua_isnil(L, -1))
    channels = check_size_argument(L, -1, "channel count", false);

  lua_pop(L, 1);

  lua_getfield(L, 1, "frames");

  if (lua_isnil(L, -1))
    return luaL_error(L, "audio buffer requires a 'frames' field");

  size_t frames = check_size_argument(L, -1, "frame count", true);

  lua_pop(L, 1);

  lua_getfield(L, 1, "sample_rate");

  if (lua_isnil(L, -1))
    return luaL_error(L, "audio buffer requires a 'sample_rate' field");

  size_t sample_rate = check_size_argument(L, -1, "sample rate", false);

  lua_pop(L, 1);

  push_audio_buffer(L, channels, frames, sample_rate);
  return 1;
}

static size_t check_audio_buffer_channel_index(lua_State *L,
  const audio_buffer *buffer, int argument
)
{
  lua_Integer channel = luaL_checkinteger(L, argument);

  if (channel < 1 || (uintmax_t)channel > (uintmax_t)buffer->channels)
    luaL_argerror(L, argument, "channel is out of range");

  return (size_t)channel - 1;
}

static size_t check_audio_buffer_frame_index(lua_State *L,
  const audio_buffer *buffer, int argument
)
{
  lua_Integer frame = luaL_checkinteger(L, argument);

  if (frame < 1 || (uintmax_t)frame > (uintmax_t)buffer->frames)
    luaL_argerror(L, argument, "frame is out of range");

  return (size_t)frame - 1;
}

static float check_audio_sample(lua_State *L, int argument)
{
  lua_Number value = luaL_checknumber(L, argument);

  /*
   * Reject NaN, infinities, and values outside the float range.
   * Values outside [-1, 1] remain permitted.
   */
  if (!(value >= -(lua_Number)FLT_MAX &&
        value <=  (lua_Number)FLT_MAX))
    luaL_argerror(L, argument, "expected a finite float");

  return (float)value;
}

static int audio_buffer_get(lua_State *L)
{
  const audio_buffer *buffer = check_owned_audio_buffer(L, 1);
  size_t channel = check_audio_buffer_channel_index(L, buffer, 2);
  size_t frame = check_audio_buffer_frame_index(L, buffer, 3);
  const float *samples = audio_buffer_const_channel(buffer, channel);

  lua_pushnumber(L, (lua_Number)samples[frame]);
  return 1;
}

static int audio_buffer_set(lua_State *L)
{
  audio_buffer *buffer = check_owned_audio_buffer(L, 1);
  size_t channel = check_audio_buffer_channel_index(L, buffer, 2);
  size_t frame = check_audio_buffer_frame_index(L, buffer, 3);
  const float value = check_audio_sample(L, 4);
  float *samples = audio_buffer_channel(buffer, channel);
  samples[frame] = value;

  return 0;
}

static int audio_buffer_clear(lua_State *L)
{
  audio_buffer *buffer = check_owned_audio_buffer(L, 1);

  size_t sample_count = buffer->channels * buffer->frames;

  if (sample_count != 0)
    memset(buffer->samples, 0, sample_count * sizeof(float));

  return 0;
}

static int audio_buffer_fill(lua_State *L)
{
  audio_buffer *buffer = check_owned_audio_buffer(L, 1);
  float value = check_audio_sample(L, 2);

  size_t sample_count = buffer->channels * buffer->frames;

  for (size_t i = 0; i < sample_count; ++i)
    buffer->samples[i] = value;

  return 0;
}

static int audio_buffer_len(lua_State *L)
{
  const audio_buffer *buffer = check_audio_buffer(L, 1);

  lua_pushinteger(L, (lua_Integer)buffer->frames);
  return 1;
}

typedef struct {
  size_t finite_count;
  size_t nonfinite_count;

  double minimum;
  double maximum;
  double mean;

  /*
   * Scaled sum of squares. This avoids overflowing while calculating
   * RMS for large finite float values.
   *
   * sum(x^2) = square_scale^2 * square_sum
   */
  double square_scale;
  double square_sum;
} audio_channel_analysis;

static audio_channel_analysis analyze_audio_channel(
  const float *samples, size_t frames
)
{
  audio_channel_analysis analysis = {
    .finite_count = 0,
    .nonfinite_count = 0,
    .minimum = 0.0,
    .maximum = 0.0,
    .mean = 0.0,
    .square_scale = 0.0,
    .square_sum = 1.0
  };

  for (size_t frame = 0; frame < frames; ++frame) {
    double value = (double)samples[frame];

    if (!isfinite(value)) {
      ++analysis.nonfinite_count;
      continue;
    }

    ++analysis.finite_count;

    if (analysis.finite_count == 1) {
      analysis.minimum = value;
      analysis.maximum = value;
      analysis.mean = value;
    } else {
      if (value < analysis.minimum)
        analysis.minimum = value;

      if (value > analysis.maximum)
        analysis.maximum = value;

      /*
       * Incremental mean avoids growing a potentially large sum.
       */
      analysis.mean +=
        (value - analysis.mean) /
        (double)analysis.finite_count;
    }

    /*
     * Stable scaled sum-of-squares calculation.
     */
    double magnitude = fabs(value);

    if (magnitude != 0.0) {
      if (analysis.square_scale < magnitude) {
        double ratio =
          analysis.square_scale / magnitude;

        analysis.square_sum =
          1.0 + analysis.square_sum * ratio * ratio;

        analysis.square_scale = magnitude;
      } else {
        double ratio =
          magnitude / analysis.square_scale;

        analysis.square_sum += ratio * ratio;
      }
    }
  }

  return analysis;
}

static double audio_channel_rms(const audio_channel_analysis *analysis)
{
  if (analysis->finite_count == 0 || analysis->square_scale == 0.0)
    return 0.0;

  return analysis->square_scale *
    sqrt(analysis->square_sum / (double)analysis->finite_count);
}

static int audio_buffer_analyze_channel(lua_State *L)
{
  const audio_buffer *buffer = check_owned_audio_buffer(L, 1);
  size_t channel = check_audio_buffer_channel_index(L, buffer, 2);

  audio_channel_analysis stats = analyze_audio_channel(
    audio_buffer_const_channel(buffer, channel), buffer->frames
  );

  lua_createtable(L, 0, 7);
  int result = lua_absindex(L, -1);

  set_event_uint64_field(L, result, "finite_count", stats.finite_count);
  set_event_uint64_field(L, result, "nonfinite_count", stats.nonfinite_count);

  if (stats.finite_count != 0) {
    lua_pushnumber(L, stats.minimum);
    lua_setfield(L, result, "min");

    lua_pushnumber(L, stats.maximum);
    lua_setfield(L, result, "max");

    lua_pushnumber(L, fmax(fabs(stats.minimum), fabs(stats.maximum)));
    lua_setfield(L, result, "peak");

    lua_pushnumber(L, audio_channel_rms(&stats));
    lua_setfield(L, result, "rms");

    lua_pushnumber(L, stats.mean);
    lua_setfield(L, result, "mean");
  }

  return 1;
}

static int audio_buffer_index(lua_State *L)
{
  const audio_buffer *buffer = check_audio_buffer(L, 1);

  if (lua_type(L, 2) == LUA_TSTRING) {
    const char *key = lua_tostring(L, 2);

    if (strcmp(key, "channels") == 0) {
      lua_pushinteger(L, (lua_Integer)buffer->channels);
      return 1;
    }

    if (strcmp(key, "frames") == 0) {
      lua_pushinteger(L, (lua_Integer)buffer->frames);
      return 1;
    }

    if (strcmp(key, "sample_rate") == 0) {
      lua_pushinteger(L, (lua_Integer)buffer->sample_rate);
      return 1;
    }
  }

  /*
   * Fall back to methods stored directly in the metatable.
   */
  luaL_getmetatable(L, AUDIO_BUFFER_MT);
  lua_pushvalue(L, 2);
  lua_rawget(L, -2);

  return 1;
}

static void register_audio_buffer(lua_State *L)
{
  static const luaL_Reg methods[] = {
    { "get",   audio_buffer_get },
    { "set",   audio_buffer_set },
    { "clear", audio_buffer_clear },
    { "fill",  audio_buffer_fill },
    { "analyze_channel", audio_buffer_analyze_channel },
    { NULL, NULL }
  };

  if (luaL_newmetatable(L, AUDIO_BUFFER_MT)) {
    luaL_setfuncs(L, methods, 0);

    lua_pushliteral(L, "dsp.audio_buffer");
    lua_setfield(L, -2, "__name");

    lua_pushcfunction(L, audio_buffer_index);
    lua_setfield(L, -2, "__index");

    lua_pushcfunction(L, audio_buffer_len);
    lua_setfield(L, -2, "__len");
  }

  lua_pop(L, 1);
}

static int module_render(lua_State *L)
{
  luaL_checktype(L, 1, LUA_TTABLE);

  /*
   * Keep these strings on the Lua stack until rendering finishes.
   */
  lua_getfield(L, 1, "output_file");
  const char *output_path = luaL_optstring(L, -1, NULL);

  lua_getfield(L, 1, "input_file");
  const char *input_path = luaL_optstring(L, -1, NULL);

  if (input_path != NULL && output_path != NULL && strcmp(input_path, output_path) == 0)
    return luaL_error(L, "input and output files must differ");

  lua_getfield(L, 1, "sample_rate");
  lua_Integer rate = luaL_optinteger(L, -1, 44100);
  lua_pop(L, 1);

  if (rate <= 0 || rate > INT_MAX)
    return luaL_error(L, "invalid sample_rate");

  lua_getfield(L, 1, "output_channels");
  lua_Integer channels = luaL_optinteger(L, -1, 2);
  lua_pop(L, 1);

  if (channels <= 0 || channels > INT_MAX)
    return luaL_error(L, "invalid output_channels");

  lua_getfield(L, 1, "duration");
  bool has_duration = !lua_isnil(L, -1);
  double duration = luaL_optnumber(L, -1, 0.0);
  lua_pop(L, 1);

  lua_getfield(L, 1, "tail");
  bool has_tail = !lua_isnil(L, -1);
  double tail = luaL_optnumber(L, -1, 0.0);
  lua_pop(L, 1);

  if (has_duration && has_tail)
    return luaL_error(L, "specify either duration or tail, not both");

  if (!isfinite(duration) || duration < 0)
    return luaL_error(L, "duration must be finite and non-negative");

  if (!isfinite(tail) || tail < 0)
    return luaL_error(L, "tail must be finite and non-negative");

  lua_getfield(L, 1, "events");
  luaL_checktype(L, -1, LUA_TTABLE);
  int events = lua_absindex(L, -1);
  size_t event_count = lua_rawlen(L, events);

  if ((uintmax_t)event_count > (uintmax_t)LUA_MAXINTEGER)
    return luaL_error(L, "too many events");

  size_t pending_count = event_count;

  /*
   * Construct a private DSP with room for the entire score.
   * Forward the existing engine options, where supplied.
   */
  lua_pushcfunction(L, dsp_new);
  lua_newtable(L);

  const char *options[] = {
    "frames_per_block", "audio_bus_channels", "node_capacity", "buffer_capacity"
  };

  for (size_t i = 0; i < sizeof options / sizeof options[0]; ++i) {
    lua_getfield(L, 1, options[i]);
    lua_setfield(L, -2, options[i]);
  }

  lua_pushinteger(L, rate);
  lua_setfield(L, -2, "sample_rate");

  lua_pushinteger(L, pending_count != 0 ? (lua_Integer)pending_count : 1);
  lua_setfield(L, -2, "pending_capacity");

  /*
   * These queues are unused offline, but dsp_new requires capacities.
   */
  lua_pushinteger(L, 1);
  lua_setfield(L, -2, "incoming_capacity");

  lua_pushinteger(L, 1);
  lua_setfield(L, -2, "unref_capacity");

  lua_pushinteger(L, 1);
  lua_setfield(L, -2, "event_capacity");

  lua_call(L, 1, 1);

  int engine = lua_absindex(L, -1);
  dsp *sp = luaL_checkudata(L, engine, DSP_MT);

  if ((uintmax_t)channels > (uintmax_t)sp->audio_bus_channels)
    return luaL_error(L, "not enough audio buses for output");

  /*
   * Register the score's compiled synths using the existing method.
   */
  lua_getfield(L, 1, "synths");
  luaL_checktype(L, -1, LUA_TTABLE);
  int synths = lua_absindex(L, -1);

  size_t synth_count = lua_rawlen(L, synths);

  if ((uintmax_t)synth_count > (uintmax_t)LUA_MAXINTEGER)
    return luaL_error(L, "too many synths");

  for (size_t i = 0; i < synth_count; ++i) {
    lua_rawgeti(L, synths, (lua_Integer)i + 1);
    int factory = lua_absindex(L, -1);

    lua_pushcfunction(L, dsp_register_synth);
    lua_pushvalue(L, engine);
    lua_pushvalue(L, factory);
    lua_call(L, 2, 0);

    lua_pop(L, 1); /* factory */
  }

  double last_when = 0.0;

  /* Heap entries point into packet userdata pinned by this table. */
  lua_getiuservalue(L, engine, DSP_UV_INSTANCE_REFS);
  int score_refs = lua_absindex(L, -1);

  for (size_t i = 0; i < event_count; ++i) {
    lua_rawgeti(L, events, (lua_Integer)i + 1);
    int event = lua_absindex(L, -1);

    encoded_command cmd = encode_command(L, engine, event);
    if (cmd.when < 0.0)
      return luaL_error(L, "offline event times must be non-negative");

    if (cmd.when > last_when) last_when = cmd.when;

    (void)luaL_ref(L, score_refs);  /* pop and pin packet, including owner */

    if (sp->next_sequence == UINT64_MAX)
      return luaL_error(L, "DSP sequence space exhausted");

    if (cmd.install != NULL) {
      if (cmd.install->moved)
        return luaL_error(L, "audio buffer has already been handed off");
      cmd.install->moved = true;
    }

    assert(sp->pending_size < sp->pending_capacity);
    pending_push(sp->pending, &sp->pending_size, (scheduled_packet){
      .when = cmd.when,
      .sequence = sp->next_sequence++,
      .packet = cmd.packet,
    });

    lua_pop(L, 1);  /* event */
  }

  lua_pop(L, 1);  /* score_refs */

  double frames;

  if (has_duration) {
    /* Preserve the existing explicit-duration behavior. */
    frames = floor(duration * (double)rate);
  } else {
    frames = ceil((last_when + tail) * (double)rate);

    /*
     * render() processes [0, total_frames). With tail = 0, a final
     * message on an exact sample boundary still needs that sample.
     */
    if (pending_count != 0) {
      double through_last = ceil(last_when * (double)rate) + 1.0;
      frames = fmax(frames, through_last);
    }
  }

  if (!(frames >= 0.0 && frames < 0x1p63))
    return luaL_error(L, "render length is too large");

  sf_count_t total_frames = (sf_count_t)frames;

  /*
   * With no output file, retain the rendered output in a planar
   * audio_buffer and return it to Lua.
   */
  audio_buffer *rendered_buffer = NULL;
  int rendered_buffer_index = 0;

  if (output_path == NULL) {
    if ((uintmax_t)total_frames > (uintmax_t)SIZE_MAX)
      return luaL_error(L, "rendered audio buffer is too large");

    rendered_buffer = push_audio_buffer(
      L,
      (size_t)channels,
      (size_t)total_frames,
      (size_t)rate
    );

    rendered_buffer_index = lua_absindex(L, -1);
  }

  /*
   * Allocate file I/O buffers before opening any files.
   * The DSP allocation already validated the corresponding bus size.
   */
  float *output = lua_newuserdatauv(
    L,
    sp->frames_per_block * (size_t)channels * sizeof(float),
    0
  );

  float *input = NULL;
  size_t input_capacity =
    sp->audio_bus_channels - (size_t)channels;

  if (input_path != NULL) {
    if (input_capacity == 0)
      return luaL_error(L, "not enough audio buses for input");

    /*
     * Reserve for any input channel count that fits our bus layout.
     * The actual count is obtained when opening the file.
     */
    input = lua_newuserdatauv(
      L,
      sp->frames_per_block * input_capacity * sizeof(float),
      0
    );
  }

  /*
   * No Lua operations below this point until the files are closed.
   */
  SNDFILE *source = NULL;
  SNDFILE *destination = NULL;
  const char *error = NULL;
  size_t input_channels = 0;

  SF_INFO source_info = {0};
  SF_INFO destination_info = {
    .samplerate = (int)rate,
    .channels = (int)channels,
    .format = SF_FORMAT_WAV | SF_FORMAT_FLOAT
  };

  if (input_path != NULL) {
    source = sf_open(input_path, SFM_READ, &source_info);

    if (source == NULL) {
      error = "could not open input file";
      goto finish;
    }

    if (source_info.samplerate != rate) {
      error = "input file sample rate does not match sample_rate";
      goto finish;
    }

    if (source_info.channels <= 0 ||
        (size_t)source_info.channels > input_capacity) {
      error = "input file has too many channels";
      goto finish;
    }

    input_channels = (size_t)source_info.channels;
  }

  if (output_path != NULL) {
    destination = sf_open(output_path, SFM_WRITE, &destination_info);

    if (destination == NULL) {
      error = "could not open output file";
      goto finish;
    }
  }

  sf_count_t rendered = 0;

  while (rendered < total_frames) {
    size_t count = sp->frames_per_block;

    if ((uintmax_t)(total_frames - rendered) < (uintmax_t)count)
      count = (size_t)(total_frames - rendered);

    if (source != NULL) {
      /*
       * A short read leaves silence after EOF.
       */
      memset(input, 0, count * input_channels * sizeof(float));
      sf_readf_float(source, input, (sf_count_t)count);

      if (sf_error(source) != SF_ERR_NO_ERROR) {
        error = "input read failed";
        goto finish;
      }
    }

    render(
      sp, (double)rendered / (double)rate,
      output, input,
      (size_t)rate, count,
      (size_t)channels, input_channels
    );

    if (destination != NULL) {
      if (sf_writef_float(destination, output, (sf_count_t)count) !=
          (sf_count_t)count) {
        error = "output write failed";
        goto finish;
      }
    } else {
      size_t first_frame = (size_t)rendered;

      /*
       * render() produces interleaved output, whereas audio_buffer uses
       * planar channel storage.
       */
      for (size_t channel = 0; channel < (size_t)channels; ++channel) {
        float *destination_channel =
          audio_buffer_channel(rendered_buffer, channel) + first_frame;

        for (size_t frame = 0; frame < count; ++frame)
          destination_channel[frame] =
            output[frame * (size_t)channels + channel];
      }
    }

    rendered += (sf_count_t)count;
  }

finish:
  if (destination != NULL) {
    int result = sf_close(destination);
    if (result != 0 && error == NULL)
      error = "could not finalize output file";
  }

  if (source != NULL)
    sf_close(source);

  if (error != NULL)
    return luaL_error(L, "%s", error);

  if (rendered_buffer != NULL) {
    lua_pushvalue(L, rendered_buffer_index);
    return 1;
  }

  return 0;
}

static int dsp_index(lua_State *L)
{
  dsp *sp = luaL_checkudata(L, 1, DSP_MT);

  if (lua_type(L, 2) == LUA_TSTRING) {
    const char *key = lua_tostring(L, 2);

    if (strcmp(key, "frames_per_block") == 0) {
      lua_pushinteger(L, (lua_Integer)sp->frames_per_block);
      return 1;
    } else if (strcmp(key, "sample_rate") == 0) {
      lua_pushinteger(L, (lua_Integer)sp->sample_rate);
      return 1;
    } else if (strcmp(key, "audio_bus_channels") == 0) {
      lua_pushinteger(L, (lua_Integer)sp->audio_bus_channels);
      return 1;
    } else if (strcmp(key, "buffer_capacity") == 0) {
      lua_pushinteger(L, (lua_Integer)sp->buffer_capacity);
      return 1;
    } else if (strcmp(key, "callback") == 0) {
      lua_pushlightuserdata(L, (void *)data_callback);
      return 1;
    } else if (strcmp(key, "callback_data") == 0) {
      lua_pushlightuserdata(L, sp);
      return 1;
    }
  }

  luaL_getmetatable(L, DSP_MT);
  lua_pushvalue(L, 2);
  lua_rawget(L, -2);
  return 1;
}

int luaopen_luason_dsp_core(lua_State* L)
{
  static const luaL_Reg functions[] = {
    { "audio_buffer", audio_buffer_new },
    { "new", dsp_new },
    { "render", module_render },
    { "time", module_time },
    { NULL, NULL }
  };
  static const luaL_Reg dsp_methods[] = {
    { "register_synth", dsp_register_synth },
    { "send", dsp_send },
    { "poll", dsp_poll },
    { NULL, NULL }
  };
  register_audio_buffer(L);

  luaL_newlib(L, functions);
  int module = lua_absindex(L, -1);

  luaL_getmetatable(L, AUDIO_BUFFER_MT);
  lua_setfield(L, module, "AudioBuffer");

  luaL_newmetatable(L, DSP_MT);
  luaL_setfuncs(L, dsp_methods, 0);

  lua_pushcfunction(L, dsp_index);
  lua_setfield(L, -2, "__index");

  /* mt.__gc = dsp_gc */
  lua_pushcfunction(L, dsp_gc);
  lua_setfield(L, -2, "__gc");

  lua_setfield(L, module, "dsp");

  return 1;
}

#include <lua.h>
#include <lauxlib.h>

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define MA_IMPLEMENTATION
#define MA_API static
#define MA_NO_GENERATION
#define MA_NO_ENCODING
#define MA_NO_DECODING
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_NODE_GRAPH
#include "miniaudio.h"

#define DEVICE_MT   "miniaudio.Device"

typedef void (*audio_callback_function)(
  float *output, const float *input, size_t sample_rate, size_t frame_count,
  size_t output_channels, size_t input_channels, void *data
);

typedef struct {
  ma_device device;

  int initialized;
  int running;

  /* Only changed while stopped. */
  audio_callback_function callback;
  void *callback_data;

  /* Uservalue 1 retains the processor object. */
} Device;

static int ma_error(lua_State *L, const char *operation, ma_result result)
{
  const char *description = ma_result_description(result);

  return luaL_error(L, "%s failed: %s", operation, description != NULL ? description : "unknown miniaudio error");
}

static Device *check_device(lua_State *L)
{
  return (Device *)luaL_checkudata(L, 1, DEVICE_MT);
}

static void ensure_open(lua_State *L, Device *device)
{
  if (!device->initialized) luaL_error(L, "audio device is closed");
}

static const char *device_mode_name(ma_device_type mode)
{
  switch (mode) {
  case ma_device_type_playback: return "playback";
  case ma_device_type_capture: return "capture";
  case ma_device_type_duplex: return "duplex";
  default: return "unknown";
  }
}

static ma_device_type parse_device_mode(lua_State *L, const char *mode)
{
  if (strcmp(mode, "playback") == 0) return ma_device_type_playback;
  if (strcmp(mode, "capture") == 0) return ma_device_type_capture;
  if (strcmp(mode, "duplex") == 0) return ma_device_type_duplex;

  luaL_error(L, "invalid audio device mode '%s'; expected 'playback', 'capture', or 'duplex'", mode);

  return ma_device_type_playback;
}

static ma_uint32 get_u32_option(lua_State *L,
  int options, const char *name, ma_uint32 default_value
)
{
  lua_Integer value;

  lua_getfield(L, options, name);

  if (lua_isnil(L, -1)) {
    lua_pop(L, 1);
    return default_value;
  }

  if (!lua_isinteger(L, -1)) {
    luaL_error(L, "%s must be an integer", name);
  }

  value = lua_tointeger(L, -1);

  if (value < 0 || (lua_Unsigned)value > (lua_Unsigned)UINT32_MAX)
    luaL_error(L, "%s must be between 0 and 4294967295", name);

  lua_pop(L, 1);
  return (ma_uint32)value;
}

static void data_callback(ma_device *device,
  void *output, const void *input, ma_uint32 frame_count
)
{
  Device *self = device->pUserData;

  if (self->callback != NULL) {
    self->callback(
      output, input, device->sampleRate, frame_count,
      device->playback.channels, device->capture.channels, self->callback_data
    );
  }
}

/*
Always uninitializes the device, even if stopping fails.

No Lua calls are made until all audio callbacks have finished.
*/
static ma_result shutdown_device(Device *device)
{
  ma_result result = MA_SUCCESS;

  if (!device->initialized) return MA_SUCCESS;

  if (device->running) result = ma_device_stop(&device->device);

  ma_device_uninit(&device->device);

  device->initialized = 0;
  device->running = 0;
  device->callback = NULL;
  device->callback_data = NULL;

  return result;
}

static int device_start(lua_State *L)
{
  Device *device = check_device(L);
  ma_result result;

  ensure_open(L, device);

  if (device->running) return 0;

  device->running = 1;

  result = ma_device_start(&device->device);

  if (result != MA_SUCCESS) {
    device->running = 0;
    return ma_error(L, "ma_device_start", result);
  }

  return 0;
}

static int device_stop(lua_State *L)
{
  Device *device = check_device(L);
  ma_result result;

  ensure_open(L, device);

  if (!device->running) return 0;

  result = ma_device_stop(&device->device);

  if (result != MA_SUCCESS) {
    /*
    Leave running true: it is not safe to replace or release the
    callback if stopping failed.
    */
    return ma_error(L, "ma_device_stop", result);
  }

  device->running = 0;
  return 0;
}

static int device_close(lua_State *L)
{
  Device *device = check_device(L);
  ma_result result = shutdown_device(device);

  /* Release the callback only after the audio thread has finished. */
  lua_pushnil(L);
  lua_setiuservalue(L, 1, 1);

  if (result != MA_SUCCESS) {
    return ma_error(L, "ma_device_stop", result);
  }

  return 0;
}

static int device_gc(lua_State *L)
{
  Device *device = check_device(L);

  (void)shutdown_device(device);

  lua_pushnil(L);
  lua_setiuservalue(L, 1, 1);

  return 0;
}

static int device_tostring(lua_State *L)
{
  Device *device = check_device(L);
  const char *state;
  char buffer[256];
  size_t length;

  if (!device->initialized) {
    state = "closed";
  } else if (device->running) {
    state = "running";
  } else {
    state = "stopped";
  }

  length = (size_t)snprintf(
    buffer, sizeof(buffer),
    "miniaudio.Device{sample_rate=%lu",
    (unsigned long)device->device.sampleRate);

  if (device->device.playback.channels != 0) {
    length += (size_t)snprintf(
      buffer + length, sizeof(buffer) - length,
      ", playback_channels=%lu",
      (unsigned long)device->device.playback.channels);
  }

  if (device->device.capture.channels != 0) {
    length += (size_t)snprintf(
      buffer + length, sizeof(buffer) - length,
      ", capture_channels=%lu",
      (unsigned long)device->device.capture.channels);
  }

  snprintf(
    buffer + length, sizeof(buffer) - length,
    ", state=%s}", state);

  lua_pushstring(L, buffer);
  return 1;
}

static int device_index(lua_State *L)
{
  Device *device = check_device(L);
  const char *key;

  if (lua_type(L, 2) != LUA_TSTRING) {
    lua_pushnil(L);
    return 1;
  }

  key = lua_tostring(L, 2);

  if (strcmp(key, "running") == 0) {
    lua_pushboolean(L, device->running);
  } else if (strcmp(key, "closed") == 0) {
    lua_pushboolean(L, !device->initialized);
  } else if (strcmp(key, "mode") == 0) {
    lua_pushstring(L, device_mode_name(device->device.type));
  } else if (strcmp(key, "sample_rate") == 0) {
    lua_pushinteger(L, (lua_Integer)device->device.sampleRate);
  } else if (strcmp(key, "playback_channels") == 0) {
    lua_pushinteger(L, (lua_Integer)device->device.playback.channels);
  } else if (strcmp(key, "capture_channels") == 0) {
    lua_pushinteger(L, (lua_Integer)device->device.capture.channels);
  } else if (strcmp(key, "callback") == 0) {
    lua_getiuservalue(L, 1, 1);
  } else {
    /* Look up methods registered with luaL_setfuncs. */
    luaL_getmetatable(L, DEVICE_MT);
    lua_pushvalue(L, 2);
    lua_rawget(L, -2);
  }

  return 1;
}

static void read_processor(lua_State *L,
  int index, audio_callback_function *function, void **data
)
{
  index = lua_absindex(L, index);

  *function = NULL;
  *data = NULL;

  if (lua_isnil(L, index)) return;

  int type = lua_type(L, index);

  if (type != LUA_TUSERDATA && type != LUA_TTABLE)
    luaL_error(L, "expected an audio processor or nil");

  lua_getfield(L, index, "callback");

  if (!lua_islightuserdata(L, -1))
    luaL_error(L, "processor.callback must be lightuserdata");

  void *code = lua_touserdata(L, -1);

  if (code == NULL)
    luaL_error(L, "processor.callback must not be null");

  /*
   * Platform-specific code-pointer conversion, as already required
   * by the gccjit lightuserdata interface.
   */
  *function = (audio_callback_function)code;

  lua_pop(L, 1);

  lua_getfield(L, index, "callback_data");

  if (!lua_isnil(L, -1)) {
    if (!lua_islightuserdata(L, -1))
      luaL_error(
        L, "processor.callback_data must be lightuserdata or nil"
      );

    *data = lua_touserdata(L, -1);
  }

  lua_pop(L, 1);
}

static int device_newindex(lua_State *L)
{
  Device *device = check_device(L);
  const char *key = luaL_checkstring(L, 2);

  if (strcmp(key, "callback") != 0)
    return luaL_error(L, "unknown or read-only device property '%s'", key);

  ensure_open(L, device);

  if (device->running)
    return luaL_error(L, "cannot replace the callback while the device is running");

  audio_callback_function function;
  void *data;

  read_processor(L, 3, &function, &data);

  /*
   * Property lookup may execute Lua. Recheck before committing.
   */
  ensure_open(L, device);

  if (device->running)
    return luaL_error(
      L, "cannot replace the callback while the device is running"
    );

  /* Retain the processor, not merely its pointers. */
  lua_pushvalue(L, 3);
  lua_setiuservalue(L, 1, 1);

  device->callback = function;
  device->callback_data = data;

  return 0;
}

static int miniaudio_open(lua_State *L)
{
  ma_device_type mode = ma_device_type_playback;
  ma_uint32 sample_rate = 48000;
  ma_uint32 playback_channels = 2;
  ma_uint32 capture_channels = 2;

  audio_callback_function callback = NULL;
  void *callback_data = NULL;

  Device *device;
  ma_device_config config;
  ma_result result;
  int callback_index;
  int device_index;

  if (!lua_isnoneornil(L, 1)) {
    luaL_checktype(L, 1, LUA_TTABLE);

    lua_getfield(L, 1, "mode");
    mode = parse_device_mode(
      L, luaL_optstring(L, -1, "playback")
    );
    lua_pop(L, 1);

    sample_rate = get_u32_option(
      L, 1, "sample_rate", 48000
    );

    ma_uint32 channels = get_u32_option(
      L, 1, "channels", 2
    );

    playback_channels = get_u32_option(
      L, 1, "playback_channels", channels
    );

    capture_channels = get_u32_option(
      L, 1, "capture_channels", channels
    );

    /*
     * Leave the original processor on the stack.
     */
    lua_getfield(L, 1, "callback");
  } else {
    lua_pushnil(L);
  }

  callback_index = lua_absindex(L, -1);

  if (sample_rate == 0)
    return luaL_error(
      L, "sample_rate must be greater than zero"
    );

  if (mode == ma_device_type_capture) {
    playback_channels = 0;
  } else if (playback_channels == 0) {
    return luaL_error(
      L, "playback_channels must be greater than zero"
    );
  }

  if (mode == ma_device_type_playback) {
    capture_channels = 0;
  } else if (capture_channels == 0) {
    return luaL_error(
      L, "capture_channels must be greater than zero"
    );
  }

  /*
   * Resolve properties before acquiring any native device resources.
   * read_processor() leaves the stack unchanged.
   */
  read_processor(
    L, callback_index, &callback, &callback_data
  );

  device = lua_newuserdatauv(L, sizeof *device, 1);
  memset(device, 0, sizeof *device);

  device_index = lua_absindex(L, -1);

  device->callback = callback;
  device->callback_data = callback_data;

  /*
   * Install the finalizer before initializing native resources.
   */
  luaL_setmetatable(L, DEVICE_MT);

  /* Retain the processor for as long as the device holds its pointers. */
  lua_pushvalue(L, callback_index);
  lua_setiuservalue(L, device_index, 1);

  config = ma_device_config_init(mode);
  config.sampleRate = sample_rate;
  config.dataCallback = data_callback;
  config.pUserData = device;

  if (playback_channels != 0) {
    config.playback.format = ma_format_f32;
    config.playback.channels = playback_channels;
  }

  if (capture_channels != 0) {
    config.capture.format = ma_format_f32;
    config.capture.channels = capture_channels;
  }

  result = ma_device_init(NULL, &config, &device->device);

  if (result != MA_SUCCESS)
    return ma_error(L, "ma_device_init", result);

  device->initialized = 1;
  return 1;
}

static const luaL_Reg device_methods[] = {
  {"start",       device_start},
  {"stop",        device_stop},
  {"close",       device_close},
  {"__close",     device_close},
  {"__gc",        device_gc},
  {"__tostring",  device_tostring},
  {"__index",     device_index},
  {"__newindex",  device_newindex},
  {NULL, NULL}
};

int luaopen_luason_audio_miniaudio(lua_State *L)
{
  static const luaL_Reg functions[] = {
    {"open", miniaudio_open},
    {NULL, NULL}
  };

  luaL_newlib(L, functions);

  luaL_newmetatable(L, DEVICE_MT);
  luaL_setfuncs(L, device_methods, 0);
  lua_setfield(L, -2, "Device");

  return 1;
}

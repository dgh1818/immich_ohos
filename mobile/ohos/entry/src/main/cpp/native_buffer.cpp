#include <cstdint>
#include <cstdlib>
#include <cstring>

#include <napi/native_api.h>
#include <js_native_api.h>
extern "C" {
#include "native_core.h"
}

namespace {

napi_value MakeInt64(napi_env env, int64_t value) {
  napi_value result;
  napi_create_int64(env, value, &result);
  return result;
}

napi_value ReturnUndefined(napi_env env) {
  napi_value undefined;
  napi_get_undefined(env, &undefined);
  return undefined;
}

napi_value Allocate(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1) {
    return MakeInt64(env, 0);
  }

  int64_t size = 0;
  if (napi_get_value_int64(env, args[0], &size) != napi_ok || size <= 0) {
    return MakeInt64(env, 0);
  }

  void* ptr = std::malloc(static_cast<size_t>(size));
  if (!ptr) {
    return MakeInt64(env, 0);
  }

  return MakeInt64(env, reinterpret_cast<int64_t>(ptr));
}

napi_value Free(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1) {
    return ReturnUndefined(env);
  }

  int64_t ptr_value = 0;
  if (napi_get_value_int64(env, args[0], &ptr_value) != napi_ok || ptr_value == 0) {
    return ReturnUndefined(env);
  }

  std::free(reinterpret_cast<void*>(ptr_value));
  return ReturnUndefined(env);
}

napi_value Realloc(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 2) {
    return MakeInt64(env, 0);
  }

  int64_t ptr_value = 0;
  int64_t size = 0;
  if (napi_get_value_int64(env, args[0], &ptr_value) != napi_ok ||
      napi_get_value_int64(env, args[1], &size) != napi_ok ||
      ptr_value == 0 || size <= 0) {
    return MakeInt64(env, 0);
  }

  void* ptr = std::realloc(reinterpret_cast<void*>(ptr_value), static_cast<size_t>(size));
  if (!ptr) {
    return MakeInt64(env, 0);
  }

  return MakeInt64(env, reinterpret_cast<int64_t>(ptr));
}

napi_value Copy(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value args[4];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 4) {
    return MakeInt64(env, 0);
  }

  void* data = nullptr;
  size_t source_length = 0;
  if (napi_get_arraybuffer_info(env, args[0], &data, &source_length) != napi_ok ||
      data == nullptr || source_length == 0) {
    return MakeInt64(env, 0);
  }

  int64_t dest_value = 0;
  int64_t offset_value = 0;
  int64_t length_value = 0;
  if (napi_get_value_int64(env, args[1], &dest_value) != napi_ok ||
      napi_get_value_int64(env, args[2], &offset_value) != napi_ok ||
      napi_get_value_int64(env, args[3], &length_value) != napi_ok ||
      dest_value == 0 || offset_value < 0) {
    return MakeInt64(env, 0);
  }

  size_t copy_length = source_length;
  if (length_value > 0 && static_cast<size_t>(length_value) < copy_length) {
    copy_length = static_cast<size_t>(length_value);
  }
  if (copy_length == 0) {
    return MakeInt64(env, 0);
  }

  void* dest = reinterpret_cast<void*>(dest_value + offset_value);
  std::memcpy(dest, data, copy_length);
  return MakeInt64(env, static_cast<int64_t>(copy_length));
}

// ArkTS keeps the streamed buffer and flag alive until this worker returns.
napi_value DecodeImage(napi_env env, napi_callback_info info) {
  size_t argc = 5;
  napi_value args[5];
  int64_t length = 0, flag = 0, address = 0;
  uint32_t width = 0, height = 0;
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 5 ||
      napi_get_value_int64(env, args[1], &length) != napi_ok || length <= 0 ||
      napi_get_value_uint32(env, args[2], &width) != napi_ok ||
      napi_get_value_uint32(env, args[3], &height) != napi_ok ||
      napi_get_value_int64(env, args[4], &flag) != napi_ok || !flag) {
    return ReturnUndefined(env);
  }
  void* data = nullptr;
  size_t size = 0;
  if (napi_get_value_int64(env, args[0], &address) == napi_ok) {
    data = reinterpret_cast<void*>(address);
  } else if (napi_get_arraybuffer_info(env, args[0], &data, &size) != napi_ok ||
             size != static_cast<size_t>(length)) {
    return ReturnUndefined(env);
  }
  NativeCoreImageInfo decoded{};
  auto* pixels = native_core_decode_image(static_cast<const uint8_t*>(data), length, false,
      width, height, 16384, reinterpret_cast<bool*>(flag), &decoded);
  napi_value result;
  if (!pixels || decoded.bit_depth != 8 || napi_create_object(env, &result) != napi_ok ||
      napi_set_named_property(env, result, "width", MakeInt64(env, decoded.width)) != napi_ok ||
      napi_set_named_property(env, result, "height", MakeInt64(env, decoded.height)) != napi_ok ||
      napi_set_named_property(env, result, "pointer", MakeInt64(env, reinterpret_cast<int64_t>(pixels))) != napi_ok) {
    std::free(pixels);
    return ReturnUndefined(env);
  }
  return result;
}

napi_value CancelDecode(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value arg;
  int64_t flag = 0;
  if (napi_get_cb_info(env, info, &argc, &arg, nullptr, nullptr) == napi_ok && argc == 1 &&
      napi_get_value_int64(env, arg, &flag) == napi_ok) {
    native_core_cancel(reinterpret_cast<bool*>(flag));
  }
  return ReturnUndefined(env);
}

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor descriptors[] = {
    {"allocate", nullptr, Allocate, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"free", nullptr, Free, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"realloc", nullptr, Realloc, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"copy", nullptr, Copy, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"decodeImage", nullptr, DecodeImage, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"cancelDecode", nullptr, CancelDecode, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors);
  return exports;
}

}  // namespace

EXTERN_C_START
static napi_module native_buffer_module = {
    1,
    0,
    nullptr,
    Init,
    "native_buffer",
    nullptr,
    {0},
};

static void RegisterNativeBufferModule(void) __attribute__((constructor));
static void RegisterNativeBufferModule(void) {
  napi_module_register(&native_buffer_module);
}
EXTERN_C_END

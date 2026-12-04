#include "mellow_win_js_sandbox.h"

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <type_traits>
#include <utility>

namespace {

// ============================================================================
// 轻量 Chakra (Edge JSRT) ABI 类型与枚举声明（纯动态 LoadLibrary 绑定，0 静态依赖）
// ============================================================================
using JsRuntimeHandle = void*;
using JsContextRef = void*;
using JsValueRef = void*;
using JsPropertyIdRef = void*;
using JsErrorCode = unsigned int;

constexpr JsErrorCode kJsNoError = 0;

enum JsRuntimeAttributes : unsigned int {
  JsRuntimeAttributeNone = 0x00000000,
  JsRuntimeAttributeDisableBackgroundWork = 0x00000004,
};

enum JsValueType : int {
  JsUndefined = 0,
  JsNull = 1,
  JsNumber = 2,
  JsString = 3,
  JsBoolean = 4,
  JsObject = 5,
  JsFunction = 6,
  JsError = 7,
  JsArray = 8,
};

using JsNativeFunction = JsValueRef(CALLBACK*)(JsValueRef callee,
                                             bool is_construct_call,
                                             JsValueRef* arguments,
                                             unsigned short argument_count,
                                             void* callback_state);
using JsPromiseContinuationCallback = void(CALLBACK*)(JsValueRef task,
                                                    void* callback_state);

using FnJsCreateRuntime = JsErrorCode(CALLBACK*)(JsRuntimeAttributes,
                                                 void*,
                                                 JsRuntimeHandle*);
using FnJsDisposeRuntime = JsErrorCode(CALLBACK*)(JsRuntimeHandle);
using FnJsDisableRuntimeExecution = JsErrorCode(CALLBACK*)(JsRuntimeHandle);
using FnJsCreateContext = JsErrorCode(CALLBACK*)(JsRuntimeHandle, JsContextRef*);
using FnJsSetCurrentContext = JsErrorCode(CALLBACK*)(JsContextRef);
using FnJsRunScript = JsErrorCode(CALLBACK*)(const wchar_t*,
                                             uintptr_t,
                                             const wchar_t*,
                                             JsValueRef*);
using FnJsGetGlobalObject = JsErrorCode(CALLBACK*)(JsValueRef*);
using FnJsGetPropertyIdFromName = JsErrorCode(CALLBACK*)(const wchar_t*,
                                                         JsPropertyIdRef*);
using FnJsGetProperty = JsErrorCode(CALLBACK*)(JsValueRef,
                                               JsPropertyIdRef,
                                               JsValueRef*);
using FnJsSetProperty = JsErrorCode(CALLBACK*)(JsValueRef,
                                               JsPropertyIdRef,
                                               JsValueRef,
                                               bool);
using FnJsCreateObject = JsErrorCode(CALLBACK*)(JsValueRef*);
using FnJsCreateFunction = JsErrorCode(CALLBACK*)(JsNativeFunction,
                                                  void*,
                                                  JsValueRef*);
using FnJsCallFunction = JsErrorCode(CALLBACK*)(JsValueRef,
                                                JsValueRef*,
                                                unsigned short,
                                                JsValueRef*);
using FnJsPointerToString = JsErrorCode(CALLBACK*)(const wchar_t*,
                                                   size_t,
                                                   JsValueRef*);
using FnJsStringToPointer = JsErrorCode(CALLBACK*)(JsValueRef,
                                                   const wchar_t**,
                                                   size_t*);
using FnJsConvertValueToString = JsErrorCode(CALLBACK*)(JsValueRef, JsValueRef*);
using FnJsNumberToInt = JsErrorCode(CALLBACK*)(JsValueRef, int*);
using FnJsGetValueType = JsErrorCode(CALLBACK*)(JsValueRef, JsValueType*);
using FnJsGetUndefinedValue = JsErrorCode(CALLBACK*)(JsValueRef*);
using FnJsGetAndClearException = JsErrorCode(CALLBACK*)(JsValueRef*);
using FnJsSetPromiseContinuationCallback =
    JsErrorCode(CALLBACK*)(JsPromiseContinuationCallback, void*);
using FnJsAddRef = JsErrorCode(CALLBACK*)(JsValueRef, unsigned int*);
using FnJsRelease = JsErrorCode(CALLBACK*)(JsValueRef, unsigned int*);

// ============================================================================
// UTF-8 / UTF-16 与 JSON 双向编解码器（零异常 / 适配 _HAS_EXCEPTIONS=0）
// ============================================================================
std::wstring Utf8ToWide(const std::string& str) {
  if (str.empty()) return std::wstring();
  const int size = MultiByteToWideChar(CP_UTF8, 0, str.data(),
                                       static_cast<int>(str.size()), nullptr, 0);
  if (size <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, str.data(), static_cast<int>(str.size()),
                      out.data(), size);
  return out;
}

std::string WideToUtf8(const wchar_t* wstr, size_t len) {
  if (!wstr || len == 0) return std::string();
  const int size = WideCharToMultiByte(CP_UTF8, 0, wstr, static_cast<int>(len),
                                       nullptr, 0, nullptr, nullptr);
  if (size <= 0) return std::string();
  std::string out(static_cast<size_t>(size), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wstr, static_cast<int>(len), out.data(),
                      size, nullptr, nullptr);
  return out;
}

void AppendJsonEscapedString(const std::string& s, std::string* out) {
  out->push_back('"');
  for (unsigned char ch : s) {
    switch (ch) {
      case '"':
        out->append("\\\"");
        break;
      case '\\':
        out->append("\\\\");
        break;
      case '\b':
        out->append("\\b");
        break;
      case '\f':
        out->append("\\f");
        break;
      case '\n':
        out->append("\\n");
        break;
      case '\r':
        out->append("\\r");
        break;
      case '\t':
        out->append("\\t");
        break;
      default:
        if (ch < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(ch));
          out->append(buf);
        } else {
          out->push_back(static_cast<char>(ch));
        }
        break;
    }
  }
  out->push_back('"');
}

void EncodeEncodableToJson(const flutter::EncodableValue& val,
                           std::string* out) {
  if (std::holds_alternative<std::monostate>(val)) {
    out->append("null");
  } else if (const auto* b = std::get_if<bool>(&val)) {
    out->append(*b ? "true" : "false");
  } else if (const auto* i32 = std::get_if<int32_t>(&val)) {
    out->append(std::to_string(*i32));
  } else if (const auto* i64 = std::get_if<int64_t>(&val)) {
    out->append(std::to_string(*i64));
  } else if (const auto* d = std::get_if<double>(&val)) {
    if (!std::isfinite(*d)) {
      out->append("null");
    } else {
      char buf[64];
      std::snprintf(buf, sizeof(buf), "%.15g", *d);
      out->append(buf);
    }
  } else if (const auto* s = std::get_if<std::string>(&val)) {
    AppendJsonEscapedString(*s, out);
  } else if (const auto* list = std::get_if<flutter::EncodableList>(&val)) {
    out->push_back('[');
    for (size_t i = 0; i < list->size(); ++i) {
      if (i > 0) out->push_back(',');
      EncodeEncodableToJson((*list)[i], out);
    }
    out->push_back(']');
  } else if (const auto* map = std::get_if<flutter::EncodableMap>(&val)) {
    out->push_back('{');
    bool first = true;
    for (const auto& kv : *map) {
      const auto* key_str = std::get_if<std::string>(&kv.first);
      if (!key_str) continue;
      if (!first) out->push_back(',');
      first = false;
      AppendJsonEscapedString(*key_str, out);
      out->push_back(':');
      EncodeEncodableToJson(kv.second, out);
    }
    out->push_back('}');
  } else {
    out->append("null");
  }
}

class JsonParser {
 public:
  explicit JsonParser(const std::string& src) : src_(src), pos_(0) {}

  bool ParseRoot(flutter::EncodableValue* out) {
    SkipWs();
    if (!ParseValue(out, 0)) return false;
    SkipWs();
    return pos_ == src_.size();
  }

 private:
  static constexpr int kMaxDepth = 64;

  void SkipWs() {
    while (pos_ < src_.size()) {
      const char c = src_[pos_];
      if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
        ++pos_;
      } else {
        break;
      }
    }
  }

  bool ParseHex4(uint32_t* out_val) {
    if (pos_ + 4 > src_.size()) return false;
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) {
      const char c = src_[pos_ + i];
      v <<= 4;
      if (c >= '0' && c <= '9') {
        v |= static_cast<uint32_t>(c - '0');
      } else if (c >= 'a' && c <= 'f') {
        v |= static_cast<uint32_t>(c - 'a' + 10);
      } else if (c >= 'A' && c <= 'F') {
        v |= static_cast<uint32_t>(c - 'A' + 10);
      } else {
        return false;
      }
    }
    pos_ += 4;
    *out_val = v;
    return true;
  }

  static void AppendUtf8CodePoint(uint32_t cp, std::string* out) {
    if (cp <= 0x7F) {
      out->push_back(static_cast<char>(cp));
    } else if (cp <= 0x7FF) {
      out->push_back(static_cast<char>(0xC0 | (cp >> 6)));
      out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
      out->push_back(static_cast<char>(0xE0 | (cp >> 12)));
      out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
      out->push_back(static_cast<char>(0xF0 | (cp >> 18)));
      out->push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
      out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
  }

  bool ParseStringRaw(std::string* out) {
    if (pos_ >= src_.size() || src_[pos_] != '"') return false;
    ++pos_;
    out->clear();
    while (pos_ < src_.size()) {
      const char c = src_[pos_++];
      if (c == '"') {
        return true;
      }
      if (c == '\\') {
        if (pos_ >= src_.size()) return false;
        const char esc = src_[pos_++];
        switch (esc) {
          case '"':
            out->push_back('"');
            break;
          case '\\':
            out->push_back('\\');
            break;
          case '/':
            out->push_back('/');
            break;
          case 'b':
            out->push_back('\b');
            break;
          case 'f':
            out->push_back('\f');
            break;
          case 'n':
            out->push_back('\n');
            break;
          case 'r':
            out->push_back('\r');
            break;
          case 't':
            out->push_back('\t');
            break;
          case 'u': {
            uint32_t cp1 = 0;
            if (!ParseHex4(&cp1)) return false;
            if (cp1 >= 0xD800 && cp1 <= 0xDBFF && pos_ + 2 <= src_.size() &&
                src_[pos_] == '\\' && src_[pos_ + 1] == 'u') {
              const size_t saved = pos_;
              pos_ += 2;
              uint32_t cp2 = 0;
              if (ParseHex4(&cp2) && cp2 >= 0xDC00 && cp2 <= 0xDFFF) {
                const uint32_t full =
                    0x10000 + (((cp1 - 0xD800) << 10) | (cp2 - 0xDC00));
                AppendUtf8CodePoint(full, out);
              } else {
                pos_ = saved;
                AppendUtf8CodePoint(cp1, out);
              }
            } else {
              AppendUtf8CodePoint(cp1, out);
            }
            break;
          }
          default:
            return false;
        }
      } else {
        out->push_back(c);
      }
    }
    return false;
  }

  bool ParseNumber(flutter::EncodableValue* out) {
    const size_t start = pos_;
    if (pos_ < src_.size() && src_[pos_] == '-') ++pos_;
    if (pos_ >= src_.size()) return false;
    if (src_[pos_] == '0') {
      ++pos_;
    } else if (src_[pos_] >= '1' && src_[pos_] <= '9') {
      while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
        ++pos_;
      }
    } else {
      return false;
    }

    bool is_float = false;
    if (pos_ < src_.size() && src_[pos_] == '.') {
      is_float = true;
      ++pos_;
      if (pos_ >= src_.size() || src_[pos_] < '0' || src_[pos_] > '9') {
        return false;
      }
      while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
        ++pos_;
      }
    }
    if (pos_ < src_.size() && (src_[pos_] == 'e' || src_[pos_] == 'E')) {
      is_float = true;
      ++pos_;
      if (pos_ < src_.size() && (src_[pos_] == '+' || src_[pos_] == '-')) {
        ++pos_;
      }
      if (pos_ >= src_.size() || src_[pos_] < '0' || src_[pos_] > '9') {
        return false;
      }
      while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
        ++pos_;
      }
    }

    const std::string num_str = src_.substr(start, pos_ - start);
    if (!is_float) {
      char* end_ptr = nullptr;
      errno = 0;
      const long long iv = std::strtoll(num_str.c_str(), &end_ptr, 10);
      if (errno == 0 && end_ptr == num_str.c_str() + num_str.size()) {
        *out = flutter::EncodableValue(static_cast<int64_t>(iv));
        return true;
      }
    }
    char* end_ptr = nullptr;
    const double dv = std::strtod(num_str.c_str(), &end_ptr);
    if (end_ptr != num_str.c_str() + num_str.size()) return false;
    *out = flutter::EncodableValue(dv);
    return true;
  }

  bool ParseValue(flutter::EncodableValue* out, int depth) {
    if (depth > kMaxDepth) return false;
    SkipWs();
    if (pos_ >= src_.size()) return false;

    const char c = src_[pos_];
    if (c == 'n') {
      if (src_.compare(pos_, 4, "null") == 0) {
        pos_ += 4;
        *out = flutter::EncodableValue();
        return true;
      }
      return false;
    }
    if (c == 't') {
      if (src_.compare(pos_, 4, "true") == 0) {
        pos_ += 4;
        *out = flutter::EncodableValue(true);
        return true;
      }
      return false;
    }
    if (c == 'f') {
      if (src_.compare(pos_, 5, "false") == 0) {
        pos_ += 5;
        *out = flutter::EncodableValue(false);
        return true;
      }
      return false;
    }
    if (c == '"') {
      std::string str;
      if (!ParseStringRaw(&str)) return false;
      *out = flutter::EncodableValue(std::move(str));
      return true;
    }
    if (c == '[') {
      ++pos_;
      flutter::EncodableList list;
      SkipWs();
      if (pos_ < src_.size() && src_[pos_] == ']') {
        ++pos_;
        *out = flutter::EncodableValue(std::move(list));
        return true;
      }
      for (;;) {
        flutter::EncodableValue elem;
        if (!ParseValue(&elem, depth + 1)) return false;
        list.push_back(std::move(elem));
        SkipWs();
        if (pos_ >= src_.size()) return false;
        if (src_[pos_] == ']') {
          ++pos_;
          *out = flutter::EncodableValue(std::move(list));
          return true;
        }
        if (src_[pos_] != ',') return false;
        ++pos_;
      }
    }
    if (c == '{') {
      ++pos_;
      flutter::EncodableMap map;
      SkipWs();
      if (pos_ < src_.size() && src_[pos_] == '}') {
        ++pos_;
        *out = flutter::EncodableValue(std::move(map));
        return true;
      }
      for (;;) {
        SkipWs();
        std::string key;
        if (!ParseStringRaw(&key)) return false;
        SkipWs();
        if (pos_ >= src_.size() || src_[pos_] != ':') return false;
        ++pos_;
        flutter::EncodableValue val;
        if (!ParseValue(&val, depth + 1)) return false;
        map[flutter::EncodableValue(std::move(key))] = std::move(val);
        SkipWs();
        if (pos_ >= src_.size()) return false;
        if (src_[pos_] == '}') {
          ++pos_;
          *out = flutter::EncodableValue(std::move(map));
          return true;
        }
        if (src_[pos_] != ',') return false;
        ++pos_;
      }
    }
    if (c == '-' || (c >= '0' && c <= '9')) {
      return ParseNumber(out);
    }
    return false;
  }

  const std::string& src_;
  size_t pos_ = 0;
};

bool ParseJsonToEncodable(const std::string& json_str,
                          flutter::EncodableValue* out) {
  JsonParser parser(json_str);
  return parser.ParseRoot(out);
}

std::string FindStringArg(const flutter::EncodableMap* args, const char* key) {
  if (!args) return std::string();
  auto it = args->find(flutter::EncodableValue(key));
  if (it == args->end()) return std::string();
  if (const auto* s = std::get_if<std::string>(&it->second)) {
    return *s;
  }
  return std::string();
}

flutter::EncodableMap BuildErrorMap(const std::string& error_msg) {
  flutter::EncodableMap m;
  m[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
  m[flutter::EncodableValue("error")] = flutter::EncodableValue(error_msg);
  return m;
}

}  // namespace

struct MellowWinJsSandbox::ChakraApi {
  FnJsCreateRuntime JsCreateRuntime = nullptr;
  FnJsDisposeRuntime JsDisposeRuntime = nullptr;
  FnJsDisableRuntimeExecution JsDisableRuntimeExecution = nullptr;
  FnJsCreateContext JsCreateContext = nullptr;
  FnJsSetCurrentContext JsSetCurrentContext = nullptr;
  FnJsRunScript JsRunScript = nullptr;
  FnJsGetGlobalObject JsGetGlobalObject = nullptr;
  FnJsGetPropertyIdFromName JsGetPropertyIdFromName = nullptr;
  FnJsGetProperty JsGetProperty = nullptr;
  FnJsSetProperty JsSetProperty = nullptr;
  FnJsCreateObject JsCreateObject = nullptr;
  FnJsCreateFunction JsCreateFunction = nullptr;
  FnJsCallFunction JsCallFunction = nullptr;
  FnJsPointerToString JsPointerToString = nullptr;
  FnJsStringToPointer JsStringToPointer = nullptr;
  FnJsConvertValueToString JsConvertValueToString = nullptr;
  FnJsNumberToInt JsNumberToInt = nullptr;
  FnJsGetValueType JsGetValueType = nullptr;
  FnJsGetUndefinedValue JsGetUndefinedValue = nullptr;
  FnJsGetAndClearException JsGetAndClearException = nullptr;
  FnJsSetPromiseContinuationCallback JsSetPromiseContinuationCallback = nullptr;
  FnJsAddRef JsAddRef = nullptr;
  FnJsRelease JsRelease = nullptr;
};

MellowWinJsSandbox::MellowWinJsSandbox(HWND notify_hwnd, UINT notify_message)
    : notify_hwnd_(notify_hwnd), notify_message_(notify_message) {}

MellowWinJsSandbox::~MellowWinJsSandbox() {
  Shutdown();
}

void MellowWinJsSandbox::AttachChannel(
    flutter::MethodChannel<flutter::EncodableValue>* channel) {
  channel_ = channel;
}

bool MellowWinJsSandbox::EnsureChakraLoaded() {
  std::lock_guard<std::mutex> lock(chakra_mutex_);
  if (chakra_probe_attempted_) {
    return chakra_available_;
  }
  chakra_probe_attempted_ = true;

  chakra_dll_ = LoadLibraryW(L"chakra.dll");
  if (!chakra_dll_) {
    chakra_available_ = false;
    return false;
  }

  auto api = std::make_unique<ChakraApi>();
  auto bind = [this](auto& fn, const char* name) -> bool {
    fn = reinterpret_cast<std::decay_t<decltype(fn)>>(
        GetProcAddress(chakra_dll_, name));
    return fn != nullptr;
  };

  const bool all_ok =
      bind(api->JsCreateRuntime, "JsCreateRuntime") &&
      bind(api->JsDisposeRuntime, "JsDisposeRuntime") &&
      bind(api->JsDisableRuntimeExecution, "JsDisableRuntimeExecution") &&
      bind(api->JsCreateContext, "JsCreateContext") &&
      bind(api->JsSetCurrentContext, "JsSetCurrentContext") &&
      bind(api->JsRunScript, "JsRunScript") &&
      bind(api->JsGetGlobalObject, "JsGetGlobalObject") &&
      bind(api->JsGetPropertyIdFromName, "JsGetPropertyIdFromName") &&
      bind(api->JsGetProperty, "JsGetProperty") &&
      bind(api->JsSetProperty, "JsSetProperty") &&
      bind(api->JsCreateObject, "JsCreateObject") &&
      bind(api->JsCreateFunction, "JsCreateFunction") &&
      bind(api->JsCallFunction, "JsCallFunction") &&
      bind(api->JsPointerToString, "JsPointerToString") &&
      bind(api->JsStringToPointer, "JsStringToPointer") &&
      bind(api->JsConvertValueToString, "JsConvertValueToString") &&
      bind(api->JsNumberToInt, "JsNumberToInt") &&
      bind(api->JsGetValueType, "JsGetValueType") &&
      bind(api->JsGetUndefinedValue, "JsGetUndefinedValue") &&
      bind(api->JsGetAndClearException, "JsGetAndClearException") &&
      bind(api->JsSetPromiseContinuationCallback,
           "JsSetPromiseContinuationCallback") &&
      bind(api->JsAddRef, "JsAddRef") &&
      bind(api->JsRelease, "JsRelease");

  if (!all_ok) {
    FreeLibrary(chakra_dll_);
    chakra_dll_ = nullptr;
    chakra_available_ = false;
    return false;
  }

  api_ = std::move(api);
  chakra_available_ = true;
  return true;
}

bool MellowWinJsSandbox::EnsureWorkerStarted() {
  if (!EnsureChakraLoaded()) return false;
  std::lock_guard<std::mutex> lock(worker_mutex_);
  if (shutdown_requested_.load()) return false;
  if (!worker_started_) {
    worker_started_ = true;
    worker_thread_ = std::thread(&MellowWinJsSandbox::WorkerLoop, this);
  }
  return true;
}

void MellowWinJsSandbox::PostWorkerCommand(WorkerCommand cmd) {
  {
    std::lock_guard<std::mutex> lock(worker_mutex_);
    command_queue_.push_back(std::move(cmd));
  }
  worker_cv_.notify_all();
}

void MellowWinJsSandbox::PostUiMethodSuccess(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
    flutter::EncodableValue value) {
  if (!result) return;
  HWND target = nullptr;
  UINT msg = 0;
  {
    std::lock_guard<std::mutex> lock(ui_mutex_);
    if (shutdown_requested_.load()) return;
    UiDispatchItem item;
    item.kind = UiDispatchItem::Kind::kMethodSuccess;
    item.result = std::move(result);
    item.payload = std::move(value);
    ui_queue_.push_back(std::move(item));
    target = notify_hwnd_;
    msg = notify_message_;
  }
  if (target && IsWindow(target)) {
    PostMessageW(target, msg, 0, 0);
  }
}

void MellowWinJsSandbox::PostUiHttpRequest(flutter::EncodableValue payload) {
  HWND target = nullptr;
  UINT msg = 0;
  {
    std::lock_guard<std::mutex> lock(ui_mutex_);
    if (shutdown_requested_.load()) return;
    UiDispatchItem item;
    item.kind = UiDispatchItem::Kind::kInvokeDartHttpRequest;
    item.payload = std::move(payload);
    ui_queue_.push_back(std::move(item));
    target = notify_hwnd_;
    msg = notify_message_;
  }
  if (target && IsWindow(target)) {
    PostMessageW(target, msg, 0, 0);
  }
}

void MellowWinJsSandbox::DrainAndDispatchUiEvents() {
  std::deque<UiDispatchItem> items;
  {
    std::lock_guard<std::mutex> lock(ui_mutex_);
    items.swap(ui_queue_);
  }
  for (auto& item : items) {
    if (item.kind == UiDispatchItem::Kind::kMethodSuccess) {
      if (item.result) {
        item.result->Success(item.payload);
      }
    } else if (item.kind == UiDispatchItem::Kind::kInvokeDartHttpRequest) {
      if (channel_) {
        channel_->InvokeMethod(
            "onHttpRequest",
            std::make_unique<flutter::EncodableValue>(item.payload));
      }
    }
  }
}

void MellowWinJsSandbox::Shutdown() {
  const bool was_shutdown = shutdown_requested_.exchange(true);
  if (was_shutdown) return;

  {
    std::lock_guard<std::mutex> lock(ui_mutex_);
    notify_hwnd_ = nullptr;
    channel_ = nullptr;
    ui_queue_.clear();
  }

  {
    std::lock_guard<std::mutex> chakra_lock(chakra_mutex_);
    std::lock_guard<std::mutex> rt_lock(active_runtimes_mutex_);
    if (api_ && api_->JsDisableRuntimeExecution) {
      for (void* rt : active_runtimes_) {
        if (rt) {
          api_->JsDisableRuntimeExecution(rt);
        }
      }
    }
  }

  bool need_join = false;
  {
    std::lock_guard<std::mutex> lock(worker_mutex_);
    if (worker_started_) {
      WorkerCommand cmd;
      cmd.kind = WorkerCommand::Kind::kShutdown;
      command_queue_.push_back(std::move(cmd));
      need_join = worker_thread_.joinable();
    }
  }
  worker_cv_.notify_all();
  if (need_join) {
    worker_thread_.join();
  }

  std::lock_guard<std::mutex> lock(chakra_mutex_);
  api_.reset();
  if (chakra_dll_) {
    FreeLibrary(chakra_dll_);
    chakra_dll_ = nullptr;
  }
  chakra_available_ = false;
}

void MellowWinJsSandbox::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

  if (method == "isAvailable") {
    result->Success(flutter::EncodableValue(EnsureChakraLoaded()));
    return;
  }

  if (method == "loadScript") {
    const std::string source_id = FindStringArg(args, "sourceId");
    const std::string bootstrap_js = FindStringArg(args, "bootstrapJs");
    const std::string script_js = FindStringArg(args, "scriptJs");
    if (source_id.empty() || bootstrap_js.empty() || script_js.empty()) {
      result->Success(flutter::EncodableValue(
          BuildErrorMap("loadScript 缺少必要参数 (sourceId/bootstrapJs/scriptJs)")));
      return;
    }
    if (!EnsureWorkerStarted()) {
      result->Success(flutter::EncodableValue(
          BuildErrorMap("当前 Windows 环境缺少 chakra.dll，JSRT 沙箱不可用")));
      return;
    }

    std::string script_info_json = "{}";
    if (args) {
      auto it = args->find(flutter::EncodableValue("scriptInfo"));
      if (it != args->end()) {
        if (const auto* s = std::get_if<std::string>(&it->second)) {
          flutter::EncodableValue parsed_info;
          if (!s->empty() && (*s)[0] == '{' &&
              ParseJsonToEncodable(*s, &parsed_info)) {
            script_info_json = *s;
          }
        } else if (std::holds_alternative<flutter::EncodableMap>(it->second)) {
          script_info_json.clear();
          EncodeEncodableToJson(it->second, &script_info_json);
        }
      }
    }

    WorkerCommand cmd;
    cmd.kind = WorkerCommand::Kind::kLoadScript;
    cmd.source_id = source_id;
    cmd.bootstrap_js = bootstrap_js;
    cmd.script_js = script_js;
    cmd.script_info_json = std::move(script_info_json);
    cmd.result = std::move(result);
    PostWorkerCommand(std::move(cmd));
    return;
  }

  if (method == "invokeAction") {
    const std::string source_id = FindStringArg(args, "sourceId");
    const std::string source = FindStringArg(args, "source");
    const std::string action = FindStringArg(args, "action");
    std::string info_json = FindStringArg(args, "infoJson");
    if (info_json.empty()) info_json = "{}";

    if (source_id.empty()) {
      result->Success(flutter::EncodableValue(
          BuildErrorMap("sourceId 不能为空")));
      return;
    }
    if (!EnsureWorkerStarted()) {
      result->Success(flutter::EncodableValue(
          BuildErrorMap("Windows JSRT 沙箱不可用")));
      return;
    }

    WorkerCommand cmd;
    cmd.kind = WorkerCommand::Kind::kInvokeAction;
    cmd.source_id = source_id;
    cmd.source = source;
    cmd.action = action;
    cmd.info_json = info_json;
    cmd.result = std::move(result);
    PostWorkerCommand(std::move(cmd));
    return;
  }

  if (method == "deliverHttpResponse") {
    const std::string request_id = FindStringArg(args, "requestId");
    if (request_id.empty() || !EnsureWorkerStarted()) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    std::string resp_json;
    if (args) {
      EncodeEncodableToJson(flutter::EncodableValue(*args), &resp_json);
    } else {
      resp_json = "{}";
    }

    WorkerCommand cmd;
    cmd.kind = WorkerCommand::Kind::kDeliverHttpResponse;
    cmd.request_id = request_id;
    cmd.http_response_json = std::move(resp_json);
    PostWorkerCommand(std::move(cmd));
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "disposeScript") {
    const std::string source_id = FindStringArg(args, "sourceId");
    if (!source_id.empty() && worker_started_) {
      WorkerCommand cmd;
      cmd.kind = WorkerCommand::Kind::kDisposeScript;
      cmd.source_id = source_id;
      PostWorkerCommand(std::move(cmd));
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "disposeAll") {
    if (worker_started_) {
      WorkerCommand cmd;
      cmd.kind = WorkerCommand::Kind::kDisposeAll;
      PostWorkerCommand(std::move(cmd));
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  result->NotImplemented();
}

// ============================================================================
// 专属 JSRT 单线程运行时（仅此线程允许操作 JsRuntimeHandle 与 JsContextRef）
// ============================================================================
void MellowWinJsSandbox::WorkerLoop() {
  struct SessionState {
    std::string source_id;
    uint64_t token = 0;
    JsRuntimeHandle runtime = nullptr;
    JsContextRef context = nullptr;
    bool init_completed = false;
    std::chrono::steady_clock::time_point init_deadline{};
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> init_result;
  };

  struct PendingActionState {
    std::string call_id;
    std::string source_id;
    std::chrono::steady_clock::time_point deadline{};
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  };

  struct TimerEntry {
    uint64_t session_token = 0;
    int timer_id = 0;
    std::chrono::steady_clock::time_point deadline{};
  };

  struct PromiseTaskEntry {
    uint64_t session_token = 0;
    JsValueRef task = nullptr;
  };

  struct RuntimeEnv {
    MellowWinJsSandbox* owner = nullptr;
    MellowWinJsSandbox::ChakraApi* api = nullptr;
    uint64_t next_token = 1;
    uint64_t next_call_seq = 1;
    uintptr_t next_source_ctx = 1;

    std::unordered_map<std::string, std::shared_ptr<SessionState>> sessions_by_id;
    std::unordered_map<uint64_t, std::shared_ptr<SessionState>> sessions_by_token;
    std::unordered_map<std::string, PendingActionState> pending_actions;
    std::unordered_map<std::string, std::string> request_to_source_id;
    std::vector<TimerEntry> timers;
    std::deque<PromiseTaskEntry> promise_tasks;
    std::vector<std::string> pending_dispose_ids;
  };

  RuntimeEnv env;
  env.owner = this;
  env.api = api_.get();
  if (!env.api) {
    // 若运行期符号表缺失，排空并失败响应所有命令
    std::deque<WorkerCommand> pending;
    {
      std::lock_guard<std::mutex> lock(worker_mutex_);
      pending.swap(command_queue_);
    }
    for (auto& cmd : pending) {
      if (cmd.result) {
        PostUiMethodSuccess(
            std::move(cmd.result),
            flutter::EncodableValue(BuildErrorMap("Chakra JSRT 接口未就绪")));
      }
    }
    return;
  }

  struct CallbackHolder {
    static std::string JsValToUtf8(RuntimeEnv* e, JsValueRef val) {
      if (!e || !val) return std::string();
      JsValueRef str_val = nullptr;
      JsValueType type = JsUndefined;
      if (e->api->JsGetValueType(val, &type) != kJsNoError) return std::string();
      if (type == JsUndefined || type == JsNull) return std::string();
      if (type == JsString) {
        str_val = val;
      } else {
        if (e->api->JsConvertValueToString(val, &str_val) != kJsNoError ||
            !str_val) {
          return std::string();
        }
      }
      const wchar_t* ptr = nullptr;
      size_t len = 0;
      if (e->api->JsStringToPointer(str_val, &ptr, &len) != kJsNoError ||
          !ptr) {
        return std::string();
      }
      return WideToUtf8(ptr, len);
    }

    static JsValueRef MakeJsString(RuntimeEnv* e, const std::string& utf8) {
      const std::wstring wide = Utf8ToWide(utf8);
      JsValueRef out = nullptr;
      e->api->JsPointerToString(wide.c_str(), wide.size(), &out);
      return out;
    }

    static JsValueRef MakeUndefined(RuntimeEnv* e) {
      JsValueRef u = nullptr;
      e->api->JsGetUndefinedValue(&u);
      return u;
    }

    static std::string ExtractAndClearException(RuntimeEnv* e) {
      JsValueRef exc = nullptr;
      if (e->api->JsGetAndClearException(&exc) != kJsNoError || !exc) {
        return "脚本执行异常";
      }
      const std::string msg = JsValToUtf8(e, exc);
      return msg.empty() ? "脚本执行异常" : msg;
    }

    // 线程安全单次结束 Session 初始化回调
    static void CompleteSessionInit(RuntimeEnv* e,
                                    const std::shared_ptr<SessionState>& sess,
                                    flutter::EncodableValue response) {
      if (!sess || sess->init_completed) return;
      sess->init_completed = true;
      if (sess->init_result) {
        e->owner->PostUiMethodSuccess(std::move(sess->init_result),
                                      std::move(response));
      }
    }

    static void DisposeSessionById(RuntimeEnv* e,
                                   const std::string& source_id,
                                   const std::string& reason) {
      auto it = e->sessions_by_id.find(source_id);
      if (it == e->sessions_by_id.end()) return;
      auto sess = it->second;
      e->sessions_by_id.erase(it);
      e->sessions_by_token.erase(sess->token);

      if (!sess->init_completed) {
        CompleteSessionInit(e, sess,
                            flutter::EncodableValue(BuildErrorMap(reason)));
      }

      // 清理属于该 session 的定时器和未决 Promise
      e->timers.erase(
          std::remove_if(e->timers.begin(), e->timers.end(),
                         [&](const TimerEntry& t) {
                           return t.session_token == sess->token;
                         }),
          e->timers.end());

      std::deque<PromiseTaskEntry> kept_promises;
      bool switched_for_release = false;
      while (!e->promise_tasks.empty()) {
        auto pt = e->promise_tasks.front();
        e->promise_tasks.pop_front();
        if (pt.session_token == sess->token) {
          if (pt.task) {
            if (!switched_for_release && sess->context) {
              e->api->JsSetCurrentContext(sess->context);
              switched_for_release = true;
            }
            e->api->JsRelease(pt.task, nullptr);
          }
        } else {
          kept_promises.push_back(pt);
        }
      }
      e->promise_tasks.swap(kept_promises);

      for (auto req_it = e->request_to_source_id.begin();
           req_it != e->request_to_source_id.end();) {
        if (req_it->second == source_id) {
          req_it = e->request_to_source_id.erase(req_it);
        } else {
          ++req_it;
        }
      }

      for (auto act_it = e->pending_actions.begin();
           act_it != e->pending_actions.end();) {
        if (act_it->second.source_id == source_id) {
          if (act_it->second.result) {
            e->owner->PostUiMethodSuccess(
                std::move(act_it->second.result),
                flutter::EncodableValue(BuildErrorMap(reason)));
          }
          act_it = e->pending_actions.erase(act_it);
        } else {
          ++act_it;
        }
      }

      e->api->JsSetCurrentContext(nullptr);
      if (sess->context) {
        e->api->JsRelease(sess->context, nullptr);
        sess->context = nullptr;
      }
      if (sess->runtime) {
        JsRuntimeHandle rt_to_dispose = sess->runtime;
        sess->runtime = nullptr;
        {
          std::lock_guard<std::mutex> rt_lock(e->owner->active_runtimes_mutex_);
          auto& rts = e->owner->active_runtimes_;
          rts.erase(std::remove(rts.begin(), rts.end(), rt_to_dispose),
                    rts.end());
        }
        e->api->JsDisposeRuntime(rt_to_dispose);
      }
    }

    static std::pair<RuntimeEnv*, uint64_t> UnpackState(void* state) {
      // callback_state 指向持久化的 SessionCallbackTag
      auto* tag = reinterpret_cast<std::pair<RuntimeEnv*, uint64_t>*>(state);
      if (!tag) return {nullptr, 0};
      return *tag;
    }

    static void CALLBACK PromiseContinuationProc(JsValueRef task,
                                                   void* callback_state) {
      auto [e, token] = UnpackState(callback_state);
      if (!e || !task) return;
      if (e->sessions_by_token.find(token) == e->sessions_by_token.end()) return;
      unsigned int refs = 0;
      if (e->api->JsAddRef(task, &refs) == kJsNoError) {
        e->promise_tasks.push_back({token, task});
      }
    }

    static JsValueRef CALLBACK BridgeOnInited(JsValueRef,
                                              bool,
                                              JsValueRef* args,
                                              unsigned short argc,
                                              void* callback_state) {
      auto [e, token] = UnpackState(callback_state);
      if (!e) return nullptr;
      auto sess_it = e->sessions_by_token.find(token);
      if (sess_it == e->sessions_by_token.end()) return MakeUndefined(e);
      auto sess = sess_it->second;

      const std::string payload_str =
          (argc >= 2) ? JsValToUtf8(e, args[1]) : std::string();
      flutter::EncodableValue parsed;
      if (!ParseJsonToEncodable(payload_str, &parsed) ||
          !std::holds_alternative<flutter::EncodableMap>(parsed)) {
        CompleteSessionInit(
            e, sess,
            flutter::EncodableValue(BuildErrorMap("脚本初始化返回无效载荷")));
        e->pending_dispose_ids.push_back(sess->source_id);
        return MakeUndefined(e);
      }

      const auto& pmap = std::get<flutter::EncodableMap>(parsed);
      bool ok = false;
      auto it_ok = pmap.find(flutter::EncodableValue("ok"));
      auto it_status = pmap.find(flutter::EncodableValue("status"));
      auto it_sources = pmap.find(flutter::EncodableValue("sources"));
      auto it_err = pmap.find(flutter::EncodableValue("error"));

      if (it_ok != pmap.end() && std::holds_alternative<bool>(it_ok->second)) {
        ok = std::get<bool>(it_ok->second);
      } else if (it_status != pmap.end() &&
                 std::holds_alternative<bool>(it_status->second)) {
        ok = std::get<bool>(it_status->second);
      } else if (it_err != pmap.end() &&
                 !std::holds_alternative<std::monostate>(it_err->second)) {
        ok = false;
      } else {
        ok = (it_sources != pmap.end() &&
              std::holds_alternative<flutter::EncodableMap>(it_sources->second));
      }

      flutter::EncodableMap resp;
      resp[flutter::EncodableValue("ok")] = flutter::EncodableValue(ok);
      if (it_sources != pmap.end() &&
          !std::holds_alternative<std::monostate>(it_sources->second)) {
        resp[flutter::EncodableValue("sources")] = it_sources->second;
      } else {
        resp[flutter::EncodableValue("sources")] = flutter::EncodableValue();
      }
      if (it_err != pmap.end() &&
          std::holds_alternative<std::string>(it_err->second)) {
        resp[flutter::EncodableValue("error")] = it_err->second;
      } else {
        resp[flutter::EncodableValue("error")] = flutter::EncodableValue();
      }

      CompleteSessionInit(e, sess, flutter::EncodableValue(std::move(resp)));
      if (!ok) {
        e->pending_dispose_ids.push_back(sess->source_id);
      }
      return MakeUndefined(e);
    }

    static JsValueRef CALLBACK BridgeOnActionResult(JsValueRef,
                                                    bool,
                                                    JsValueRef* args,
                                                    unsigned short argc,
                                                    void* callback_state) {
      auto [e, token] = UnpackState(callback_state);
      (void)token;
      if (!e || argc < 3) return MakeUndefined(e);
      const std::string call_id = JsValToUtf8(e, args[1]);
      const std::string result_str = JsValToUtf8(e, args[2]);
      auto act_it = e->pending_actions.find(call_id);
      if (act_it == e->pending_actions.end()) return MakeUndefined(e);

      flutter::EncodableValue parsed;
      flutter::EncodableMap resp;
      if (!ParseJsonToEncodable(result_str, &parsed) ||
          !std::holds_alternative<flutter::EncodableMap>(parsed)) {
        resp = BuildErrorMap("动作结果 JSON 解析失败");
      } else {
        const auto& rmap = std::get<flutter::EncodableMap>(parsed);
        bool ok = false;
        auto it_ok = rmap.find(flutter::EncodableValue("ok"));
        if (it_ok != rmap.end() && std::holds_alternative<bool>(it_ok->second)) {
          ok = std::get<bool>(it_ok->second);
        }
        resp[flutter::EncodableValue("ok")] = flutter::EncodableValue(ok);
        auto it_data = rmap.find(flutter::EncodableValue("data"));
        resp[flutter::EncodableValue("data")] =
            (it_data != rmap.end()) ? it_data->second : flutter::EncodableValue();
        auto it_err = rmap.find(flutter::EncodableValue("error"));
        resp[flutter::EncodableValue("error")] =
            (it_err != rmap.end()) ? it_err->second : flutter::EncodableValue();
      }

      if (act_it->second.result) {
        e->owner->PostUiMethodSuccess(std::move(act_it->second.result),
                                      flutter::EncodableValue(std::move(resp)));
      }
      e->pending_actions.erase(act_it);
      return MakeUndefined(e);
    }

    static JsValueRef CALLBACK BridgePostHttpRequest(JsValueRef,
                                                     bool,
                                                     JsValueRef* args,
                                                     unsigned short argc,
                                                     void* callback_state) {
      auto [e, token] = UnpackState(callback_state);
      if (!e || argc < 2) return MakeUndefined(e);
      auto sess_it = e->sessions_by_token.find(token);
      if (sess_it == e->sessions_by_token.end()) return MakeUndefined(e);
      const std::string source_id = sess_it->second->source_id;

      const std::string req_str = JsValToUtf8(e, args[1]);
      flutter::EncodableValue parsed;
      if (!ParseJsonToEncodable(req_str, &parsed) ||
          !std::holds_alternative<flutter::EncodableMap>(parsed)) {
        return MakeUndefined(e);
      }

      flutter::EncodableMap payload = std::get<flutter::EncodableMap>(parsed);
      const std::string req_id = FindStringArg(&payload, "requestId");
      if (req_id.empty()) return MakeUndefined(e);

      e->request_to_source_id[req_id] = source_id;
      payload[flutter::EncodableValue("sourceId")] =
          flutter::EncodableValue(source_id);

      if (payload.find(flutter::EncodableValue("method")) == payload.end()) {
        payload[flutter::EncodableValue("method")] =
            flutter::EncodableValue("GET");
      }
      if (payload.find(flutter::EncodableValue("headers")) == payload.end()) {
        payload[flutter::EncodableValue("headers")] =
            flutter::EncodableValue(flutter::EncodableMap{});
      }
      if (payload.find(flutter::EncodableValue("timeoutMs")) == payload.end()) {
        payload[flutter::EncodableValue("timeoutMs")] =
            flutter::EncodableValue(int64_t{10000});
      }

      e->owner->PostUiHttpRequest(flutter::EncodableValue(std::move(payload)));
      return MakeUndefined(e);
    }

    static JsValueRef CALLBACK BridgeScheduleTimer(JsValueRef,
                                                   bool,
                                                   JsValueRef* args,
                                                   unsigned short argc,
                                                   void* callback_state) {
      auto [e, token] = UnpackState(callback_state);
      if (!e || argc < 3) return MakeUndefined(e);
      if (e->sessions_by_token.find(token) == e->sessions_by_token.end()) {
        return MakeUndefined(e);
      }
      int timer_id = 0;
      int delay_ms = 0;
      e->api->JsNumberToInt(args[1], &timer_id);
      e->api->JsNumberToInt(args[2], &delay_ms);
      if (delay_ms < 0) delay_ms = 0;
      if (delay_ms > 60000) delay_ms = 60000;

      TimerEntry entry;
      entry.session_token = token;
      entry.timer_id = timer_id;
      entry.deadline = std::chrono::steady_clock::now() +
                       std::chrono::milliseconds(delay_ms);
      e->timers.push_back(entry);
      return MakeUndefined(e);
    }

    static JsValueRef CALLBACK BridgeCancelTimer(JsValueRef,
                                                 bool,
                                                 JsValueRef* args,
                                                 unsigned short argc,
                                                 void* callback_state) {
      auto [e, token] = UnpackState(callback_state);
      if (!e || argc < 2) return MakeUndefined(e);
      int timer_id = 0;
      e->api->JsNumberToInt(args[1], &timer_id);
      e->timers.erase(
          std::remove_if(e->timers.begin(), e->timers.end(),
                         [&](const TimerEntry& t) {
                           return t.session_token == token &&
                                  t.timer_id == timer_id;
                         }),
          e->timers.end());
      return MakeUndefined(e);
    }

    static void DrainPromiseMicrotasks(RuntimeEnv* e) {
      size_t guard = 0;
      while (!e->promise_tasks.empty() && guard < 2048) {
        ++guard;
        const auto item = e->promise_tasks.front();
        e->promise_tasks.pop_front();
        auto sess_it = e->sessions_by_token.find(item.session_token);
        if (sess_it != e->sessions_by_token.end() && item.task) {
          e->api->JsSetCurrentContext(sess_it->second->context);
          JsValueRef global = nullptr;
          if (e->api->JsGetGlobalObject(&global) == kJsNoError && global) {
            JsValueRef ret = nullptr;
            if (e->api->JsCallFunction(item.task, &global, 1, &ret) !=
                kJsNoError) {
              ExtractAndClearException(e);
            }
          }
        }
        if (item.task) {
          e->api->JsRelease(item.task, nullptr);
        }
      }
    }

    static bool SetBridgeProperty(RuntimeEnv* e,
                                  JsValueRef bridge_obj,
                                  const wchar_t* name,
                                  JsNativeFunction fn,
                                  void* tag) {
      JsPropertyIdRef prop_id = nullptr;
      if (e->api->JsGetPropertyIdFromName(name, &prop_id) != kJsNoError) {
        return false;
      }
      JsValueRef js_fn = nullptr;
      if (e->api->JsCreateFunction(fn, tag, &js_fn) != kJsNoError) {
        return false;
      }
      return e->api->JsSetProperty(bridge_obj, prop_id, js_fn, true) ==
             kJsNoError;
    }

    static bool RunScriptUtf8(RuntimeEnv* e,
                              const std::string& code,
                              const wchar_t* url,
                              std::string* out_error) {
      const std::wstring wcode = Utf8ToWide(code);
      JsValueRef res = nullptr;
      const JsErrorCode err =
          e->api->JsRunScript(wcode.c_str(), e->next_source_ctx++, url, &res);
      if (err != kJsNoError) {
        if (out_error) *out_error = ExtractAndClearException(e);
        return false;
      }
      return true;
    }
  };

  // 保存每会话 token 的稳定回调标签，随 WorkerLoop 结束统一销毁
  std::vector<std::unique_ptr<std::pair<RuntimeEnv*, uint64_t>>> callback_tags;

  for (;;) {
    std::deque<WorkerCommand> cmds;
    {
      std::unique_lock<std::mutex> lock(worker_mutex_);
      if (command_queue_.empty()) {
        auto next_wake =
            std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
        for (const auto& kv : env.sessions_by_id) {
          if (!kv.second->init_completed && kv.second->init_deadline < next_wake) {
            next_wake = kv.second->init_deadline;
          }
        }
        for (const auto& kv : env.pending_actions) {
          if (kv.second.deadline < next_wake) {
            next_wake = kv.second.deadline;
          }
        }
        for (const auto& t : env.timers) {
          if (t.deadline < next_wake) {
            next_wake = t.deadline;
          }
        }
        worker_cv_.wait_until(lock, next_wake, [&] {
          return !command_queue_.empty() || shutdown_requested_.load();
        });
      }
      cmds.swap(command_queue_);
    }

    bool should_exit = shutdown_requested_.load();
    while (!cmds.empty()) {
      auto cmd = std::move(cmds.front());
      cmds.pop_front();

      if (cmd.kind == WorkerCommand::Kind::kShutdown) {
        should_exit = true;
        break;
      }

      if (cmd.kind == WorkerCommand::Kind::kDisposeAll) {
        std::vector<std::string> ids;
        ids.reserve(env.sessions_by_id.size());
        for (const auto& kv : env.sessions_by_id) {
          ids.push_back(kv.first);
        }
        for (const auto& id : ids) {
          CallbackHolder::DisposeSessionById(&env, id, "沙箱已全部销毁");
        }
        continue;
      }

      if (cmd.kind == WorkerCommand::Kind::kDisposeScript) {
        CallbackHolder::DisposeSessionById(&env, cmd.source_id, "脚本实例已被销毁");
        continue;
      }

      if (cmd.kind == WorkerCommand::Kind::kLoadScript) {
        CallbackHolder::DisposeSessionById(&env, cmd.source_id, "已重新加载新脚本");

        // 每个脚本会话独占隔离 JsRuntimeHandle 并禁用后台工作线程，
        // 彻底规避 Windows 系统自带 chakra.dll 多上下文并发 JIT/Recycler 访问冲突
        JsRuntimeHandle rt = nullptr;
        if (env.api->JsCreateRuntime(JsRuntimeAttributeDisableBackgroundWork,
                                     nullptr, &rt) != kJsNoError ||
            !rt) {
          if (cmd.result) {
            PostUiMethodSuccess(
                std::move(cmd.result),
                flutter::EncodableValue(BuildErrorMap("创建 Chakra Runtime 失败")));
          }
          continue;
        }

        JsContextRef ctx = nullptr;
        if (env.api->JsCreateContext(rt, &ctx) != kJsNoError || !ctx) {
          env.api->JsDisposeRuntime(rt);
          if (cmd.result) {
            PostUiMethodSuccess(
                std::move(cmd.result),
                flutter::EncodableValue(BuildErrorMap("创建 JSRT 上下文失败")));
          }
          continue;
        }
        // 显式增加上下文引用计数，防止切换上下文后被 Chakra GC 误回收
        env.api->JsAddRef(ctx, nullptr);

        {
          std::lock_guard<std::mutex> rt_lock(active_runtimes_mutex_);
          active_runtimes_.push_back(rt);
        }

        auto sess = std::make_shared<SessionState>();
        sess->source_id = cmd.source_id;
        sess->token = env.next_token++;
        sess->runtime = rt;
        sess->context = ctx;
        sess->init_completed = false;
        sess->init_deadline =
            std::chrono::steady_clock::now() + std::chrono::milliseconds(8000);
        sess->init_result = std::move(cmd.result);

        env.sessions_by_id[sess->source_id] = sess;
        env.sessions_by_token[sess->token] = sess;

        auto tag = std::make_unique<std::pair<RuntimeEnv*, uint64_t>>(
            &env, sess->token);
        void* tag_ptr = tag.get();
        callback_tags.push_back(std::move(tag));

        env.api->JsSetCurrentContext(ctx);
        env.api->JsSetPromiseContinuationCallback(
            CallbackHolder::PromiseContinuationProc, tag_ptr);

        JsValueRef global = nullptr;
        JsValueRef bridge = nullptr;
        JsPropertyIdRef bridge_prop = nullptr;
        bool setup_ok =
            (env.api->JsGetGlobalObject(&global) == kJsNoError && global &&
             env.api->JsCreateObject(&bridge) == kJsNoError && bridge &&
             env.api->JsGetPropertyIdFromName(L"__mellowBridge", &bridge_prop) ==
                 kJsNoError &&
             CallbackHolder::SetBridgeProperty(
                 &env, bridge, L"onInited", CallbackHolder::BridgeOnInited,
                 tag_ptr) &&
             CallbackHolder::SetBridgeProperty(
                 &env, bridge, L"onActionResult",
                 CallbackHolder::BridgeOnActionResult, tag_ptr) &&
             CallbackHolder::SetBridgeProperty(
                 &env, bridge, L"postHttpRequest",
                 CallbackHolder::BridgePostHttpRequest, tag_ptr) &&
             CallbackHolder::SetBridgeProperty(
                 &env, bridge, L"_scheduleTimer",
                 CallbackHolder::BridgeScheduleTimer, tag_ptr) &&
             CallbackHolder::SetBridgeProperty(
                 &env, bridge, L"_cancelTimer",
                 CallbackHolder::BridgeCancelTimer, tag_ptr) &&
             env.api->JsSetProperty(global, bridge_prop, bridge, true) ==
                 kJsNoError);

        if (!setup_ok) {
          CallbackHolder::DisposeSessionById(&env, sess->source_id,
                                             "注入原生桥接对象失败");
          continue;
        }

        std::string source_id_json;
        AppendJsonEscapedString(sess->source_id, &source_id_json);
        std::string preamble =
            "(function(g){"
            "if(typeof g.globalThis==='undefined'){g.globalThis=g;}"
            "g.__mellowSourceId=" +
            source_id_json +
            ";"
            "g.__mellowScriptInfo=" +
            cmd.script_info_json +
            ";"
            "var __t={};var __nid=1;"
            "g.setTimeout=function(fn,ms){"
            "if(typeof fn!=='function')return 0;"
            "var id=__nid++;"
            "var args=Array.prototype.slice.call(arguments,2);"
            "__t[id]=function(){fn.apply(g,args);};"
            "g.__mellowBridge._scheduleTimer(id,Number(ms)||0);"
            "return id;"
            "};"
            "g.clearTimeout=function(id){"
            "if(!id)return;delete __t[id];"
            "g.__mellowBridge._cancelTimer(Number(id)||0);"
            "};"
            "g.__mellowFireTimer=function(id){"
            "var f=__t[id];if(f){delete __t[id];f();}"
            "};"
            "if(typeof g.console==='undefined'){"
            "g.console={log:function(){},warn:function(){},error:function(){},"
            "info:function(){},debug:function(){}};"
            "}"
            "})(this);";

        std::string run_err;
        if (!CallbackHolder::RunScriptUtf8(&env, preamble, L"mellow_preamble.js",
                                           &run_err) ||
            !CallbackHolder::RunScriptUtf8(&env, cmd.bootstrap_js,
                                           L"lx_bootstrap.js", &run_err) ||
            !CallbackHolder::RunScriptUtf8(&env, cmd.script_js, L"lx_script.js",
                                           &run_err)) {
          CallbackHolder::DisposeSessionById(&env, sess->source_id, run_err);
          continue;
        }

        CallbackHolder::DrainPromiseMicrotasks(&env);
        if (!env.pending_dispose_ids.empty()) {
          auto to_dispose = std::move(env.pending_dispose_ids);
          env.pending_dispose_ids.clear();
          for (const auto& id : to_dispose) {
            CallbackHolder::DisposeSessionById(&env, id, "脚本初始化失败");
          }
        }
        continue;
      }

      if (cmd.kind == WorkerCommand::Kind::kInvokeAction) {
        auto sess_it = env.sessions_by_id.find(cmd.source_id);
        if (sess_it == env.sessions_by_id.end()) {
          if (cmd.result) {
            PostUiMethodSuccess(
                std::move(cmd.result),
                flutter::EncodableValue(
                    BuildErrorMap("落雪脚本沙箱未就绪: " + cmd.source_id)));
          }
          continue;
        }

        auto sess = sess_it->second;
        const std::string call_id =
            "act_" + std::to_string(env.next_call_seq++);
        PendingActionState act;
        act.call_id = call_id;
        act.source_id = cmd.source_id;
        act.deadline =
            std::chrono::steady_clock::now() + std::chrono::milliseconds(10000);
        act.result = std::move(cmd.result);
        env.pending_actions.emplace(call_id, std::move(act));

        env.api->JsSetCurrentContext(sess->context);
        JsValueRef global = nullptr;
        JsPropertyIdRef prop = nullptr;
        JsValueRef fn = nullptr;
        if (env.api->JsGetGlobalObject(&global) != kJsNoError || !global ||
            env.api->JsGetPropertyIdFromName(L"__mellowInvokeAction", &prop) !=
                kJsNoError ||
            env.api->JsGetProperty(global, prop, &fn) != kJsNoError || !fn) {
          auto ait = env.pending_actions.find(call_id);
          if (ait != env.pending_actions.end()) {
            if (ait->second.result) {
              PostUiMethodSuccess(
                  std::move(ait->second.result),
                  flutter::EncodableValue(
                      BuildErrorMap("__mellowInvokeAction 未注册")));
            }
            env.pending_actions.erase(ait);
          }
          continue;
        }

        JsValueType fn_type = JsUndefined;
        if (env.api->JsGetValueType(fn, &fn_type) != kJsNoError ||
            fn_type != JsFunction) {
          auto ait = env.pending_actions.find(call_id);
          if (ait != env.pending_actions.end()) {
            if (ait->second.result) {
              PostUiMethodSuccess(
                  std::move(ait->second.result),
                  flutter::EncodableValue(
                      BuildErrorMap("__mellowInvokeAction 非有效函数")));
            }
            env.pending_actions.erase(ait);
          }
          continue;
        }

        JsValueRef call_args[5] = {
            global,
            CallbackHolder::MakeJsString(&env, cmd.source),
            CallbackHolder::MakeJsString(&env, cmd.action),
            CallbackHolder::MakeJsString(&env, cmd.info_json),
            CallbackHolder::MakeJsString(&env, call_id),
        };
        JsValueRef ret_val = nullptr;
        if (env.api->JsCallFunction(fn, call_args, 5, &ret_val) != kJsNoError) {
          const std::string err = CallbackHolder::ExtractAndClearException(&env);
          auto ait = env.pending_actions.find(call_id);
          if (ait != env.pending_actions.end()) {
            if (ait->second.result) {
              PostUiMethodSuccess(std::move(ait->second.result),
                                  flutter::EncodableValue(BuildErrorMap(err)));
            }
            env.pending_actions.erase(ait);
          }
          continue;
        }

        CallbackHolder::DrainPromiseMicrotasks(&env);
        if (!env.pending_dispose_ids.empty()) {
          auto to_dispose = std::move(env.pending_dispose_ids);
          env.pending_dispose_ids.clear();
          for (const auto& id : to_dispose) {
            CallbackHolder::DisposeSessionById(&env, id, "脚本初始化失败");
          }
        }
        continue;
      }

      if (cmd.kind == WorkerCommand::Kind::kDeliverHttpResponse) {
        auto req_it = env.request_to_source_id.find(cmd.request_id);
        if (req_it == env.request_to_source_id.end()) continue;
        const std::string source_id = req_it->second;
        env.request_to_source_id.erase(req_it);

        auto sess_it = env.sessions_by_id.find(source_id);
        if (sess_it == env.sessions_by_id.end()) continue;

        env.api->JsSetCurrentContext(sess_it->second->context);
        JsValueRef global = nullptr;
        if (env.api->JsGetGlobalObject(&global) != kJsNoError || !global) {
          continue;
        }

        JsPropertyIdRef prop = nullptr;
        JsValueRef fn = nullptr;
        JsValueType fn_type = JsUndefined;
        bool found = false;
        for (const wchar_t* name :
             {L"__mellowDeliverHttpResponse", L"__mellowOnHttpResponse"}) {
          if (env.api->JsGetPropertyIdFromName(name, &prop) == kJsNoError &&
              env.api->JsGetProperty(global, prop, &fn) == kJsNoError && fn &&
              env.api->JsGetValueType(fn, &fn_type) == kJsNoError &&
              fn_type == JsFunction) {
            found = true;
            break;
          }
        }
        if (found) {
          JsValueRef call_args[2] = {
              global,
              CallbackHolder::MakeJsString(&env, cmd.http_response_json),
          };
          JsValueRef ret = nullptr;
          if (env.api->JsCallFunction(fn, call_args, 2, &ret) != kJsNoError) {
            CallbackHolder::ExtractAndClearException(&env);
          }
          CallbackHolder::DrainPromiseMicrotasks(&env);
        }
        continue;
      }
    }

    if (should_exit) {
      break;
    }

    // 1. 触发到期定时器
    const auto now = std::chrono::steady_clock::now();
    std::vector<TimerEntry> due_timers;
    std::vector<TimerEntry> remaining_timers;
    for (const auto& t : env.timers) {
      if (t.deadline <= now) {
        due_timers.push_back(t);
      } else {
        remaining_timers.push_back(t);
      }
    }
    env.timers.swap(remaining_timers);

    for (const auto& t : due_timers) {
      auto sess_it = env.sessions_by_token.find(t.session_token);
      if (sess_it == env.sessions_by_token.end()) continue;
      env.api->JsSetCurrentContext(sess_it->second->context);
      JsValueRef global = nullptr;
      JsPropertyIdRef prop = nullptr;
      JsValueRef fn = nullptr;
      if (env.api->JsGetGlobalObject(&global) == kJsNoError && global &&
          env.api->JsGetPropertyIdFromName(L"__mellowFireTimer", &prop) ==
              kJsNoError &&
          env.api->JsGetProperty(global, prop, &fn) == kJsNoError && fn) {
        std::string fire_arg = std::to_string(t.timer_id);
        JsValueRef call_args[2] = {
            global,
            CallbackHolder::MakeJsString(&env, fire_arg),
        };
        JsValueRef ret = nullptr;
        if (env.api->JsCallFunction(fn, call_args, 2, &ret) != kJsNoError) {
          CallbackHolder::ExtractAndClearException(&env);
        }
        CallbackHolder::DrainPromiseMicrotasks(&env);
      }
    }

    // 2. 检查 8s 初始化超时与 10s 动作调用超时
    const auto check_now = std::chrono::steady_clock::now();
    std::vector<std::string> expired_inits;
    for (const auto& kv : env.sessions_by_id) {
      if (!kv.second->init_completed && kv.second->init_deadline <= check_now) {
        expired_inits.push_back(kv.first);
      }
    }
    for (const auto& id : expired_inits) {
      CallbackHolder::DisposeSessionById(&env, id, "落雪脚本初始化超时 (8s)");
    }

    for (auto act_it = env.pending_actions.begin();
         act_it != env.pending_actions.end();) {
      if (act_it->second.deadline <= check_now) {
        if (act_it->second.result) {
          PostUiMethodSuccess(
              std::move(act_it->second.result),
              flutter::EncodableValue(BuildErrorMap("落雪脚本调用超时 (10s)")));
        }
        act_it = env.pending_actions.erase(act_it);
      } else {
        ++act_it;
      }
    }

    if (!env.pending_dispose_ids.empty()) {
      auto to_dispose = std::move(env.pending_dispose_ids);
      env.pending_dispose_ids.clear();
      for (const auto& id : to_dispose) {
        CallbackHolder::DisposeSessionById(&env, id, "脚本初始化失败");
      }
    }
  }

  // 安全销毁全部活跃会话（逐个释放 Promise 引用、Context 引用与独立 Runtime）
  std::vector<std::string> remaining_ids;
  remaining_ids.reserve(env.sessions_by_id.size());
  for (const auto& kv : env.sessions_by_id) {
    remaining_ids.push_back(kv.first);
  }
  for (const auto& id : remaining_ids) {
    CallbackHolder::DisposeSessionById(&env, id, "沙箱已关闭");
  }
  env.api->JsSetCurrentContext(nullptr);
  env.sessions_by_id.clear();
  env.sessions_by_token.clear();
  env.pending_actions.clear();
  env.timers.clear();
  env.request_to_source_id.clear();
}

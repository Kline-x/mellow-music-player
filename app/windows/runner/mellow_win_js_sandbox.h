#ifndef RUNNER_MELLOW_WIN_JS_SANDBOX_H_
#define RUNNER_MELLOW_WIN_JS_SANDBOX_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/method_result.h>
#include <windows.h>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

// Windows 零体积膨胀落雪自定义源 JS 沙箱
// - 动态 LoadLibraryW(L"chakra.dll") 加载系统内置 Edge JSRT 引擎，0 KB 体积增量；
// - 若系统无 chakra.dll，IsAvailable() 返回 false 供上层回退静态解析；
// - 所有 JSRT 上下文在专属单线程轮询运行（内建 setTimeout/clearTimeout 与 Promise
//   微任务驱动、3s 初始化超时与 10s 动作调用超时），并通过 PostMessageW 在 UI
//   主线程单次响应 Flutter MethodResult 与派发 onHttpRequest SSRF 代理。
class MellowWinJsSandbox {
 public:
  MellowWinJsSandbox(HWND notify_hwnd, UINT notify_message);
  ~MellowWinJsSandbox();

  MellowWinJsSandbox(const MellowWinJsSandbox&) = delete;
  MellowWinJsSandbox& operator=(const MellowWinJsSandbox&) = delete;

  // 绑定 MethodChannel（供回调 Dart onHttpRequest）
  void AttachChannel(
      flutter::MethodChannel<flutter::EncodableValue>* channel);

  // 处理来自 Flutter MethodChannel 的调用（主线程调用）
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // 由主线程在收到 notify_message 时拉取并派发 UI 结果与 onHttpRequest 事件
  void DrainAndDispatchUiEvents();

  // 彻底销毁全部沙箱上下文与专属 JSRT 线程
  void Shutdown();

 private:
  struct UiDispatchItem {
    enum class Kind {
      kMethodSuccess,
      kInvokeDartHttpRequest,
    };
    Kind kind = Kind::kMethodSuccess;
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
    flutter::EncodableValue payload;
  };

  struct WorkerCommand {
    enum class Kind {
      kLoadScript,
      kInvokeAction,
      kDeliverHttpResponse,
      kDisposeScript,
      kDisposeAll,
      kShutdown,
    };
    Kind kind = Kind::kShutdown;
    std::string source_id;
    std::string bootstrap_js;
    std::string script_js;
    std::string script_info_json;
    std::string source;
    std::string action;
    std::string info_json;
    std::string request_id;
    std::string http_response_json;
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  };

  bool EnsureChakraLoaded();
  bool EnsureWorkerStarted();
  void PostWorkerCommand(WorkerCommand cmd);
  void PostUiMethodSuccess(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
      flutter::EncodableValue value);
  void PostUiHttpRequest(flutter::EncodableValue payload);
  void WorkerLoop();

  HWND notify_hwnd_ = nullptr;
  UINT notify_message_ = 0;
  flutter::MethodChannel<flutter::EncodableValue>* channel_ = nullptr;

  std::mutex chakra_mutex_;
  bool chakra_probe_attempted_ = false;
  bool chakra_available_ = false;
  HMODULE chakra_dll_ = nullptr;

  // JSRT 动态符号表在 .cpp 内部由 Pimpl 持有
  struct ChakraApi;
  std::unique_ptr<ChakraApi> api_;

  std::mutex worker_mutex_;
  std::condition_variable worker_cv_;
  std::deque<WorkerCommand> command_queue_;
  bool worker_started_ = false;
  std::atomic<bool> shutdown_requested_{false};
  std::mutex active_runtimes_mutex_;
  std::vector<void*> active_runtimes_;
  std::thread worker_thread_;

  std::mutex ui_mutex_;
  std::deque<UiDispatchItem> ui_queue_;
};

#endif  // RUNNER_MELLOW_WIN_JS_SANDBOX_H_

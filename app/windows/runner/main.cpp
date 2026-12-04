#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr const wchar_t kSingleInstanceMutexName[] =
    L"Local\\MellowMusicSingleInstanceMutex";
constexpr const wchar_t kRunnerWindowClassName[] =
    L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr const wchar_t kAppWindowTitle[] = L"\u6DA6\u97F3";

class ScopedSingleInstanceMutex {
 public:
  explicit ScopedSingleInstanceMutex(HANDLE handle) : handle_(handle) {}
  ~ScopedSingleInstanceMutex() {
    if (handle_ != nullptr) {
      ::ReleaseMutex(handle_);
      ::CloseHandle(handle_);
      handle_ = nullptr;
    }
  }
  ScopedSingleInstanceMutex(const ScopedSingleInstanceMutex&) = delete;
  ScopedSingleInstanceMutex& operator=(const ScopedSingleInstanceMutex&) = delete;

 private:
  HANDLE handle_ = nullptr;
};

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // 单实例互斥校验：若已有润音实例在运行，唤醒其主窗口置前并立即退出
  HANDLE raw_mutex = ::CreateMutexW(nullptr, TRUE, kSingleInstanceMutexName);
  if (raw_mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    ::CloseHandle(raw_mutex);
    HWND existing_hwnd = ::FindWindowW(kRunnerWindowClassName, kAppWindowTitle);
    if (existing_hwnd == nullptr) {
      existing_hwnd = ::FindWindowW(kRunnerWindowClassName, nullptr);
    }
    if (existing_hwnd != nullptr && ::IsWindow(existing_hwnd)) {
      DWORD target_pid = 0;
      ::GetWindowThreadProcessId(existing_hwnd, &target_pid);
      if (target_pid != 0) {
        ::AllowSetForegroundWindow(target_pid);
      } else {
        ::AllowSetForegroundWindow(ASFW_ANY);
      }
      ::SendMessageTimeoutW(existing_hwnd, WM_MELLOW_BRING_TO_FRONT, 0, 0,
                            SMTO_ABORTIFHUNG, 1500, nullptr);
    }
    return EXIT_SUCCESS;
  }
  ScopedSingleInstanceMutex single_instance_guard(raw_mutex);

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(0, 0);
  Win32Window::Size size(1320, 840);
  if (!window.Create(kAppWindowTitle, origin, size)) {
    ::CoUninitialize();
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}

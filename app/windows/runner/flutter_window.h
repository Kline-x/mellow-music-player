#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <shellapi.h>
#include <windows.media.h>
#include <wrl/client.h>

#include <cstdint>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>

#include "floating_lyric_window.h"
#include "mellow_win_audio_engine.h"
#include "mellow_win_js_sandbox.h"
#include "win32_window.h"

#define WM_MELLOW_BRING_TO_FRONT (WM_APP + 209)

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  struct SmtcUiEvent {
    bool is_seek = false;
    std::string button;
    int64_t position_ms = 0;
  };

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Windows System Media Transport Controls (SMTC) & Hardware Media Key Channel
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> smtc_channel_;
  Microsoft::WRL::ComPtr<ABI::Windows::Media::ISystemMediaTransportControls> smtc_;
  Microsoft::WRL::ComPtr<ABI::Windows::Media::ISystemMediaTransportControls2> smtc2_;
  EventRegistrationToken smtc_button_token_ = {};
  EventRegistrationToken smtc_seek_token_ = {};
  bool smtc_button_subscribed_ = false;
  bool smtc_seek_subscribed_ = false;
  std::mutex smtc_event_mutex_;
  std::deque<SmtcUiEvent> smtc_event_queue_;
  std::string last_smtc_track_id_;
  std::string last_smtc_cover_url_;
  std::string original_smtc_title_;
  std::string original_smtc_artist_;
  std::string original_smtc_album_;
  std::string original_smtc_cover_url_;
  std::string current_smtc_lyric_;
  std::string last_applied_smtc_title_;
  std::string last_applied_smtc_artist_;
  bool lockscreen_lyric_enabled_ = true;
  int64_t last_smtc_position_ms_ = 0;
  int64_t last_smtc_duration_ms_ = 0;

  void SetupSmtcChannel();
  void InitWinRtSmtc();
  void ShutdownWinRtSmtc();
  void UpdateWinRtSmtcMetadata(const std::string& title,
                               const std::string& artist,
                               const std::string& album,
                               const std::string& cover_url);
  void ApplyLockscreenLyricState();
  void HandleSmtcLyricUpdate(const flutter::EncodableMap* args,
                             const std::string& direct_lyric = std::string());
  void UpdateWinRtSmtcPlaybackState(bool is_playing);
  void UpdateWinRtSmtcTimeline(int64_t position_ms, int64_t duration_ms);
  void ClearWinRtSmtc();
  void DispatchPendingSmtcEvents();
  void HandleAppCommand(short app_command);

  // Windows System Tray (Shell_NotifyIcon) & Background Close Control
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> tray_channel_;
  NOTIFYICONDATAW nid_ = {};
  bool is_tray_installed_ = false;
  bool minimize_to_tray_ = true;

  void SetupTray();
  void RemoveTray();
  void UpdateTrayTooltip(const std::wstring& tooltip);
  void ShowTrayContextMenu();

  // Windows Independent Transparent Floating Lyric Window & TopMost Channel
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      floating_lyric_channel_;
  std::unique_ptr<FloatingLyricWindow> floating_lyric_window_;
  bool is_always_on_top_ = false;
  bool is_click_through_ = false;
  void SetupFloatingLyricChannel();

  // Windows Native Audio Engine (Media Foundation + XAudio2 DSP)
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      win_audio_channel_;
  std::unique_ptr<MellowWinAudioEngine> win_audio_engine_;
  void SetupWinAudioChannel();
  void DispatchPendingWinAudioEvents();

  // Windows Zero-Bloat LX Custom Source JS Sandbox (Dynamic chakra.dll JSRT)
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      lx_js_sandbox_channel_;
  std::unique_ptr<MellowWinJsSandbox> win_js_sandbox_;
  void SetupLxJsSandboxChannel();
  void DispatchPendingJsSandboxEvents();

  // Windows Framing, Theme & App Installer Channels
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> window_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      app_installer_channel_;
  HWND guarded_flutter_view_hwnd_ = nullptr;
  void SetupWindowChannel();
  void SetupAppInstallerChannel();
  void InstallFlutterViewA11yGuard(HWND view_hwnd);
  void RemoveFlutterViewA11yGuard();
};

#endif  // RUNNER_FLUTTER_WINDOW_H_

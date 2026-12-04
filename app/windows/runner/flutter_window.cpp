#include "flutter_window.h"

#include <roapi.h>
#include <shellapi.h>
#include <shobjidl.h>
#include <systemmediatransportcontrolsinterop.h>
#include <windows.foundation.h>
#include <windows.storage.streams.h>
#include <winstring.h>
#include <wrl/event.h>

#include <algorithm>
#include <cctype>
#include <cstring>
#include <cwctype>
#include <optional>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "utils.h"

#define WM_TRAY_ICON (WM_USER + 101)
#define WM_MELLOW_AUDIO_EVENT (WM_APP + 201)
#define WM_MELLOW_SMTC_EVENT (WM_APP + 202)
#define WM_MELLOW_JS_SANDBOX_EVENT (WM_APP + 203)

#define IDM_TRAY_SHOW 1001
#define IDM_TRAY_PLAY_PAUSE 1002
#define IDM_TRAY_PREV 1003
#define IDM_TRAY_NEXT 1004
#define IDM_TRAY_EXIT 1005
#define IDM_TRAY_FLOATING_LYRIC 1006
#define IDM_TRAY_TOPMOST 1007
#define IDM_TRAY_UNLOCK_LYRIC 1008

#ifndef FLUTTER_VERSION
#define FLUTTER_VERSION "1.1.4"
#endif

#ifndef FLUTTER_VERSION_BUILD
#define FLUTTER_VERSION_BUILD 6
#endif

namespace {

std::wstring Utf8ToWide(const std::string& str) {
  if (str.empty()) return std::wstring();
  const int size = MultiByteToWideChar(
      CP_UTF8, 0, str.data(), static_cast<int>(str.size()), nullptr, 0);
  if (size <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, str.data(), static_cast<int>(str.size()),
                      out.data(), size);
  return out;
}

class ScopedHString {
 public:
  explicit ScopedHString(const wchar_t* text) {
    if (text) {
      WindowsCreateString(text, static_cast<UINT32>(wcslen(text)), &hstr_);
    }
  }
  explicit ScopedHString(const std::wstring& text) {
    WindowsCreateString(text.c_str(), static_cast<UINT32>(text.size()), &hstr_);
  }
  ~ScopedHString() {
    if (hstr_) {
      WindowsDeleteString(hstr_);
      hstr_ = nullptr;
    }
  }
  ScopedHString(const ScopedHString&) = delete;
  ScopedHString& operator=(const ScopedHString&) = delete;

  HSTRING Get() const { return hstr_; }

 private:
  HSTRING hstr_ = nullptr;
};

std::string FindStringArg(const flutter::EncodableMap* args, const char* key) {
  if (!args) return std::string();
  auto it = args->find(flutter::EncodableValue(key));
  if (it == args->end()) return std::string();
  if (const auto* val = std::get_if<std::string>(&it->second)) {
    return *val;
  }
  return std::string();
}

std::optional<bool> FindBoolArg(const flutter::EncodableMap* args,
                                const char* key) {
  if (!args) return std::nullopt;
  auto it = args->find(flutter::EncodableValue(key));
  if (it == args->end()) return std::nullopt;
  if (const auto* val = std::get_if<bool>(&it->second)) {
    return *val;
  }
  return std::nullopt;
}

std::optional<int64_t> FindInt64Arg(const flutter::EncodableMap* args,
                                    const char* key) {
  if (!args) return std::nullopt;
  auto it = args->find(flutter::EncodableValue(key));
  if (it == args->end()) return std::nullopt;
  if (const auto* val32 = std::get_if<int32_t>(&it->second)) {
    return static_cast<int64_t>(*val32);
  }
  if (const auto* val64 = std::get_if<int64_t>(&it->second)) {
    return *val64;
  }
  if (const auto* vald = std::get_if<double>(&it->second)) {
    return static_cast<int64_t>(*vald);
  }
  return std::nullopt;
}

std::optional<double> FindDoubleArg(const flutter::EncodableMap* args,
                                    const char* key) {
  if (!args) return std::nullopt;
  auto it = args->find(flutter::EncodableValue(key));
  if (it == args->end()) return std::nullopt;
  if (const auto* vald = std::get_if<double>(&it->second)) {
    return *vald;
  }
  if (const auto* val32 = std::get_if<int32_t>(&it->second)) {
    return static_cast<double>(*val32);
  }
  if (const auto* val64 = std::get_if<int64_t>(&it->second)) {
    return static_cast<double>(*val64);
  }
  return std::nullopt;
}

std::string TrimAsciiWhitespace(const std::string& input) {
  size_t start = 0;
  while (start < input.size() &&
         (input[start] == ' ' || input[start] == '\t' ||
          input[start] == '\r' || input[start] == '\n')) {
    ++start;
  }
  size_t end = input.size();
  while (end > start &&
         (input[end - 1] == ' ' || input[end - 1] == '\t' ||
          input[end - 1] == '\r' || input[end - 1] == '\n')) {
    --end;
  }
  return input.substr(start, end - start);
}

bool StartsWithIgnoreCase(const std::string& str, const char* prefix) {
  const size_t prefix_len = strlen(prefix);
  if (str.size() < prefix_len) return false;
  for (size_t i = 0; i < prefix_len; ++i) {
    const unsigned char c1 = static_cast<unsigned char>(str[i]);
    const unsigned char c2 = static_cast<unsigned char>(prefix[i]);
    if (std::tolower(c1) != std::tolower(c2)) {
      return false;
    }
  }
  return true;
}

bool EndsWithIgnoreCaseW(const std::wstring& str, const wchar_t* suffix) {
  const size_t suffix_len = wcslen(suffix);
  if (str.size() < suffix_len) return false;
  const size_t offset = str.size() - suffix_len;
  for (size_t i = 0; i < suffix_len; ++i) {
    if (towlower(str[offset + i]) != towlower(suffix[i])) {
      return false;
    }
  }
  return true;
}

bool IsValidHttpOrHttpsUrl(const std::string& url) {
  if (url.empty()) return false;
  if (!StartsWithIgnoreCase(url, "http://") &&
      !StartsWithIgnoreCase(url, "https://")) {
    return false;
  }
  for (const unsigned char ch : url) {
    if (ch < 0x20 || ch == 0x7F || ch == '"' || ch == ' ') {
      return false;
    }
  }
  return true;
}

constexpr const wchar_t kFlutterViewOrigWndProcProp[] =
    L"MellowFlutterViewOrigWndProc";

// 检测 Windows 系统是否真正开启了屏幕阅读器（如讲述人 / NVDA）。
// 仅在屏幕阅读器开启时放行 WM_GETOBJECT 给 flutter_windows.dll，
// 防止 ChsIME / TextInputHost / TabTip 等常规进程发送 UIA 探测误激活
// Flutter 3.47.x AccessibilityBridge::CreateRemoveReparentedNodesUpdate 空指针崩溃。
bool IsWindowsScreenReaderActive() {
  BOOL screen_reader = FALSE;
  if (::SystemParametersInfoW(SPI_GETSCREENREADER, 0, &screen_reader, 0)) {
    return screen_reader != FALSE;
  }
  return false;
}

LRESULT CALLBACK FlutterViewA11yGuardProc(HWND hwnd,
                                          UINT message,
                                          WPARAM wparam,
                                          LPARAM lparam) {
  auto orig_proc = reinterpret_cast<WNDPROC>(
      ::GetPropW(hwnd, kFlutterViewOrigWndProcProp));
  if (message == WM_GETOBJECT && !IsWindowsScreenReaderActive()) {
    return ::DefWindowProcW(hwnd, message, wparam, lparam);
  }
  if (message == WM_NCDESTROY) {
    ::RemovePropW(hwnd, kFlutterViewOrigWndProcProp);
    if (orig_proc) {
      ::SetWindowLongPtrW(hwnd, GWLP_WNDPROC,
                          reinterpret_cast<LONG_PTR>(orig_proc));
    }
  }
  if (orig_proc) {
    return ::CallWindowProcW(orig_proc, hwnd, message, wparam, lparam);
  }
  return ::DefWindowProcW(hwnd, message, wparam, lparam);
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetupSmtcChannel();
  SetupTray();
  SetupFloatingLyricChannel();
  SetupWinAudioChannel();
  SetupLxJsSandboxChannel();
  SetupWindowChannel();
  SetupAppInstallerChannel();
  HWND view_hwnd = flutter_controller_->view()->GetNativeWindow();
  InstallFlutterViewA11yGuard(view_hwnd);
  SetChildContent(view_hwnd);

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    HWND hwnd = this->GetHandle();
    if (hwnd != nullptr && ::IsWindow(hwnd)) {
      this->Show();
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (win_js_sandbox_) {
    win_js_sandbox_->Shutdown();
    win_js_sandbox_ = nullptr;
  }
  if (win_audio_engine_) {
    win_audio_engine_->Shutdown();
    win_audio_engine_ = nullptr;
  }
  if (floating_lyric_window_) {
    floating_lyric_window_->Destroy();
    floating_lyric_window_ = nullptr;
  }
  ShutdownWinRtSmtc();
  RemoveTray();

  app_installer_channel_ = nullptr;
  window_channel_ = nullptr;
  lx_js_sandbox_channel_ = nullptr;
  win_audio_channel_ = nullptr;
  floating_lyric_channel_ = nullptr;
  tray_channel_ = nullptr;
  smtc_channel_ = nullptr;

  if (flutter_controller_) {
    RemoveFlutterViewA11yGuard();
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::InitWinRtSmtc() {
  if (smtc_) return;
  HWND hwnd = GetHandle();
  if (!hwnd) return;

  ScopedHString smtc_class_id(RuntimeClass_Windows_Media_SystemMediaTransportControls);
  Microsoft::WRL::ComPtr<ISystemMediaTransportControlsInterop> interop;
  HRESULT hr = RoGetActivationFactory(smtc_class_id.Get(), IID_PPV_ARGS(&interop));
  if (hr == CO_E_NOTINITIALIZED) {
    RoInitialize(RO_INIT_SINGLETHREADED);
    hr = RoGetActivationFactory(smtc_class_id.Get(), IID_PPV_ARGS(&interop));
  }
  if (FAILED(hr) || !interop) {
    return;
  }

  hr = interop->GetForWindow(hwnd, IID_PPV_ARGS(&smtc_));
  if (FAILED(hr) || !smtc_) {
    return;
  }

  smtc_->put_IsEnabled(TRUE);
  smtc_->put_IsPlayEnabled(TRUE);
  smtc_->put_IsPauseEnabled(TRUE);
  smtc_->put_IsNextEnabled(TRUE);
  smtc_->put_IsPreviousEnabled(TRUE);
  smtc_->put_IsStopEnabled(TRUE);
  smtc_->put_PlaybackStatus(ABI::Windows::Media::MediaPlaybackStatus_Closed);

  using ButtonHandler = ABI::Windows::Foundation::ITypedEventHandler<
      ABI::Windows::Media::SystemMediaTransportControls*,
      ABI::Windows::Media::SystemMediaTransportControlsButtonPressedEventArgs*>;
  auto button_cb = Microsoft::WRL::Callback<ButtonHandler>(
      [this](
          ABI::Windows::Media::ISystemMediaTransportControls*,
          ABI::Windows::Media::ISystemMediaTransportControlsButtonPressedEventArgs*
              args) -> HRESULT {
        if (!args) return S_OK;
        ABI::Windows::Media::SystemMediaTransportControlsButton button =
            ABI::Windows::Media::SystemMediaTransportControlsButton_Play;
        if (SUCCEEDED(args->get_Button(&button))) {
          std::string action;
          switch (button) {
            case ABI::Windows::Media::SystemMediaTransportControlsButton_Play:
              action = "play";
              break;
            case ABI::Windows::Media::SystemMediaTransportControlsButton_Pause:
              action = "pause";
              break;
            case ABI::Windows::Media::SystemMediaTransportControlsButton_Next:
              action = "next";
              break;
            case ABI::Windows::Media::SystemMediaTransportControlsButton_Previous:
              action = "previous";
              break;
            case ABI::Windows::Media::SystemMediaTransportControlsButton_Stop:
              action = "stop";
              break;
            default:
              break;
          }
          if (!action.empty()) {
            {
              std::lock_guard<std::mutex> lock(smtc_event_mutex_);
              SmtcUiEvent ev;
              ev.is_seek = false;
              ev.button = std::move(action);
              smtc_event_queue_.push_back(std::move(ev));
            }
            HWND target = GetHandle();
            if (target && IsWindow(target)) {
              PostMessageW(target, WM_MELLOW_SMTC_EVENT, 0, 0);
            }
          }
        }
        return S_OK;
      });
  if (button_cb &&
      SUCCEEDED(smtc_->add_ButtonPressed(button_cb.Get(), &smtc_button_token_))) {
    smtc_button_subscribed_ = true;
  }

  if (SUCCEEDED(smtc_.As(&smtc2_)) && smtc2_) {
    using SeekHandler = ABI::Windows::Foundation::ITypedEventHandler<
        ABI::Windows::Media::SystemMediaTransportControls*,
        ABI::Windows::Media::PlaybackPositionChangeRequestedEventArgs*>;
    auto seek_cb = Microsoft::WRL::Callback<SeekHandler>(
        [this](
            ABI::Windows::Media::ISystemMediaTransportControls*,
            ABI::Windows::Media::IPlaybackPositionChangeRequestedEventArgs* args)
            -> HRESULT {
          if (!args) return S_OK;
          ABI::Windows::Foundation::TimeSpan ts = {};
          if (SUCCEEDED(args->get_RequestedPlaybackPosition(&ts))) {
            const int64_t pos_ms =
                (std::max)(int64_t{0}, static_cast<int64_t>(ts.Duration / 10000LL));
            {
              std::lock_guard<std::mutex> lock(smtc_event_mutex_);
              SmtcUiEvent ev;
              ev.is_seek = true;
              ev.position_ms = pos_ms;
              smtc_event_queue_.push_back(std::move(ev));
            }
            HWND target = GetHandle();
            if (target && IsWindow(target)) {
              PostMessageW(target, WM_MELLOW_SMTC_EVENT, 0, 0);
            }
          }
          return S_OK;
        });
    if (seek_cb &&
        SUCCEEDED(smtc2_->add_PlaybackPositionChangeRequested(
            seek_cb.Get(), &smtc_seek_token_))) {
      smtc_seek_subscribed_ = true;
    }
  }
}

void FlutterWindow::ShutdownWinRtSmtc() {
  if (smtc2_ && smtc_seek_subscribed_) {
    smtc2_->remove_PlaybackPositionChangeRequested(smtc_seek_token_);
    smtc_seek_subscribed_ = false;
  }
  if (smtc_ && smtc_button_subscribed_) {
    smtc_->remove_ButtonPressed(smtc_button_token_);
    smtc_button_subscribed_ = false;
  }
  smtc2_.Reset();
  smtc_.Reset();
}

void FlutterWindow::UpdateWinRtSmtcMetadata(const std::string& title,
                                            const std::string& artist,
                                            const std::string& album,
                                            const std::string& cover_url) {
  InitWinRtSmtc();
  if (!smtc_) return;

  Microsoft::WRL::ComPtr<
      ABI::Windows::Media::ISystemMediaTransportControlsDisplayUpdater>
      updater;
  if (FAILED(smtc_->get_DisplayUpdater(&updater)) || !updater) {
    return;
  }

  updater->put_Type(ABI::Windows::Media::MediaPlaybackType_Music);
  Microsoft::WRL::ComPtr<ABI::Windows::Media::IMusicDisplayProperties> music;
  if (SUCCEEDED(updater->get_MusicProperties(&music)) && music) {
    const ScopedHString h_title(Utf8ToWide(title.empty() ? "润音" : title));
    const ScopedHString h_artist(Utf8ToWide(artist));
    const ScopedHString h_album(Utf8ToWide(album));
    music->put_Title(h_title.Get());
    music->put_Artist(h_artist.Get());
    Microsoft::WRL::ComPtr<ABI::Windows::Media::IMusicDisplayProperties2>
        music2;
    if (SUCCEEDED(music.As(&music2)) && music2) {
      music2->put_AlbumTitle(h_album.Get());
    }
  }

  // 按 cover_url 去重，避免同专辑/同曲目重复更新导致系统卡片封面反复下载闪烁
  if (cover_url != last_smtc_cover_url_) {
    last_smtc_cover_url_ = cover_url;
    if (cover_url.rfind("http://", 0) == 0 ||
        cover_url.rfind("https://", 0) == 0) {
      ScopedHString uri_class_id(RuntimeClass_Windows_Foundation_Uri);
      Microsoft::WRL::ComPtr<ABI::Windows::Foundation::IUriRuntimeClassFactory>
          uri_factory;
      if (SUCCEEDED(RoGetActivationFactory(uri_class_id.Get(),
                                           IID_PPV_ARGS(&uri_factory))) &&
          uri_factory) {
        ScopedHString h_uri(Utf8ToWide(cover_url));
        Microsoft::WRL::ComPtr<ABI::Windows::Foundation::IUriRuntimeClass> uri;
        if (SUCCEEDED(uri_factory->CreateUri(h_uri.Get(), &uri)) && uri) {
          ScopedHString stream_ref_id(
              RuntimeClass_Windows_Storage_Streams_RandomAccessStreamReference);
          Microsoft::WRL::ComPtr<
              ABI::Windows::Storage::Streams::IRandomAccessStreamReferenceStatics>
              stream_statics;
          if (SUCCEEDED(RoGetActivationFactory(
                  stream_ref_id.Get(), IID_PPV_ARGS(&stream_statics))) &&
              stream_statics) {
            Microsoft::WRL::ComPtr<
                ABI::Windows::Storage::Streams::IRandomAccessStreamReference>
                thumb;
            if (SUCCEEDED(stream_statics->CreateFromUri(uri.Get(), &thumb)) &&
                thumb) {
              updater->put_Thumbnail(thumb.Get());
            }
          }
        }
      }
    } else {
      updater->put_Thumbnail(nullptr);
    }
  }

  updater->Update();
}

void FlutterWindow::UpdateWinRtSmtcPlaybackState(bool is_playing) {
  if (floating_lyric_window_) {
    floating_lyric_window_->SetPlaying(is_playing);
  }
  InitWinRtSmtc();
  if (!smtc_) return;
  smtc_->put_IsEnabled(TRUE);
  smtc_->put_PlaybackStatus(
      is_playing ? ABI::Windows::Media::MediaPlaybackStatus_Playing
                 : ABI::Windows::Media::MediaPlaybackStatus_Paused);
}

void FlutterWindow::ApplyLockscreenLyricState() {
  std::string display_title;
  std::string display_artist;
  if (lockscreen_lyric_enabled_ && !current_smtc_lyric_.empty()) {
    display_title = current_smtc_lyric_;
    display_artist = original_smtc_title_;
    if (!original_smtc_artist_.empty()) {
      display_artist = display_artist.empty()
                           ? original_smtc_artist_
                           : (display_artist + " - " + original_smtc_artist_);
    }
  } else {
    if (original_smtc_title_.empty() && original_smtc_artist_.empty() &&
        original_smtc_album_.empty()) {
      return;
    }
    display_title = original_smtc_title_;
    display_artist = original_smtc_artist_;
  }

  if (display_title == last_applied_smtc_title_ &&
      display_artist == last_applied_smtc_artist_ &&
      original_smtc_cover_url_ == last_smtc_cover_url_) {
    return;
  }
  last_applied_smtc_title_ = display_title;
  last_applied_smtc_artist_ = display_artist;
  UpdateWinRtSmtcMetadata(display_title, display_artist, original_smtc_album_,
                          original_smtc_cover_url_);
}

void FlutterWindow::HandleSmtcLyricUpdate(const flutter::EncodableMap* args,
                                          const std::string& direct_lyric) {
  std::string raw_lyric = direct_lyric;
  if (raw_lyric.empty() && args) {
    raw_lyric = FindStringArg(args, "lyric");
    if (raw_lyric.empty()) {
      raw_lyric = FindStringArg(args, "currentLine");
    }
  }
  if (args) {
    const auto enabled_opt = FindBoolArg(args, "enabled");
    if (enabled_opt.has_value()) {
      lockscreen_lyric_enabled_ = *enabled_opt;
    } else {
      const auto lock_opt = FindBoolArg(args, "lockscreenEnabled");
      if (lock_opt.has_value()) {
        lockscreen_lyric_enabled_ = *lock_opt;
      }
    }
    if (original_smtc_title_.empty()) {
      const std::string fallback_title = FindStringArg(args, "title");
      if (!fallback_title.empty()) {
        original_smtc_title_ = fallback_title;
      }
    }
    if (original_smtc_artist_.empty()) {
      const std::string fallback_artist = FindStringArg(args, "artist");
      if (!fallback_artist.empty()) {
        original_smtc_artist_ = fallback_artist;
      }
    }
  }
  current_smtc_lyric_ = TrimAsciiWhitespace(raw_lyric);
  ApplyLockscreenLyricState();
}

void FlutterWindow::UpdateWinRtSmtcTimeline(int64_t position_ms,
                                            int64_t duration_ms) {
  InitWinRtSmtc();
  if (!smtc2_) return;

  last_smtc_position_ms_ = (std::max)(int64_t{0}, position_ms);
  last_smtc_duration_ms_ = (std::max)(int64_t{0}, duration_ms);

  ScopedHString tl_class_id(
      RuntimeClass_Windows_Media_SystemMediaTransportControlsTimelineProperties);
  Microsoft::WRL::ComPtr<IInspectable> inspectable;
  if (FAILED(RoActivateInstance(tl_class_id.Get(), &inspectable)) ||
      !inspectable) {
    return;
  }

  Microsoft::WRL::ComPtr<
      ABI::Windows::Media::ISystemMediaTransportControlsTimelineProperties>
      timeline;
  if (FAILED(inspectable.As(&timeline)) || !timeline) {
    return;
  }

  const int64_t safe_dur = last_smtc_duration_ms_;
  const int64_t safe_pos =
      (std::max)(int64_t{0}, (std::min)(last_smtc_position_ms_,
                                        safe_dur > 0 ? safe_dur : last_smtc_position_ms_));

  timeline->put_StartTime({0});
  timeline->put_MinSeekTime({0});
  timeline->put_Position({safe_pos * 10000LL});
  timeline->put_EndTime({safe_dur * 10000LL});
  timeline->put_MaxSeekTime({safe_dur * 10000LL});

  smtc2_->UpdateTimelineProperties(timeline.Get());
}

void FlutterWindow::ClearWinRtSmtc() {
  last_smtc_track_id_.clear();
  last_smtc_cover_url_.clear();
  original_smtc_title_.clear();
  original_smtc_artist_.clear();
  original_smtc_album_.clear();
  original_smtc_cover_url_.clear();
  current_smtc_lyric_.clear();
  last_applied_smtc_title_.clear();
  last_applied_smtc_artist_.clear();
  last_smtc_position_ms_ = 0;
  last_smtc_duration_ms_ = 0;
  if (floating_lyric_window_) {
    floating_lyric_window_->SetPlaying(false);
  }
  if (!smtc_) return;
  Microsoft::WRL::ComPtr<
      ABI::Windows::Media::ISystemMediaTransportControlsDisplayUpdater>
      updater;
  if (SUCCEEDED(smtc_->get_DisplayUpdater(&updater)) && updater) {
    updater->ClearAll();
    updater->Update();
  }
  smtc_->put_PlaybackStatus(ABI::Windows::Media::MediaPlaybackStatus_Closed);
}

void FlutterWindow::DispatchPendingSmtcEvents() {
  std::vector<SmtcUiEvent> events;
  {
    std::lock_guard<std::mutex> lock(smtc_event_mutex_);
    while (!smtc_event_queue_.empty()) {
      events.push_back(std::move(smtc_event_queue_.front()));
      smtc_event_queue_.pop_front();
    }
  }
  for (const auto& ev : events) {
    if (ev.is_seek) {
      if (smtc_channel_) {
        flutter::EncodableMap args;
        args[flutter::EncodableValue("positionMs")] =
            flutter::EncodableValue(ev.position_ms);
        smtc_channel_->InvokeMethod(
            "onSeekRequested", std::make_unique<flutter::EncodableValue>(args));
      } else if (win_audio_channel_) {
        flutter::EncodableMap args;
        args[flutter::EncodableValue("positionMs")] =
            flutter::EncodableValue(ev.position_ms);
        win_audio_channel_->InvokeMethod(
            "onSeekTo", std::make_unique<flutter::EncodableValue>(args));
      }
    } else {
      if (smtc_channel_) {
        flutter::EncodableMap args;
        args[flutter::EncodableValue("button")] =
            flutter::EncodableValue(ev.button);
        smtc_channel_->InvokeMethod(
            "onButtonPressed", std::make_unique<flutter::EncodableValue>(args));
      } else if (win_audio_channel_) {
        flutter::EncodableMap args;
        args[flutter::EncodableValue("action")] =
            flutter::EncodableValue(ev.button);
        win_audio_channel_->InvokeMethod(
            "onMediaButton", std::make_unique<flutter::EncodableValue>(args));
      }
    }
  }
}

void FlutterWindow::SetupSmtcChannel() {
  if (!flutter_controller_ || !flutter_controller_->engine()) return;

  smtc_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.kline.mellow_music/smtc",
          &flutter::StandardMethodCodec::GetInstance());

  smtc_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "init") {
          this->InitWinRtSmtc();
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "updateMetadata") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          std::string track_id = FindStringArg(args, "id");
          if (track_id.empty()) {
            track_id = FindStringArg(args, "trackId");
          }
          const bool track_changed =
              !track_id.empty() && track_id != last_smtc_track_id_;
          if (track_changed) {
            last_smtc_track_id_ = track_id;
            last_smtc_position_ms_ = 0;
            current_smtc_lyric_.clear();
          }

          original_smtc_title_ = FindStringArg(args, "title");
          original_smtc_artist_ = FindStringArg(args, "artist");
          original_smtc_album_ = FindStringArg(args, "album");
          original_smtc_cover_url_ = FindStringArg(args, "coverUrl");
          if (track_changed) {
            last_applied_smtc_title_.clear();
            last_applied_smtc_artist_.clear();
          }
          this->ApplyLockscreenLyricState();

          const auto duration_ms = FindInt64Arg(args, "durationMs");
          const auto position_ms = FindInt64Arg(args, "positionMs");
          if (position_ms.has_value()) {
            last_smtc_position_ms_ = (std::max)(int64_t{0}, *position_ms);
          }
          if (duration_ms.has_value()) {
            last_smtc_duration_ms_ = (std::max)(int64_t{0}, *duration_ms);
            if (position_ms.has_value() || track_changed) {
              this->UpdateWinRtSmtcTimeline(last_smtc_position_ms_,
                                            last_smtc_duration_ms_);
            }
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "updateLyricLine") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          std::string direct;
          if (!args && call.arguments()) {
            if (const auto* s = std::get_if<std::string>(call.arguments())) {
              direct = *s;
            }
          }
          this->HandleSmtcLyricUpdate(args, direct);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "updatePlaybackState") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          const bool playing = FindBoolArg(args, "isPlaying").value_or(false);
          this->UpdateWinRtSmtcPlaybackState(playing);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "updateTimeline") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          const int64_t pos_ms =
              FindInt64Arg(args, "positionMs").value_or(0);
          const int64_t dur_ms =
              FindInt64Arg(args, "durationMs").value_or(0);
          this->UpdateWinRtSmtcTimeline(pos_ms, dur_ms);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "clear") {
          this->ClearWinRtSmtc();
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::HandleAppCommand(short app_command) {
  std::string action;
  switch (app_command) {
    case APPCOMMAND_MEDIA_PLAY_PAUSE:
      action = "toggleplay";
      break;
    case APPCOMMAND_MEDIA_PLAY:
      action = "play";
      break;
    case APPCOMMAND_MEDIA_PAUSE:
      action = "pause";
      break;
    case APPCOMMAND_MEDIA_NEXTTRACK:
      action = "next";
      break;
    case APPCOMMAND_MEDIA_PREVIOUSTRACK:
      action = "previous";
      break;
    case APPCOMMAND_MEDIA_STOP:
      action = "stop";
      break;
  }

  if (!action.empty()) {
    if (smtc_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("button")] = flutter::EncodableValue(action);
      smtc_channel_->InvokeMethod(
          "onButtonPressed", std::make_unique<flutter::EncodableValue>(args));
    } else if (win_audio_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("action")] = flutter::EncodableValue(action);
      win_audio_channel_->InvokeMethod(
          "onMediaButton", std::make_unique<flutter::EncodableValue>(args));
    }
  }
}

void FlutterWindow::SetupTray() {
  if (!flutter_controller_ || !flutter_controller_->engine()) return;

  HWND hwnd = GetHandle();
  if (!hwnd) return;

  memset(&nid_, 0, sizeof(NOTIFYICONDATAW));
  nid_.cbSize = sizeof(NOTIFYICONDATAW);
  nid_.hWnd = hwnd;
  nid_.uID = 1;
  nid_.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  nid_.uCallbackMessage = WM_TRAY_ICON;
  nid_.hIcon =
      LoadIcon(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON));
  wcscpy_s(nid_.szTip, L"Mellow Music · 润音");
  Shell_NotifyIconW(NIM_ADD, &nid_);
  is_tray_installed_ = true;

  tray_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.kline.mellow_music/tray",
          &flutter::StandardMethodCodec::GetInstance());

  tray_channel_->SetMethodCallHandler(
      [this, hwnd](const flutter::MethodCall<flutter::EncodableValue>& call,
                   std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                       result) {
        if (call.method_name() == "init") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          const auto min_to_tray = FindBoolArg(args, "minimizeToTray");
          if (min_to_tray.has_value()) {
            this->minimize_to_tray_ = *min_to_tray;
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "setMinimizeToTray") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          const auto enabled = FindBoolArg(args, "enabled");
          if (enabled.has_value()) {
            this->minimize_to_tray_ = *enabled;
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "updateTrayTooltip") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          const std::string tip = FindStringArg(args, "tooltip");
          if (!tip.empty()) {
            this->UpdateTrayTooltip(Utf8ToWide(tip));
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "showWindow") {
          ShowWindow(hwnd, SW_RESTORE);
          SetForegroundWindow(hwnd);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "hideWindow") {
          ShowWindow(hwnd, SW_HIDE);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "minimizeWindow") {
          ShowWindow(hwnd, SW_MINIMIZE);
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::RemoveTray() {
  if (is_tray_installed_) {
    Shell_NotifyIconW(NIM_DELETE, &nid_);
    is_tray_installed_ = false;
  }
}

void FlutterWindow::UpdateTrayTooltip(const std::wstring& tooltip) {
  if (!is_tray_installed_) return;
  wcsncpy_s(nid_.szTip, tooltip.c_str(), _countof(nid_.szTip) - 1);
  nid_.szTip[_countof(nid_.szTip) - 1] = L'\0';
  nid_.uFlags = NIF_TIP;
  Shell_NotifyIconW(NIM_MODIFY, &nid_);
}

void FlutterWindow::ShowTrayContextMenu() {
  POINT pt;
  GetCursorPos(&pt);
  HMENU hMenu = CreatePopupMenu();
  if (!hMenu) return;

  const bool lyric_visible =
      floating_lyric_window_ && floating_lyric_window_->IsVisible();

  AppendMenuW(hMenu, MF_STRING, IDM_TRAY_SHOW, L"显示主界面");
  AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(hMenu, MF_STRING, IDM_TRAY_PLAY_PAUSE, L"播放 / 暂停");
  AppendMenuW(hMenu, MF_STRING, IDM_TRAY_PREV, L"上一首");
  AppendMenuW(hMenu, MF_STRING, IDM_TRAY_NEXT, L"下一首");
  AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(hMenu, MF_STRING, IDM_TRAY_FLOATING_LYRIC,
              lyric_visible ? L"关闭桌面歌词 (Ctrl+D)" : L"开启桌面歌词 (Ctrl+D)");
  AppendMenuW(hMenu,
              MF_STRING | (is_click_through_ ? 0 : MF_GRAYED),
              IDM_TRAY_UNLOCK_LYRIC,
              is_click_through_ ? L"解锁桌面歌词" : L"解锁桌面歌词 (未锁定)");
  AppendMenuW(hMenu, MF_STRING, IDM_TRAY_TOPMOST,
              is_always_on_top_ ? L"取消主窗口置顶" : L"主窗口始终置顶");
  AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(hMenu, MF_STRING, IDM_TRAY_EXIT, L"退出 润音");

  HWND hwnd = GetHandle();
  SetForegroundWindow(hwnd);

  const int cmd = TrackPopupMenu(
      hMenu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, pt.x, pt.y, 0,
      hwnd, nullptr);
  DestroyMenu(hMenu);

  if (cmd == IDM_TRAY_SHOW) {
    ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
  } else if (cmd == IDM_TRAY_PLAY_PAUSE) {
    if (smtc_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("button")] =
          flutter::EncodableValue("toggleplay");
      smtc_channel_->InvokeMethod(
          "onButtonPressed", std::make_unique<flutter::EncodableValue>(args));
    }
  } else if (cmd == IDM_TRAY_PREV) {
    if (smtc_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("button")] =
          flutter::EncodableValue("previous");
      smtc_channel_->InvokeMethod(
          "onButtonPressed", std::make_unique<flutter::EncodableValue>(args));
    }
  } else if (cmd == IDM_TRAY_NEXT) {
    if (smtc_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("button")] = flutter::EncodableValue("next");
      smtc_channel_->InvokeMethod(
          "onButtonPressed", std::make_unique<flutter::EncodableValue>(args));
    }
  } else if (cmd == IDM_TRAY_FLOATING_LYRIC) {
    if (floating_lyric_channel_) {
      floating_lyric_channel_->InvokeMethod("toggleFloatingLyric", nullptr);
    }
  } else if (cmd == IDM_TRAY_UNLOCK_LYRIC) {
    is_click_through_ = false;
    if (floating_lyric_window_) {
      floating_lyric_window_->SetClickThrough(false);
    }
    if (floating_lyric_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("clickThrough")] =
          flutter::EncodableValue(false);
      floating_lyric_channel_->InvokeMethod(
          "onClickThroughChanged",
          std::make_unique<flutter::EncodableValue>(args));
    }
  } else if (cmd == IDM_TRAY_TOPMOST) {
    is_always_on_top_ = !is_always_on_top_;
    SetWindowPos(hwnd, is_always_on_top_ ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0,
                 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    if (floating_lyric_window_) {
      floating_lyric_window_->EnsureTopMost();
    }
    if (floating_lyric_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("alwaysOnTop")] =
          flutter::EncodableValue(is_always_on_top_);
      floating_lyric_channel_->InvokeMethod(
          "onAlwaysOnTopChanged",
          std::make_unique<flutter::EncodableValue>(args));
    }
  } else if (cmd == IDM_TRAY_EXIT) {
    minimize_to_tray_ = false;
    if (floating_lyric_window_) {
      floating_lyric_window_->Destroy();
    }
    RemoveTray();
    DestroyWindow(hwnd);
  }
}

void FlutterWindow::SetupFloatingLyricChannel() {
  if (!flutter_controller_ || !flutter_controller_->engine()) return;

  HWND hwnd = GetHandle();
  if (!hwnd) return;

  floating_lyric_window_ = std::make_unique<FloatingLyricWindow>(hwnd);
  floating_lyric_window_->SetCallbacks(
      [this](double x, double y) {
        if (floating_lyric_channel_) {
          flutter::EncodableMap args;
          args[flutter::EncodableValue("x")] = flutter::EncodableValue(x);
          args[flutter::EncodableValue("y")] = flutter::EncodableValue(y);
          floating_lyric_channel_->InvokeMethod(
              "onPositionChanged",
              std::make_unique<flutter::EncodableValue>(args));
        }
      },
      [this](bool click_through) {
        this->is_click_through_ = click_through;
        if (floating_lyric_channel_) {
          flutter::EncodableMap args;
          args[flutter::EncodableValue("clickThrough")] =
              flutter::EncodableValue(click_through);
          floating_lyric_channel_->InvokeMethod(
              "onClickThroughChanged",
              std::make_unique<flutter::EncodableValue>(args));
        }
      },
      [this](const std::string& action) {
        if (floating_lyric_channel_) {
          flutter::EncodableMap args;
          args[flutter::EncodableValue("action")] =
              flutter::EncodableValue(action);
          floating_lyric_channel_->InvokeMethod(
              "onOverlayAction",
              std::make_unique<flutter::EncodableValue>(args));
        }
      });

  floating_lyric_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.kline.mellow_music/floating_lyric",
          &flutter::StandardMethodCodec::GetInstance());

  floating_lyric_channel_->SetMethodCallHandler(
      [this, hwnd](const flutter::MethodCall<flutter::EncodableValue>& call,
                   std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                       result) {
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

        if (call.method_name() == "setVisible") {
          const bool visible = FindBoolArg(args, "visible").value_or(false);
          if (floating_lyric_window_) {
            floating_lyric_window_->SetVisible(visible);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "show") {
          if (floating_lyric_window_) {
            floating_lyric_window_->SetVisible(true);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "hide") {
          if (floating_lyric_window_) {
            floating_lyric_window_->SetVisible(false);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "setAlwaysOnTop") {
          const auto on_top = FindBoolArg(args, "alwaysOnTop");
          if (on_top.has_value()) {
            this->is_always_on_top_ = *on_top;
            SetWindowPos(hwnd, *on_top ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0,
                         0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
            if (floating_lyric_window_) {
              floating_lyric_window_->EnsureTopMost();
            }
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "setClickThrough") {
          // 铁律：仅针对独立透明歌词小窗 lyric_hwnd_ 切换 WS_EX_TRANSPARENT，
          // 绝不对主窗口 HWND 施加点击穿透！
          const auto click_through = FindBoolArg(args, "clickThrough");
          if (click_through.has_value()) {
            this->is_click_through_ = *click_through;
            if (floating_lyric_window_) {
              floating_lyric_window_->SetClickThrough(*click_through);
            }
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "isAlwaysOnTop") {
          result->Success(flutter::EncodableValue(this->is_always_on_top_));
        } else if (call.method_name() == "isClickThrough") {
          result->Success(flutter::EncodableValue(this->is_click_through_));
        } else if (call.method_name() == "updateLyric") {
          const std::string cur = FindStringArg(args, "currentLine");
          const std::string next = FindStringArg(args, "nextLine");
          const std::string title = FindStringArg(args, "title");
          const std::string artist = FindStringArg(args, "artist");
          if (floating_lyric_window_) {
            std::string info = title;
            if (!artist.empty()) {
              info = info.empty() ? artist : (info + " - " + artist);
            }
            floating_lyric_window_->UpdateLyric(
                Utf8ToWide(cur), Utf8ToWide(next), Utf8ToWide(info));
          }
          if (original_smtc_title_.empty() && !title.empty()) {
            original_smtc_title_ = title;
          }
          if (original_smtc_artist_.empty() && !artist.empty()) {
            original_smtc_artist_ = artist;
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "setLockscreenLyricEnabled") {
          const auto enabled = FindBoolArg(args, "enabled");
          if (enabled.has_value()) {
            lockscreen_lyric_enabled_ = *enabled;
            ApplyLockscreenLyricState();
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "setFontSize") {
          if (floating_lyric_window_) {
            const double size = FindDoubleArg(args, "fontSize").value_or(17.5);
            const std::string level = FindStringArg(args, "level");
            floating_lyric_window_->SetFontSize(size, level);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "setPosition") {
          if (floating_lyric_window_) {
            const auto x = FindDoubleArg(args, "x");
            const auto y = FindDoubleArg(args, "y");
            if (x.has_value() && y.has_value()) {
              floating_lyric_window_->SetPosition(*x, *y);
            }
          }
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::SetupWinAudioChannel() {
  if (!flutter_controller_ || !flutter_controller_->engine()) return;

  HWND hwnd = GetHandle();
  if (!hwnd) return;

  win_audio_engine_ =
      std::make_unique<MellowWinAudioEngine>(hwnd, WM_MELLOW_AUDIO_EVENT);

  win_audio_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.kline.mellow_music/win_audio",
          &flutter::StandardMethodCodec::GetInstance());

  win_audio_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

        if (call.method_name() == "isAvailable") {
          const bool ok =
              win_audio_engine_ ? win_audio_engine_->IsAvailable() : false;
          result->Success(flutter::EncodableValue(ok));
        } else if (call.method_name() == "play") {
          const std::string url = FindStringArg(args, "url");
          std::map<std::string, std::string> headers;
          if (args) {
            auto h_it = args->find(flutter::EncodableValue("headers"));
            if (h_it != args->end()) {
              if (const auto* hmap =
                      std::get_if<flutter::EncodableMap>(&h_it->second)) {
                for (const auto& kv : *hmap) {
                  const auto* k = std::get_if<std::string>(&kv.first);
                  const auto* v = std::get_if<std::string>(&kv.second);
                  if (k && !k->empty() && v) {
                    headers[*k] = *v;
                  }
                }
              }
            }
          }
          const bool ok =
              win_audio_engine_ ? win_audio_engine_->Play(url, headers) : false;
          if (!ok) {
            result->Error("WIN_AUDIO_PLAY_FAILED",
                          "Media Foundation / XAudio2 无法启动播放",
                          flutter::EncodableValue());
          } else {
            result->Success(flutter::EncodableValue(true));
          }
        } else if (call.method_name() == "pause") {
          if (win_audio_engine_) win_audio_engine_->Pause();
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "resume") {
          if (win_audio_engine_) win_audio_engine_->Resume();
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "stop") {
          if (win_audio_engine_) win_audio_engine_->Stop();
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "seek") {
          const int64_t pos_ms = FindInt64Arg(args, "positionMs").value_or(0);
          if (win_audio_engine_) win_audio_engine_->Seek(pos_ms);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "setVolume") {
          const double vol = FindDoubleArg(args, "volume").value_or(0.85);
          if (win_audio_engine_) win_audio_engine_->SetVolume(vol);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "applyAudioEffects") {
          if (win_audio_engine_) {
            const bool enabled = FindBoolArg(args, "enabled").value_or(false);
            const double bass = FindDoubleArg(args, "bassBoost").value_or(0.0);
            const double spatial =
                FindDoubleArg(args, "spatializer").value_or(0.0);
            std::vector<double> gains;
            if (args) {
              auto it = args->find(flutter::EncodableValue("bandGainsDb"));
              if (it != args->end()) {
                if (const auto* list =
                        std::get_if<flutter::EncodableList>(&it->second)) {
                  gains.reserve(list->size());
                  for (const auto& item : *list) {
                    if (const auto* d = std::get_if<double>(&item)) {
                      gains.push_back(*d);
                    } else if (const auto* i32 = std::get_if<int32_t>(&item)) {
                      gains.push_back(static_cast<double>(*i32));
                    } else if (const auto* i64 = std::get_if<int64_t>(&item)) {
                      gains.push_back(static_cast<double>(*i64));
                    }
                  }
                }
              }
            }
            win_audio_engine_->ApplyAudioEffects(enabled, gains, bass, spatial);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "updateNowPlaying") {
          const std::string track_id = FindStringArg(args, "trackId");
          const bool track_changed =
              !track_id.empty() && track_id != last_smtc_track_id_;
          if (track_changed) {
            last_smtc_track_id_ = track_id;
            current_smtc_lyric_.clear();
          }
          original_smtc_title_ = FindStringArg(args, "title");
          original_smtc_artist_ = FindStringArg(args, "artist");
          original_smtc_album_ = FindStringArg(args, "album");
          original_smtc_cover_url_ = FindStringArg(args, "coverUrl");
          if (track_changed) {
            last_applied_smtc_title_.clear();
            last_applied_smtc_artist_.clear();
          }
          this->ApplyLockscreenLyricState();
          const auto is_playing = FindBoolArg(args, "isPlaying");
          if (is_playing.has_value()) {
            this->UpdateWinRtSmtcPlaybackState(*is_playing);
          }
          const int64_t dur_ms = FindInt64Arg(args, "durationMs").value_or(0);
          const int64_t pos_ms = FindInt64Arg(args, "positionMs").value_or(0);
          if (dur_ms > 0) {
            this->UpdateWinRtSmtcTimeline(pos_ms, dur_ms);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "updateLyricLine") {
          std::string direct;
          if (!args && call.arguments()) {
            if (const auto* s = std::get_if<std::string>(call.arguments())) {
              direct = *s;
            }
          }
          this->HandleSmtcLyricUpdate(args, direct);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "clearNowPlaying") {
          this->ClearWinRtSmtc();
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::DispatchPendingWinAudioEvents() {
  if (!win_audio_engine_ || !win_audio_channel_) return;
  const auto events = win_audio_engine_->DrainEvents();
  for (const auto& ev : events) {
    switch (ev.type) {
      case MellowWinAudioEngine::EventType::kPositionChanged: {
        flutter::EncodableMap args;
        args[flutter::EncodableValue("positionMs")] =
            flutter::EncodableValue(ev.int_value);
        win_audio_channel_->InvokeMethod(
            "onPositionChanged",
            std::make_unique<flutter::EncodableValue>(args));
        break;
      }
      case MellowWinAudioEngine::EventType::kDurationChanged: {
        flutter::EncodableMap args;
        args[flutter::EncodableValue("durationMs")] =
            flutter::EncodableValue(ev.int_value);
        win_audio_channel_->InvokeMethod(
            "onDurationChanged",
            std::make_unique<flutter::EncodableValue>(args));
        break;
      }
      case MellowWinAudioEngine::EventType::kPlayingChanged: {
        if (floating_lyric_window_) {
          floating_lyric_window_->SetPlaying(ev.bool_value);
        }
        flutter::EncodableMap args;
        args[flutter::EncodableValue("isPlaying")] =
            flutter::EncodableValue(ev.bool_value);
        win_audio_channel_->InvokeMethod(
            "onPlayingChanged",
            std::make_unique<flutter::EncodableValue>(args));
        break;
      }
      case MellowWinAudioEngine::EventType::kPlayerComplete: {
        win_audio_channel_->InvokeMethod("onPlayerComplete", nullptr);
        break;
      }
      case MellowWinAudioEngine::EventType::kPlaybackError: {
        flutter::EncodableMap args;
        args[flutter::EncodableValue("code")] =
            flutter::EncodableValue(ev.code);
        args[flutter::EncodableValue("message")] =
            flutter::EncodableValue(ev.message);
        win_audio_channel_->InvokeMethod(
            "onPlaybackError",
            std::make_unique<flutter::EncodableValue>(args));
        break;
      }
    }
  }
}

void FlutterWindow::SetupLxJsSandboxChannel() {
  if (!flutter_controller_ || !flutter_controller_->engine()) return;

  HWND hwnd = GetHandle();
  if (!hwnd) return;

  win_js_sandbox_ =
      std::make_unique<MellowWinJsSandbox>(hwnd, WM_MELLOW_JS_SANDBOX_EVENT);

  lx_js_sandbox_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.kline.mellow_music/lx_js_sandbox",
          &flutter::StandardMethodCodec::GetInstance());

  win_js_sandbox_->AttachChannel(lx_js_sandbox_channel_.get());

  lx_js_sandbox_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (!win_js_sandbox_) {
          result->Success(flutter::EncodableValue(false));
          return;
        }
        win_js_sandbox_->HandleMethodCall(call, std::move(result));
      });
}

void FlutterWindow::DispatchPendingJsSandboxEvents() {
  if (win_js_sandbox_) {
    win_js_sandbox_->DrainAndDispatchUiEvents();
  }
}

void FlutterWindow::SetupWindowChannel() {
  HWND hwnd = GetHandle();
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.kline.mellow_music/window",
          &flutter::StandardMethodCodec::GetInstance());

  window_channel_->SetMethodCallHandler(
      [this, hwnd](const flutter::MethodCall<flutter::EncodableValue>& call,
                   std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                       result) {
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
        if (call.method_name() == "firstFrameReady") {
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "setTheme") {
          const auto is_dark = FindBoolArg(args, "isDark");
          if (is_dark.has_value()) {
            Win32Window::ApplyThemeMode(hwnd, *is_dark);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "minimize") {
          ShowWindow(hwnd, SW_MINIMIZE);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "hide") {
          ShowWindow(hwnd, SW_HIDE);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "show") {
          ShowWindow(hwnd, SW_RESTORE);
          SetForegroundWindow(hwnd);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "close") {
          if (this->minimize_to_tray_) {
            ShowWindow(hwnd, SW_HIDE);
          } else {
            PostMessageW(hwnd, WM_CLOSE, 0, 0);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "openFile") {
          const std::string path = FindStringArg(args, "path");
          if (path.empty()) {
            result->Error("INVALID_PATH", "文件路径不能为空",
                          flutter::EncodableValue());
            return;
          }
          const std::wstring wide_path = Utf8ToWide(path);
          HINSTANCE exec_res = ShellExecuteW(
              nullptr, L"open", wide_path.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
          const bool ok = reinterpret_cast<INT_PTR>(exec_res) > 32;
          if (ok) {
            result->Success(flutter::EncodableValue(true));
          } else {
            result->Error("OPEN_FAILED", "无法启动目标文件",
                          flutter::EncodableValue());
          }
        } else if (call.method_name() == "pickMusicDirectory") {
          Microsoft::WRL::ComPtr<IFileOpenDialog> dialog;
          HRESULT hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                        CLSCTX_INPROC_SERVER,
                                        IID_PPV_ARGS(&dialog));
          if (hr == CO_E_NOTINITIALIZED) {
            CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
            hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                  CLSCTX_INPROC_SERVER,
                                  IID_PPV_ARGS(&dialog));
          }
          if (FAILED(hr) || !dialog) {
            result->Error("DIALOG_INIT_FAILED", "无法初始化目录选择器",
                          flutter::EncodableValue());
            return;
          }
          FILEOPENDIALOGOPTIONS options = 0;
          if (SUCCEEDED(dialog->GetOptions(&options))) {
            dialog->SetOptions(options | FOS_PICKFOLDERS | FOS_PATHMUSTEXIST |
                               FOS_FORCEFILESYSTEM);
          }
          dialog->SetTitle(L"选择本地音乐文件夹");
          hr = dialog->Show(hwnd);
          if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
            result->Success(flutter::EncodableValue());
            return;
          }
          if (FAILED(hr)) {
            result->Error("DIALOG_SHOW_FAILED", "目录选择对话框打开失败",
                          flutter::EncodableValue());
            return;
          }
          Microsoft::WRL::ComPtr<IShellItem> item;
          if (FAILED(dialog->GetResult(&item)) || !item) {
            result->Success(flutter::EncodableValue());
            return;
          }
          PWSTR psz_path = nullptr;
          hr = item->GetDisplayName(SIGDN_FILESYSPATH, &psz_path);
          if (SUCCEEDED(hr) && psz_path != nullptr) {
            const std::string utf8_path = Utf8FromUtf16(psz_path);
            ::CoTaskMemFree(psz_path);
            result->Success(flutter::EncodableValue(utf8_path));
          } else {
            if (psz_path != nullptr) {
              ::CoTaskMemFree(psz_path);
            }
            result->Success(flutter::EncodableValue());
          }
        } else if (call.method_name() == "startDrag") {
          if (hwnd && ::IsWindow(hwnd)) {
            ::ReleaseCapture();
            ::SendMessageW(hwnd, WM_NCLBUTTONDOWN,
                           static_cast<WPARAM>(HTCAPTION), 0);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "openUrl") {
          std::string url = FindStringArg(args, "url");
          if (url.empty() && call.arguments()) {
            if (const auto* raw = std::get_if<std::string>(call.arguments())) {
              url = *raw;
            }
          }
          url = TrimAsciiWhitespace(url);
          if (!IsValidHttpOrHttpsUrl(url)) {
            result->Error("INVALID_URL", "仅允许通过浏览器打开 http/https 链接",
                          flutter::EncodableValue());
            return;
          }
          const std::wstring wide_url = Utf8ToWide(url);
          HINSTANCE exec_res = ::ShellExecuteW(
              nullptr, L"open", wide_url.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
          if (reinterpret_cast<INT_PTR>(exec_res) > 32) {
            result->Success(flutter::EncodableValue(true));
          } else {
            result->Error("OPEN_URL_FAILED", "无法唤起默认浏览器",
                          flutter::EncodableValue());
          }
        } else if (call.method_name() == "getAppVersion") {
          flutter::EncodableMap version_map;
          version_map[flutter::EncodableValue("versionName")] =
              flutter::EncodableValue(std::string(FLUTTER_VERSION));
          version_map[flutter::EncodableValue("versionCode")] =
              flutter::EncodableValue(static_cast<int64_t>(FLUTTER_VERSION_BUILD));
          result->Success(flutter::EncodableValue(version_map));
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::SetupAppInstallerChannel() {
  if (!flutter_controller_ || !flutter_controller_->engine()) return;

  app_installer_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.kline.mellow_music/app_installer",
          &flutter::StandardMethodCodec::GetInstance());

  app_installer_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "getAppVersion") {
          flutter::EncodableMap version_map;
          version_map[flutter::EncodableValue("versionName")] =
              flutter::EncodableValue(std::string(FLUTTER_VERSION));
          version_map[flutter::EncodableValue("versionCode")] =
              flutter::EncodableValue(static_cast<int64_t>(FLUTTER_VERSION_BUILD));
          result->Success(flutter::EncodableValue(version_map));
        } else if (call.method_name() == "launchInstaller") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          std::string path = FindStringArg(args, "filePath");
          if (path.empty()) {
            path = FindStringArg(args, "path");
          }
          path = TrimAsciiWhitespace(path);
          if (path.empty()) {
            result->Error("INVALID_PATH", "安装器路径不能为空",
                          flutter::EncodableValue());
            return;
          }
          const std::wstring wide_path = Utf8ToWide(path);
          const DWORD attrs = ::GetFileAttributesW(wide_path.c_str());
          if (attrs == INVALID_FILE_ATTRIBUTES ||
              (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            result->Error("FILE_NOT_FOUND", "安装器文件不存在",
                          flutter::EncodableValue());
            return;
          }
          if (!EndsWithIgnoreCaseW(wide_path, L".exe") &&
              !EndsWithIgnoreCaseW(wide_path, L".msi")) {
            result->Error("UNSUPPORTED_INSTALLER", "仅支持拉起 .exe / .msi 安装器",
                          flutter::EncodableValue());
            return;
          }

          SHELLEXECUTEINFOW sei = {};
          sei.cbSize = sizeof(SHELLEXECUTEINFOW);
          sei.fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
          sei.hwnd = this->GetHandle();
          sei.lpVerb = L"runas";
          sei.lpFile = wide_path.c_str();
          sei.lpParameters = nullptr;
          sei.lpDirectory = nullptr;
          sei.nShow = SW_SHOWNORMAL;

          if (::ShellExecuteExW(&sei)) {
            result->Success(flutter::EncodableValue(true));
          } else {
            const DWORD err = ::GetLastError();
            if (err == ERROR_CANCELLED) {
              result->Success(flutter::EncodableValue(false));
            } else {
              result->Error(
                  "LAUNCH_FAILED",
                  "启动安装器失败 (error=" + std::to_string(err) + ")",
                  flutter::EncodableValue());
            }
          }
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::InstallFlutterViewA11yGuard(HWND view_hwnd) {
  RemoveFlutterViewA11yGuard();
  if (view_hwnd == nullptr || !::IsWindow(view_hwnd)) {
    return;
  }
  LONG_PTR current = ::GetWindowLongPtrW(view_hwnd, GWLP_WNDPROC);
  if (current == 0 ||
      current == reinterpret_cast<LONG_PTR>(&FlutterViewA11yGuardProc)) {
    return;
  }
  if (::SetPropW(view_hwnd, kFlutterViewOrigWndProcProp,
                 reinterpret_cast<HANDLE>(current))) {
    ::SetWindowLongPtrW(
        view_hwnd, GWLP_WNDPROC,
        reinterpret_cast<LONG_PTR>(&FlutterViewA11yGuardProc));
    guarded_flutter_view_hwnd_ = view_hwnd;
  }
}

void FlutterWindow::RemoveFlutterViewA11yGuard() {
  if (guarded_flutter_view_hwnd_ != nullptr &&
      ::IsWindow(guarded_flutter_view_hwnd_)) {
    auto orig_proc = reinterpret_cast<WNDPROC>(
        ::GetPropW(guarded_flutter_view_hwnd_, kFlutterViewOrigWndProcProp));
    ::RemovePropW(guarded_flutter_view_hwnd_, kFlutterViewOrigWndProcProp);
    if (orig_proc != nullptr) {
      ::SetWindowLongPtrW(guarded_flutter_view_hwnd_, GWLP_WNDPROC,
                          reinterpret_cast<LONG_PTR>(orig_proc));
    }
  }
  guarded_flutter_view_hwnd_ = nullptr;
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // 未开启屏幕阅读器时拦截顶层窗口 WM_GETOBJECT，避免误激活有空指针缺陷的引擎无障碍树
  if (message == WM_GETOBJECT && !IsWindowsScreenReaderActive()) {
    return ::DefWindowProcW(hwnd, message, wparam, lparam);
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
    case WM_MELLOW_AUDIO_EVENT:
      DispatchPendingWinAudioEvents();
      return 0;
    case WM_MELLOW_SMTC_EVENT:
      DispatchPendingSmtcEvents();
      return 0;
    case WM_MELLOW_JS_SANDBOX_EVENT:
      DispatchPendingJsSandboxEvents();
      return 0;
    case WM_MELLOW_BRING_TO_FRONT: {
      if (::IsIconic(hwnd)) {
        ::ShowWindow(hwnd, SW_RESTORE);
      } else if (!::IsWindowVisible(hwnd)) {
        ::ShowWindow(hwnd, SW_SHOW);
      }
      ::SetForegroundWindow(hwnd);
      ::BringWindowToTop(hwnd);
      if (floating_lyric_window_ && floating_lyric_window_->IsVisible()) {
        floating_lyric_window_->EnsureTopMost();
      }
      return 0;
    }
    case WM_APPCOMMAND: {
      short cmd = GET_APPCOMMAND_LPARAM(lparam);
      HandleAppCommand(cmd);
      return TRUE;
    }
    case WM_CLOSE: {
      if (minimize_to_tray_) {
        ShowWindow(hwnd, SW_HIDE);
        return 0;
      }
      break;
    }
    case WM_TRAY_ICON: {
      switch (lparam) {
        case WM_LBUTTONUP:
        case WM_LBUTTONDBLCLK:
          ShowWindow(hwnd, SW_RESTORE);
          SetForegroundWindow(hwnd);
          return 0;
        case WM_RBUTTONUP:
          ShowTrayContextMenu();
          return 0;
      }
      break;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

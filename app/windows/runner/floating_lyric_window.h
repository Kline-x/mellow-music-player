#ifndef RUNNER_FLOATING_LYRIC_WINDOW_H_
#define RUNNER_FLOATING_LYRIC_WINDOW_H_

#include <windows.h>

#include <functional>
#include <string>

// Windows 原生独立顶层透明桌面歌词小窗
// 独立于主窗口 HWND 创建，使用 GDI+ 离屏 Premultiplied ARGB 位图与
// UpdateLayeredWindow 渲染抗锯齿发光双行歌词及悬停矢量微控手柄，
// 仅对小窗自身切换 WS_EX_TRANSPARENT。
class FloatingLyricWindow {
 public:
  explicit FloatingLyricWindow(HWND owner_hwnd);
  ~FloatingLyricWindow();

  FloatingLyricWindow(const FloatingLyricWindow&) = delete;
  FloatingLyricWindow& operator=(const FloatingLyricWindow&) = delete;

  // 控制窗口显隐
  void SetVisible(bool visible);
  bool IsVisible() const { return visible_; }

  // 仅针对当前独立歌词小窗切换鼠标点击穿透 (WS_EX_TRANSPARENT)
  void SetClickThrough(bool click_through);
  bool IsClickThrough() const { return click_through_; }

  // 同步当前播放状态，用于悬停微控栏切换播放/暂停矢量图标
  void SetPlaying(bool is_playing);

  // 显式置顶维护
  void EnsureTopMost();

  // 更新双行歌词与歌曲信息并重绘
  void UpdateLyric(const std::wstring& current_line,
                   const std::wstring& next_line,
                   const std::wstring& song_info);

  // 更新字号档位与字号数值 (normal: 17.5, large: 20.5, xlarge: 24.0)
  void SetFontSize(double font_size, const std::string& level);

  // 设置桌面坐标 (物理像素/屏幕工作区坐标，内部自动 Clamp 到屏幕安全区)
  void SetPosition(double x, double y);

  // 设置位置变更、解锁及微控按钮动作回调，用于同步回 Dart
  void SetCallbacks(
      std::function<void(double x, double y)> on_position_changed,
      std::function<void(bool click_through)> on_click_through_changed,
      std::function<void(const std::string& action)> on_overlay_action =
          nullptr);

  // 主动销毁并释放资源
  void Destroy();

 private:
  static constexpr int kControlButtonCount = 6;
  static constexpr UINT_PTR kHoverMonitorTimerId = 1001;

  bool EnsureWindowCreated();
  void RenderAndRefresh();
  void UpdateWindowSizeAndClampPosition(bool apply_position);
  double GetScaleFactor() const;

  int HitTestControlButton(POINT client_pt) const;
  void OnCursorMoved(HWND hwnd, bool is_non_client);
  void UpdateHoverStateFromCursor(HWND hwnd);

  static LRESULT CALLBACK StaticWndProc(HWND hwnd,
                                        UINT message,
                                        WPARAM wparam,
                                        LPARAM lparam) noexcept;
  LRESULT HandleMessage(HWND hwnd,
                        UINT message,
                        WPARAM wparam,
                        LPARAM lparam) noexcept;

  HWND owner_hwnd_ = nullptr;
  HWND lyric_hwnd_ = nullptr;

  ULONG_PTR gdiplus_token_ = 0;
  bool gdiplus_initialized_ = false;
  bool visible_ = false;
  bool click_through_ = false;
  bool is_playing_ = false;
  bool is_hovered_ = false;
  bool tracking_nc_leave_ = false;
  bool tracking_client_leave_ = false;
  int hovered_button_index_ = -1;
  int pressed_button_index_ = -1;

  bool has_custom_position_ = false;
  int pos_x_ = 0;
  int pos_y_ = 0;

  double font_size_ = 17.5;
  std::string font_level_ = "normal";

  std::wstring current_line_ = L"♪ Mellow Music · 润音 ♪";
  std::wstring next_line_ = L"桌面悬浮歌词已就绪";
  std::wstring song_info_;

  std::function<void(double x, double y)> on_position_changed_;
  std::function<void(bool click_through)> on_click_through_changed_;
  std::function<void(const std::string& action)> on_overlay_action_;
};

#endif  // RUNNER_FLOATING_LYRIC_WINDOW_H_

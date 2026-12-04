#include "floating_lyric_window.h"

#include <flutter_windows.h>
#include <objidl.h>
#include <windowsx.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <utility>

// Gdiplus 头文件依赖 min/max，在 NOMINMAX 环境下引入 std::min/max 兼容层
namespace Gdiplus {
using std::max;
using std::min;
}  // namespace Gdiplus
#include <gdiplus.h>

namespace {

constexpr const wchar_t kFloatingLyricWindowClass[] =
    L"MELLOW_FLOATING_LYRIC_WINDOW";
bool g_lyric_class_registered = false;

constexpr int kButtonCount = 6;
constexpr std::array<const char*, kButtonCount> kControlActions = {
    "prev", "togglePlay", "next", "cycleFont", "lock", "close",
};

std::pair<int, int> ResolveBaseDimensions(const std::string& level) {
  if (level == "xlarge") {
    return {840, 148};
  }
  if (level == "large") {
    return {780, 136};
  }
  return {720, 124};
}

void AddRoundedRectPath(Gdiplus::GraphicsPath& path,
                        const Gdiplus::RectF& rect,
                        float radius) {
  const float max_radius = (std::min)(rect.Width, rect.Height) * 0.5f;
  const float r = (std::max)(1.0f, (std::min)(radius, max_radius));
  const float d = r * 2.0f;

  path.AddArc(rect.X, rect.Y, d, d, 180.0f, 90.0f);
  path.AddArc(rect.X + rect.Width - d, rect.Y, d, d, 270.0f, 90.0f);
  path.AddArc(rect.X + rect.Width - d, rect.Y + rect.Height - d, d, d, 0.0f,
              90.0f);
  path.AddArc(rect.X, rect.Y + rect.Height - d, d, d, 90.0f, 90.0f);
  path.CloseFigure();
}

void ComputeControlBarLayout(
    int width,
    double scale,
    Gdiplus::RectF* out_bar_rect,
    std::array<Gdiplus::RectF, kButtonCount>* out_btn_rects) {
  const float s = static_cast<float>(scale);
  const float margin = 6.0f * s;
  const float btn_w = 30.0f * s;
  const float btn_h = 24.0f * s;
  const float gap = 6.0f * s;
  const float total_btns_w =
      btn_w * static_cast<float>(kButtonCount) +
      gap * static_cast<float>(kButtonCount - 1);
  const float bar_pad_x = 10.0f * s;
  const float bar_pad_y = 3.0f * s;
  const float bar_w = total_btns_w + bar_pad_x * 2.0f;
  const float bar_h = btn_h + bar_pad_y * 2.0f;
  const float bar_x = (static_cast<float>(width) - bar_w) * 0.5f;
  const float bar_y = margin + 5.0f * s;

  if (out_bar_rect) {
    *out_bar_rect = Gdiplus::RectF(bar_x, bar_y, bar_w, bar_h);
  }
  if (out_btn_rects) {
    const float start_x = bar_x + bar_pad_x;
    const float btn_y = bar_y + bar_pad_y;
    for (int i = 0; i < kButtonCount; ++i) {
      (*out_btn_rects)[static_cast<size_t>(i)] = Gdiplus::RectF(
          start_x + static_cast<float>(i) * (btn_w + gap), btn_y, btn_w, btn_h);
    }
  }
}

void DrawControlButtonGlyph(Gdiplus::Graphics& g,
                            int index,
                            const Gdiplus::RectF& rect,
                            float s,
                            bool is_playing,
                            bool hovered,
                            bool pressed,
                            const Gdiplus::FontFamily* font_family) {
  // 1. 按钮悬停 / 按下高亮圆角背景
  if (hovered || pressed) {
    Gdiplus::GraphicsPath btn_bg_path;
    AddRoundedRectPath(btn_bg_path, rect, 7.0f * s);
    Gdiplus::Color fill_color =
        (index == 5)
            ? Gdiplus::Color(static_cast<BYTE>(pressed ? 210 : 165), 239, 68, 68)
            : Gdiplus::Color(static_cast<BYTE>(pressed ? 145 : 95), 56, 189,
                             248);
    Gdiplus::SolidBrush btn_bg_brush(fill_color);
    g.FillPath(&btn_bg_brush, &btn_bg_path);
  }

  const Gdiplus::Color fg_color =
      (hovered || pressed) ? Gdiplus::Color(255, 255, 255, 255)
                           : Gdiplus::Color(232, 226, 232, 240);
  Gdiplus::SolidBrush fg_brush(fg_color);
  Gdiplus::Pen fg_pen(fg_color, 1.7f * s);
  fg_pen.SetStartCap(Gdiplus::LineCapRound);
  fg_pen.SetEndCap(Gdiplus::LineCapRound);
  fg_pen.SetLineJoin(Gdiplus::LineJoinRound);

  const float cx = rect.X + rect.Width * 0.5f;
  const float cy = rect.Y + rect.Height * 0.5f;

  switch (index) {
    case 0: {  // prev: 上一首 (左竖线 + 向左实心三角)
      g.FillRectangle(&fg_brush, cx - 5.4f * s, cy - 4.8f * s, 1.8f * s,
                      9.6f * s);
      const std::array<Gdiplus::PointF, 3> tri = {{
          Gdiplus::PointF(cx - 3.2f * s, cy),
          Gdiplus::PointF(cx + 4.8f * s, cy - 5.0f * s),
          Gdiplus::PointF(cx + 4.8f * s, cy + 5.0f * s),
      }};
      g.FillPolygon(&fg_brush, tri.data(), static_cast<INT>(tri.size()));
      break;
    }
    case 1: {  // togglePlay: 播放 / 暂停
      if (is_playing) {
        g.FillRectangle(&fg_brush, cx - 4.2f * s, cy - 4.8f * s, 2.7f * s,
                        9.6f * s);
        g.FillRectangle(&fg_brush, cx + 1.5f * s, cy - 4.8f * s, 2.7f * s,
                        9.6f * s);
      } else {
        const std::array<Gdiplus::PointF, 3> tri = {{
            Gdiplus::PointF(cx - 3.5f * s, cy - 5.2f * s),
            Gdiplus::PointF(cx + 5.3f * s, cy),
            Gdiplus::PointF(cx - 3.5f * s, cy + 5.2f * s),
        }};
        g.FillPolygon(&fg_brush, tri.data(), static_cast<INT>(tri.size()));
      }
      break;
    }
    case 2: {  // next: 下一首 (向右实心三角 + 右竖线)
      const std::array<Gdiplus::PointF, 3> tri = {{
          Gdiplus::PointF(cx - 4.8f * s, cy - 5.0f * s),
          Gdiplus::PointF(cx + 3.2f * s, cy),
          Gdiplus::PointF(cx - 4.8f * s, cy + 5.0f * s),
      }};
      g.FillPolygon(&fg_brush, tri.data(), static_cast<INT>(tri.size()));
      g.FillRectangle(&fg_brush, cx + 3.6f * s, cy - 4.8f * s, 1.8f * s,
                      9.6f * s);
      break;
    }
    case 3: {  // cycleFont: 字号 (A+)
      Gdiplus::Font label_font(font_family, 11.2f * s, Gdiplus::FontStyleBold,
                               Gdiplus::UnitPixel);
      Gdiplus::StringFormat fmt;
      fmt.SetAlignment(Gdiplus::StringAlignmentCenter);
      fmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
      g.DrawString(L"A+", -1, &label_font, rect, &fmt, &fg_brush);
      break;
    }
    case 4: {  // lock: 锁定穿透 (圆拱锁梁 + 圆角锁体)
      g.DrawArc(&fg_pen, cx - 3.1f * s, cy - 5.6f * s, 6.2f * s, 6.0f * s,
                180.0f, 180.0f);
      g.DrawLine(&fg_pen, cx - 3.1f * s, cy - 2.6f * s, cx - 3.1f * s,
                 cy - 0.8f * s);
      g.DrawLine(&fg_pen, cx + 3.1f * s, cy - 2.6f * s, cx + 3.1f * s,
                 cy - 0.8f * s);
      Gdiplus::GraphicsPath lock_body;
      AddRoundedRectPath(
          lock_body,
          Gdiplus::RectF(cx - 4.5f * s, cy - 1.0f * s, 9.0f * s, 6.5f * s),
          1.6f * s);
      g.FillPath(&fg_brush, &lock_body);
      break;
    }
    case 5: {  // close: 关闭悬浮歌词
      const float r = 4.1f * s;
      g.DrawLine(&fg_pen, cx - r, cy - r, cx + r, cy + r);
      g.DrawLine(&fg_pen, cx + r, cy - r, cx - r, cy + r);
      break;
    }
  }
}

}  // namespace

FloatingLyricWindow::FloatingLyricWindow(HWND owner_hwnd)
    : owner_hwnd_(owner_hwnd) {
  Gdiplus::GdiplusStartupInput input;
  if (Gdiplus::GdiplusStartup(&gdiplus_token_, &input, nullptr) ==
      Gdiplus::Ok) {
    gdiplus_initialized_ = true;
  }
}

FloatingLyricWindow::~FloatingLyricWindow() {
  Destroy();
  if (gdiplus_initialized_) {
    Gdiplus::GdiplusShutdown(gdiplus_token_);
    gdiplus_initialized_ = false;
  }
}

void FloatingLyricWindow::SetCallbacks(
    std::function<void(double x, double y)> on_position_changed,
    std::function<void(bool click_through)> on_click_through_changed,
    std::function<void(const std::string& action)> on_overlay_action) {
  on_position_changed_ = std::move(on_position_changed);
  on_click_through_changed_ = std::move(on_click_through_changed);
  on_overlay_action_ = std::move(on_overlay_action);
}

void FloatingLyricWindow::Destroy() {
  if (lyric_hwnd_) {
    HWND target = lyric_hwnd_;
    lyric_hwnd_ = nullptr;
    ::KillTimer(target, kHoverMonitorTimerId);
    if (::GetCapture() == target) {
      ::ReleaseCapture();
    }
    ::DestroyWindow(target);
  }
  visible_ = false;
  is_hovered_ = false;
  tracking_nc_leave_ = false;
  tracking_client_leave_ = false;
  hovered_button_index_ = -1;
  pressed_button_index_ = -1;
}

double FloatingLyricWindow::GetScaleFactor() const {
  HWND ref_hwnd = lyric_hwnd_ ? lyric_hwnd_ : owner_hwnd_;
  HMONITOR monitor = nullptr;
  if (ref_hwnd && IsWindow(ref_hwnd)) {
    monitor = MonitorFromWindow(ref_hwnd, MONITOR_DEFAULTTONEAREST);
  } else {
    const POINT origin = {0, 0};
    monitor = MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
  }
  const UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  const double scale = static_cast<double>(dpi) / 96.0;
  return scale > 0.5 ? scale : 1.0;
}

bool FloatingLyricWindow::EnsureWindowCreated() {
  if (lyric_hwnd_ && IsWindow(lyric_hwnd_)) {
    return true;
  }

  HINSTANCE hinst = GetModuleHandleW(nullptr);
  if (!g_lyric_class_registered) {
    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(WNDCLASSEXW);
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = FloatingLyricWindow::StaticWndProc;
    wc.hInstance = hinst;
    wc.hCursor = LoadCursorW(nullptr, IDC_SIZEALL);
    wc.lpszClassName = kFloatingLyricWindowClass;
    if (RegisterClassExW(&wc) != 0 ||
        GetLastError() == ERROR_CLASS_ALREADY_EXISTS) {
      g_lyric_class_registered = true;
    }
  }

  RECT work_area = {0, 0, 1920, 1080};
  SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0);

  const double scale = GetScaleFactor();
  const auto [base_w, base_h] = ResolveBaseDimensions(font_level_);
  const int w = static_cast<int>(std::round(base_w * scale));
  const int h = static_cast<int>(std::round(base_h * scale));

  if (!has_custom_position_) {
    pos_x_ = (static_cast<int>(work_area.left) +
              static_cast<int>(work_area.right) - w) /
             2;
    pos_y_ = static_cast<int>(work_area.bottom) - h -
             static_cast<int>(std::round(56.0 * scale));
  }

  DWORD ex_style =
      WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
  if (click_through_) {
    ex_style |= WS_EX_TRANSPARENT;
  }

  lyric_hwnd_ = CreateWindowExW(
      ex_style, kFloatingLyricWindowClass, L"润音桌面歌词", WS_POPUP, pos_x_,
      pos_y_, w, h, nullptr, nullptr, hinst, this);

  if (!lyric_hwnd_) {
    return false;
  }

  UpdateWindowSizeAndClampPosition(true);
  RenderAndRefresh();
  return true;
}

void FloatingLyricWindow::UpdateWindowSizeAndClampPosition(bool apply_position) {
  if (!lyric_hwnd_ || !IsWindow(lyric_hwnd_)) return;

  if (!apply_position) {
    RECT cur_rc = {};
    if (GetWindowRect(lyric_hwnd_, &cur_rc)) {
      pos_x_ = cur_rc.left;
      pos_y_ = cur_rc.top;
    }
  }

  const double scale = GetScaleFactor();
  const auto [base_w, base_h] = ResolveBaseDimensions(font_level_);
  const int w = static_cast<int>(std::round(base_w * scale));
  const int h = static_cast<int>(std::round(base_h * scale));

  POINT pt = {pos_x_ + w / 2, pos_y_ + h / 2};
  HMONITOR monitor = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
  MONITORINFO mi = {};
  mi.cbSize = sizeof(MONITORINFO);
  RECT work_area = {0, 0, 1920, 1080};
  if (GetMonitorInfoW(monitor, &mi)) {
    work_area = mi.rcWork;
  } else {
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0);
  }

  const int min_x = static_cast<int>(work_area.left);
  const int max_x = (std::max)(min_x, static_cast<int>(work_area.right) - w);
  const int min_y = static_cast<int>(work_area.top);
  const int max_y = (std::max)(min_y, static_cast<int>(work_area.bottom) - h);

  pos_x_ = (std::max)(min_x, (std::min)(pos_x_, max_x));
  pos_y_ = (std::max)(min_y, (std::min)(pos_y_, max_y));

  // 同步更新窗口尺寸与屏幕安全边界夹取位置（严禁误传 SWP_NOSIZE / SWP_NOMOVE）
  SetWindowPos(lyric_hwnd_, HWND_TOPMOST, pos_x_, pos_y_, w, h, SWP_NOACTIVATE);
}

void FloatingLyricWindow::SetVisible(bool visible) {
  visible_ = visible;
  if (visible) {
    if (!EnsureWindowCreated()) return;
    UpdateWindowSizeAndClampPosition(true);
    RenderAndRefresh();
    ShowWindow(lyric_hwnd_, SW_SHOWNOACTIVATE);
    EnsureTopMost();
  } else {
    is_hovered_ = false;
    hovered_button_index_ = -1;
    pressed_button_index_ = -1;
    if (lyric_hwnd_ && IsWindow(lyric_hwnd_)) {
      ::KillTimer(lyric_hwnd_, kHoverMonitorTimerId);
      ShowWindow(lyric_hwnd_, SW_HIDE);
    }
  }
}

void FloatingLyricWindow::SetClickThrough(bool click_through) {
  click_through_ = click_through;
  if (lyric_hwnd_ && IsWindow(lyric_hwnd_)) {
    LONG_PTR ex_style = GetWindowLongPtrW(lyric_hwnd_, GWL_EXSTYLE);
    if (click_through) {
      ex_style |= WS_EX_TRANSPARENT;
      is_hovered_ = false;
      hovered_button_index_ = -1;
      pressed_button_index_ = -1;
      tracking_nc_leave_ = false;
      tracking_client_leave_ = false;
      ::KillTimer(lyric_hwnd_, kHoverMonitorTimerId);
      if (::GetCapture() == lyric_hwnd_) {
        ::ReleaseCapture();
      }
    } else {
      ex_style &= ~WS_EX_TRANSPARENT;
    }
    SetWindowLongPtrW(lyric_hwnd_, GWL_EXSTYLE, ex_style);
    SetWindowPos(lyric_hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
    RenderAndRefresh();
  }
}

void FloatingLyricWindow::SetPlaying(bool is_playing) {
  if (is_playing_ == is_playing) return;
  is_playing_ = is_playing;
  if (visible_ && !click_through_ && is_hovered_ && lyric_hwnd_ &&
      IsWindow(lyric_hwnd_)) {
    RenderAndRefresh();
  }
}

void FloatingLyricWindow::EnsureTopMost() {
  if (lyric_hwnd_ && IsWindow(lyric_hwnd_) && visible_) {
    SetWindowPos(lyric_hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
  }
}

void FloatingLyricWindow::UpdateLyric(const std::wstring& current_line,
                                      const std::wstring& next_line,
                                      const std::wstring& song_info) {
  const std::wstring next_cur =
      current_line.empty() ? L"♪ Mellow Music · 润音 ♪" : current_line;
  if (current_line_ == next_cur && next_line_ == next_line &&
      song_info_ == song_info) {
    return;
  }
  current_line_ = next_cur;
  next_line_ = next_line;
  song_info_ = song_info;
  if (visible_ && lyric_hwnd_ && IsWindow(lyric_hwnd_)) {
    RenderAndRefresh();
  }
}

void FloatingLyricWindow::SetFontSize(double font_size,
                                      const std::string& level) {
  if (font_size >= 12.0 && font_size <= 40.0) {
    font_size_ = font_size;
  }
  if (!level.empty()) {
    font_level_ = level;
  }
  if (lyric_hwnd_ && IsWindow(lyric_hwnd_)) {
    UpdateWindowSizeAndClampPosition(false);
    if (visible_) {
      RenderAndRefresh();
    }
  }
}

void FloatingLyricWindow::SetPosition(double x, double y) {
  has_custom_position_ = true;
  pos_x_ = static_cast<int>(std::round(x));
  pos_y_ = static_cast<int>(std::round(y));
  if (lyric_hwnd_ && IsWindow(lyric_hwnd_)) {
    UpdateWindowSizeAndClampPosition(true);
    if (visible_) {
      RenderAndRefresh();
    }
  }
}

int FloatingLyricWindow::HitTestControlButton(POINT client_pt) const {
  if (click_through_ || !is_hovered_ || !lyric_hwnd_ || !IsWindow(lyric_hwnd_)) {
    return -1;
  }
  RECT wnd_rect = {};
  if (!GetWindowRect(lyric_hwnd_, &wnd_rect)) {
    return -1;
  }
  const int width = static_cast<int>(wnd_rect.right - wnd_rect.left);
  if (width <= 0) return -1;

  std::array<Gdiplus::RectF, kButtonCount> btn_rects;
  ComputeControlBarLayout(width, GetScaleFactor(), nullptr, &btn_rects);

  const float px = static_cast<float>(client_pt.x);
  const float py = static_cast<float>(client_pt.y);
  for (int i = 0; i < kButtonCount; ++i) {
    const auto& r = btn_rects[static_cast<size_t>(i)];
    if (px >= r.X && px <= r.X + r.Width && py >= r.Y && py <= r.Y + r.Height) {
      return i;
    }
  }
  return -1;
}

void FloatingLyricWindow::OnCursorMoved(HWND hwnd, bool is_non_client) {
  if (click_through_) return;

  POINT cursor = {};
  ::GetCursorPos(&cursor);
  ::ScreenToClient(hwnd, &cursor);

  const bool was_hovered = is_hovered_;
  is_hovered_ = true;
  const int next_btn = HitTestControlButton(cursor);
  const bool btn_changed = (next_btn != hovered_button_index_);
  hovered_button_index_ = next_btn;

  if (!was_hovered || btn_changed) {
    RenderAndRefresh();
  }

  ::SetTimer(hwnd, kHoverMonitorTimerId, 80, nullptr);

  if (is_non_client && !tracking_nc_leave_) {
    TRACKMOUSEEVENT tme = {};
    tme.cbSize = sizeof(TRACKMOUSEEVENT);
    tme.dwFlags = TME_LEAVE | TME_NONCLIENT;
    tme.hwndTrack = hwnd;
    ::TrackMouseEvent(&tme);
    tracking_nc_leave_ = true;
  } else if (!is_non_client && !tracking_client_leave_) {
    TRACKMOUSEEVENT tme = {};
    tme.cbSize = sizeof(TRACKMOUSEEVENT);
    tme.dwFlags = TME_LEAVE;
    tme.hwndTrack = hwnd;
    ::TrackMouseEvent(&tme);
    tracking_client_leave_ = true;
  }
}

void FloatingLyricWindow::UpdateHoverStateFromCursor(HWND hwnd) {
  if (click_through_) {
    ::KillTimer(hwnd, kHoverMonitorTimerId);
    return;
  }
  if (pressed_button_index_ >= 0) {
    return;
  }

  POINT cursor = {};
  ::GetCursorPos(&cursor);
  RECT wnd_rect = {};
  if (::GetWindowRect(hwnd, &wnd_rect) && ::PtInRect(&wnd_rect, cursor)) {
    // 仍在整个歌词悬浮窗矩形内（防止 HTCAPTION <-> HTCLIENT 跨区瞬间误关微控栏）
    POINT client_pt = cursor;
    ::ScreenToClient(hwnd, &client_pt);
    const int next_btn = HitTestControlButton(client_pt);
    if (!is_hovered_ || next_btn != hovered_button_index_) {
      is_hovered_ = true;
      hovered_button_index_ = next_btn;
      RenderAndRefresh();
    }
    return;
  }

  ::KillTimer(hwnd, kHoverMonitorTimerId);
  tracking_nc_leave_ = false;
  tracking_client_leave_ = false;
  if (is_hovered_ || hovered_button_index_ != -1) {
    is_hovered_ = false;
    hovered_button_index_ = -1;
    RenderAndRefresh();
  }
}

void FloatingLyricWindow::RenderAndRefresh() {
  if (!gdiplus_initialized_ || !lyric_hwnd_ || !IsWindow(lyric_hwnd_)) return;

  RECT wnd_rect = {};
  if (!GetWindowRect(lyric_hwnd_, &wnd_rect)) return;

  const int width = static_cast<int>(wnd_rect.right - wnd_rect.left);
  const int height = static_cast<int>(wnd_rect.bottom - wnd_rect.top);
  if (width <= 0 || height <= 0) return;

  const double scale = GetScaleFactor();
  const float s = static_cast<float>(scale);

  // 直接创建 32-bit 自顶向下 DIB 并绑定 PixelFormat32bppPARGB 原位绘制，
  // 彻底跳过 Bitmap::GetHBITMAP 的二次预乘混合导致的文字发暗问题
  HDC screen_dc = GetDC(nullptr);
  if (!screen_dc) return;
  HDC mem_dc = CreateCompatibleDC(screen_dc);
  if (!mem_dc) {
    ReleaseDC(nullptr, screen_dc);
    return;
  }

  BITMAPINFO bmi = {};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = width;
  bmi.bmiHeader.biHeight = -height;  // 自顶向下与 GDI+ 坐标系一致
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;

  void* dib_bits = nullptr;
  HBITMAP hbmp =
      CreateDIBSection(screen_dc, &bmi, DIB_RGB_COLORS, &dib_bits, nullptr, 0);
  if (!hbmp || !dib_bits) {
    if (hbmp) DeleteObject(hbmp);
    DeleteDC(mem_dc);
    ReleaseDC(nullptr, screen_dc);
    return;
  }

  {
    Gdiplus::Bitmap offscreen(width, height, width * 4, PixelFormat32bppPARGB,
                              static_cast<BYTE*>(dib_bits));
    Gdiplus::Graphics g(&offscreen);
    g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
    g.SetTextRenderingHint(Gdiplus::TextRenderingHintAntiAliasGridFit);
    g.Clear(Gdiplus::Color(0, 0, 0, 0));

    const float margin = 6.0f * s;
    const Gdiplus::RectF card_rect(
        margin, margin, static_cast<float>(width) - margin * 2.0f,
        static_cast<float>(height) - margin * 2.0f);
    const float radius = 20.0f * s;

    // 1. 绘制柔和黑曜石半透明胶囊背景
    Gdiplus::GraphicsPath card_path;
    AddRoundedRectPath(card_path, card_rect, radius);

    if (!click_through_) {
      const BYTE bg_alpha = is_hovered_ ? 226 : 196;
      Gdiplus::LinearGradientBrush bg_brush(
          Gdiplus::PointF(card_rect.X, card_rect.Y),
          Gdiplus::PointF(card_rect.X, card_rect.Y + card_rect.Height),
          Gdiplus::Color(bg_alpha, 18, 23, 35),
          Gdiplus::Color(static_cast<BYTE>(bg_alpha - 20), 11, 15, 24));
      g.FillPath(&bg_brush, &card_path);

      const BYTE border_alpha = is_hovered_ ? 155 : 102;
      Gdiplus::Pen border_pen(Gdiplus::Color(border_alpha, 168, 185, 208),
                              1.2f * s);
      g.DrawPath(&border_pen, &card_path);
    } else {
      // 穿透锁定态下极度轻盈透明，保证底层画面清晰
      Gdiplus::SolidBrush subtle_bg(Gdiplus::Color(56, 10, 14, 22));
      g.FillPath(&subtle_bg, &card_path);
    }

    // 2. 配置字体与排版格式
    Gdiplus::FontFamily font_family(L"Microsoft YaHei UI");
    const Gdiplus::FontFamily* active_family = &font_family;
    Gdiplus::FontFamily fallback_family(L"Segoe UI");
    if (!font_family.IsAvailable()) {
      active_family = &fallback_family;
    }

    // 3. 未锁定且悬停时，在顶部绘制 6 键矢量微控手柄胶囊
    const bool show_controls = !click_through_ && is_hovered_;
    if (show_controls) {
      Gdiplus::RectF bar_rect;
      std::array<Gdiplus::RectF, kButtonCount> btn_rects;
      ComputeControlBarLayout(width, scale, &bar_rect, &btn_rects);

      Gdiplus::GraphicsPath bar_path;
      AddRoundedRectPath(bar_path, bar_rect, bar_rect.Height * 0.5f);
      Gdiplus::SolidBrush bar_bg(Gdiplus::Color(195, 15, 23, 42));
      g.FillPath(&bar_bg, &bar_path);

      Gdiplus::Pen bar_border(Gdiplus::Color(95, 255, 255, 255), 1.0f * s);
      g.DrawPath(&bar_border, &bar_path);

      for (int i = 0; i < kButtonCount; ++i) {
        DrawControlButtonGlyph(
            g, i, btn_rects[static_cast<size_t>(i)], s, is_playing_,
            hovered_button_index_ == i, pressed_button_index_ == i,
            active_family);
      }
    }

    const float main_pt = static_cast<float>(font_size_) * s;
    const float sub_pt = static_cast<float>(font_size_ * 0.68) * s;

    Gdiplus::Font main_font(active_family, main_pt, Gdiplus::FontStyleBold,
                            Gdiplus::UnitPixel);
    Gdiplus::Font sub_font(active_family, sub_pt, Gdiplus::FontStyleRegular,
                           Gdiplus::UnitPixel);

    Gdiplus::StringFormat fmt;
    fmt.SetAlignment(Gdiplus::StringAlignmentCenter);
    fmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
    fmt.SetTrimming(Gdiplus::StringTrimmingEllipsisCharacter);
    fmt.SetFormatFlags(Gdiplus::StringFormatFlagsNoWrap);

    const float pad_x = 22.0f * s;
    const float main_top =
        card_rect.Y + (show_controls ? 38.0f : 18.0f) * s;
    const float main_height = main_pt * 1.45f;
    const float sub_top = main_top + main_height + 2.0f * s;
    const float sub_height =
        (std::max)(18.0f * s, card_rect.Y + card_rect.Height - sub_top -
                                  8.0f * s);

    const Gdiplus::RectF main_rect(card_rect.X + pad_x, main_top,
                                   card_rect.Width - pad_x * 2.0f, main_height);
    const Gdiplus::RectF sub_rect(card_rect.X + pad_x, sub_top,
                                  card_rect.Width - pad_x * 2.0f, sub_height);

    // 4. 主歌词立体深影、清澈天蓝柔光与高亮度冰白蓝本体（深浅壁纸均通透醒目）
    const float shadow_offset = 1.6f * s;
    Gdiplus::SolidBrush main_shadow_brush(Gdiplus::Color(225, 0, 0, 0));
    Gdiplus::RectF main_shadow_rect = main_rect;
    main_shadow_rect.Offset(0.0f, shadow_offset);
    g.DrawString(current_line_.c_str(), -1, &main_font, main_shadow_rect, &fmt,
                 &main_shadow_brush);

    Gdiplus::SolidBrush main_glow_brush(Gdiplus::Color(150, 56, 189, 248));
    Gdiplus::RectF glow_rect = main_rect;
    glow_rect.Offset(0.0f, -0.5f * s);
    g.DrawString(current_line_.c_str(), -1, &main_font, glow_rect, &fmt,
                 &main_glow_brush);

    Gdiplus::SolidBrush main_text_brush(Gdiplus::Color(255, 240, 249, 255));
    g.DrawString(current_line_.c_str(), -1, &main_font, main_rect, &fmt,
                 &main_text_brush);

    // 5. 次行歌词或曲目提示（提亮雾白提升可读性）
    const std::wstring& second_text =
        !next_line_.empty() ? next_line_ : song_info_;
    if (!second_text.empty()) {
      Gdiplus::SolidBrush sub_shadow_brush(Gdiplus::Color(190, 0, 0, 0));
      Gdiplus::RectF sub_shadow_rect = sub_rect;
      sub_shadow_rect.Offset(0.0f, 1.1f * s);
      g.DrawString(second_text.c_str(), -1, &sub_font, sub_shadow_rect, &fmt,
                   &sub_shadow_brush);

      Gdiplus::SolidBrush sub_text_brush(Gdiplus::Color(
          static_cast<BYTE>(click_through_ ? 230 : 242), 236, 242, 249));
      g.DrawString(second_text.c_str(), -1, &sub_font, sub_rect, &fmt,
                   &sub_text_brush);
    }
  }

  // 6. 零拷贝推送分层预乘 ARGB 位图至桌面
  HGDIOBJ old_bmp = SelectObject(mem_dc, hbmp);
  POINT pt_dst = {wnd_rect.left, wnd_rect.top};
  SIZE wnd_size = {width, height};
  POINT pt_src = {0, 0};
  BLENDFUNCTION blend = {};
  blend.BlendOp = AC_SRC_OVER;
  blend.SourceConstantAlpha = 255;
  blend.AlphaFormat = AC_SRC_ALPHA;

  UpdateLayeredWindow(lyric_hwnd_, screen_dc, &pt_dst, &wnd_size, mem_dc,
                      &pt_src, 0, &blend, ULW_ALPHA);

  SelectObject(mem_dc, old_bmp);
  DeleteObject(hbmp);
  DeleteDC(mem_dc);
  ReleaseDC(nullptr, screen_dc);
}

// static
LRESULT CALLBACK FloatingLyricWindow::StaticWndProc(HWND hwnd,
                                                    UINT message,
                                                    WPARAM wparam,
                                                    LPARAM lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto* cs = reinterpret_cast<CREATESTRUCTW*>(lparam);
    auto* self = reinterpret_cast<FloatingLyricWindow*>(cs->lpCreateParams);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    if (self) {
      self->lyric_hwnd_ = hwnd;
    }
    return TRUE;
  }

  auto* self = reinterpret_cast<FloatingLyricWindow*>(
      GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (self) {
    return self->HandleMessage(hwnd, message, wparam, lparam);
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

LRESULT FloatingLyricWindow::HandleMessage(HWND hwnd,
                                           UINT message,
                                           WPARAM wparam,
                                           LPARAM lparam) noexcept {
  switch (message) {
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;

    case WM_NCHITTEST: {
      if (click_through_) {
        return HTTRANSPARENT;
      }
      if (is_hovered_) {
        POINT pt = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
        ::ScreenToClient(hwnd, &pt);
        if (HitTestControlButton(pt) >= 0) {
          return HTCLIENT;
        }
      }
      return HTCAPTION;
    }

    case WM_SETCURSOR: {
      if (!click_through_) {
        const WORD hit = LOWORD(lparam);
        if (hit == HTCLIENT) {
          ::SetCursor(::LoadCursorW(nullptr, IDC_HAND));
          return TRUE;
        }
        if (hit == HTCAPTION) {
          ::SetCursor(::LoadCursorW(nullptr, IDC_SIZEALL));
          return TRUE;
        }
      }
      break;
    }

    case WM_NCMOUSEMOVE:
      OnCursorMoved(hwnd, true);
      break;

    case WM_MOUSEMOVE:
      OnCursorMoved(hwnd, false);
      return 0;

    case WM_NCMOUSELEAVE:
      tracking_nc_leave_ = false;
      UpdateHoverStateFromCursor(hwnd);
      return 0;

    case WM_MOUSELEAVE:
      tracking_client_leave_ = false;
      UpdateHoverStateFromCursor(hwnd);
      return 0;

    case WM_TIMER:
      if (wparam == kHoverMonitorTimerId) {
        UpdateHoverStateFromCursor(hwnd);
        return 0;
      }
      break;

    case WM_LBUTTONDOWN: {
      if (!click_through_) {
        POINT pt = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
        const int hit_idx = HitTestControlButton(pt);
        if (hit_idx >= 0) {
          pressed_button_index_ = hit_idx;
          hovered_button_index_ = hit_idx;
          ::SetCapture(hwnd);
          RenderAndRefresh();
          return 0;
        }
      }
      break;
    }

    case WM_LBUTTONUP: {
      if (pressed_button_index_ >= 0) {
        const int pressed = pressed_button_index_;
        pressed_button_index_ = -1;
        if (::GetCapture() == hwnd) {
          ::ReleaseCapture();
        }
        POINT pt = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
        const int release_idx = HitTestControlButton(pt);
        if (!click_through_ && release_idx == pressed && release_idx >= 0 &&
            release_idx < kButtonCount) {
          const char* action =
              kControlActions[static_cast<size_t>(release_idx)];
          if (on_overlay_action_) {
            on_overlay_action_(action);
          }
        }
        if (visible_ && !click_through_ && ::IsWindow(hwnd)) {
          RenderAndRefresh();
        }
        return 0;
      }
      break;
    }

    case WM_CAPTURECHANGED:
      if (pressed_button_index_ >= 0) {
        pressed_button_index_ = -1;
        if (visible_ && !click_through_ && ::IsWindow(hwnd)) {
          RenderAndRefresh();
        }
      }
      return 0;

    case WM_EXITSIZEMOVE: {
      RECT rc = {};
      if (GetWindowRect(hwnd, &rc)) {
        has_custom_position_ = true;
        pos_x_ = rc.left;
        pos_y_ = rc.top;
        if (on_position_changed_) {
          on_position_changed_(static_cast<double>(pos_x_),
                               static_cast<double>(pos_y_));
        }
      }
      return 0;
    }

    case WM_DPICHANGED: {
      auto* suggested = reinterpret_cast<RECT*>(lparam);
      if (suggested) {
        pos_x_ = suggested->left;
        pos_y_ = suggested->top;
      }
      UpdateWindowSizeAndClampPosition(true);
      RenderAndRefresh();
      return 0;
    }

    case WM_DESTROY:
      ::KillTimer(hwnd, kHoverMonitorTimerId);
      if (lyric_hwnd_ == hwnd) {
        lyric_hwnd_ = nullptr;
      }
      return 0;
  }

  return DefWindowProcW(hwnd, message, wparam, lparam);
}

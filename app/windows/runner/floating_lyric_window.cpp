#include "floating_lyric_window.h"

#include <flutter_windows.h>
#include <objidl.h>

#include <algorithm>
#include <cmath>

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
    std::function<void(bool click_through)> on_click_through_changed) {
  on_position_changed_ = std::move(on_position_changed);
  on_click_through_changed_ = std::move(on_click_through_changed);
}

void FloatingLyricWindow::Destroy() {
  if (lyric_hwnd_) {
    HWND target = lyric_hwnd_;
    lyric_hwnd_ = nullptr;
    DestroyWindow(target);
  }
  visible_ = false;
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
    if (RegisterClassExW(&wc) != 0 || GetLastError() == ERROR_CLASS_ALREADY_EXISTS) {
      g_lyric_class_registered = true;
    }
  }

  RECT work_area = {0, 0, 1920, 1080};
  SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0);

  const double scale = GetScaleFactor();
  const int base_w = font_level_ == "xlarge" ? 840 : (font_level_ == "large" ? 780 : 720);
  const int base_h = font_level_ == "xlarge" ? 136 : (font_level_ == "large" ? 124 : 112);
  const int w = static_cast<int>(std::round(base_w * scale));
  const int h = static_cast<int>(std::round(base_h * scale));

  if (!has_custom_position_) {
    pos_x_ = (work_area.left + work_area.right - w) / 2;
    pos_y_ = work_area.bottom - h - static_cast<int>(std::round(56.0 * scale));
  }

  DWORD ex_style =
      WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
  if (click_through_) {
    ex_style |= WS_EX_TRANSPARENT;
  }

  lyric_hwnd_ = CreateWindowExW(
      ex_style,
      kFloatingLyricWindowClass,
      L"润音桌面歌词",
      WS_POPUP,
      pos_x_,
      pos_y_,
      w,
      h,
      nullptr,
      nullptr,
      hinst,
      this);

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
  const int base_w =
      font_level_ == "xlarge" ? 840 : (font_level_ == "large" ? 780 : 720);
  const int base_h =
      font_level_ == "xlarge" ? 136 : (font_level_ == "large" ? 124 : 112);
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
  const int max_x =
      (std::max)(min_x, static_cast<int>(work_area.right) - w);
  const int min_y = static_cast<int>(work_area.top);
  const int max_y =
      (std::max)(min_y, static_cast<int>(work_area.bottom) - h);

  pos_x_ = (std::max)(min_x, (std::min)(pos_x_, max_x));
  pos_y_ = (std::max)(min_y, (std::min)(pos_y_, max_y));

  // 同步更新窗口尺寸与屏幕安全边界夹取位置（严禁误传 SWP_NOSIZE / SWP_NOMOVE）
  SetWindowPos(lyric_hwnd_, HWND_TOPMOST, pos_x_, pos_y_, w, h,
               SWP_NOACTIVATE);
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
    if (lyric_hwnd_ && IsWindow(lyric_hwnd_)) {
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
    } else {
      ex_style &= ~WS_EX_TRANSPARENT;
    }
    SetWindowLongPtrW(lyric_hwnd_, GWL_EXSTYLE, ex_style);
    SetWindowPos(lyric_hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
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

void FloatingLyricWindow::RenderAndRefresh() {
  if (!gdiplus_initialized_ || !lyric_hwnd_ || !IsWindow(lyric_hwnd_)) return;

  RECT wnd_rect = {};
  if (!GetWindowRect(lyric_hwnd_, &wnd_rect)) return;

  const int width = wnd_rect.right - wnd_rect.left;
  const int height = wnd_rect.bottom - wnd_rect.top;
  if (width <= 0 || height <= 0) return;

  const double scale = GetScaleFactor();

  // 创建 32-bit Premultiplied ARGB 离屏位图以确保 UpdateLayeredWindow 完美抗锯齿与透明
  Gdiplus::Bitmap offscreen(width, height, PixelFormat32bppPARGB);
  Gdiplus::Graphics g(&offscreen);
  g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
  g.SetTextRenderingHint(Gdiplus::TextRenderingHintAntiAlias);
  g.Clear(Gdiplus::Color(0, 0, 0, 0));

  const float margin = static_cast<float>(6.0 * scale);
  const Gdiplus::RectF card_rect(
      margin, margin, static_cast<float>(width) - margin * 2.0f,
      static_cast<float>(height) - margin * 2.0f);
  const float radius = static_cast<float>(20.0 * scale);

  // 1. 绘制柔和黑曜石半透明胶囊背景
  Gdiplus::GraphicsPath card_path;
  AddRoundedRectPath(card_path, card_rect, radius);

  if (!click_through_) {
    const BYTE bg_alpha = is_hovered_ ? 215 : 178;
    Gdiplus::LinearGradientBrush bg_brush(
        Gdiplus::PointF(card_rect.X, card_rect.Y),
        Gdiplus::PointF(card_rect.X, card_rect.Y + card_rect.Height),
        Gdiplus::Color(bg_alpha, 20, 24, 34),
        Gdiplus::Color(static_cast<BYTE>(bg_alpha - 24), 12, 16, 24));
    g.FillPath(&bg_brush, &card_path);

    const BYTE border_alpha = is_hovered_ ? 140 : 75;
    Gdiplus::Pen border_pen(Gdiplus::Color(border_alpha, 148, 163, 184),
                            static_cast<float>(1.2 * scale));
    g.DrawPath(&border_pen, &card_path);
  } else {
    // 穿透锁定态下极度轻盈透明，保证底层画面清晰
    Gdiplus::SolidBrush subtle_bg(Gdiplus::Color(48, 10, 14, 22));
    g.FillPath(&subtle_bg, &card_path);
  }

  // 2. 配置字体与排版格式
  Gdiplus::FontFamily font_family(L"Microsoft YaHei UI");
  const Gdiplus::FontFamily* active_family = &font_family;
  Gdiplus::FontFamily fallback_family(L"Segoe UI");
  if (!font_family.IsAvailable()) {
    active_family = &fallback_family;
  }

  const float main_pt = static_cast<float>(font_size_ * scale);
  const float sub_pt = static_cast<float>(font_size_ * 0.68 * scale);

  Gdiplus::Font main_font(active_family, main_pt, Gdiplus::FontStyleBold,
                          Gdiplus::UnitPixel);
  Gdiplus::Font sub_font(active_family, sub_pt, Gdiplus::FontStyleRegular,
                         Gdiplus::UnitPixel);

  Gdiplus::StringFormat fmt;
  fmt.SetAlignment(Gdiplus::StringAlignmentCenter);
  fmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
  fmt.SetTrimming(Gdiplus::StringTrimmingEllipsisCharacter);
  fmt.SetFormatFlags(Gdiplus::StringFormatFlagsNoWrap);

  const float pad_x = static_cast<float>(22.0 * scale);
  const float main_top = card_rect.Y + static_cast<float>(12.0 * scale);
  const float main_height = main_pt * 1.45f;
  const float sub_top = main_top + main_height + static_cast<float>(2.0 * scale);
  const float sub_height =
      (std::max)(18.0f, card_rect.Y + card_rect.Height - sub_top -
                            static_cast<float>(10.0 * scale));

  const Gdiplus::RectF main_rect(card_rect.X + pad_x, main_top,
                                 card_rect.Width - pad_x * 2.0f, main_height);
  const Gdiplus::RectF sub_rect(card_rect.X + pad_x, sub_top,
                                card_rect.Width - pad_x * 2.0f, sub_height);

  // 3. 主歌词发光/阴影与高亮本体
  const float shadow_offset = static_cast<float>(1.6 * scale);
  Gdiplus::SolidBrush main_shadow_brush(Gdiplus::Color(190, 0, 0, 0));
  Gdiplus::RectF main_shadow_rect = main_rect;
  main_shadow_rect.Offset(0.0f, shadow_offset);
  g.DrawString(current_line_.c_str(), -1, &main_font, main_shadow_rect, &fmt,
               &main_shadow_brush);

  Gdiplus::SolidBrush main_glow_brush(Gdiplus::Color(90, 56, 189, 248));
  Gdiplus::RectF glow_rect = main_rect;
  glow_rect.Offset(0.0f, -0.6f * static_cast<float>(scale));
  g.DrawString(current_line_.c_str(), -1, &main_font, glow_rect, &fmt,
               &main_glow_brush);

  Gdiplus::SolidBrush main_text_brush(Gdiplus::Color(255, 125, 211, 252));
  g.DrawString(current_line_.c_str(), -1, &main_font, main_rect, &fmt,
               &main_text_brush);

  // 4. 次行歌词或曲目提示
  const std::wstring& second_text =
      !next_line_.empty() ? next_line_ : song_info_;
  if (!second_text.empty()) {
    Gdiplus::SolidBrush sub_shadow_brush(Gdiplus::Color(160, 0, 0, 0));
    Gdiplus::RectF sub_shadow_rect = sub_rect;
    sub_shadow_rect.Offset(0.0f, static_cast<float>(1.0 * scale));
    g.DrawString(second_text.c_str(), -1, &sub_font, sub_shadow_rect, &fmt,
                 &sub_shadow_brush);

    Gdiplus::SolidBrush sub_text_brush(Gdiplus::Color(
        static_cast<BYTE>(click_through_ ? 215 : 225), 226, 232, 240));
    g.DrawString(second_text.c_str(), -1, &sub_font, sub_rect, &fmt,
                 &sub_text_brush);
  }

  // 5. 推送分层透明位图至桌面
  HDC screen_dc = GetDC(nullptr);
  if (!screen_dc) return;
  HDC mem_dc = CreateCompatibleDC(screen_dc);
  if (!mem_dc) {
    ReleaseDC(nullptr, screen_dc);
    return;
  }

  HBITMAP hbmp = nullptr;
  if (offscreen.GetHBITMAP(Gdiplus::Color(0, 0, 0, 0), &hbmp) == Gdiplus::Ok &&
      hbmp != nullptr) {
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
  }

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

    case WM_NCHITTEST:
      if (click_through_) {
        return HTTRANSPARENT;
      }
      return HTCAPTION;

    case WM_NCMOUSEMOVE:
      if (!click_through_ && !is_hovered_) {
        is_hovered_ = true;
        RenderAndRefresh();
        if (!tracking_mouse_leave_) {
          TRACKMOUSEEVENT tme = {};
          tme.cbSize = sizeof(TRACKMOUSEEVENT);
          tme.dwFlags = TME_LEAVE | TME_NONCLIENT;
          tme.hwndTrack = hwnd;
          TrackMouseEvent(&tme);
          tracking_mouse_leave_ = true;
        }
      }
      break;

    case WM_NCMOUSELEAVE:
      tracking_mouse_leave_ = false;
      if (is_hovered_) {
        is_hovered_ = false;
        RenderAndRefresh();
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
      if (lyric_hwnd_ == hwnd) {
        lyric_hwnd_ = nullptr;
      }
      return 0;
  }

  return DefWindowProcW(hwnd, message, wparam, lparam);
}

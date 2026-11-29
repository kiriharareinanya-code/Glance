#include "tile_window.h"

#include <dwmapi.h>

#include <algorithm>
#include <map>
#include <unordered_set>
#include <utility>

#include "flutter_window.h"
#include "flutter_windows.h"
#include "resource.h"
#include "utils.h"

namespace {

constexpr const wchar_t kTileWindowClass[] = L"GlanceTileWindow";
constexpr UINT kWmDpiChangedBeforeParent = 0x02E2;

extern "C" {

struct FlutterDesktopViewControllerProperties {
  int width;
  int height;
};

FLUTTER_EXPORT FlutterDesktopViewControllerRef
FlutterDesktopEngineCreateViewController(
    FlutterDesktopEngineRef engine,
    const FlutterDesktopViewControllerProperties* properties);

FLUTTER_EXPORT FlutterDesktopEngineRef FlutterDesktopEngineForId(
    int64_t engine_id);

}  // extern "C"

void LogMsg(const std::string& msg) {
  if (FlutterWindow* fw = FlutterWindow::instance()) {
    fw->Log(msg);
  }
}

std::map<std::string, TileWindow*>& ActiveTiles() {
  static auto* m = new std::map<std::string, TileWindow*>();
  return *m;
}

std::vector<TileWindow*>& IdlePool() {
  static auto* v = new std::vector<TileWindow*>();
  return *v;
}

}  // namespace

bool TileWindow::topmost_ = false;
bool TileWindow::revealed_ = false;
bool TileWindow::lifting_above_band_ = false;

void TileWindow::SetTopmostMode(bool topmost) {
  topmost_ = topmost;
}

bool TileWindow::HasActiveWindows() {
  return !ActiveTiles().empty();
}

int64_t TileWindow::Acquire(const std::string& card_id,
                            int64_t engine_id,
                            int x,
                            int y,
                            int w,
                            int h,
                            int radius) {
  auto& active = ActiveTiles();
  auto it = active.find(card_id);
  if (it != active.end()) {
    it->second->SetBounds(x, y, w, h, radius);
    if (revealed_) {
      it->second->ShowNoActivate();
    }
    return it->second->view_id_;
  }

  TileWindow* win = nullptr;
  auto& pool = IdlePool();
  if (!pool.empty()) {
    win = pool.back();
    pool.pop_back();
    win->SetBounds(x, y, w, h, radius);
  } else {
    win = new TileWindow();
    if (!win->Create(engine_id, x, y, w, h, radius)) {
      delete win;
      return -1;
    }
  }

  active[card_id] = win;
  if (revealed_) {
    win->ShowNoActivate();
  }
  return win->view_id_;
}

void TileWindow::UpdateBounds(const std::string& card_id,
                              int x,
                              int y,
                              int w,
                              int h,
                              int radius) {
  auto& active = ActiveTiles();
  auto it = active.find(card_id);
  if (it == active.end()) return;
  it->second->SetBounds(x, y, w, h, radius);
}

void TileWindow::Release(const std::string& card_id) {
  auto& active = ActiveTiles();
  auto it = active.find(card_id);
  if (it == active.end()) return;
  TileWindow* win = it->second;
  active.erase(it);
  win->Hide();
  IdlePool().push_back(win);
}

void TileWindow::RevealAll() {
  revealed_ = true;
  auto& active = ActiveTiles();
  std::vector<HWND> to_show;
  to_show.reserve(active.size());
  for (auto& kv : active) {
    HWND h = kv.second->hwnd_;
    if (h && !::IsWindowVisible(h)) {
      to_show.push_back(h);
    }
  }
  if (!to_show.empty()) {
    HDWP hdwp = ::BeginDeferWindowPos(static_cast<int>(to_show.size()));
    for (HWND h : to_show) {
      if (!hdwp) break;
      hdwp = ::DeferWindowPos(
          hdwp, h, nullptr, 0, 0, 0, 0,
          SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
              SWP_SHOWWINDOW);
    }
    if (!hdwp || !::EndDeferWindowPos(hdwp)) {
      for (HWND h : to_show) {
        ::ShowWindow(h, SW_SHOWNOACTIVATE);
      }
    }
  }
  for (auto& kv : active) {
    if (kv.second->controller_) {
      FlutterDesktopViewControllerForceRedraw(
          static_cast<FlutterDesktopViewControllerRef>(kv.second->controller_));
    }
  }
}

bool TileWindow::KeepAllAboveDesktopBand() {
  auto& active = ActiveTiles();
  if (active.empty()) return false;

  const HWND band = FindDesktopBand();
  if (!band) return false;

  std::unordered_set<HWND> active_hwnds;
  active_hwnds.reserve(active.size());
  for (const auto& kv : active) {
    HWND h = kv.second->hwnd_;
    if (h && ::IsWindowVisible(h) && !::IsIconic(h)) {
      active_hwnds.insert(h);
    }
  }
  if (active_hwnds.empty()) return false;

  // 从顶向下扫描 Z 序：一旦先遇到桌面带而此时还有磁贴未出现，说明这些磁贴被压在了桌面带下方
  bool hit_band = false;
  std::vector<HWND> below_band;
  for (HWND it = ::GetWindow(::GetDesktopWindow(), GW_CHILD); it;
       it = ::GetWindow(it, GW_HWNDNEXT)) {
    if (it == band) {
      hit_band = true;
      continue;
    }
    if (active_hwnds.count(it) > 0 && hit_band) {
      below_band.push_back(it);
    }
  }
  if (below_band.empty()) return false;

  const HWND raw_above = ::GetWindow(band, GW_HWNDPREV);
  const HWND insert_after = raw_above ? raw_above : HWND_TOP;
  struct LiftGuard {
    LiftGuard() { lifting_above_band_ = true; }
    ~LiftGuard() { lifting_above_band_ = false; }
  } guard;

  bool lifted = false;
  HDWP hdwp = ::BeginDeferWindowPos(static_cast<int>(below_band.size()));
  for (HWND h : below_band) {
    if (!hdwp) break;
    hdwp = ::DeferWindowPos(
        hdwp, h, insert_after, 0, 0, 0, 0,
        SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOSENDCHANGING);
  }
  if (hdwp && ::EndDeferWindowPos(hdwp)) {
    lifted = true;
  } else {
    for (HWND h : below_band) {
      if (::SetWindowPos(
              h, insert_after, 0, 0, 0, 0,
              SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOSENDCHANGING)) {
        lifted = true;
      }
    }
  }
  return lifted;
}

std::vector<RECT> TileWindow::ActiveScreenRects() {
  std::vector<RECT> out;
  auto& active = ActiveTiles();
  out.reserve(active.size());
  for (const auto& kv : active) {
    HWND h = kv.second->hwnd_;
    if (!h || !::IsWindowVisible(h) || ::IsIconic(h)) continue;
    RECT rc{};
    if (::GetWindowRect(h, &rc) && rc.right > rc.left && rc.bottom > rc.top) {
      out.push_back(rc);
    }
  }
  return out;
}

LRESULT CALLBACK TileWindow::WndProc(HWND hwnd,
                                     UINT msg,
                                     WPARAM w,
                                     LPARAM l) {
  if (msg == WM_NCCREATE) {
    auto* cs = reinterpret_cast<CREATESTRUCT*>(l);
    ::SetWindowLongPtr(hwnd, GWLP_USERDATA,
                       reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    auto* self = static_cast<TileWindow*>(cs->lpCreateParams);
    self->hwnd_ = hwnd;
  }
  auto* self =
      reinterpret_cast<TileWindow*>(::GetWindowLongPtr(hwnd, GWLP_USERDATA));
  if (self) return self->Handle(hwnd, msg, w, l);
  return ::DefWindowProc(hwnd, msg, w, l);
}

LRESULT TileWindow::Handle(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
  if (controller_) {
    LRESULT result = 0;
    if (FlutterDesktopViewControllerHandleTopLevelWindowProc(
            static_cast<FlutterDesktopViewControllerRef>(controller_), hwnd,
            msg, w, l, &result)) {
      return result;
    }
  }

  switch (msg) {
    case WM_ERASEBKGND:
      return 1;
    case WM_SYSCOMMAND:
      if ((w & 0xFFF0) == SC_MINIMIZE) return 0;
      break;
    case WM_SIZE: {
      RECT rc{};
      ::GetClientRect(hwnd, &rc);
      const int cw = rc.right - rc.left;
      const int ch = rc.bottom - rc.top;
      if (child_ && cw > 0 && ch > 0) {
        ::MoveWindow(child_, 0, 0, cw, ch, TRUE);
      }
      return 0;
    }
    case WM_DPICHANGED: {
      if (child_) {
        ::SendMessage(child_, kWmDpiChangedBeforeParent, w, l);
      }
      return 0;
    }
    case WM_ACTIVATE:
      if (LOWORD(w) != WA_INACTIVE && child_) {
        ::SetFocus(child_);
      }
      return 0;
    case WM_WINDOWPOSCHANGING: {
      auto* pos = reinterpret_cast<WINDOWPOS*>(l);
      if (topmost_) {
        pos->hwndInsertAfter = HWND_TOPMOST;
        pos->flags &= ~SWP_NOZORDER;
      } else if (!lifting_above_band_) {
        HWND above_band = nullptr;
        const HWND band = FindDesktopBand();
        if (band) above_band = ::GetWindow(band, GW_HWNDPREV);
        const bool lifting_above_band =
            above_band != nullptr && pos->hwndInsertAfter == above_band;
        if (!lifting_above_band) {
          pos->hwndInsertAfter = HWND_BOTTOM;
          pos->flags &= ~SWP_NOZORDER;
        }
      }
      break;
    }
    case WM_DESTROY:
      hwnd_ = nullptr;
      return 0;
    default:
      break;
  }
  return ::DefWindowProc(hwnd, msg, w, l);
}

void TileWindow::EnsureWindowClass(HINSTANCE hinst) {
  static bool registered = false;
  if (registered) return;
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = TileWindow::WndProc;
  wc.hInstance = hinst;
  wc.lpszClassName = kTileWindowClass;
  wc.hCursor = ::LoadCursor(nullptr, IDC_ARROW);
  wc.hIcon = ::LoadIcon(hinst, MAKEINTRESOURCE(IDI_APP_ICON));
  wc.hbrBackground = nullptr;
  if (::RegisterClassExW(&wc) != 0 ||
      ::GetLastError() == ERROR_CLASS_ALREADY_EXISTS) {
    registered = true;
  }
}

bool TileWindow::Create(int64_t engine_id,
                        int x,
                        int y,
                        int w,
                        int h,
                        int radius) {
  FlutterDesktopEngineRef engine = FlutterDesktopEngineForId(engine_id);
  if (!engine) {
    LogMsg("TileWindow: 拿不到 Flutter 引擎");
    return false;
  }

  const int cw = (std::max)(1, w);
  const int ch = (std::max)(1, h);

  HINSTANCE hinst = ::GetModuleHandle(nullptr);
  EnsureWindowClass(hinst);

  DWORD ex_style = WS_EX_TOOLWINDOW;
  if (topmost_) ex_style |= WS_EX_TOPMOST;

  hwnd_ = ::CreateWindowExW(ex_style, kTileWindowClass, L"",
                            WS_POPUP | WS_CLIPCHILDREN, x, y, cw, ch, nullptr,
                            nullptr, hinst, this);
  if (!hwnd_) {
    LogMsg("TileWindow: 建窗失败 err=" + std::to_string(::GetLastError()));
    return false;
  }

  // 启用 DWM 逐像素透明，使抗锯齿圆角与透明区域不被合成成黑底
  HRGN empty_region = ::CreateRectRgn(0, 0, -1, -1);
  DWM_BLURBEHIND blur_behind{};
  blur_behind.dwFlags = DWM_BB_ENABLE | DWM_BB_BLURREGION;
  blur_behind.fEnable = TRUE;
  blur_behind.hRgnBlur = empty_region;
  ::DwmEnableBlurBehindWindow(hwnd_, &blur_behind);
  ::DeleteObject(empty_region);

  FlutterDesktopViewControllerProperties props{};
  props.width = cw;
  props.height = ch;

  auto* controller = FlutterDesktopEngineCreateViewController(engine, &props);
  if (!controller) {
    LogMsg("TileWindow: 创建 Flutter 视图失败");
    ::DestroyWindow(hwnd_);
    hwnd_ = nullptr;
    return false;
  }

  controller_ = controller;
  view_id_ = FlutterDesktopViewControllerGetViewId(controller);
  child_ = FlutterDesktopViewGetHWND(
      FlutterDesktopViewControllerGetView(controller));

  ::SetParent(child_, hwnd_);
  ::SendMessage(child_, kWmDpiChangedBeforeParent, 0, 0);
  ::MoveWindow(child_, 0, 0, cw, ch, TRUE);

  last_x_ = x;
  last_y_ = y;
  last_w_ = cw;
  last_h_ = ch;
  SetBounds(x, y, cw, ch, radius);

  LogMsg("TileWindow: 已建视图 viewId=" + std::to_string(view_id_) + " " +
         std::to_string(cw) + "x" + std::to_string(ch));
  return true;
}

void TileWindow::SetBounds(int x, int y, int w, int h, int radius) {
  (void)radius;
  if (!hwnd_) return;
  const int cw = (std::max)(1, w);
  const int ch = (std::max)(1, h);
  const bool pos_changed = (x != last_x_ || y != last_y_);
  const bool size_changed = (cw != last_w_ || ch != last_h_);

  if (pos_changed || size_changed) {
    UINT flags = SWP_NOZORDER | SWP_NOACTIVATE;
    if (!size_changed) flags |= SWP_NOSIZE;
    if (!pos_changed) flags |= SWP_NOMOVE;
    ::SetWindowPos(hwnd_, nullptr, x, y, cw, ch, flags);
    last_x_ = x;
    last_y_ = y;
    last_w_ = cw;
    last_h_ = ch;
  }
}

void TileWindow::ShowNoActivate() {
  if (!hwnd_) return;
  if (!::IsWindowVisible(hwnd_)) {
    ::ShowWindow(hwnd_, SW_SHOWNOACTIVATE);
  }
  if (controller_) {
    FlutterDesktopViewControllerForceRedraw(
        static_cast<FlutterDesktopViewControllerRef>(controller_));
  }
}

void TileWindow::Hide() {
  if (!hwnd_) return;
  ::ShowWindow(hwnd_, SW_HIDE);
}

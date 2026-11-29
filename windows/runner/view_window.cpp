#include "view_window.h"

#include <dwmapi.h>

#include <map>
#include <utility>

#include "flutter_window.h"
#include "flutter_windows.h"
#include "resource.h"

namespace {

// 无边框窗口四个角的圆角半径（逻辑像素）。Win11 走 DWM 圆角，Win10 用区域裁剪。
constexpr int kCornerRadiusLogical = 12;
constexpr UINT kWmDpiChangedBeforeParent = 0x02E2;
constexpr UINT_PTR kSyncSizeTimerId = 1001;

// ---- 两个"已导出但没写进公开头文件"的接口 ----
//
// 见 view_window.h 顶部的说明。声明抄自引擎源码里的
// flutter_windows_internal.h，符号在 flutter_windows.dll.lib 中。
extern "C" {

struct FlutterDesktopViewControllerProperties {
  int width;
  int height;
};

// 在**已有的**引擎上再开一个视图。与公开的 FlutterDesktopViewControllerCreate
// 的区别只有一条：那个会接管引擎的所有权，这个不会。
FLUTTER_EXPORT FlutterDesktopViewControllerRef
FlutterDesktopEngineCreateViewController(
    FlutterDesktopEngineRef engine,
    const FlutterDesktopViewControllerProperties* properties);

// 按 Dart 侧 PlatformDispatcher.instance.engineId 找回引擎。
// C++ 这边拿不到 flutter::FlutterEngine 内部那个 ref（是私有的），
// 所以绕一圈：Dart 把自己的 engineId 报上来，这里换成引擎指针。
FLUTTER_EXPORT FlutterDesktopEngineRef FlutterDesktopEngineForId(
    int64_t engine_id);

}  // extern "C"

int Scaled(int logical, UINT dpi) {
  return MulDiv(logical, static_cast<int>(dpi), 96);
}

// ---- 窗口尺寸记忆（反馈 Fb0031）----
//
// "修改设置窗口大小后关闭，重新打开会回到初始状态"——建窗口时只认 spec 里的
// 默认尺寸，从来没记过用户拉过的。存在 HKCU 下：它属于这台机器的偏好，
// 不该跟着便携版 userdata 一起被整个文件夹拷走。
constexpr wchar_t kWindowSizeRegPath[] = L"Software\\Glance\\WindowSizes";

void SaveWindowSize(const std::string& key, int width, int height) {
  HKEY hk = nullptr;
  if (RegCreateKeyExW(HKEY_CURRENT_USER, kWindowSizeRegPath, 0, nullptr,
                      REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, nullptr, &hk,
                      nullptr) != ERROR_SUCCESS) {
    return;
  }
  const std::wstring name(key.begin(), key.end());
  wchar_t buf[32];
  swprintf_s(buf, L"%dx%d", width, height);
  RegSetValueExW(hk, name.c_str(), 0, REG_SZ,
                 reinterpret_cast<const BYTE*>(buf),
                 (static_cast<DWORD>(wcslen(buf)) + 1) * sizeof(wchar_t));
  RegCloseKey(hk);
}

bool LoadWindowSize(const std::string& key, int* width, int* height) {
  HKEY hk = nullptr;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, kWindowSizeRegPath, 0, KEY_READ, &hk) !=
      ERROR_SUCCESS) {
    return false;
  }
  const std::wstring name(key.begin(), key.end());
  wchar_t buf[32] = {};
  DWORD len = sizeof(buf);
  const LONG r = RegQueryValueExW(hk, name.c_str(), nullptr, nullptr,
                                  reinterpret_cast<LPBYTE>(buf), &len);
  RegCloseKey(hk);
  if (r != ERROR_SUCCESS) return false;
  int w = 0, h = 0;
  if (swscanf_s(buf, L"%dx%d", &w, &h) != 2) return false;
  *width = w;
  *height = h;
  return true;
}

// 无边框窗口的圆角。Win11 用 DWM 圆角（dwm_round_ok_ 时**不要**区域裁剪——
// SetWindowRgn 会把 DWM 的圆角盖掉，两者不能共存）；Win10 用区域裁剪模拟。
// 最大化时铺满屏幕不留圆角。SetWindowRgn 成功后 region 归系统所有。
// redraw：拖动缩放期间传 FALSE。每帧都带重绘地重设窗口区域会让整窗反复
// 擦除重画，表现就是持续闪烁；松手时再补一次 TRUE 把圆角刷干净即可。
void ApplyRoundedRegion(HWND hwnd, int w, int h, bool apply, BOOL redraw) {
  if (!apply) {
    SetWindowRgn(hwnd, nullptr, redraw);
    return;
  }
  const UINT dpi = GetDpiForWindow(hwnd);
  const int d = Scaled(kCornerRadiusLogical, dpi) * 2;
  HRGN rgn = CreateRoundRectRgn(0, 0, w + 1, h + 1, d, d);
  SetWindowRgn(hwnd, rgn, redraw);
}

// native 这边的 printf 在发布版是丢的（GUI 子系统没有控制台），统一转给 Dart
// 落进 userdata\logs\。引擎还没起来时只能丢——那阶段也没人会看。
void Log(const std::string& message) {
  if (FlutterWindow* w = FlutterWindow::instance()) w->Log(message);
}

}  // namespace

ViewWindow* ViewWindow::ForKey(const std::string& key) {
  // 进程级注册表。窗口对象一旦建立就活到进程结束，和以前函数内 static 的
  // 效果一样，只是现在可以有多个。
  static std::map<std::string, ViewWindow*>* windows =
      new std::map<std::string, ViewWindow*>();

  auto it = windows->find(key);
  if (it != windows->end()) return it->second;

  ViewWindowSpec spec{};
  if (key == "panel") {
    spec = {L"VectraPanelWindow", L"Glance 设置", 900, 640, 720, 520};
  } else {
    // 插件市场的窗口预留（"market"）已删：从未有过入口，真要做时按
    // panel 的样子重新加一个 key 分支即可，别背历史包袱。
    return nullptr;
  }

  auto* w = new ViewWindow(key, spec);
  (*windows)[key] = w;
  return w;
}

ViewWindow::ViewWindow(std::string key, const ViewWindowSpec& spec)
    : key_(std::move(key)), spec_(spec) {}

LRESULT CALLBACK ViewWindow::WndProc(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
  if (msg == WM_NCCREATE) {
    auto* cs = reinterpret_cast<CREATESTRUCT*>(l);
    SetWindowLongPtr(hwnd, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    auto* self = static_cast<ViewWindow*>(cs->lpCreateParams);
    self->hwnd_ = hwnd;
    // 深浅色：Dart 已经推过就用它的值（推送早于建窗是常态），
    // 否则先跟随**系统**，等 Dart 那边下一次推送覆盖。
    // 20 = DWMWA_USE_IMMERSIVE_DARK_MODE
    self->SetDarkMode(pending_dark_valid_ ? pending_dark_
                                         : !SystemIsLightTheme());
  }
  auto* self =
      reinterpret_cast<ViewWindow*>(GetWindowLongPtr(hwnd, GWLP_USERDATA));
  if (self) return self->Handle(hwnd, msg, w, l);
  return DefWindowProc(hwnd, msg, w, l);
}

LRESULT ViewWindow::Handle(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
  // 先给 Flutter 处理（DPI 变化、辅助功能等）
  if (controller_) {
    LRESULT result = 0;
    if (FlutterDesktopViewControllerHandleTopLevelWindowProc(
            static_cast<FlutterDesktopViewControllerRef>(controller_), hwnd,
            msg, w, l, &result)) {
      return result;
    }
  }

  switch (msg) {
    // 整个客户区都被 Flutter 的子窗口盖着，没有一块地方需要我们擦背景。
    // 返回非 0 表示"已经擦过了"，系统就不会再拿黑色背景刷刷一遍 ——
    // 这是拖动缩放时整窗黑闪的另一半原因（另一半是 WS_CLIPCHILDREN）。
    case WM_NCCALCSIZE:
      // wparam=TRUE 时把非客户区全部划进客户区：系统标题栏/边框从此"看不见"，
      // 但样式里它们仍然存在——DWM 因此照常播最小化/最大化动画、给系统阴影。
      // 标题栏区域由 Flutter 的自绘标题栏盖住（window_chrome.dart）。
      // 最大化尺寸不用在这里裁：带 WS_CAPTION 的窗口系统自动避开任务栏，
      // WM_GETMINMAXINFO 里的自定义计算继续作为兜底。
      if (w) return 0;
      break;

    case WM_ERASEBKGND:
      return 1;
    case WM_ENTERSIZEMOVE:
      KillTimer(hwnd, kSyncSizeTimerId);
      sync_restore_w_ = 0;
      sync_restore_h_ = 0;
      in_size_move_ = true;
      return 0;
    case WM_TIMER:
      if (w == kSyncSizeTimerId) {
        KillTimer(hwnd, kSyncSizeTimerId);
        const int rw = sync_restore_w_;
        const int rh = sync_restore_h_;
        sync_restore_w_ = 0;
        sync_restore_h_ = 0;
        if (child_) {
          SendMessage(child_, kWmDpiChangedBeforeParent, 0, 0);
        }
        if (rw > 0 && rh > 0 && !IsZoomed(hwnd) && !IsIconic(hwnd)) {
          SetWindowPos(hwnd, nullptr, 0, 0, rw, rh,
                       SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE |
                           SWP_FRAMECHANGED);
        }
        if (controller_) {
          FlutterDesktopViewControllerForceRedraw(
              static_cast<FlutterDesktopViewControllerRef>(controller_));
        }
        return 0;
      }
      break;
    case WM_DPICHANGED: {
      if (child_) {
        SendMessage(child_, kWmDpiChangedBeforeParent, w, l);
      }
      const auto* suggested = reinterpret_cast<const RECT*>(l);
      if (suggested) {
        SetWindowPos(hwnd, nullptr, suggested->left, suggested->top,
                     suggested->right - suggested->left,
                     suggested->bottom - suggested->top,
                     SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
      }
      return 0;
    }
    // 拖动贴边分屏（反馈 Fb0011 当年自己实现的 snap）已删：WS_THICKFRAME
    // 加回来之后系统 Aero Snap 原生生效（Win11 还带布局选择浮层），
    // 两套 snap 同时工作会在 WM_EXITSIZEMOVE 里互相覆盖。
    case WM_EXITSIZEMOVE: {
      in_size_move_ = false;
      // 拖动期间区域是按 bRedraw=FALSE 设的，松手后补一次带重绘的，
      // 保证圆角最终是干净的
      if (!dwm_round_ok_) {
        RECT rc{};
        GetClientRect(hwnd, &rc);
        ApplyRoundedRegion(hwnd, rc.right - rc.left, rc.bottom - rc.top,
                           !IsZoomed(hwnd), TRUE);
      }
      // 记下最终尺寸（反馈 Fb0031）。最大化/最小化时不记——那是状态不是尺寸。
      // WS_POPUP 没有非客户区，客户区尺寸就是窗口尺寸。
      if (!IsZoomed(hwnd) && !IsIconic(hwnd)) {
        RECT rc{};
        GetClientRect(hwnd, &rc);
        SaveWindowSize(key_, rc.right - rc.left, rc.bottom - rc.top);
      }
      return 0;
    }
    case WM_SIZE: {
      // 子视图铺满客户区；缩放后 Win10 的区域圆角要按新尺寸重算
      RECT rc{};
      GetClientRect(hwnd, &rc);
      const int cw = rc.right - rc.left;
      const int ch = rc.bottom - rc.top;
      if (child_) {
        MoveWindow(child_, 0, 0, cw, ch, TRUE);
      }
      if (!dwm_round_ok_) {
        // 同理：拖动中每帧 SetWindowRgn 都带重绘的话，整窗会被反复擦亮擦暗
        ApplyRoundedRegion(hwnd, cw, ch, !IsZoomed(hwnd),
                           in_size_move_ ? FALSE : TRUE);
      }
      return 0;
    }
    case WM_GETMINMAXINFO: {
      // 先让系统填默认值，再覆盖我们关心的几项。直接返回会把 ptMaxTrackSize
      // 之类留成 0，窗口尺寸会出各种怪事。
      const LRESULT r = DefWindowProc(hwnd, msg, w, l);
      const UINT dpi = GetDpiForWindow(hwnd);
      auto* mmi = reinterpret_cast<MINMAXINFO*>(l);
      mmi->ptMinTrackSize.x = Scaled(spec_.min_width, dpi);
      mmi->ptMinTrackSize.y = Scaled(spec_.min_height, dpi);

      // 最大化范围必须自己算。
      //
      // 这是个无边框窗口（WS_POPUP，没有 WS_CAPTION / WS_THICKFRAME），
      // DefWindowProc 对这类窗口给出的 ptMaxSize 是**整块屏幕**，而不是排除
      // 任务栏后的工作区——普通 WS_OVERLAPPEDWINDOW 窗口才会自动避开任务栏。
      // 不改的话点最大化就变成盖住任务栏的"全屏"。
      //
      // ptMaxPosition 是相对**窗口所在那块显示器**的原点，不是屏幕原点，
      // 所以要减掉 rcMonitor 的左上角，否则多显示器下会跑到主屏去。
      HMONITOR mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      MONITORINFO mi{};
      mi.cbSize = sizeof(mi);
      if (GetMonitorInfo(mon, &mi)) {
        mmi->ptMaxPosition.x = mi.rcWork.left - mi.rcMonitor.left;
        mmi->ptMaxPosition.y = mi.rcWork.top - mi.rcMonitor.top;
        mmi->ptMaxSize.x = mi.rcWork.right - mi.rcWork.left;
        mmi->ptMaxSize.y = mi.rcWork.bottom - mi.rcWork.top;
        // ptMaxTrackSize 保持系统给的值：它限制的是手动拖拽能拉多大，
        // 压到单屏工作区会让窗口没法横跨两块屏。
      }
      return r;
    }
    case WM_CLOSE:
      // 点 X 只收起，不退出——托盘还在，磁贴也还在跑。
      // 同步通知 Dart 把可见性置 false，避免 Alt+F4 / 任务栏关闭后
      // 内容树滞留后台、下次打开也不重播入场动画。
      Hide();
      if (FlutterWindow* fw = FlutterWindow::instance()) {
        fw->NotifyWindowHidden(key_);
      }
      return 0;
    case WM_ACTIVATE:
      if (LOWORD(w) != WA_INACTIVE && child_) SetFocus(child_);
      return 0;
    case WM_DESTROY:
      KillTimer(hwnd, kSyncSizeTimerId);
      sync_restore_w_ = 0;
      sync_restore_h_ = 0;
      hwnd_ = nullptr;
      return 0;
    default:
      break;
  }
  return DefWindowProc(hwnd, msg, w, l);
}

int64_t ViewWindow::Create(int64_t engine_id) {
  if (hwnd_) return view_id_;  // 只建一次

  FlutterDesktopEngineRef engine = FlutterDesktopEngineForId(engine_id);
  if (!engine) {
    Log(key_ + " 窗口：拿不到引擎");
    return -1;
  }

  WNDCLASSEX wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = ViewWindow::WndProc;
  wc.hInstance = GetModuleHandle(nullptr);
  wc.lpszClassName = spec_.class_name;
  wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
  // 无边框窗口的缩放边缘（非客户区）露出来的底色用黑的，跟深色界面一致
  wc.hbrBackground = reinterpret_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
  wc.hIcon = LoadIcon(wc.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
  RegisterClassEx(&wc);

  // 无边框自绘窗口——用 rossy/borderless-window（Office/VS/UWP 同款）的做法：
  //
  //   保留 WS_OVERLAPPEDWINDOW（含 WS_CAPTION/WS_THICKFRAME），再在
  //   WM_NCCALCSIZE 里返回 0 把非客户区从视觉上吃掉。
  //
  // 早年用 WS_POPUP 的写法有个换不回来的代价：**DWM 只给带系统标题栏的
  // 窗口播最小化/最大化/还原动画**（BorderlessWindow issue #11 的结论：
  // "WS_CAPTION is required for the animations; if you remove it there is
  // no way to enable them"）——用户实测点最大化就是瞬间跳变。换成标准样式
  // 之后动画、Aero Snap、系统阴影、任务栏行为全部回到原生水平。
  // WS_EX_APPWINDOW 继续保留：WS_POPUP 时代需要它进任务栏，留着无害。
  const UINT dpi = GetDpiForSystem();
  RECT wa{};
  SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
  int w = Scaled(spec_.width, dpi);
  int h = Scaled(spec_.height, dpi);
  // 恢复上次拉过的尺寸（反馈 Fb0031：改完大小、关掉再开又回到初始尺寸）。
  // 存的是物理像素。两个前提：还合乎最小尺寸，且塞得进当前工作区——
  // 换到更小的显示器之后，上次那个尺寸会整个跑出屏幕。
  int saved_w = 0, saved_h = 0;
  if (LoadWindowSize(key_, &saved_w, &saved_h) &&
      saved_w >= Scaled(spec_.min_width, dpi) &&
      saved_h >= Scaled(spec_.min_height, dpi) &&
      saved_w <= wa.right - wa.left && saved_h <= wa.bottom - wa.top) {
    w = saved_w;
    h = saved_h;
  }
  const int x = wa.left + ((wa.right - wa.left) - w) / 2;
  const int y = wa.top + ((wa.bottom - wa.top) - h) / 2;

  // WS_CLIPCHILDREN：界面全部由 Flutter 的子窗口画，父窗口不该再往那块地方
  // 涂东西。不加的话每次 WM_SIZE 父窗口都会把整个客户区先擦一遍（背景刷是
  // 黑的），子窗口随后才重画，拖动缩放时就是整窗一直黑闪。
  const DWORD ex_style = WS_EX_APPWINDOW;
  hwnd_ = CreateWindowEx(ex_style, spec_.class_name, spec_.title,
                         WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN, x, y, w, h,
                         nullptr, nullptr, wc.hInstance, this);
  if (!hwnd_) {
    Log(key_ + " 窗口：建窗口失败 err=" + std::to_string(GetLastError()));
    return -1;
  }

  // ---- 圆角：Win11 走 DWM，Win10 走区域裁剪 ----
  // 33 = DWMWA_WINDOW_CORNER_PREFERENCE，2 = DWMWCP_ROUND
  int corner = 2;
  dwm_round_ok_ =
      SUCCEEDED(DwmSetWindowAttribute(hwnd_, 33, &corner, sizeof(corner)));

  // 强制系统立刻走一次 WM_NCCALCSIZE(TRUE)，确保后续 GetClientRect 拿到完整无边框客户区。
  SetWindowPos(hwnd_, nullptr, 0, 0, 0, 0,
               SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                   SWP_NOACTIVATE);

  // 玻璃不走 native：WCA 亚克力在这台 Win10 上渲染成整窗透明、还拖慢合成。
  // 和磁贴卡片一样，模糊由 Flutter 侧直接画那张预模糊壁纸（见 panel_app.dart），
  // 这里就是一块普通不透明窗口 + 区域圆角。
  RECT rc{};
  GetClientRect(hwnd_, &rc);
  const int cw = rc.right - rc.left;
  const int ch = rc.bottom - rc.top;
  ApplyRoundedRegion(hwnd_, cw, ch, !dwm_round_ok_ && !IsZoomed(hwnd_), TRUE);

  FlutterDesktopViewControllerProperties props{};
  props.width = cw;
  props.height = ch;

  auto* controller = FlutterDesktopEngineCreateViewController(engine, &props);
  if (!controller) {
    Log(key_ + " 窗口：建视图失败");
    DestroyWindow(hwnd_);
    hwnd_ = nullptr;
    return -1;
  }
  controller_ = controller;
  view_id_ = FlutterDesktopViewControllerGetViewId(controller);

  child_ = FlutterDesktopViewGetHWND(
      FlutterDesktopViewControllerGetView(controller));
  // 照抄 Win32Window::SetChildContent 的做法：只 SetParent + MoveWindow。
  // 自己再去改 WS_CHILD 是多余的，Flutter 建出来的视图窗口本来就是子窗口。
  SetParent(child_, hwnd_);
  // child_ 在 SetParent 之前是无父窗口状态（默认 96 DPI），挂到父窗口后
  // 主动补发 WM_DPICHANGED_BEFOREPARENT，让 Flutter 视图同步当前窗口真实 DPI。
  SendMessage(child_, kWmDpiChangedBeforeParent, 0, 0);
  MoveWindow(child_, 0, 0, props.width, props.height, TRUE);
  SetFocus(child_);

  Log(key_ + " 窗口：视图已建立 viewId=" + std::to_string(view_id_) +
      " 客户区=" + std::to_string(props.width) + "x" +
      std::to_string(props.height));
  return view_id_;
}

void ViewWindow::Show() {
  if (!hwnd_) return;
  // 已最小化就还原，否则只是把它提到前面
  if (IsIconic(hwnd_)) {
    ShowWindow(hwnd_, SW_RESTORE);
  } else {
    ShowWindow(hwnd_, SW_SHOW);
  }
  SetForegroundWindow(hwnd_);
  if (child_) {
    SendMessage(child_, kWmDpiChangedBeforeParent, 0, 0);
  }
  if (!IsZoomed(hwnd_) && !IsIconic(hwnd_)) {
    RECT wr{};
    GetWindowRect(hwnd_, &wr);
    const int ww = wr.right - wr.left;
    const int wh = wr.bottom - wr.top;
    if (ww > 1 && wh > 1) {
      if (sync_restore_w_ <= 0 || sync_restore_h_ <= 0) {
        sync_restore_w_ = ww;
        sync_restore_h_ = wh;
      }
      SetWindowPos(hwnd_, nullptr, 0, 0, sync_restore_w_, sync_restore_h_ - 1,
                   SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
      SetTimer(hwnd_, kSyncSizeTimerId, 45, nullptr);
    }
  } else if (controller_) {
    FlutterDesktopViewControllerForceRedraw(
        static_cast<FlutterDesktopViewControllerRef>(controller_));
  }
  if (child_) SetFocus(child_);
}

void ViewWindow::Hide() {
  if (!hwnd_) return;
  KillTimer(hwnd_, kSyncSizeTimerId);
  if (sync_restore_w_ > 0 && sync_restore_h_ > 0 && !IsZoomed(hwnd_) &&
      !IsIconic(hwnd_)) {
    SetWindowPos(hwnd_, nullptr, 0, 0, sync_restore_w_, sync_restore_h_,
                 SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
  }
  sync_restore_w_ = 0;
  sync_restore_h_ = 0;
  ShowWindow(hwnd_, SW_HIDE);
}

bool ViewWindow::visible() const {
  return hwnd_ && IsWindowVisible(hwnd_);
}

// 无边框窗口的标题栏拖动。不能用 WM_NCHITTEST 的 HTCAPTION（Flutter 窗口命中
// 测试失效，见 flutter_window.cpp 里 setRegion 的实测记录），改用经典方案：
// ReleaseCapture + 主动发一条 WM_NCLBUTTONDOWN(HTCAPTION)，系统随即接管鼠标、
// 进入窗口移动循环。由 Flutter 标题栏的指针按下事件触发。
void ViewWindow::DragMove() {
  if (!hwnd_) return;
  ReleaseCapture();
  SendMessage(hwnd_, WM_NCLBUTTONDOWN, HTCAPTION, 0);
}

// 无边框窗口的缩放，和上面的拖动是同一个套路。
//
// 这个窗口没有 WS_THICKFRAME（加了会在 Win10 上画出一圈约 7px 的可见边框），
// 而且就算加了也没用：Flutter 的子窗口铺满整个客户区，鼠标消息全被它吃掉，
// 父窗口的 WM_NCHITTEST 压根不会为客户区内的点触发，系统缩放边缘点不到。
//
// 所以缩放改由 Flutter 侧发起：那边在窗口四周放一圈透明手柄，指针按下时
// 把对应的命中码传过来，这里补一发 WM_NCLBUTTONDOWN，系统随即接管鼠标、
// 进入标准的窗口缩放循环——最小尺寸、贴边、多显示器都由系统照常处理，
// 我们不用自己算一行几何。
void ViewWindow::ResizeFrom(int edge) {
  if (!hwnd_) return;
  // 最大化状态下拖边缘缩放，系统行为是原地把窗口拉变形却仍标记为最大化，
  // 后面点"还原"会跳回一个和屏幕无关的尺寸。直接忽略更干净。
  if (IsZoomed(hwnd_)) return;
  // 只认这八个合法命中码，别让上层随手传个数字进来就发出去
  switch (edge) {
    case HTLEFT:
    case HTRIGHT:
    case HTTOP:
    case HTBOTTOM:
    case HTTOPLEFT:
    case HTTOPRIGHT:
    case HTBOTTOMLEFT:
    case HTBOTTOMRIGHT:
      break;
    default:
      return;
  }
  ReleaseCapture();
  SendMessage(hwnd_, WM_NCLBUTTONDOWN, static_cast<WPARAM>(edge), 0);
}

bool ViewWindow::pending_dark_valid_ = false;
bool ViewWindow::pending_dark_ = false;

void ViewWindow::RememberDarkMode(bool dark) {
  pending_dark_valid_ = true;
  pending_dark_ = dark;
}

void ViewWindow::SetDarkMode(bool dark) {
  if (!hwnd_) return;
  const BOOL value = dark ? TRUE : FALSE;
  DwmSetWindowAttribute(hwnd_, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &value,
                        sizeof(value));
  // 非客户区（那 1px 边框）按新主题重画。只发 WM_NCPAINT 在 Win11 上不够，
  // RedrawWindow 带 RDW_FRAME 才会走完整条非客户区绘制路径。
  RedrawWindow(hwnd_, nullptr, nullptr,
               RDW_FRAME | RDW_INVALIDATE | RDW_NOCHILDREN);
}

void ViewWindow::Minimize() {
  // 自绘按钮如果直接 ShowWindow(SW_MINIMIZE) 会跳过 DWM 动画——只有走
  // 系统命令路径（WM_SYSCOMMAND）才有 Win11 那个最小化/最大化的缩放动画。
  if (hwnd_) PostMessageW(hwnd_, WM_SYSCOMMAND, SC_MINIMIZE, 0);
}

void ViewWindow::ToggleMaximize() {
  if (!hwnd_) return;
  PostMessageW(hwnd_, WM_SYSCOMMAND,
               IsZoomed(hwnd_) ? SC_RESTORE : SC_MAXIMIZE, 0);
}

#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
// embedder 的公开 API：FlutterDesktopGetDpiForHWND 用的是 Flutter 内部
// 同一套 DPI 口径，能跟 MediaQuery.devicePixelRatio 对得上。
#include <flutter_windows.h>
#include <dwmapi.h>
#include <shellapi.h>  // ShellExecuteW（打开日志目录）
#include <windowsx.h>  // GET_X_LPARAM / GET_Y_LPARAM

#include <cstdio>

#include <memory>
#include <optional>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "accent.h"
#include "desktop_capture.h"
#include "desktop_icons.h"
#include "hit_region.h"
#include "view_window.h"
#include "perf_monitor.h"
#include "smtc.h"
#include "splash_window.h"
#include "tile_window.h"
#include "utils.h"

namespace {

constexpr const char kChannelName[] = "vectra/native";

// 揭幕兜底：从窗口创建起最多等这么久，就算 Dart 没报"全部就绪"也把磁贴
// 显示出来。比 splash 自己的 4 秒超时留得宽一点，正常情况轮不到它。
constexpr UINT_PTR kRevealFallbackTimer = 2;

// 磁贴被最小化后的自恢复消息。RegisterWindowMessage 保证全局唯一，
// 不会和 Flutter engine 或其它组件的 WM_USER 区间撞上。
const UINT kTileRestoreMessage = RegisterWindowMessageW(L"Glance.TileRestore");
constexpr UINT kRevealFallbackMs = 8000;

// 桌面带看门狗（KeepAboveDesktopBand）。
//
// 实测（Z 序逐位测量）："显示桌面"（Win+D / 任务栏右下角按钮）根本不最小化
// 磁贴——磁贴是 WS_EX_TOOLWINDOW，不在 shell 的最小化名单里；shell 真正干的
// 是把桌面带（Progman/WorkerW，壁纸+图标那一层）抬到底层窗口之上，壁纸和
// 图标直接把磁贴盖住，看起来就像"被最小化"了。之前两版修复（拦
// WM_SYSCOMMAND、WM_SIZE 自恢复）全是冲着这个不存在的最小化去的，自然无效。
//
// 对策是让磁贴"跟桌面走"：定时器盯着 Z 序，一旦桌面带跑到磁贴上面（说明
// 用户按了显示桌面），就把磁贴抬回桌面带正上方——磁贴属于桌面层，桌面露出
// 来的时候它也应该在。正常状态下桌面带在最底，定时器什么都不做。
constexpr UINT_PTR kDesktopBandWatchTimer = 4;
constexpr UINT kDesktopBandWatchMs = 1000;
constexpr UINT_PTR kDesktopBandFastCheckTimer = 5;
constexpr UINT kDesktopBandFastCheckMs = 40;

void CALLBACK ForegroundWinEventProc(HWINEVENTHOOK,
                                     DWORD event,
                                     HWND,
                                     LONG,
                                     LONG,
                                     DWORD,
                                     DWORD) {
  if (event != EVENT_SYSTEM_FOREGROUND) return;
  FlutterWindow* self = FlutterWindow::instance();
  if (!self) return;
  HWND main_hwnd = self->GetHandle();
  if (!main_hwnd) return;
  self->CheckDesktopBand(main_hwnd);
  ::SetTimer(main_hwnd, kDesktopBandFastCheckTimer, kDesktopBandFastCheckMs,
             nullptr);
}

// 开机自启走 HKCU 的 Run 键：不需要管理员权限，也不用装计划任务。
constexpr const wchar_t kRunKeyPath[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
// 自启动条目名（改名后写入 Glance）。旧名 "Vectra" 会在读写时被清理，
// 否则老用户升级后会留下两条重复的自启项（见 CleanupLegacyRunValue）。
constexpr const wchar_t kRunValueName[] = L"Glance";
constexpr const wchar_t kLegacyRunValueName[] = L"Vectra";

std::wstring CurrentExePath() {
  wchar_t buf[MAX_PATH]{};
  const DWORD n = ::GetModuleFileNameW(nullptr, buf, MAX_PATH);
  return std::wstring(buf, n);
}

// Dart 传过来的字符串都是 UTF-8，Win32 的 W 版 API 要 UTF-16。
// utils.h 里只有反方向的 Utf8FromUtf16，这里补上正方向。
std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return std::wstring();
  const int n = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                      static_cast<int>(utf8.size()), nullptr, 0);
  if (n <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(n), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        out.data(), n);
  return out;
}

// Win32 W 版 API 返回的 UTF-16 转回 UTF-8。
std::string WideToUtf8(const wchar_t* wstr) {
  if (!wstr || wcslen(wstr) == 0) return std::string();
  const int n = ::WideCharToMultiByte(CP_UTF8, 0, wstr,
                                      static_cast<int>(wcslen(wstr)),
                                      nullptr, 0, nullptr, nullptr);
  if (n <= 0) return std::string();
  std::string out(static_cast<size_t>(n), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wstr, static_cast<int>(wcslen(wstr)),
                        out.data(), n, nullptr, nullptr);
  return out;
}

// 读 Run 键里登记的命令行；没有则返回空串。
std::wstring ReadRunValue() {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kRunKeyPath, 0, KEY_READ, &key) !=
      ERROR_SUCCESS) {
    return L"";
  }
  wchar_t buf[1024]{};
  DWORD size = sizeof(buf);
  DWORD type = 0;
  const LSTATUS st = ::RegQueryValueExW(key, kRunValueName, nullptr, &type,
                                        reinterpret_cast<LPBYTE>(buf), &size);
  ::RegCloseKey(key);
  if (st != ERROR_SUCCESS || type != REG_SZ) return L"";
  return std::wstring(buf, size / sizeof(wchar_t) > 0
                               ? (size / sizeof(wchar_t)) - 1
                               : 0);
}

// 登记的路径两端有引号（路径含空格时必须加），比对前先剥掉。
std::wstring StripQuotes(const std::wstring& s) {
  if (s.size() >= 2 && s.front() == L'"' && s.back() == L'"') {
    return s.substr(1, s.size() - 2);
  }
  return s;
}

// 清掉改名前的自启动条目（旧值名 "Vectra"）。不清的话，改名前开过自启的
// 用户升级后会同时存在 Vectra / Glance 两条，开机拉起两个实例。
void DeleteLegacyRunValue() {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kRunKeyPath, 0, KEY_WRITE, &key) !=
      ERROR_SUCCESS) {
    return;
  }
  ::RegDeleteValueW(key, kLegacyRunValueName);
  ::RegCloseKey(key);
}

bool WriteRunValue(const std::wstring& command) {
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kRunKeyPath, 0, nullptr, 0,
                        KEY_WRITE, nullptr, &key, nullptr) != ERROR_SUCCESS) {
    return false;
  }
  DeleteLegacyRunValue();
  const LSTATUS st = ::RegSetValueExW(
      key, kRunValueName, 0, REG_SZ,
      reinterpret_cast<const BYTE*>(command.c_str()),
      static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t)));
  ::RegCloseKey(key);
  return st == ERROR_SUCCESS;
}

bool DeleteRunValue() {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kRunKeyPath, 0, KEY_WRITE, &key) !=
      ERROR_SUCCESS) {
    return true;  // 键都不在，等于已经关了
  }
  const LSTATUS st = ::RegDeleteValueW(key, kRunValueName);
  // 关闭自启时把改名前的旧条目一并清掉，避免残留
  ::RegDeleteValueW(key, kLegacyRunValueName);
  ::RegCloseKey(key);
  return st == ERROR_SUCCESS || st == ERROR_FILE_NOT_FOUND;
}

// 把窗口区域设成所有卡片圆角矩形的并集。区域之外的部分既不绘制也不接收输入。
void ApplyWindowRegion(HWND hwnd, const std::vector<HitRect>& rects) {
  HRGN combined = CreateRectRgn(0, 0, 0, 0);
  for (const auto& r : rects) {
    const int d = static_cast<int>(r.radius * 2);
    // CreateRoundRectRgn 的右/下边界是开区间，要 +1 才能覆盖到最后一列/行
    HRGN one = CreateRoundRectRgn(
        static_cast<int>(r.x), static_cast<int>(r.y),
        static_cast<int>(r.x + r.w) + 1, static_cast<int>(r.y + r.h) + 1, d, d);
    CombineRgn(combined, combined, one, RGN_OR);
    DeleteObject(one);
  }
  // SetWindowRgn 成功后由系统接管 combined 的生命周期，不能再 DeleteObject
  SetWindowRgn(hwnd, combined, TRUE);
}

// 桌面带看门狗（详见 kDesktopBandWatchTimer 处的注释）。
// 返回 true 表示这次真的抬了一下（供日志判断）。
bool KeepAboveDesktopBand(HWND hwnd) {
  if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) return false;
  const HWND band = FindDesktopBand();
  if (!band || band == hwnd) return false;
  // 从 Z 序顶往下数，先碰到谁谁在上面：先碰到桌面带 = 桌面被"显示"了，
  // 磁贴正被壁纸+图标盖着。先碰到磁贴 = 位置正常，什么都不用做。
  bool band_above = false;
  for (HWND it = ::GetWindow(::GetDesktopWindow(), GW_CHILD); it;
       it = ::GetWindow(it, GW_HWNDNEXT)) {
    if (it == hwnd) break;
    if (it == band) {
      band_above = true;
      break;
    }
  }
  if (!band_above) return false;
  // 把磁贴插到桌面带正上方。SetWindowPos 的 hwndInsertAfter 语义是
  // "新位置上面挨着的那个窗口"，所以要传桌面带现在的上邻；桌面带已经
  // 在最顶时传 nullptr（= HWND_TOP）。WM_WINDOWPOSCHANGING 里认得这个
  // 插入位置并放行，其余来源的 Z 改动照旧被压回底部。
  const HWND above_band = ::GetWindow(band, GW_HWNDPREV);
  return ::SetWindowPos(hwnd, above_band, 0, 0, 0, 0,
                        SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE) != FALSE;
}

// 缓存一份最近推送下来的卡片物理坐标矩形，与拖拽标记一起用于遮挡判断。
std::vector<HitRect> g_card_rects;
bool g_dragging = false;

// 检查所有卡片矩形是否已被前景窗口（如全屏游戏、最大化浏览器/IDE）100% 遮挡。
// 哪怕有半张卡片露在外面都返回 false，仅完全不可见时暂停渲染与周期任务。
bool AreCardsOccluded(HWND hwnd) {
  if (g_dragging) return false;

  const auto tile_rects = TileWindow::ActiveScreenRects();
  const bool use_tile_windows = !tile_rects.empty();
  if (!use_tile_windows) {
    if (!::IsWindowVisible(hwnd) || ::IsIconic(hwnd)) return true;
    if (g_card_rects.empty()) return false;
  }

  // 缓存上次遮挡结果：只要前景窗口、其矩形和磁贴布局签名未变，跳过 GDI 区域计算
  static bool s_cache_valid = false;
  static HWND s_last_fg = nullptr;
  static RECT s_last_fg_rc{};
  static size_t s_last_tile_count = 0;
  static uint64_t s_last_rects_hash = 0;
  static bool s_last_occluded = false;

  uint64_t rects_hash = 14695981039346656037ULL;
  auto mix = [&](int32_t v) {
    rects_hash ^= static_cast<uint64_t>(static_cast<uint32_t>(v));
    rects_hash *= 1099511628211ULL;
  };
  const size_t tile_count =
      use_tile_windows ? tile_rects.size() : g_card_rects.size();
  if (use_tile_windows) {
    for (const auto& rc : tile_rects) {
      mix(rc.left);
      mix(rc.top);
      mix(rc.right);
      mix(rc.bottom);
    }
  } else {
    for (const auto& r : g_card_rects) {
      mix(static_cast<int32_t>(r.x));
      mix(static_cast<int32_t>(r.y));
      mix(static_cast<int32_t>(r.w));
      mix(static_cast<int32_t>(r.h));
    }
  }

  HWND fg = ::GetForegroundWindow();
  RECT fg_rc{};
  if (fg && ::IsWindowVisible(fg) && !::IsIconic(fg)) {
    if (FAILED(::DwmGetWindowAttribute(fg, DWMWA_EXTENDED_FRAME_BOUNDS, &fg_rc,
                                       sizeof(fg_rc)))) {
      ::GetWindowRect(fg, &fg_rc);
    }
  }
  if (s_cache_valid && fg == s_last_fg && ::EqualRect(&fg_rc, &s_last_fg_rc) &&
      tile_count == s_last_tile_count && rects_hash == s_last_rects_hash) {
    return s_last_occluded;
  }

  HRGN vis = ::CreateRectRgn(0, 0, 0, 0);
  if (!vis) return false;
  bool any_rect = false;
  if (use_tile_windows) {
    for (const auto& rc : tile_rects) {
      HRGN one = ::CreateRectRgnIndirect(&rc);
      if (one) {
        ::CombineRgn(vis, vis, one, RGN_OR);
        ::DeleteObject(one);
        any_rect = true;
      }
    }
  } else {
    RECT win_rc{};
    if (!::GetWindowRect(hwnd, &win_rc)) {
      ::DeleteObject(vis);
      return false;
    }
    for (const auto& r : g_card_rects) {
      if (r.w <= 0 || r.h <= 0) continue;
      const int left = win_rc.left + static_cast<int>(r.x);
      const int top = win_rc.top + static_cast<int>(r.y);
      const int right = win_rc.left + static_cast<int>(r.x + r.w);
      const int bottom = win_rc.top + static_cast<int>(r.y + r.h);
      HRGN one = ::CreateRectRgn(left, top, right, bottom);
      if (one) {
        ::CombineRgn(vis, vis, one, RGN_OR);
        ::DeleteObject(one);
        any_rect = true;
      }
    }
  }
  if (!any_rect) {
    ::DeleteObject(vis);
    return false;
  }

  const HWND band = FindDesktopBand();
  bool occluded = false;
  for (HWND w = ::GetWindow(::GetDesktopWindow(), GW_CHILD); w && w != band;
       w = ::GetWindow(w, GW_HWNDNEXT)) {
    if (w == hwnd) {
      if (!use_tile_windows) break;
      continue;
    }
    if (!::IsWindowVisible(w) || ::IsIconic(w)) continue;
    // 跳过自身的 TileWindow（桌面磁贴窗口本身不遮挡彼此判定）
    wchar_t cls[32]{};
    if (::GetClassNameW(w, cls, 32) > 0 &&
        wcscmp(cls, L"GlanceTileWindow") == 0) {
      continue;
    }
    // Win10/11 隐身挂起窗口（UWP 休眠、虚拟桌面切换）在 Z 序上但实际不可见
    DWORD cloaked = 0;
    if (SUCCEEDED(::DwmGetWindowAttribute(w, DWMWA_CLOAKED, &cloaked,
                                          sizeof(cloaked))) &&
        cloaked != 0) {
      continue;
    }
    const LONG_PTR ex = ::GetWindowLongPtrW(w, GWL_EXSTYLE);
    if (ex & WS_EX_TRANSPARENT) continue;
    if (ex & WS_EX_LAYERED) {
      BYTE alpha = 255;
      DWORD flags = 0;
      if (!::GetLayeredWindowAttributes(w, nullptr, &alpha, &flags) ||
          flags == 0 || ((flags & LWA_ALPHA) && alpha < 250)) {
        continue;
      }
    }
    RECT rc{};
    if (FAILED(::DwmGetWindowAttribute(w, DWMWA_EXTENDED_FRAME_BOUNDS, &rc,
                                       sizeof(rc)))) {
      if (!::GetWindowRect(w, &rc)) continue;
    }
    if (rc.right <= rc.left || rc.bottom <= rc.top) continue;
    HRGN wr = ::CreateRectRgnIndirect(&rc);
    if (wr) {
      const int res = ::CombineRgn(vis, vis, wr, RGN_DIFF);
      ::DeleteObject(wr);
      if (res == NULLREGION) {
        occluded = true;
        break;
      }
    }
  }
  ::DeleteObject(vis);

  s_cache_valid = true;
  s_last_fg = fg;
  s_last_fg_rc = fg_rc;
  s_last_tile_count = tile_count;
  s_last_rects_hash = rects_hash;
  s_last_occluded = occluded;
  return occluded;
}


// Windows 的 WM_DPICHANGED_BEFOREPARENT。
//
// 数值写在 SDK 更新之后才有这个宏，所以自己定义一个。
// 它是「父窗口先收到、再转给孩子」的那条 DPI 预告消息。
constexpr UINT kWmDpiChangedBeforeParent = 0x02E2;




// Dart 每次卡片位置变化时推下一批矩形；C++ 侧只负责存和查，不做业务判断。
void HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
    HWND hwnd,
    HWND view_hwnd) {
  if (call.method_name() == "setRegion") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args) {
      result->Error("bad_args", "expected a map with cards/extra");
      return;
    }
    auto parse = [](const flutter::EncodableValue& value) {
      std::vector<HitRect> out;
      const auto* list = std::get_if<flutter::EncodableList>(&value);
      if (!list) return out;
      out.reserve(list->size());
      for (const auto& item : *list) {
        const auto* map = std::get_if<flutter::EncodableMap>(&item);
        if (!map) continue;
        auto number = [&](const char* key, double fallback) -> double {
          auto it = map->find(flutter::EncodableValue(key));
          if (it == map->end()) return fallback;
          if (const auto* d = std::get_if<double>(&it->second)) return *d;
          if (const auto* i = std::get_if<int32_t>(&it->second)) return *i;
          if (const auto* i64 = std::get_if<int64_t>(&it->second))
            return static_cast<double>(*i64);
          return fallback;
        };
        out.push_back(HitRect{number("x", 0), number("y", 0), number("w", 0),
                              number("h", 0), number("radius", 26)});
      }
      return out;
    };

    auto find = [&](const char* key) -> flutter::EncodableValue {
      auto it = args->find(flutter::EncodableValue(key));
      return it == args->end() ? flutter::EncodableValue() : it->second;
    };

    std::vector<HitRect> cards = parse(find("cards"));
    // extra 只进窗口区域、不进命中判定：拖拽辅助线要看得见，但点上去
    // 应该穿透到桌面，而不是被这条 2px 的细线接住。
    std::vector<HitRect> extra = parse(find("extra"));

    std::vector<HitRect> region = cards;
    region.insert(region.end(), extra.begin(), extra.end());

    // WM_NCHITTEST 在 Flutter 的窗口结构下不生效：顶层和 FLUTTERVIEW 子窗口
    // 两处都返回 HTTRANSPARENT，桌面依然收不到点击（已用"强制永远穿透"的控制
    // 实验确认）。改用 SetWindowRgn —— 区域之外的像素在系统看来不属于本窗口，
    // 命中与消息路由都会自然落到下层。
    ApplyWindowRegion(hwnd, region);
    g_card_rects = cards;
    HitRegion::Instance().SetRects(std::move(cards));
    result->Success();
    return;
  }

  // 这里原先有 setPanelMode：控制面板画在磁贴这个全屏窗口里时，需要临时
  // 解除窗口区域裁剪、把窗口顶到最前、还要用 AttachThreadInput 抢前台。
  // 面板已经搬进任务栏里的独立窗口（见 panel_window.h），这段整块删除——
  // 那段抢前台的代码正是磁贴被顶到浏览器和 QQ 上面去的根源。

  if (call.method_name() == "setBackdrop") {
    // Windows 11 的系统背景材质。窗口区域已被裁成卡片形状，所以材质会
    // 恰好只出现在卡片里 —— 正是"每张磁贴是一块毛玻璃"想要的效果。
    //
    // DWMWA_SYSTEMBACKDROP_TYPE = 38，取值：
    //   0 AUTO / 1 NONE / 2 MAINWINDOW(云母) / 3 TRANSIENTWINDOW(亚克力)
    // 需要 Windows 11 22621+。旧系统上调用会失败，把结果回传给 Dart，
    // 由 Dart 回退到不透明底色，而不是留下一张全黑的卡片。
    const auto* v = std::get_if<int32_t>(call.arguments());
    int type = v ? *v : 1;

    // 实测记录（两条都失败，别再走回头路）：
    //   1. DwmExtendFrameIntoClientArea(-1)：把窗口框架玻璃铺满整个窗口矩形，
    //      框架不受 SetWindowRgn 约束 —— 整个桌面糊成一片灰。
    //   2. DWMWA_SYSTEMBACKDROP_TYPE（云母/亚克力）：同样按整个窗口矩形绘制，
    //      去掉上面那句之后依然整屏发灰。它和区域裁剪天生不兼容。
    //
    // 改用 Win10 时代的 SetWindowCompositionAttribute 亚克力模糊：
    // 它画的是窗口自身的背景，受窗口区域裁剪。
    int backdrop_none = 1;  // DWMSBT_NONE，先确保系统材质是关的
    DwmSetWindowAttribute(hwnd, 38, &backdrop_none, sizeof(backdrop_none));

    const bool ok = ApplyAccentBlur(hwnd, type != 1);
    result->Success(flutter::EncodableValue(ok));
    return;
  }

  if (call.method_name() == "captureDesktop") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    auto geti = [&](const char* k, int def) {
      if (!args) return def;
      auto it = args->find(flutter::EncodableValue(k));
      if (it == args->end()) return def;
      if (const auto* i = std::get_if<int32_t>(&it->second)) return *i;
      if (const auto* d = std::get_if<double>(&it->second))
        return static_cast<int>(*d);
      return def;
    };
    const int w = geti("w", 0);
    const int h = geti("h", 0);
    std::vector<uint8_t> pixels = CaptureDesktop(w, h);
    if (pixels.empty()) {
      result->Success();  // 交给 Dart 回退到读壁纸文件
    } else {
      result->Success(flutter::EncodableValue(std::move(pixels)));
    }
    return;
  }

  if (call.method_name() == "setDragging") {
    const auto* flag = std::get_if<bool>(call.arguments());
    const bool on = flag && *flag;
    g_dragging = on;
    HitRegion::Instance().SetDragging(on);
    if (on) {
      // 整窗放开，拖拽期间不再有任何 SetWindowRgn
      SetWindowRgn(hwnd, nullptr, TRUE);
    }
    // 关闭时什么都不做：Dart 会在 _endDrag 里推一次 setRegion 恢复
    result->Success();
    return;
  }

  // ---- 独立磁贴小窗（每张卡片一个 FlutterView）----
  if (call.method_name() == "tileAcquire") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args) {
      result->Error("bad_args", "expected map");
      return;
    }
    auto get_str = [&](const char* k) -> std::string {
      auto it = args->find(flutter::EncodableValue(k));
      if (it == args->end()) return "";
      if (const auto* s = std::get_if<std::string>(&it->second)) return *s;
      return "";
    };
    auto get_i64 = [&](const char* k, int64_t def = 0) -> int64_t {
      auto it = args->find(flutter::EncodableValue(k));
      if (it == args->end()) return def;
      if (const auto* v64 = std::get_if<int64_t>(&it->second)) return *v64;
      if (const auto* v32 = std::get_if<int32_t>(&it->second)) return *v32;
      if (const auto* d = std::get_if<double>(&it->second))
        return static_cast<int64_t>(*d);
      return def;
    };
    const std::string id = get_str("id");
    const int64_t engine_id = get_i64("engineId");
    const int x = static_cast<int>(get_i64("x"));
    const int y = static_cast<int>(get_i64("y"));
    const int w = static_cast<int>(get_i64("w", 100));
    const int h = static_cast<int>(get_i64("h", 100));
    const int radius = static_cast<int>(get_i64("radius", 26));
    const int64_t vid =
        TileWindow::Acquire(id, engine_id, x, y, w, h, radius);
    result->Success(flutter::EncodableValue(vid));
    return;
  }

  if (call.method_name() == "tileUpdateBounds") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args) {
      result->Error("bad_args", "expected map");
      return;
    }
    auto get_str = [&](const char* k) -> std::string {
      auto it = args->find(flutter::EncodableValue(k));
      if (it == args->end()) return "";
      if (const auto* s = std::get_if<std::string>(&it->second)) return *s;
      return "";
    };
    auto get_i64 = [&](const char* k, int64_t def = 0) -> int64_t {
      auto it = args->find(flutter::EncodableValue(k));
      if (it == args->end()) return def;
      if (const auto* v64 = std::get_if<int64_t>(&it->second)) return *v64;
      if (const auto* v32 = std::get_if<int32_t>(&it->second)) return *v32;
      if (const auto* d = std::get_if<double>(&it->second))
        return static_cast<int64_t>(*d);
      return def;
    };
    TileWindow::UpdateBounds(
        get_str("id"), static_cast<int>(get_i64("x")),
        static_cast<int>(get_i64("y")), static_cast<int>(get_i64("w", 100)),
        static_cast<int>(get_i64("h", 100)),
        static_cast<int>(get_i64("radius", 26)));
    result->Success();
    return;
  }

  if (call.method_name() == "tileRelease") {
    const auto* id = std::get_if<std::string>(call.arguments());
    if (id && !id->empty()) {
      TileWindow::Release(*id);
    }
    result->Success();
    return;
  }

  if (call.method_name() == "setGuidesOverlay") {
    const auto* flag = std::get_if<bool>(call.arguments());
    const bool show = flag && *flag;
    g_dragging = show;
    if (show) {
      g_card_rects.clear();
      HitRegion::Instance().SetRects({});
      HitRegion::Instance().SetDragging(false);
      ::SetWindowRgn(hwnd, nullptr, TRUE);
      ::ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    } else {
      ::ShowWindow(hwnd, SW_HIDE);
    }
    result->Success();
    return;
  }

  // 这里原先有 setTopmost：AI 侧边栏还和磁贴共用一个窗口时用它把窗口顶起来，
  // 是死代码，删除。

  if (call.method_name() == "getWorkArea") {
    // 主显示器的工作区：屏幕范围减去任务栏等应用栏。
    // 磁贴用它决定上下边界，免得压在任务栏上面。
    RECT wa{};
    if (!SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0)) {
      result->Success();
      return;
    }
    flutter::EncodableMap area{
        {flutter::EncodableValue("x"), flutter::EncodableValue(static_cast<int32_t>(wa.left))},
        {flutter::EncodableValue("y"), flutter::EncodableValue(static_cast<int32_t>(wa.top))},
        {flutter::EncodableValue("w"), flutter::EncodableValue(static_cast<int32_t>(wa.right - wa.left))},
        {flutter::EncodableValue("h"), flutter::EncodableValue(static_cast<int32_t>(wa.bottom - wa.top))},
    };
    result->Success(flutter::EncodableValue(area));
    return;
  }

  if (call.method_name() == "smtcState") {
    // 首次调用才起工作线程：没装歌词插件的用户不该白白多一条线程 + 每 250ms
    // 一次 WinRT 调用。Start() 是幂等的。
    Smtc::Instance().Start();
    const SmtcSnapshot s = Smtc::Instance().Snapshot();
    auto str = [](const std::string& v) { return flutter::EncodableValue(v); };
    auto i64 = [](int64_t v) { return flutter::EncodableValue(v); };
    flutter::EncodableMap out{
        {flutter::EncodableValue("available"), flutter::EncodableValue(s.available)},
        {flutter::EncodableValue("app"), str(s.app)},
        {flutter::EncodableValue("title"), str(s.title)},
        {flutter::EncodableValue("artist"), str(s.artist)},
        {flutter::EncodableValue("album"), str(s.album)},
        {flutter::EncodableValue("status"), flutter::EncodableValue(s.status)},
        {flutter::EncodableValue("canPlay"), flutter::EncodableValue(s.can_play)},
        {flutter::EncodableValue("canPause"), flutter::EncodableValue(s.can_pause)},
        {flutter::EncodableValue("canNext"), flutter::EncodableValue(s.can_next)},
        {flutter::EncodableValue("canPrev"), flutter::EncodableValue(s.can_prev)},
        {flutter::EncodableValue("canSeek"), flutter::EncodableValue(s.can_seek)},
        {flutter::EncodableValue("position"), i64(s.position_ms)},
        {flutter::EncodableValue("duration"), i64(s.duration_ms)},
        {flutter::EncodableValue("positionAge"), i64(s.position_age_ms)},
        {flutter::EncodableValue("updatedAt"), i64(s.updated_at_ms)},
        {flutter::EncodableValue("artId"), flutter::EncodableValue(s.art_id)},
    };
    result->Success(flutter::EncodableValue(out));
    return;
  }

  if (call.method_name() == "smtcArt") {
    // 封面字节按版本号取：号对不上说明调用方拿的是过期版本，返回空让它重取。
    // 这样封面每首歌只搬一次，而不是每次轮询都搬十几万字节。
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    int want = -1;
    if (args) {
      auto it = args->find(flutter::EncodableValue("id"));
      if (it != args->end()) {
        if (const auto* i = std::get_if<int32_t>(&it->second)) want = *i;
      }
    }
    std::vector<uint8_t> bytes = Smtc::Instance().Art(want);
    if (bytes.empty()) {
      result->Success();
    } else {
      result->Success(flutter::EncodableValue(std::move(bytes)));
    }
    return;
  }

  if (call.method_name() == "smtcControl") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    std::string cmd;
    int64_t pos = 0;
    if (args) {
      auto it = args->find(flutter::EncodableValue("cmd"));
      if (it != args->end()) {
        if (const auto* s = std::get_if<std::string>(&it->second)) cmd = *s;
      }
      auto p = args->find(flutter::EncodableValue("posMs"));
      if (p != args->end()) {
        if (const auto* v = std::get_if<int64_t>(&p->second)) {
          pos = *v;
        } else if (const auto* v32 = std::get_if<int32_t>(&p->second)) {
          pos = *v32;
        } else if (const auto* d = std::get_if<double>(&p->second)) {
          pos = static_cast<int64_t>(*d);
        }
      }
    }
    if (cmd.empty()) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    Smtc::Instance().Start();
    result->Success(flutter::EncodableValue(Smtc::Instance().Control(cmd, pos)));
    return;
  }

  if (call.method_name() == "getPerfSnapshot") {
    // 「性能」磁贴每秒拉一次。差分状态在 PerfMonitor 实例里，这里无状态。
    result->Success(
        flutter::EncodableValue(PerfMonitor::Instance().Snapshot()));
    return;
  }

  // ---- 次级窗口（设置）----
  //
  // 这几条都带一个 key 参数指明操作哪个窗口。窗口的实现是共用的
  // （见 view_window.h），这里只负责把 key 换成窗口对象。
  // 插件市场窗口的预留已删（从未有过入口）。
  if (call.method_name() == "createView") {
    // Dart 把自己的 engineId 报上来，这边据此在**同一个引擎**上再开一个视图。
    // 之所以要 Dart 报：C++ 拿不到 flutter::FlutterEngine 内部那个
    // FlutterDesktopEngineRef（私有成员，只有 FlutterViewController 是友元）。
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    int64_t engine_id = 0;
    std::string key;
    if (args) {
      auto it = args->find(flutter::EncodableValue("engineId"));
      if (it != args->end()) {
        if (const auto* v = std::get_if<int64_t>(&it->second)) {
          engine_id = *v;
        } else if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
          engine_id = *v32;
        }
      }
      auto k = args->find(flutter::EncodableValue("key"));
      if (k != args->end()) {
        if (const auto* s = std::get_if<std::string>(&k->second)) key = *s;
      }
    }
    ViewWindow* win = ViewWindow::ForKey(key);
    if (engine_id == 0 || win == nullptr) {
      result->Success(flutter::EncodableValue(static_cast<int64_t>(-1)));
      return;
    }
    result->Success(flutter::EncodableValue(win->Create(engine_id)));
    return;
  }

  // 下面几条的参数就是窗口 key 本身
  // 窗口级深浅色：面板里的"主题"改了、或系统深浅色翻转时推过来。
  // 参数是 {key, dark}——和 windowMinimize 那几个（只带 key）不同，
  // 所以单独一段，不混进下面那个分支。
  if (call.method_name() == "windowSetDarkMode") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (args) {
      const auto* key = std::get_if<std::string>(
          &args->at(flutter::EncodableValue("key")));
      const auto* dark = std::get_if<bool>(
          &args->at(flutter::EncodableValue("dark")));
      if (key && dark) {
        // 先记住：窗口可能还没建出来（Dart 在面板首次 build 时就推了值）
        ViewWindow::RememberDarkMode(*dark);
        if (ViewWindow* win = ViewWindow::ForKey(*key)) {
          win->SetDarkMode(*dark);
        }
      }
    }
    result->Success();
    return;
  }

  if (call.method_name() == "windowShow" ||
      call.method_name() == "windowHide" ||
      call.method_name() == "windowDragMove" ||
      call.method_name() == "windowMinimize" ||
      call.method_name() == "windowToggleMaximize") {
    const auto* key = std::get_if<std::string>(call.arguments());
    ViewWindow* win = key ? ViewWindow::ForKey(*key) : nullptr;
    if (win) {
      const std::string& m = call.method_name();
      if (m == "windowShow") {
        win->Show();
      } else if (m == "windowHide") {
        win->Hide();
      } else if (m == "windowDragMove") {
        win->DragMove();
      } else if (m == "windowMinimize") {
        win->Minimize();
      } else {
        win->ToggleMaximize();
      }
    }
    result->Success();
    return;
  }
  // 启动幕布：Dart 侧每加载好一张卡片就报一次，全好了报 splashFinish
  if (call.method_name() == "splashProgress") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args) {
      result->Error("bad_args", "expected {ready, total}");
      return;
    }
    // 整数要把 int32/int64/double 都认下来：Dart 的 int 经标准编解码器出来
    // 是哪一种取决于取值范围，只认 int32 的话大一点的数就静默变成 0
    // （实测就是这么把进度卡在 0/0 的，见 setRegion 里同样的写法）。
    auto pick = [&](const char* key) -> int {
      auto it = args->find(flutter::EncodableValue(key));
      if (it == args->end()) return 0;
      if (const auto* v = std::get_if<int32_t>(&it->second)) return *v;
      if (const auto* v64 = std::get_if<int64_t>(&it->second))
        return static_cast<int>(*v64);
      if (const auto* d = std::get_if<double>(&it->second))
        return static_cast<int>(*d);
      return 0;
    };
    SplashWindow::instance()->SetProgress(pick("ready"), pick("total"));
    result->Success();
    return;
  }
  if (call.method_name() == "splashFinish") {
    SplashWindow* splash = SplashWindow::instance();
    splash->Finish();
    // 幕布正常在的话，揭幕交给它在拉开的那一刻发消息过来；万一它压根没建起来
    // （建窗失败等），这里就得自己把磁贴放出来，否则要等 8 秒兜底。
    if (!splash->alive()) {
      if (FlutterWindow* w = FlutterWindow::instance()) w->RevealTiles();
    }
    result->Success();
    return;
  }
  if (call.method_name() == "windowResize") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args) {
      result->Error("bad_args", "expected {key, edge}");
      return;
    }
    std::string key;
    auto k = args->find(flutter::EncodableValue("key"));
    if (k != args->end()) {
      if (const auto* s = std::get_if<std::string>(&k->second)) key = *s;
    }
    int edge = 0;
    auto e = args->find(flutter::EncodableValue("edge"));
    if (e != args->end()) {
      if (const auto* v = std::get_if<int32_t>(&e->second)) {
        edge = *v;
      } else if (const auto* v64 = std::get_if<int64_t>(&e->second)) {
        edge = static_cast<int>(*v64);
      }
    }
    if (ViewWindow* win = ViewWindow::ForKey(key)) win->ResizeFrom(edge);
    result->Success();
    return;
  }

  // 在资源管理器里打开日志目录（面板"关于"页那个按钮）。
  //
  // 目录不存在也照开：ShellExecute 会弹一个"找不到"的框，比"点了没反应"
  // 清楚。真正的日志目录在第一条日志写下去时就建好了，正常不会缺。
  if (call.method_name() == "openLogDir") {
    const auto* dir = std::get_if<std::string>(call.arguments());
    if (!dir || dir->empty()) {
      result->Error("bad_args", "openLogDir 需要目录路径");
      return;
    }
    const std::wstring wdir = Utf8ToWide(*dir);
    ::ShellExecuteW(nullptr, L"open", wdir.c_str(), nullptr, nullptr,
                    SW_SHOWNORMAL);
    result->Success();
    return;
  }

  // 启动本地程序（launcher 卡片点了快捷方式）。
  // 路径和扩展名白名单在 Dart 宿主层把过关，这里只管执行。
  // ShellExecuteW 的返回值大于 32 才算成功，失败码原样报回去：
  // "点了没反应"这种事必须留下线索。
  if (call.method_name() == "launchApp") {
    const auto* path = std::get_if<std::string>(call.arguments());
    if (!path || path->empty()) {
      result->Error("bad_args", "launchApp 需要程序路径");
      return;
    }
    const std::wstring wpath = Utf8ToWide(*path);
    const auto rc = reinterpret_cast<intptr_t>(::ShellExecuteW(
        nullptr, L"open", wpath.c_str(), nullptr, nullptr, SW_SHOWNORMAL));
    if (rc <= 32) {
      result->Error("launch_failed", "ShellExecuteW 返回 " + std::to_string(rc));
      return;
    }
    result->Success(true);
    return;
  }

  // 系统文件选择对话框。传入 {title, ext}，返回选中的文件路径（string）。
  // 用户取消时返回 null（Flutter 侧拿到 null）。
  if (call.method_name() == "pickFile") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    std::wstring title = L"选择文件";
    std::vector<std::wstring> exts;
    if (args) {
      auto it = args->find(flutter::EncodableValue("title"));
      if (it != args->end()) {
        const auto* t = std::get_if<std::string>(&it->second);
        if (t && !t->empty()) title = Utf8ToWide(*t);
      }
      it = args->find(flutter::EncodableValue("ext"));
      if (it != args->end()) {
        const auto* ext_list = std::get_if<flutter::EncodableList>(&it->second);
        if (ext_list) {
          for (const auto& e : *ext_list) {
            const auto* s = std::get_if<std::string>(&e);
            if (s && !s->empty()) exts.push_back(Utf8ToWide(*s));
          }
        }
      }
    }

    // 构建过滤器：所有文件\0*.*\0可执行文件\0*.exe;*.lnk\0\0
    // 按要求的扩展名构建
    std::wstring filter_all = L"所有文件";
    filter_all.push_back(L'\0'); filter_all += L"*.*";
    filter_all.push_back(L'\0');
    if (!exts.empty()) {
      std::wstring filter_ext;
      for (size_t i = 0; i < exts.size(); ++i) {
        if (i > 0) filter_ext += L';';
        filter_ext += L"*.";
        filter_ext += exts[i];
      }
      // 加一个"指定类型"过滤器
      filter_all += L"指定类型";
      filter_all.push_back(L'\0');
      filter_all += filter_ext;
      filter_all.push_back(L'\0');
    }
    filter_all.push_back(L'\0');  // 双 \0 结尾

    // 拷贝到 mutable buffer（GetOpenFileNameW 要求可写的 buffer）
    std::vector<wchar_t> filter_buf(filter_all.begin(), filter_all.end());
    filter_buf.push_back(L'\0');

    wchar_t file_buf[MAX_PATH] = {};
    OPENFILENAMEW ofn = {};
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = hwnd;
    ofn.lpstrFilter = filter_buf.data();
    ofn.lpstrFile = file_buf;
    ofn.nMaxFile = MAX_PATH;
    ofn.lpstrTitle = title.c_str();
    ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR;

    if (::GetOpenFileNameW(&ofn)) {
      result->Success(flutter::EncodableValue(WideToUtf8(file_buf)));
    } else {
      // 用户取消或出错
      result->Success(flutter::EncodableValue(std::string()));
    }
    return;
  }

  if (call.method_name() == "getWindowRect") {
    RECT rect{};
    ::GetWindowRect(hwnd, &rect);
    // 一并把「Flutter 自己认为的 DPI」报出去，作为权威口径。
    //
    // 为什么必须报、而且必须用 embedder 的 API：
    // Flutter 的 MediaQuery.devicePixelRatio 来自 embedder 内部的
    // host_window.cc，用的是 FlutterDesktopGetDpiForHWND(view 窗口)。
    // 我们若用 GetDpiForWindow(runner 窗口) 自己去量，量的是**另一个窗口**，
    // 跨显示器时可能天然对不上。
    //
    // 更关键的是时序：改分辨率/缩放的那一刻，Windows 已经把新 DPI 应用到
    // 窗口上了，我们立刻读就是新值；而 embedder 那边的度量要等它处理完
    // 消息才更新，此刻还是旧值 —— 两者正好差一拍。
    //
    // Dart 侧拿这个 dpr 当权威口径，跟 MediaQuery 里的对一下：
    // 不一致就说明 Flutter 还没跟上，这一轮绝不能拿它换算卡片位置
    // （换算错了还会存盘固化下来，卡片就再也回不去了）。
    // 权威 DPI = **Flutter 视图窗口**的 DPI。
    //
    // 为什么是视图窗口而不是磁贴窗口、也不是显示器：
    // Flutter 的 MediaQuery.devicePixelRatio 来自 embedder 内部的
    // current_dpi_，那个值是靠 WM_DPICHANGED_BEFOREPARENT 刷新的
    // （见 engine 的 shell/platform/windows/flutter_window.cc:526），
    // 刷新的那一刻 current_dpi_ = GetDpiForHWND(视图窗口)。
    //
    // 所以：视图窗口的 GetDpiForWindow 跟 embedder 的 current_dpi_
    // **是同一个值**（前提是我们把 0x02E2 转发了，见
    // ForwardDpiChangedToFlutterView）。用它当权威口径，
    // Dart 侧拿它跟 MediaQuery 一比就知道 Flutter 跟上了没有。
    //
    // 取磁贴窗口的 DPI 不行（那是另一个窗口，跨屏时可能天然不同）；
    // 取显示器的 DPI 也不行（它比 embedder 早变，差的就是那一拍）。
    const UINT dpi = ::GetDpiForWindow(view_hwnd);
    flutter::EncodableMap out{
        {flutter::EncodableValue("x"), flutter::EncodableValue(static_cast<int32_t>(rect.left))},
        {flutter::EncodableValue("y"), flutter::EncodableValue(static_cast<int32_t>(rect.top))},
        {flutter::EncodableValue("w"), flutter::EncodableValue(static_cast<int32_t>(rect.right - rect.left))},
        {flutter::EncodableValue("h"), flutter::EncodableValue(static_cast<int32_t>(rect.bottom - rect.top))},
        {flutter::EncodableValue("dpi"), flutter::EncodableValue(static_cast<int32_t>(dpi))},
    };
    result->Success(flutter::EncodableValue(out));
    return;
  }

  // 系统是否浅色主题。深浅色适配用。
  if (call.method_name() == "getSystemTheme") {
    result->Success(flutter::EncodableValue(SystemIsLightTheme()));
    return;
  }

  // 是否已登记开机自启。
  //
  // 便携版会被整个文件夹搬走，搬完之后 Run 键里还指着老路径，自启就悄悄失效了。
  // 所以这里发现登记的路径和当前 exe 对不上时顺手改成当前路径——用户的意图是
  // 「开机启动 Glance」，不是「开机启动某个特定路径」。
  if (call.method_name() == "isAutoStart") {
    const std::wstring recorded = StripQuotes(ReadRunValue());
    if (recorded.empty()) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    const std::wstring current = CurrentExePath();
    if (::_wcsicmp(recorded.c_str(), current.c_str()) != 0) {
      WriteRunValue(L"\"" + current + L"\"");
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  // 开关开机自启。返回写完之后的实际状态，Dart 侧据此回填开关。
  if (call.method_name() == "setAutoStart") {
    const auto* on = std::get_if<bool>(call.arguments());
    if (!on) {
      result->Error("bad_args", "expected a bool");
      return;
    }
    const bool ok =
        *on ? WriteRunValue(L"\"" + CurrentExePath() + L"\"") : DeleteRunValue();
    if (!ok) {
      result->Error("registry_failed", "无法写入注册表 Run 键");
      return;
    }
    result->Success(flutter::EncodableValue(*on));
    return;
  }

  // 当前所有显示器的物理矩形 + 设备名。多显示器适配用：Dart 靠它判断每张
  // 卡片在哪块屏上、拔掉屏时往哪迁移。
  if (call.method_name() == "getMonitors") {
    flutter::EncodableList list;
    auto cb = [](HMONITOR mon, HDC, LPRECT rc, LPARAM lparam) -> BOOL {
      auto* out = reinterpret_cast<flutter::EncodableList*>(lparam);
      MONITORINFOEXW mi{};
      mi.cbSize = sizeof(mi);
      if (GetMonitorInfoW(mon, &mi)) {
        // 稳定标识：\.\DISPLAY1 这种名字是**枚举序号**，不是设备身份。
        //
        // 插拔显示器、接远程控制的虚拟屏（这台机器上就挂着两个
        // GameViewer Virtual Display Adapter）、或者改显示设置，都会让
        // Windows 重新编号，于是"\.\DISPLAY1"可能变成另一块物理屏。
        // 卡片锚在这个名字上，屏一变就认错家 —— 表现就是"切一下显示器
        // 卡片就乱飞"。
        //
        // EnumDisplayDevices 拿到的 DeviceID 是 EDID 派生的（如
        // MONITOR\SKG27AA\{4d36e96e-...}08），跟着**物理屏**走，
        // 不会因为重编号而改变。拿不到就退回设备名（老行为，至少能跑）。
        std::wstring stable_id;
        DISPLAY_DEVICEW dd{};
        dd.cb = sizeof(dd);
        if (EnumDisplayDevicesW(mi.szDevice, 0, &dd, 0)) {
          stable_id = dd.DeviceID;
        }
        if (stable_id.empty()) {
          stable_id = mi.szDevice;
        }
        flutter::EncodableMap m{
            {flutter::EncodableValue("id"),
             flutter::EncodableValue(Utf8FromUtf16(stable_id.c_str()))},
            {flutter::EncodableValue("devName"),
             flutter::EncodableValue(Utf8FromUtf16(mi.szDevice))},
            {flutter::EncodableValue("x"),
             flutter::EncodableValue(static_cast<int32_t>(mi.rcMonitor.left))},
            {flutter::EncodableValue("y"),
             flutter::EncodableValue(static_cast<int32_t>(mi.rcMonitor.top))},
            {flutter::EncodableValue("w"),
             flutter::EncodableValue(static_cast<int32_t>(
                 mi.rcMonitor.right - mi.rcMonitor.left))},
            {flutter::EncodableValue("h"),
             flutter::EncodableValue(static_cast<int32_t>(
                 mi.rcMonitor.bottom - mi.rcMonitor.top))},
        };
        out->push_back(flutter::EncodableValue(std::move(m)));
      }
      return TRUE;
    };
    EnumDisplayMonitors(nullptr, nullptr, cb,
                        reinterpret_cast<LPARAM>(&list));
    result->Success(flutter::EncodableValue(list));
    return;
  }

  if (call.method_name() == "getDesktopLayout") {
    const DesktopLayoutInfo info = QueryDesktopLayout();
    flutter::EncodableList icons;
    icons.reserve(info.icons.size());
    for (const auto& rc : info.icons) {
      flutter::EncodableMap item{
          {flutter::EncodableValue("x"),
           flutter::EncodableValue(static_cast<int32_t>(rc.x))},
          {flutter::EncodableValue("y"),
           flutter::EncodableValue(static_cast<int32_t>(rc.y))},
          {flutter::EncodableValue("w"),
           flutter::EncodableValue(static_cast<int32_t>(rc.w))},
          {flutter::EncodableValue("h"),
           flutter::EncodableValue(static_cast<int32_t>(rc.h))},
      };
      icons.push_back(flutter::EncodableValue(std::move(item)));
    }
    flutter::EncodableMap out{
        {flutter::EncodableValue("gridW"),
         flutter::EncodableValue(static_cast<int32_t>(info.grid_w))},
        {flutter::EncodableValue("gridH"),
         flutter::EncodableValue(static_cast<int32_t>(info.grid_h))},
        {flutter::EncodableValue("originX"),
         flutter::EncodableValue(static_cast<int32_t>(info.origin_x))},
        {flutter::EncodableValue("originY"),
         flutter::EncodableValue(static_cast<int32_t>(info.origin_y))},
        {flutter::EncodableValue("icons"),
         flutter::EncodableValue(std::move(icons))},
    };
    result->Success(flutter::EncodableValue(out));
    return;
  }

  result->NotImplemented();
}

}  // namespace

// 把 DPI 变化转发给 Flutter 的视图窗口。
//
// 磁贴窗口是 embedder 视图窗口的父（见 SetChildContent 里的 SetParent），
// 而 Windows 规定 DPI 预告消息由父窗口转发给孩子。embedder 靠这条消息
// 刷新它内部的 current_dpi_，Flutter 的 devicePixelRatio 才有新值。
//
// 用 SendMessage 同步转发：embedder 处理完我们才继续，
// 顺序才可靠。PostMessage 是异步的，embedder 何时处理不受控，
// 就会出现「Dart 已经开算了、Flutter 那边 dpr 还没更新」的错位。
void FlutterWindow::ForwardDpiChangedToFlutterView(HWND hwnd,
                                                     WPARAM wparam,
                                                     LPARAM lparam) {
  HWND child = ::GetWindow(hwnd, GW_CHILD);
  if (!child) return;
  // 【诊断】看这条转发到底送达没有，以及送达时视图窗口的 DPI 是多少。
  // embedder 收到后会 current_dpi_ = GetDpiForHWND(自己的窗口)，
  // 所以转发前后这个值要是变了，说明 embedder 那边真的更新了。
  ::SendMessage(child, kWmDpiChangedBeforeParent, wparam, lparam);

  // 光转发 0x02E2 还不够：embedder 收到后只是更新了内部的 current_dpi_，
  // **并不会立刻把新 dpr 报给 Flutter**。它是在窗口尺寸变化时
  // （WM_SIZE → HandleResize → OnWindowSizeChanged → SendWindowMetrics）
  // 才把 GetDpiScale() 一起报出去的。
  //
  // 磁贴窗口是盖住整个虚拟屏的，缩放变了它**尺寸没变**，于是
  // embedder 永远没有机会上报新 dpr —— Flutter 的 MediaQuery.devicePixelRatio
  // 就永远停在旧值。
  //
  // 所以转发之后要**强制触发一次尺寸变化**。用同样的尺寸再 SetWindowPos
  // 一次就行：Windows 认为尺寸"变了"（哪怕数值相同），会发 WM_SIZE。
  // 注意：必须让**尺寸真的变一下**，再变回来。
  // 用完全相同的尺寸调 SetWindowPos，Windows 认为"没变"，**不会发 WM_SIZE**，
  // embedder 也就没机会上报新 dpr（实测：这样转发过去 Flutter 的 dpr 纹丝不动）。
  //
  // 所以先缩小 1 像素再恢复，两次都会发 WM_SIZE。
  RECT cr{};
  ::GetClientRect(child, &cr);
  const int w = cr.right - cr.left;
  const int h = cr.bottom - cr.top;
  if (w > 1 && h > 1) {
    ::SetWindowPos(child, nullptr, 0, 0, w - 1, h - 1,
                   SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOMOVE);
  }
  ::SetWindowPos(child, nullptr, 0, 0, w, h,
                 SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOMOVE);

}

// 系统当前是否浅色主题（注册表 AppsUseLightTheme，1=浅色）。
// 深浅色适配用：卡片文字/描边按"底子明暗"翻转，保证可读性。
// 它也要被别的翻译单元调用，所以不能留在匿名 namespace 里。
bool SystemIsLightTheme() {
  HKEY key;
  DWORD v = 0, size = sizeof(v);
  if (RegOpenKeyExW(HKEY_CURRENT_USER,
                    L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\"
                    L"Personalize",
                    0, KEY_READ, &key) == ERROR_SUCCESS) {
    RegQueryValueExW(key, L"AppsUseLightTheme", nullptr, nullptr,
                     reinterpret_cast<LPBYTE>(&v), &size);
    RegCloseKey(key);
  }
  return v != 0;
}


namespace {
FlutterWindow* g_main_window = nullptr;



}  // namespace

FlutterWindow* FlutterWindow::instance() { return g_main_window; }

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {
  g_main_window = this;
}

FlutterWindow::~FlutterWindow() {
  if (g_main_window == this) g_main_window = nullptr;
}

void FlutterWindow::Log(const std::string& message) {
  // 引擎还没起来时（OnCreate 之前）通道是空的，那阶段的日志只能丢——
  // 但那之前 native 也确实没什么可说的。
  if (!method_channel_) return;
  method_channel_->InvokeMethod(
      "log", std::make_unique<flutter::EncodableValue>(message));
}

void FlutterWindow::NotifyWindowHidden(const std::string& key) {
  if (!method_channel_) return;
  method_channel_->InvokeMethod(
      "windowHidden", std::make_unique<flutter::EncodableValue>(key));
}

void FlutterWindow::RevealTiles() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  KillTimer(hwnd, kRevealFallbackTimer);
  TileWindow::RevealAll();
  // 独立磁贴窗口模式下，主全屏窗口默认保持隐藏，仅在拖拽显示辅助线时临时现身；
  // 仅当尚无任何独立磁贴窗口（兜底回退）时才显示主窗口。
  if (TileWindow::HasActiveWindows()) {
    if (IsWindowVisible(hwnd)) {
      ShowWindow(hwnd, SW_HIDE);
    }
    return;
  }
  if (IsWindowVisible(hwnd)) return;
  // SW_SHOWNOACTIVATE 而不是 Show()：磁贴是桌面层的东西，冒出来的时候
  // 不该把用户正在用的窗口挤到后面去，也不该抢焦点。
  ShowWindow(hwnd, SW_SHOWNOACTIVATE);
}

void FlutterWindow::CoverVirtualScreen(HWND hwnd, const char* reason) {
  // 覆盖整个虚拟屏幕，而不是主显示器：多显示器下卡片可以放到任意一块屏上。
  // SM_XVIRTUALSCREEN / SM_YVIRTUALSCREEN 可能为负（副屏在主屏左侧或上方），
  // 这也正是卡片不能只靠窗口坐标定位的原因——原点会动，见 core/monitor.dart。
  const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
  const int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
  const int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
  char buf[160];
  std::snprintf(buf, sizeof(buf), "%s 重铺虚拟屏=%d,%d %dx%d dpi=%u", reason,
                vx, vy, vw, vh, GetDpiForWindow(hwnd));
  Log(buf);
  SetWindowPos(hwnd, HWND_BOTTOM, vx, vy, vw, vh, SWP_NOACTIVATE);
}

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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  HWND hwnd = GetHandle();
  method_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  method_channel_->SetMethodCallHandler(
      [hwnd, view = flutter_controller_->view()->GetNativeWindow()](
          const auto& call, auto result) {
        HandleMethodCall(call, std::move(result), hwnd, view);
      });

  // 磁贴窗口不接受文件拖放：它常驻 Z 序最底，被任何窗口盖住就够不到，
  // 做了也只是时灵时不灵。

  // 磁贴窗口不再在第一帧就显示，改成等 RevealTiles()（见头文件里的说明）。
  //
  // 兜底必须有：万一 Dart 挂了、或者插件卡住导致 splashFinish 永远不来，
  // 窗口不能一直藏着 —— 那样整个程序看起来就是没启动。
  //
  // 定时器要在**窗口自己的线程**上装。之前挂在 SetNextFrameCallback 里，
  // 那个回调跑在 Flutter 的光栅线程上，跨线程 SetTimer 之后主线程再
  // KillTimer 是杀不掉的 —— 实测揭幕之后兜底照样触发了一次。
  SetTimer(hwnd, kRevealFallbackTimer, kRevealFallbackMs, nullptr);

  // 桌面带看门狗，程序全生命周期都开着：磁贴必须跟桌面待在一起，"显示
  // 桌面"时也不能被壁纸和图标盖住（见 kDesktopBandWatchTimer 注释）。
  SetTimer(hwnd, kDesktopBandWatchTimer, kDesktopBandWatchMs, nullptr);
  foreground_hook_ = ::SetWinEventHook(
      EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, nullptr,
      ForegroundWinEventProc, 0, 0,
      WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (foreground_hook_) {
    ::UnhookWinEvent(foreground_hook_);
    foreground_hook_ = nullptr;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::CheckDesktopBand(HWND hwnd) {
  if (TileWindow::KeepAllAboveDesktopBand()) {
    Log("显示桌面：磁贴窗口已抬回桌面带之上");
  }
  if (::IsWindowVisible(hwnd) && KeepAboveDesktopBand(hwnd)) {
    Log("显示桌面：磁贴已抬回桌面带之上");
  }
  const bool vis = !AreCardsOccluded(hwnd);
  if (vis != desktop_visible_) {
    desktop_visible_ = vis;
    if (method_channel_) {
      method_channel_->InvokeMethod(
          "desktopVisibility",
          std::make_unique<flutter::EncodableValue>(vis));
    }
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // 【诊断】主窗口的"关闭/销毁/会话结束"是全进程的退出路径
  // （main.cpp 里 SetQuitOnClose(true)，win32_window.cpp 收到销毁即
  //  PostQuitMessage）。程序出现"自己退出、无异常、无 dump"时，
  // 只有这里能说清是哪条消息带走了它。
  switch (message) {
    case WM_CLOSE:
      Log("【退出诊断】主窗口收到 WM_CLOSE");
      break;
    case WM_DESTROY:
      Log("【退出诊断】主窗口收到 WM_DESTROY（即将 PostQuitMessage 退出）");
      break;
    case WM_QUERYENDSESSION:
      Log("【退出诊断】收到 WM_QUERYENDSESSION（系统准备关机/注销）");
      break;
    case WM_ENDSESSION:
      Log("【退出诊断】收到 WM_ENDSESSION");
      break;
    case WM_DISPLAYCHANGE:
      Log("【退出诊断】收到 WM_DISPLAYCHANGE（显示器变化）");
      break;
    default:
      break;
  }

  // 揭幕兜底：Dart 一直没报"全部就绪"，也得把磁贴放出来
  if (message == WM_TIMER && wparam == kRevealFallbackTimer) {
    Log("等待卡片就绪超时，直接显示磁贴");
    RevealTiles();
    return 0;
  }

  // 桌面带看门狗：磁贴必须跟桌面待在一起，同时检测卡片是否被全屏/前景窗口完全遮挡
  if (message == WM_TIMER && wparam == kDesktopBandWatchTimer) {
    CheckDesktopBand(hwnd);
    return 0;
  }
  if (message == WM_TIMER && wparam == kDesktopBandFastCheckTimer) {
    ::KillTimer(hwnd, kDesktopBandFastCheckTimer);
    CheckDesktopBand(hwnd);
    return 0;
  }

  // 幕布开始拉开，磁贴同时现身
  if (message == kSplashRevealMessage) {
    RevealTiles();
    return 0;
  }

  // 显示器插拔：磁贴窗口重新覆盖新的虚拟屏，再通知 Dart 迁移卡片、刷新壁纸。
  // 放在交给 Flutter 之前，避免被 HandleTopLevelWindowProc 消费掉。
  if (message == WM_DISPLAYCHANGE) {
    CoverVirtualScreen(hwnd, "WM_DISPLAYCHANGE");
    if (method_channel_) {
      method_channel_->InvokeMethod(
          "displayChanged", std::make_unique<flutter::EncodableValue>(true));
    }
    return 0;
  }

  // 缩放比例变化（改了显示设置里的"缩放"，或窗口的主显示器换成了另一档缩放的屏）。
  //
  // 这条**必须**自己接管，不能落到 Win32Window 的默认处理上：那边照普通窗口的
  // 规矩办，把窗口改成系统给的"建议矩形"——建议矩形的用意是保持窗口的逻辑尺寸
  // 不变，可磁贴窗口的本分是盖住整个虚拟屏，一照做就缩成一块屏那么大，另一块屏
  // 上的卡片连带整个区域一起消失（既画不出来也点不到）。
  //
  // 重新铺满之后会走 WM_SIZE，Flutter 那边按新的 GetDpiForWindow 重新上报
  // 度量，Dart 侧的 devicePixelRatio 跟着更新；再喊一声 displayChanged，
  // 让卡片按"屏内相对位置"重新钉一遍——缩放一变，同一个逻辑坐标就落到别处了。
  if (message == WM_DPICHANGED) {
    CoverVirtualScreen(hwnd, "WM_DPICHANGED");
    // 把 DPI 变化转发给 Flutter 的视图窗口（embedder 的 HostWindow）。
    //
    // 这一步**不能省**，它是「一切换显示器卡片就乱飞」的最后一环。
    //
    // Windows 在改缩放时会先给**父窗口**发 WM_DPICHANGED_BEFOREPARENT
    // (0x02E2)，由父窗口负责转给孩子。embedder 就是靠这条消息更新它
    // 内部的 current_dpi_，Flutter 的 devicePixelRatio 才有新值
    // （见 engine 的 shell/platform/windows/flutter_window.cc:526）。
    //
    // 我们的磁贴窗口是 embedder 窗口的父（SetChildContent 做的
    // SetParent），但**从来没有转发过这条消息** —— 于是 embedder 的
    // current_dpi_ 永远停在旧值，Flutter 的 dpr 也永远停在旧值。
    //
    // 后果：Dart 侧按旧 dpr 换算卡片位置，还把结果存盘固化。
    // 实测改一次分辨率，卡片偏了 805 个像素且再也回不来。
    //
    // 转发用 SendMessageChild 同步发，这样 embedder 处理完我们再往下走，
    // 顺序才可靠（PostMessage 是异步的，embedder 可能在别的地方才处理）。
    ForwardDpiChangedToFlutterView(hwnd, wparam, lparam);
    if (method_channel_) {
      method_channel_->InvokeMethod(
          "displayChanged", std::make_unique<flutter::EncodableValue>(true));
    }
    return 0;
  }

  // WM_DPICHANGED_BEFOREPARENT：系统给父窗口的 DPI 预告，必须转给孩子。
  //
  // Windows 的规矩是「父先收，再由父转发给孩子」，父窗口不转发，
  // 孩子的 DPI 状态就永远更新不了。embedder 的 HostWindow 依赖这条
  // 消息（kWmDpiChangedBeforeParent）来刷新 current_dpi_。
  if (message == kWmDpiChangedBeforeParent) {
    ForwardDpiChangedToFlutterView(hwnd, wparam, lparam);
    return 0;
  }

  // 系统设置变化：深浅色切换（ImmersiveColorSet）与更换壁纸（SPI_SETDESKWALLPAPER / Desktop）通知 Dart。
  // 注意要在交给 Flutter 之前处理，避免被消费掉。
  if (message == WM_SETTINGCHANGE) {
    if (wparam == SPI_SETDESKWALLPAPER) {
      if (method_channel_) {
        method_channel_->InvokeMethod(
            "wallpaperChanged", std::make_unique<flutter::EncodableValue>(true));
      }
      return 0;
    }
    if (lparam != 0) {
      const wchar_t* setting = reinterpret_cast<const wchar_t*>(lparam);
      if (wcscmp(setting, L"ImmersiveColorSet") == 0) {
        if (method_channel_) {
          method_channel_->InvokeMethod(
              "themeChanged", std::make_unique<flutter::EncodableValue>(true));
        }
        return 0;
      }
      if (wcscmp(setting, L"Desktop") == 0) {
        if (method_channel_) {
          method_channel_->InvokeMethod(
              "wallpaperChanged",
              std::make_unique<flutter::EncodableValue>(true));
        }
        return 0;
      }
    }
  }

  // 磁贴不响应任何形式的最小化（双保险，别删）。
  //
  // 实测："显示桌面"（Win+D / 任务栏右下角按钮）不走这两条——它根本不最小化
  // 磁贴，而是把桌面带抬上来盖住磁贴，那头由桌面带看门狗负责（见
  // kDesktopBandWatchTimer 注释）。这里拦的是真正会最小化磁贴的路径：
  // WM_SYSCOMMAND(SC_MINIMIZE) 覆盖 Win+M / 托盘"全部最小化"之类的消息来源；
  // WM_SIZE(SIZE_MINIMIZED) 兜住任何绕过消息直接 ShowWindow 压最小化的调用，
  // Post 一条恢复消息把窗口弹回来。磁贴是盖住桌面的置底装饰层，被最小化等于
  // 整块消失——它就不该有"最小化"这个状态。
  //
  // Post 而不是在 WM_SIZE 里直接恢复：处理 WM_SIZE 的过程中改自己的显示
  // 状态是重入，交给消息队列的下一拍做更稳。
  if (message == WM_SIZE && wparam == SIZE_MINIMIZED) {
    PostMessage(hwnd, kTileRestoreMessage, 0, 0);
    return 0;
  }
  if (message == kTileRestoreMessage) {
    if (IsIconic(hwnd)) {
      // SHOWNOACTIVATE：恢复但不抢焦点——"显示桌面"之后焦点应该还留在
      // 用户原来那个窗口上，磁贴弹回来不该把前台抢走。
      ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    }
    return 0;
  }
  if (message == WM_SYSCOMMAND && (wparam & 0xFFF0) == SC_MINIMIZE) {
    return 0;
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
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

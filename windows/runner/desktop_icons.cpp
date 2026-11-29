#include "desktop_icons.h"

#include <windows.h>
#include <commctrl.h>

#include <algorithm>
#include <cstdint>

namespace {

constexpr int kMaxDesktopIcons = 512;
constexpr int kDefaultGridW = 75;
constexpr int kDefaultGridH = 100;

int FloorMod(int a, int b) {
  if (b <= 0) return 0;
  const int r = a % b;
  return r < 0 ? r + b : r;
}

BOOL CALLBACK FindShellDefViewProc(HWND hwnd, LPARAM lparam) {
  auto* out = reinterpret_cast<HWND*>(lparam);
  if (::FindWindowExW(hwnd, nullptr, L"SHELLDLL_DefView", nullptr) != nullptr) {
    *out = hwnd;
    return FALSE;
  }
  return TRUE;
}

HWND FindDesktopListView() {
  HWND progman = ::FindWindowW(L"Progman", nullptr);
  if (progman) {
    HWND def_view =
        ::FindWindowExW(progman, nullptr, L"SHELLDLL_DefView", nullptr);
    if (def_view) {
      HWND lv = ::FindWindowExW(def_view, nullptr, L"SysListView32", nullptr);
      if (lv) return lv;
    }
  }

  HWND host = nullptr;
  ::EnumWindows(FindShellDefViewProc, reinterpret_cast<LPARAM>(&host));
  if (host) {
    HWND def_view = ::FindWindowExW(host, nullptr, L"SHELLDLL_DefView", nullptr);
    if (def_view) {
      return ::FindWindowExW(def_view, nullptr, L"SysListView32", nullptr);
    }
  }
  return nullptr;
}

struct RemoteMemGuard {
  HANDLE process = nullptr;
  void* mem = nullptr;
  ~RemoteMemGuard() {
    if (process && mem) {
      ::VirtualFreeEx(process, mem, 0, MEM_RELEASE);
    }
    if (process) {
      ::CloseHandle(process);
    }
  }
};

}  // namespace

DesktopLayoutInfo QueryDesktopLayout() {
  DesktopLayoutInfo info;
  const HWND lv = FindDesktopListView();

  if (lv) {
    DWORD_PTR spacing = 0;
    if (::SendMessageTimeoutW(lv, LVM_GETITEMSPACING, FALSE, 0,
                              SMTO_ABORTIFHUNG, 200, &spacing) != 0) {
      info.grid_w = static_cast<int>(LOWORD(spacing));
      info.grid_h = static_cast<int>(HIWORD(spacing));
    }
  }

  if (info.grid_w <= 0) {
    int h_space = 0;
    if (::SystemParametersInfoW(SPI_ICONHORIZONTALSPACING, 0, &h_space, 0) &&
        h_space > 0) {
      info.grid_w = h_space;
    } else {
      info.grid_w = kDefaultGridW;
    }
  }

  if (info.grid_h <= 0) {
    int v_space = 0;
    if (::SystemParametersInfoW(SPI_ICONVERTICALSPACING, 0, &v_space, 0) &&
        v_space > 0) {
      info.grid_h = v_space;
    } else {
      info.grid_h = kDefaultGridH;
    }
  }

  POINT lv_origin{0, 0};
  bool has_lv_origin = false;
  if (lv && ::ClientToScreen(lv, &lv_origin)) {
    has_lv_origin = true;
  }

  if (lv && ::IsWindowVisible(lv)) {
    DWORD_PTR raw_count = 0;
    if (::SendMessageTimeoutW(lv, LVM_GETITEMCOUNT, 0, 0, SMTO_ABORTIFHUNG, 200,
                              &raw_count) != 0) {
      const int count =
          std::min(static_cast<int>(raw_count), kMaxDesktopIcons);
      if (count > 0) {
        DWORD pid = 0;
        ::GetWindowThreadProcessId(lv, &pid);
        if (pid != 0) {
          RemoteMemGuard guard;
          guard.process = ::OpenProcess(
              PROCESS_VM_OPERATION | PROCESS_VM_READ | PROCESS_VM_WRITE, FALSE,
              pid);
          if (guard.process) {
            guard.mem = ::VirtualAllocEx(guard.process, nullptr, sizeof(RECT),
                                         MEM_COMMIT | MEM_RESERVE,
                                         PAGE_READWRITE);
            if (guard.mem) {
              info.icons.reserve(static_cast<size_t>(count));
              for (int i = 0; i < count; ++i) {
                RECT req{LVIR_BOUNDS, 0, 0, 0};
                if (!::WriteProcessMemory(guard.process, guard.mem, &req,
                                          sizeof(RECT), nullptr)) {
                  break;
                }
                DWORD_PTR ok = 0;
                if (::SendMessageTimeoutW(
                        lv, LVM_GETITEMRECT, static_cast<WPARAM>(i),
                        reinterpret_cast<LPARAM>(guard.mem), SMTO_ABORTIFHUNG,
                        200, &ok) == 0 ||
                    ok == 0) {
                  continue;
                }
                RECT rc{};
                if (!::ReadProcessMemory(guard.process, guard.mem, &rc,
                                         sizeof(RECT), nullptr)) {
                  continue;
                }
                const int w = static_cast<int>(rc.right - rc.left);
                const int h = static_cast<int>(rc.bottom - rc.top);
                if (w <= 0 || h <= 0) continue;
                info.icons.push_back(DesktopIconRect{
                    static_cast<int>(rc.left) +
                        (has_lv_origin ? static_cast<int>(lv_origin.x) : 0),
                    static_cast<int>(rc.top) +
                        (has_lv_origin ? static_cast<int>(lv_origin.y) : 0),
                    w,
                    h,
                });
              }
            }
          }
        }
      }
    }
  }

  if (!info.icons.empty()) {
    const int base_x = has_lv_origin ? static_cast<int>(lv_origin.x) : 0;
    const int base_y = has_lv_origin ? static_cast<int>(lv_origin.y) : 0;
    const DesktopIconRect& first = info.icons.front();
    info.origin_x = base_x + FloorMod(first.x - base_x, info.grid_w);
    info.origin_y = base_y + FloorMod(first.y - base_y, info.grid_h);
  } else {
    RECT wa{};
    if (::SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0)) {
      info.origin_x = static_cast<int>(wa.left);
      info.origin_y = static_cast<int>(wa.top);
    } else if (has_lv_origin) {
      info.origin_x = static_cast<int>(lv_origin.x);
      info.origin_y = static_cast<int>(lv_origin.y);
    }
  }

  return info;
}

// netioapi.h（MIB_IF_TABLE2 / GetIfTable2）只在 _WIN32_WINNT >= 0x0600 时
// 才会被 iphlpapi.h 拉进来；runner 模板没定义这个宏，Windows 头退回老基线。
// 本应用本来就要求 Win10+，这里把基线抬到 0x0A00——只抬这个翻译单元。
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#ifndef WINVER
#define WINVER 0x0A00
#endif

// 顺序红线（SDK 10.0.26100 实测）：
//   1. winsock2.h 必须最先——不先定义 _WINSOCKAPI_，windows.h 会把旧版
//      winsock.h 拉进来，后面 ws2def.h 直接 #error 拒编；
//   2. netioapi.h 的 MIB_IF_TABLE2 一段包在 `#ifdef _WS2IPDEF_` 里，而
//      iphlpapi.h 在 user-mode 分支下自己不拉 ws2ipdef.h，只在文件头注释
//      里要求包含方先备好 <ws2def.h>/<ws2ipdef.h>。不按这个顺序，
//      GetIfTable2 一族整体"未声明"。
#include <winsock2.h>
#include <windows.h>
#include <ws2def.h>
#include <ws2ipdef.h>
#include <iphlpapi.h>
#include <netioapi.h>

#include "perf_monitor.h"

#include <algorithm>
#include <cstdint>

namespace {

unsigned long long FileTimeToUll(const FILETIME& ft) {
  ULARGE_INTEGER u;
  u.LowPart = ft.dwLowDateTime;
  u.HighPart = ft.dwHighDateTime;
  return u.QuadPart;
}

}  // namespace

PerfMonitor& PerfMonitor::Instance() {
  static PerfMonitor instance;
  return instance;
}

flutter::EncodableMap PerfMonitor::Snapshot() {
  std::lock_guard<std::mutex> lock(mutex_);
  const unsigned long long now_ms = GetTickCount64();
  const bool first = !has_prev_;

  // ---- CPU：GetSystemTimes 三个 FILETIME 的差分 ----
  // total = kernel + user（kernel 本身含 idle），busy = total - idle。
  // FILETIME 是持续累计的，跨睡眠也自洽，不需要按墙钟时间归一。
  FILETIME idle_ft, kernel_ft, user_ft;
  double cpu = -1.0;
  if (GetSystemTimes(&idle_ft, &kernel_ft, &user_ft)) {
    const unsigned long long idle = FileTimeToUll(idle_ft);
    const unsigned long long kernel = FileTimeToUll(kernel_ft);
    const unsigned long long user = FileTimeToUll(user_ft);
    if (!first) {
      const unsigned long long idle_d = idle - prev_idle_;
      const unsigned long long total_d =
          (kernel - prev_kernel_) + (user - prev_user_);
      if (total_d > 0) {
        cpu = 100.0 * (1.0 - static_cast<double>(idle_d) /
                                  static_cast<double>(total_d));
        cpu = std::clamp(cpu, 0.0, 100.0);
      }
    }
    prev_idle_ = idle;
    prev_kernel_ = kernel;
    prev_user_ = user;
  }

  // ---- 内存：一次 GlobalMemoryStatusEx，无常驻状态 ----
  MEMORYSTATUSEX ms{};
  ms.dwLength = sizeof(ms);
  unsigned long long mem_used = 0;
  unsigned long long mem_total = 0;
  if (GlobalMemoryStatusEx(&ms)) {
    mem_total = ms.ullTotalPhys;
    mem_used = ms.ullTotalPhys - ms.ullAvailPhys;
  }

  // ---- 网速：GetIfTable2 汇总非环回、Up 状态接口的八位组差分 ----
  // 已知边界：PPPoE 拨号场景下 WAN Miniport 与物理网卡同时 Up，同一段
  // 流量会数两次（TrafficMonitor 这类工具靠让用户挑网卡规避）。家用
  // 以太网 / Wi-Fi 没这个问题，先不为它上接口选择 UI。
  double down_bps = -1.0;
  double up_bps = -1.0;
  MIB_IF_TABLE2* table = nullptr;
  if (GetIfTable2(&table) == NO_ERROR && table != nullptr) {
    unsigned long long in_octets = 0;
    unsigned long long out_octets = 0;
    for (ULONG i = 0; i < table->NumEntries; ++i) {
      const MIB_IF_ROW2& row = table->Table[i];
      if (row.Type == MIB_IF_TYPE_LOOPBACK) continue;
      if (row.OperStatus != IfOperStatusUp) continue;
      in_octets += row.InOctets;
      out_octets += row.OutOctets;
    }
    FreeMibTable(table);
    if (!first && now_ms > prev_tick_ms_) {
      const double dt_s =
          static_cast<double>(now_ms - prev_tick_ms_) / 1000.0;
      // 计数器回绕（网卡重连后字节数清零）时这次差分不可信，报 -1
      // 让 UI 显示「—」，下一秒自然恢复。
      if (in_octets >= prev_in_octets_) {
        down_bps = static_cast<double>(in_octets - prev_in_octets_) / dt_s;
      }
      if (out_octets >= prev_out_octets_) {
        up_bps = static_cast<double>(out_octets - prev_out_octets_) / dt_s;
      }
    }
    prev_in_octets_ = in_octets;
    prev_out_octets_ = out_octets;
  }

  has_prev_ = true;
  prev_tick_ms_ = now_ms;

  auto dbl = [](double v) { return flutter::EncodableValue(v); };
  auto u64 = [](unsigned long long v) {
    return flutter::EncodableValue(static_cast<int64_t>(v));
  };
  flutter::EncodableMap out{
      {flutter::EncodableValue("cpu"), dbl(cpu)},
      {flutter::EncodableValue("memUsed"), u64(mem_used)},
      {flutter::EncodableValue("memTotal"), u64(mem_total)},
      {flutter::EncodableValue("down"), dbl(down_bps)},
      {flutter::EncodableValue("up"), dbl(up_bps)},
  };
  return out;
}

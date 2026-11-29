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
#include <pdh.h>
#include <pdhmsg.h>
#include <netioapi.h>

#include "perf_monitor.h"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <map>
#include <string>
#include <utility>
#include <vector>

namespace {

unsigned long long FileTimeToUll(const FILETIME& ft) {
  ULARGE_INTEGER u;
  u.LowPart = ft.dwLowDateTime;
  u.HighPart = ft.dwHighDateTime;
  return u.QuadPart;
}

flutter::EncodableMap MakePerfMap(double cpu,
                                  double gpu,
                                  double disk,
                                  unsigned long long mem_used,
                                  unsigned long long mem_total,
                                  double down_bps,
                                  double up_bps) {
  auto dbl = [](double v) { return flutter::EncodableValue(v); };
  auto u64 = [](unsigned long long v) {
    return flutter::EncodableValue(static_cast<int64_t>(v));
  };
  return flutter::EncodableMap{
      {flutter::EncodableValue("cpu"), dbl(cpu)},
      {flutter::EncodableValue("gpu"), dbl(gpu)},
      {flutter::EncodableValue("disk"), dbl(disk)},
      {flutter::EncodableValue("memUsed"), u64(mem_used)},
      {flutter::EncodableValue("memTotal"), u64(mem_total)},
      {flutter::EncodableValue("down"), dbl(down_bps)},
      {flutter::EncodableValue("up"), dbl(up_bps)},
  };
}

}  // namespace

PerfMonitor& PerfMonitor::Instance() {
  static PerfMonitor instance;
  return instance;
}

PerfMonitor::PerfMonitor()
    : cached_(MakePerfMap(-1.0, -1.0, -1.0, 0, 0, -1.0, -1.0)) {}

PerfMonitor::~PerfMonitor() {
  stop_.store(true);
  wake_cv_.notify_all();
  if (worker_.joinable()) {
    worker_.join();
  }
  PdhReset();
}

void PerfMonitor::EnsureWorker() {
  if (started_.exchange(true)) return;
  worker_ = std::thread([this] { WorkerLoop(); });
}

void PerfMonitor::WorkerLoop() {
  while (!stop_.load()) {
    const unsigned long long now_ms = GetTickCount64();
    const unsigned long long last_ms =
        last_request_ms_.load(std::memory_order_relaxed);
    if (last_ms > 0 && (now_ms - last_ms) <= 10000ULL) {
      auto snap = CollectOnce();
      {
        std::lock_guard<std::mutex> lock(cache_mutex_);
        cached_ = std::move(snap);
      }
    }
    std::unique_lock<std::mutex> lk(wake_mutex_);
    wake_cv_.wait_for(lk, std::chrono::milliseconds(1500),
                      [this] { return stop_.load(); });
  }
}

flutter::EncodableMap PerfMonitor::Snapshot() {
  last_request_ms_.store(GetTickCount64(), std::memory_order_relaxed);
  EnsureWorker();
  std::lock_guard<std::mutex> lock(cache_mutex_);
  return cached_;
}

// ---- PDH：GPU / 磁盘 ----

void PerfMonitor::PdhReset() {
  if (pdh_query_) {
    PdhCloseQuery(pdh_query_);
    pdh_query_ = nullptr;
  }
  gpu_counter_ = nullptr;
  disk_counter_ = nullptr;
  pdh_ready_ = false;
  pdh_baseline_ = false;
}

bool PerfMonitor::PdhEnsure() {
  if (pdh_ready_) return true;
  // 用英文路径加计数器：本地化系统上中文计数器名会取不到
  // （PdhAddEnglishCounter 从 Vista 起可用）。
  if (PdhOpenQueryW(nullptr, 0, &pdh_query_) != ERROR_SUCCESS) return false;
  if (PdhAddEnglishCounterW(pdh_query_,
                            L"\\GPU Engine(*)\\Utilization Percentage", 0,
                            &gpu_counter_) != ERROR_SUCCESS ||
      PdhAddEnglishCounterW(pdh_query_,
                            L"\\PhysicalDisk(*)\\% Idle Time", 0,
                            &disk_counter_) != ERROR_SUCCESS) {
    PdhReset();
    return false;
  }
  // 基线采集：速率型计数器要两次采集才有差分，首次调用先采一次垫底。
  if (PdhCollectQueryData(pdh_query_) != ERROR_SUCCESS) {
    PdhReset();
    return false;
  }
  pdh_ready_ = true;
  pdh_baseline_ = false;
  return true;
}

/// 把通配计数器的实例值取成 vector；失败返回空。
static std::vector<std::pair<std::wstring, double>> FormattedInstances(
    PDH_HCOUNTER counter) {
  std::vector<std::pair<std::wstring, double>> out;
  DWORD size = 0;
  DWORD count = 0;
  PDH_STATUS st = PdhGetFormattedCounterArrayW(counter, PDH_FMT_DOUBLE, &size,
                                               &count, nullptr);
  if (st != PDH_MORE_DATA || size == 0) return out;
  std::vector<BYTE> buf(size);
  auto* items = reinterpret_cast<PDH_FMT_COUNTERVALUE_ITEM_W*>(buf.data());
  st = PdhGetFormattedCounterArrayW(counter, PDH_FMT_DOUBLE, &size, &count,
                                    items);
  if (st != ERROR_SUCCESS) return out;
  for (DWORD i = 0; i < count; ++i) {
    if (items[i].FmtValue.CStatus != PDH_CSTATUS_VALID_DATA &&
        items[i].FmtValue.CStatus != PDH_CSTATUS_NEW_DATA) {
      continue;  // 实例刚创建/刚销毁（进程退出）的那一拍
    }
    out.emplace_back(items[i].szName, items[i].FmtValue.doubleValue);
  }
  return out;
}

/// GPU 综合利用率：实例名形如
///   pid_1234_luid_0x..._phys_0_eng_3_engtype_VideoDecode
/// 同一 (pid, engtype) 有多个 eng 实例时取组内最大值（避免同一段工作
/// 被重复计入），再对各组求和、夹到 100。与 LibreHardwareMonitor 同口径。
double PerfMonitor::GpuUtilization() {
  auto instances = FormattedInstances(gpu_counter_);
  if (instances.empty()) return -1.0;
  std::map<std::pair<int, std::wstring>, double> best;
  for (const auto& kv : instances) {
    const wchar_t* pid_tag = wcsstr(kv.first.c_str(), L"pid_");
    const wchar_t* eng_tag = wcsstr(kv.first.c_str(), L"engtype_");
    if (!pid_tag || !eng_tag) continue;
    const int pid = static_cast<int>(_wtoi(pid_tag + 4));
    auto& slot = best[{pid, std::wstring(eng_tag)}];
    if (kv.second > slot) slot = kv.second;
  }
  double total = 0.0;
  for (const auto& kv : best) total += kv.second;
  return std::clamp(total, 0.0, 100.0);
}

/// 磁盘活动率：% Idle Time → 100-空闲，多块物理盘取最大（合计会超 100，
/// 对单个圆环而言"最忙的那块盘"才是有意义的那个数字）。
double PerfMonitor::DiskActivity() {
  auto instances = FormattedInstances(disk_counter_);
  if (instances.empty()) return -1.0;
  double activity = -1.0;
  for (const auto& kv : instances) {
    const double a = std::clamp(100.0 - kv.second, 0.0, 100.0);
    if (a > activity) activity = a;
  }
  return activity;
}

flutter::EncodableMap PerfMonitor::CollectOnce() {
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

  // ---- GPU / 磁盘：PDH 计数器（惰性建查询，每拍共用一次采集）----
  double gpu = -1.0;
  double disk = -1.0;
  if (PdhEnsure() && PdhCollectQueryData(pdh_query_) == ERROR_SUCCESS) {
    if (!pdh_baseline_) {
      pdh_baseline_ = true;  // 这拍刚补上基线，下拍才有差分
      pdh_fail_streak_ = 0;
    } else {
      gpu = GpuUtilization();
      disk = DiskActivity();
      pdh_fail_streak_ = 0;
    }
  } else {
    // 采集失败（GPU Engine 实例集变化/无 GPU/驱动异常）：
    // 连续多次失败就重建查询，下一拍自然重试；本拍报 -1。
    if (++pdh_fail_streak_ >= 3) PdhReset();
  }

  has_prev_ = true;
  prev_tick_ms_ = now_ms;

  return MakePerfMap(cpu, gpu, disk, mem_used, mem_total, down_bps, up_bps);
}

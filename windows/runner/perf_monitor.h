#ifndef RUNNER_PERF_MONITOR_H_
#define RUNNER_PERF_MONITOR_H_

#include <flutter/encodable_value.h>
#include <pdh.h>

#include <mutex>

/// 系统性能快照：CPU / 内存 / GPU / 磁盘占用率与自上次调用以来的网速。
///
/// 「性能」磁贴每秒拉一次。**差分在原生侧算**——上次采样的空闲/内核/
/// 用户时间与网卡字节数存在实例里，单次调用只有几个内核 API，微秒级。
/// GPU 与磁盘走 PDH 计数器（GPU Engine 利用率、PhysicalDisk 活动时间），
/// 查询句柄惰性创建、每拍共用一次 PdhCollectQueryData。
/// 没有轮询线程、没有常驻定时器：没人拉快照就是零开销（与 smtc 的
/// 「首次调用才起线程」同一个设计取向）。
class PerfMonitor {
 public:
  static PerfMonitor& Instance();

  /// 返回字段（均为 -1 表示该值本拍不可用：首拍无基线/计数器回绕/无此硬件）：
  ///   cpu      double  总 CPU 占用率 0-100
  ///   gpu      double  GPU 综合利用率 0-100（按 pid×engtype 去重求和）
  ///   disk     double  磁盘活动率 0-100（100-空闲时间，取各物理盘最大值）
  ///   memUsed  int64   物理内存已用字节
  ///   memTotal int64   物理内存总量字节
  ///   down     double  下行速率 B/s
  ///   up       double  上行速率 B/s
  flutter::EncodableMap Snapshot();

 private:
  PerfMonitor() = default;

  // ---- CPU / 网速差分状态 ----
  bool has_prev_ = false;
  unsigned long long prev_idle_ = 0;
  unsigned long long prev_kernel_ = 0;
  unsigned long long prev_user_ = 0;
  unsigned long long prev_in_octets_ = 0;
  unsigned long long prev_out_octets_ = 0;
  unsigned long long prev_tick_ms_ = 0;

  // ---- PDH（GPU / 磁盘）状态：惰性建查询，一拍一次采集 ----
  bool PdhEnsure();
  void PdhReset();
  double GpuUtilization();
  double DiskActivity();

  PDH_HQUERY pdh_query_ = nullptr;
  PDH_HCOUNTER gpu_counter_ = nullptr;
  PDH_HCOUNTER disk_counter_ = nullptr;
  bool pdh_ready_ = false;
  bool pdh_baseline_ = false;  // 速率型计数器要两次采集才有值
  int pdh_fail_streak_ = 0;    // 连续失败计数，达到阈值就重建查询

  std::mutex mutex_;
};

#endif  // RUNNER_PERF_MONITOR_H_

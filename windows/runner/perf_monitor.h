#ifndef RUNNER_PERF_MONITOR_H_
#define RUNNER_PERF_MONITOR_H_

#include <flutter/encodable_value.h>
#include <pdh.h>

#include <atomic>
#include <condition_variable>
#include <mutex>
#include <thread>

/// 系统性能快照：CPU / 内存 / GPU / 磁盘占用率与自上次调用以来的网速。
///
/// 主 UI 线程调用 [Snapshot] 仅做微秒级缓存读取；真正的内核/PDH/网卡采集
/// 在惰性启动的后台工作线程上异步刷新，避免 PDH 枚举 GPU 引擎阻塞 Win32
/// 消息队列导致鼠标卡顿。无请求超过 10 秒自动停止采集。
class PerfMonitor {
 public:
  static PerfMonitor& Instance();
  ~PerfMonitor();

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
  PerfMonitor();

  void EnsureWorker();
  void WorkerLoop();
  flutter::EncodableMap CollectOnce();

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

  std::mutex cache_mutex_;
  flutter::EncodableMap cached_;
  std::mutex wake_mutex_;
  std::condition_variable wake_cv_;
  std::atomic<bool> started_{false};
  std::atomic<bool> stop_{false};
  std::atomic<unsigned long long> last_request_ms_{0};
  std::thread worker_;
};

#endif  // RUNNER_PERF_MONITOR_H_

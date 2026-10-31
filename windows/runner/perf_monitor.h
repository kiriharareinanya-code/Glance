#ifndef RUNNER_PERF_MONITOR_H_
#define RUNNER_PERF_MONITOR_H_

#include <flutter/encodable_value.h>

#include <mutex>

/// 系统性能快照：CPU 占用率、内存用量、自上次调用以来的网速。
///
/// 「性能」磁贴每秒拉一次。**差分在原生侧算**——上次采样的空闲/内核/
/// 用户时间与网卡字节数存在实例里，单次调用只有几个内核 API，微秒级。
/// 没有轮询线程、没有常驻定时器：没人拉快照就是零开销（与 smtc 的
/// 「首次调用才起线程」同一个设计取向）。
class PerfMonitor {
 public:
  static PerfMonitor& Instance();

  /// 返回字段：
  ///   cpu      double  总 CPU 占用率 0-100；首次调用尚无差分基线，为 -1
  ///   memUsed  int64   物理内存已用字节
  ///   memTotal int64   物理内存总量字节
  ///   down     double  下行速率 B/s；首次调用或计数器回绕时为 -1
  ///   up       double  上行速率 B/s；同上
  flutter::EncodableMap Snapshot();

 private:
  PerfMonitor() = default;

  bool has_prev_ = false;
  unsigned long long prev_idle_ = 0;
  unsigned long long prev_kernel_ = 0;
  unsigned long long prev_user_ = 0;
  unsigned long long prev_in_octets_ = 0;
  unsigned long long prev_out_octets_ = 0;
  unsigned long long prev_tick_ms_ = 0;
  std::mutex mutex_;
};

#endif  // RUNNER_PERF_MONITOR_H_

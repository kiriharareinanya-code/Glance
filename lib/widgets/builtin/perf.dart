/// 内置组件：性能。
///
/// 常驻的系统性能监视：CPU 占用率、内存用量、网速上下行。每秒一次
/// MethodChannel 快照，**差分在原生侧算**（两次采样间的 CPU 时间与网卡
/// 字节数存在 PerfMonitor 实例里），Dart 侧每次只拿一个轻量 map。
///
/// 开销预算（「一切以成品的性能开销为重」）：
///   - 原生：GetSystemTimes + GlobalMemoryStatusEx + GetIfTable2，微秒级，
///     无轮询线程；没放这张卡就是零开销
///   - Dart：1Hz 定时器 + 一次通道往返 + 一次 renderWidget 局部重绘——
///     和时钟磁贴同一节奏（时钟本来就每秒重绘）
///   - 不碰磁盘；GPU 要走 PDH 计数器且名字本地化坑多，暂缓
library;

import 'package:flutter/material.dart';

import '../../native/native_bridge.dart';
import '../catalog.dart';
import '../kit.dart' show nodeColor, nodeWeight, withGaps;

/// 网速格式化：B/s → KB/s → MB/s → GB/s。负值（无差分基线/计数器回绕）
/// 显示「—」。100 以上取整、以下留 1 位小数，宽度稳定（tabular 数字）。
String perfFormatSpeed(double? bytesPerSec) {
  if (bytesPerSec == null || bytesPerSec < 0) return '—';
  if (bytesPerSec < 1024) return '${bytesPerSec.round()} B/s';
  const units = ['KB/s', 'MB/s', 'GB/s', 'TB/s'];
  var v = bytesPerSec / 1024;
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return v >= 100
      ? '${v.round()} ${units[i]}'
      : '${v.toStringAsFixed(1)} ${units[i]}';
}

/// 内存格式化：字节 → GB（1 位小数）；不足 1 GB 退回 MB（取整）。
String perfFormatMem(double bytes) {
  if (bytes < 1 << 30) return '${(bytes / (1 << 20)).round()} MB';
  return '${(bytes / (1 << 30)).toStringAsFixed(1)} GB';
}

class PerfWidget extends BuiltinController {
  PerfWidget(super.ctx);

  String? _timer;

  /// 最近一次快照。通道失败时保留旧值——监控卡抖一下「—」比整卡空白好。
  Map<String, Object?>? _last;

  @override
  void mount() {
    _tick();
    _timer = ctx.interval(_tick, 1000);
    ctx.onCleanup(() => ctx.clearTimer(_timer!));
  }

  @override
  void onSettingsChange() => _tick();

  Future<void> _tick() async {
    Map<String, Object?>? s;
    try {
      s = await NativeBridge.perfSnapshot();
    } catch (_) {
      // 通道失败（极少，比如 shutdown 竞态）：下一秒自然重试
    }
    if (s != null) _last = s;
    if (_last == null) return; // 首拍还没回来，下一秒再画
    ctx.renderWidget(Builder(builder: (context) {
      final fg = DefaultTextStyle.of(context).style.color ?? Colors.white;
      return _body(fg);
    }));
  }

  Widget _body(Color fg) {
    final s = _last!;
    final cpu = (s['cpu'] as num?)?.toDouble() ?? -1;
    final memUsed = (s['memUsed'] as num?)?.toDouble() ?? 0;
    final memTotal = (s['memTotal'] as num?)?.toDouble() ?? 0;
    final down = (s['down'] as num?)?.toDouble();
    final up = (s['up'] as num?)?.toDouble();

    // 跟"莫奈取色"联动的强调色（与时钟磁贴同一手法）
    final accent = nodeColor(ctx.themeAccent ?? '#7CC7FF');
    final narrow = ctx.size.width < 210;
    final tall = ctx.grid.rows >= 3;
    final valueSize = tall ? 17.0 : 14.5;

    Widget row(String label, Widget value) {
      return Row(children: [
        Text(label,
            style: TextStyle(
                fontSize: 11,
                fontWeight: nodeWeight(500),
                color: fg.withValues(alpha: 0.55))),
        const Spacer(),
        value,
      ]);
    }

    Widget valueText(String text, Color color, {double? size, int weight = 700}) {
      return Text(text,
          style: TextStyle(
              fontSize: size ?? valueSize,
              fontWeight: nodeWeight(weight),
              color: color,
              height: 1.1,
              fontFeatures: const [FontFeature.tabularFigures()]));
    }

    Widget bar(double frac, Color fill) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(99),
        child: SizedBox(
          height: tall ? 5.0 : 4.0,
          child: DecoratedBox(
            decoration: BoxDecoration(color: fg.withValues(alpha: 0.12)),
            child: Align(
              alignment: Alignment.centerLeft,
              child: FractionallySizedBox(
                widthFactor: frac.clamp(0.0, 1.0),
                child: DecoratedBox(
                    decoration: BoxDecoration(color: fill)),
              ),
            ),
          ),
        ),
      );
    }

    // CPU：满载提示色。常态跟强调色走（莫奈取色），≥90% 转暖红——
    // 监视卡要让人扫一眼就知道"不对劲"。
    final cpuFrac = cpu < 0 ? 0.0 : cpu / 100;
    final cpuColor = cpu >= 90 ? const Color(0xFFFF7A6B) : accent;
    final cpuRow = row('CPU',
        valueText(cpu < 0 ? '—' : '${cpu.round()}%', cpu < 0 ? fg : cpuColor));

    // 内存：窄卡只放「占用率 · 已用」，宽卡再带上总量
    final memFrac = memTotal > 0 ? memUsed / memTotal : 0.0;
    final memValue = narrow
        ? '${(memFrac * 100).round()}% · ${perfFormatMem(memUsed)}'
        : '${(memFrac * 100).round()}% · '
            '${perfFormatMem(memUsed)} / ${perfFormatMem(memTotal)}';
    final memRow = row('内存', valueText(memValue, fg, size: narrow ? 13 : null));

    final showNet = ctx.settings['net'] != false;
    final netRow = row(
        '网速',
        Row(mainAxisSize: MainAxisSize.min, children: withGaps([
          Icon(Icons.south_rounded,
              size: 14, color: fg.withValues(alpha: 0.45)),
          valueText(perfFormatSpeed(down), fg, size: 12.5, weight: 600),
          Icon(Icons.north_rounded,
              size: 14, color: fg.withValues(alpha: 0.45)),
          valueText(perfFormatSpeed(up), fg, size: 12.5, weight: 600),
        ], 5, horizontal: true)));

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: withGaps([
          cpuRow,
          bar(cpuFrac, cpuColor),
          memRow,
          bar(memFrac, accent),
          if (showNet) netRow,
        ], tall ? 12 : 9),
      ),
    );
  }
}

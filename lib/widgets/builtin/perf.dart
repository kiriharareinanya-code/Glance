/// 内置组件：性能。
///
/// 常驻的系统性能监视：CPU / 内存 / GPU / 磁盘各画一个**四分之三圆环
/// 仪表**（小标签在上、环内放图标、占用率在环下方），网速是速率不是
/// 占用率，保持文字行。每秒一次 MethodChannel 快照，**差分在原生侧算**
/// （两次采样间的 CPU 时间、网卡字节与 PDH 计数器存在 PerfMonitor 实例
/// 里），Dart 侧每次只拿一个轻量 map。
///
/// 开销预算（「一切以成品的性能开销为重」）：
///   - 原生：GetSystemTimes + GlobalMemoryStatusEx + GetIfTable2 +
///     一次 PdhCollectQueryData，微秒级，无轮询线程；没放这张卡就是
///     零开销
///   - Dart：1Hz 定时器 + 一次通道往返 + 一次 renderWidget 局部重绘——
///     和时钟磁贴同一节奏（时钟本来就每秒重绘）
///   - 常驻 PDH 查询句柄惰性创建；GPU 无硬件/驱动异常时报 -1 显示「—」
library;

import 'dart:math' as math;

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

/// 四分之三圆环：缺口朝下，进度从左下（135°）顺时针 270° 到右下（45°）。
/// 占用率文字落在缺口正下方，环内放图标——仪表的语义一眼可读。
class _GaugePainter extends CustomPainter {
  _GaugePainter({required this.frac, required this.track, required this.fill});

  final double frac;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    const start = 135 * math.pi / 180;
    const sweep = 270 * math.pi / 180;
    final stroke = size.shortestSide * 0.085;
    final radius = (size.shortestSide - stroke) / 2 - 1;
    final rect =
        Rect.fromCircle(center: size.center(Offset.zero), radius: radius);

    Paint paintOf(Color color) => Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = color;

    canvas.drawArc(rect, start, sweep, false, paintOf(track));
    final f = frac.clamp(0.0, 1.0);
    if (f > 0) {
      // 进度极小时 rounded cap 会画成一整颗圆点，看起来像"空转有数"，
      // 压到 0 就什么都不画。
      canvas.drawArc(rect, start, sweep * f, false, paintOf(fill));
    }
  }

  @override
  bool shouldRepaint(_GaugePainter old) =>
      old.frac != frac || old.track != track || old.fill != fill;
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
    final gpu = (s['gpu'] as num?)?.toDouble() ?? -1;
    final disk = (s['disk'] as num?)?.toDouble() ?? -1;
    final memUsed = (s['memUsed'] as num?)?.toDouble() ?? 0;
    final memTotal = (s['memTotal'] as num?)?.toDouble() ?? 0;
    final down = (s['down'] as num?)?.toDouble();
    final up = (s['up'] as num?)?.toDouble();

    // 跟"莫奈取色"联动的强调色（与时钟磁贴同一手法）。
    // 占用率满载转暖红——监视卡要让人扫一眼就知道"不对劲"。
    final accent = nodeColor(ctx.themeAccent ?? '#7CC7FF');
    final hot = const Color(0xFFFF7A6B);
    final narrow = ctx.size.width < 210;
    final tall = ctx.grid.rows >= 3;
    // 2x2 与 3x3 放得下 2×2 仪表阵；3x2/4x2 用一排四个
    final twoCol = narrow || tall;
    final showNet = ctx.settings['net'] != false;

    // 尺寸自适应：圆环从卡片实际可用空间里算，而不是写死——空间利用率
    // 的关键。仪表单元外壳 ≈ 标签(0.19R) + 间距4 + 环 + 间距3 + 百分比
    // (0.30R)，闭合解 R = (可用高度 - 7) / 1.49，再被宽度/上限夹住。
    // ctx.size 为 0（预览/异常环境）时兜底 80。
    final availW = math.max(80.0, ctx.size.width - 16);
    final availH = math.max(80.0, ctx.size.height - 12);
    final netChrome = showNet ? 16.0 + 6 : 0.0; // 网速行 + 与仪表的间距
    double ring;
    if (twoCol) {
      ring = ((availH - netChrome - 6) / 2 - 7) / 1.49;
      ring = math.min(ring, (availW - 12) / 2);
    } else {
      ring = math.min((availH - netChrome - 7) / 1.49, (availW - 24) / 4);
    }
    ring = ring.clamp(40.0, 140.0);
    final labelSize = (ring * 0.19).clamp(9.5, 13.0);
    final pctSize = (ring * 0.30).clamp(12.0, 28.0);
    final iconScale = 0.34;

    // ---- 圆环仪表单元：小标签在上、四分之三环内放图标、占用率在下 ----
    Widget gauge(String label, IconData icon, double pct, Color color) {
      return Column(mainAxisSize: MainAxisSize.min, children: [
        Text(label,
            style: TextStyle(
                fontSize: labelSize,
                fontWeight: nodeWeight(500),
                color: fg.withValues(alpha: 0.55))),
        const SizedBox(height: 2),
        SizedBox(
          width: ring,
          height: ring,
          child: Stack(alignment: Alignment.center, children: [
            CustomPaint(
              size: Size.square(ring),
              painter: _GaugePainter(
                frac: pct < 0 ? 0 : pct / 100,
                track: fg.withValues(alpha: 0.12),
                fill: color,
              ),
            ),
            Icon(icon, size: ring * iconScale, color: fg.withValues(alpha: 0.55)),
          ]),
        ),
        const SizedBox(height: 2),
        Text(pct < 0 ? '—' : '${pct.round()}%',
            style: TextStyle(
                fontSize: pctSize,
                fontWeight: nodeWeight(800),
                color: pct < 0 ? fg.withValues(alpha: 0.6) : color,
                height: 1.0,
                fontFeatures: const [FontFeature.tabularFigures()])),
      ]);
    }

    // ---- 网速行（速率不是占用率，不做圆环）----
    Widget netRow = Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(Icons.south_rounded, size: 13, color: fg.withValues(alpha: 0.45)),
      Text(perfFormatSpeed(down),
          style: TextStyle(
              fontSize: 12,
              fontWeight: nodeWeight(600),
              color: fg,
              fontFeatures: const [FontFeature.tabularFigures()])),
      const SizedBox(width: 8),
      Icon(Icons.north_rounded, size: 13, color: fg.withValues(alpha: 0.45)),
      Text(perfFormatSpeed(up),
          style: TextStyle(
              fontSize: 12,
              fontWeight: nodeWeight(600),
              color: fg,
              fontFeatures: const [FontFeature.tabularFigures()])),
    ]);

    // ---- 排版：CPU / 内存 / GPU / 磁盘四个仪表 + 网速 ----
    final gauges = [
      gauge('CPU', Icons.memory_rounded, cpu, cpu >= 90 ? hot : accent),
      gauge('内存', Icons.dns_rounded,
          memTotal > 0 ? memUsed / memTotal * 100 : -1, accent),
      gauge('GPU', Icons.developer_board_rounded, gpu,
          gpu >= 90 ? hot : accent),
      gauge('磁盘', Icons.storage_rounded, disk, disk >= 90 ? hot : accent),
    ];
    Widget grid = twoCol
        ? Column(mainAxisSize: MainAxisSize.min, children: [
            Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [gauges[0], gauges[1]]),
            const SizedBox(height: 6),
            Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [gauges[2], gauges[3]]),
          ])
        : Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: gauges);

    final children = <Widget>[grid];
    if (showNet) {
      children.add(Center(child: netRow));
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: withGaps(children, 6),
        ),
      ),
    );
  }
}

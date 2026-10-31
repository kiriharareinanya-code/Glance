/// 内置组件：性能。
///
/// 常驻的系统性能监视：CPU / 内存 / GPU / 磁盘各画一个**四分之三圆环
/// 仪表**（环内放语义图标，占用率数字嵌在环底缺口里），网速是速率不是
/// 占用率，保持文字行。每秒一次 MethodChannel 快照，**差分在原生侧算**
/// （两次采样间的 CPU 时间、网卡字节与 PDH 计数器存在 PerfMonitor 实例
/// 里），Dart 侧每次只拿一个轻量 map。
///
/// 空间策略：环径从卡片实际可用空间反解（高、宽两个约束取小），数字嵌
/// 进缺口后仪表单元就是一个正方形，2×2 阵列基本铺满卡片。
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
/// 占用率数字落在缺口正中（缺口 45°-135°，数字四角只要不出内圈或探进
/// 弧段就不会压线），环内放图标。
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

/// 显卡图标：PCIe 挡板 + 卡身 + 风扇环 + 散热孔（evenodd 挖洞）。
/// Material 没有现成的显卡图标——developer_board 是芯片、developer_board
/// 旁边那圈引脚容易跟 CPU 混，自己画一个 24×24 填充型的。
class _GpuIconPainter extends CustomPainter {
  _GpuIconPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()..fillType = PathFillType.evenOdd;
    // 挡板（左侧竖条，上沿高出卡身一截）
    path.addRect(const Rect.fromLTWH(2.5, 4, 2.5, 13.5));
    // 卡身（圆角矩形）
    path.addRRect(RRect.fromRectAndRadius(
        const Rect.fromLTWH(6, 7, 16, 10), const Radius.circular(1.5)));
    // 风扇（环：外圈内圈各一 oval，evenodd 挖出环形）
    path.addOval(Rect.fromCircle(
        center: const Offset(11.5, 12), radius: 3));
    path.addOval(Rect.fromCircle(
        center: const Offset(11.5, 12), radius: 1.3));
    // 散热孔
    path.addRect(const Rect.fromLTWH(15.5, 9.3, 5, 1.5));
    path.addRect(const Rect.fromLTWH(15.5, 12.2, 5, 1.5));

    canvas.save();
    canvas.scale(size.shortestSide / 24);
    canvas.drawPath(path, Paint()..color = color);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GpuIconPainter old) => old.color != color;
}

class PerfWidget extends BuiltinController {
  PerfWidget(super.ctx);

  String? _timer;

  /// 最近一次快照。通道失败时保留旧值——监控卡抖一下「—」比整卡空白好。
  /// mount 时先垫一份全 -1 的占位快照：首拍数据回来前就有一帧可画
  /// （组件库预览图也因此不是空卡），首拍到达后自然被真数据替换。
  Map<String, Object?>? _last = const {
    'cpu': -1.0,
    'gpu': -1.0,
    'disk': -1.0,
    'memUsed': 0.0,
    'memTotal': 0.0,
    'down': -1.0,
    'up': -1.0,
  };

  @override
  void mount() {
    _draw();
    _timer = ctx.interval(_tick, 1000);
    ctx.onCleanup(() => ctx.clearTimer(_timer!));
  }

  @override
  void onSettingsChange() => _draw();

  Future<void> _tick() async {
    Map<String, Object?>? s;
    try {
      s = await NativeBridge.perfSnapshot();
    } catch (_) {
      // 通道失败（极少，比如 shutdown 竞态）：下一秒自然重试
    }
    if (s != null) _last = s;
    _draw();
  }

  void _draw() {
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

    // 环径自适应：数字嵌进缺口后，仪表单元就是一个正方形，高、宽两个
    // 约束取小，尽量铺满卡片。ctx.size 为 0（预览/异常环境）兜底 80。
    final availW = math.max(80.0, ctx.size.width - 16);
    final availH = math.max(80.0, ctx.size.height - 12);
    final netChrome = showNet ? 16.0 + 6 : 0.0; // 网速行 + 与仪表的间距
    double ring;
    if (twoCol) {
      ring = math.min((availH - netChrome - 6) / 2, (availW - 12) / 2);
    } else {
      ring = math.min(availH - netChrome - 6, (availW - 24) / 4);
    }
    ring = ring.clamp(40.0, 150.0);

    // ---- 圆环仪表单元：图标在环心偏上，占用率嵌在底部缺口 ----
    // [icon] 按环径自绘（Material 字体图标或自绘路径都行）。
    Widget gauge(Widget Function(double iconSize) icon, double pct,
        Color color) {
      return SizedBox(
        width: ring,
        height: ring,
        child: Stack(children: [
          Positioned.fill(
            child: CustomPaint(
              painter: _GaugePainter(
                frac: pct < 0 ? 0 : pct / 100,
                track: fg.withValues(alpha: 0.12),
                fill: color,
              ),
            ),
          ),
          Align(
            alignment: const Alignment(0, -0.15),
            child: icon(ring * 0.32),
          ),
          Align(
            alignment: const Alignment(0, 0.64),
            child: Text(
              pct < 0 ? '—' : '${pct.round()}%',
              style: TextStyle(
                  fontSize: (ring * 0.22).clamp(11.0, 32.0),
                  fontWeight: nodeWeight(800),
                  color: pct < 0 ? fg.withValues(alpha: 0.6) : color,
                  height: 1.0,
                  fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
        ]),
      );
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
    // spaceBetween：圆环往左右两边贴（用户指定），中间留白。
    final iconColor = fg.withValues(alpha: 0.55);
    final gauges = [
      gauge((s) => Icon(Icons.memory_rounded, size: s, color: iconColor),
          cpu, cpu >= 90 ? hot : accent),
      gauge(
          (s) => Icon(Icons.dns_rounded, size: s, color: iconColor),
          memTotal > 0 ? memUsed / memTotal * 100 : -1,
          accent),
      gauge(
          (s) =>
              CustomPaint(size: Size.square(s), painter: _GpuIconPainter(color: iconColor)),
          gpu,
          gpu >= 90 ? hot : accent),
      gauge((s) => Icon(Icons.storage_rounded, size: s, color: iconColor),
          disk, disk >= 90 ? hot : accent),
    ];
    Widget grid = twoCol
        ? Column(mainAxisSize: MainAxisSize.min, children: [
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [gauges[0], gauges[1]]),
            const SizedBox(height: 6),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [gauges[2], gauges[3]]),
          ])
        : Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,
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

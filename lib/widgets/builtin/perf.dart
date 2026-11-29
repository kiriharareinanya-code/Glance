/// 内置组件：性能。
///
/// 常驻的系统性能监视：CPU / 内存 / GPU / 磁盘各画一个**四分之三圆环
/// 仪表**（环心展示醒目百分比、上方可选语义图标、底部缺口嵌中文/英文标签），
/// 底部配网速胶囊栏与高卡片内存容量明细。每秒一次 MethodChannel 快照，
/// **差分在原生侧算**，Dart 侧仅做轻量布局与圆环平滑过渡。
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
class _GaugePainter extends CustomPainter {
  _GaugePainter({required this.frac, required this.track, required this.fill});

  final double frac;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    const start = 135 * math.pi / 180;
    const sweep = 270 * math.pi / 180;
    final stroke = (size.shortestSide * 0.095).clamp(3.0, 12.0);
    final radius = (size.shortestSide - stroke) / 2 - 1;
    if (radius <= 0) return;
    final rect =
        Rect.fromCircle(center: size.center(Offset.zero), radius: radius);

    Paint paintOf(Color color) => Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = color;

    canvas.drawArc(rect, start, sweep, false, paintOf(track));
    final f = frac.clamp(0.0, 1.0);
    if (f > 0.004) {
      // 进度极小时 rounded cap 会画成一整颗圆点，压到极小时跳过绘制
      canvas.drawArc(rect, start, sweep * f, false, paintOf(fill));
    }
  }

  @override
  bool shouldRepaint(_GaugePainter old) =>
      old.frac != frac || old.track != track || old.fill != fill;
}

/// 带平滑插值的仪表单元。
class _PerfGauge extends StatelessWidget {
  const _PerfGauge({
    super.key,
    required this.ring,
    required this.label,
    required this.pct,
    required this.color,
    required this.fg,
    required this.animate,
    required this.iconBuilder,
  });

  final double ring;
  final String label;
  final double pct;
  final Color color;
  final Color fg;
  final bool animate;
  final Widget Function(double iconSize) iconBuilder;

  @override
  Widget build(BuildContext context) {
    final targetFrac =
        pct < 0 ? 0.0 : (pct.round() / 100.0).clamp(0.0, 1.0);
    final showIcon = ring >= 62;
    final pctFontSize = (ring * (showIcon ? 0.23 : 0.25)).clamp(11.0, 28.0);
    final labelFontSize = (ring * 0.165).clamp(9.0, 13.0);

    return SizedBox(
      width: ring,
      height: ring,
      child: Stack(
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0.0, end: targetFrac),
                duration:
                    animate ? const Duration(milliseconds: 360) : Duration.zero,
                curve: const Cubic(0.05, 0.7, 0.1, 1.0),
                builder: (context, frac, _) => CustomPaint(
                  painter: _GaugePainter(
                    frac: frac,
                    track: fg.withValues(alpha: 0.11),
                    fill: color,
                  ),
                ),
              ),
            ),
          ),
          if (showIcon)
            Align(
              alignment: const Alignment(0, -0.46),
              child: iconBuilder(ring * 0.22),
            ),
          Align(
            alignment: Alignment(0, showIcon ? 0.04 : -0.04),
            child: Text(
              pct < 0 ? '—' : '${pct.round()}%',
              style: TextStyle(
                fontSize: pctFontSize,
                fontWeight: nodeWeight(800),
                color: pct < 0 ? fg.withValues(alpha: 0.5) : color,
                height: 1.0,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          Align(
            alignment: const Alignment(0, 0.80),
            child: Text(
              label,
              style: TextStyle(
                fontSize: labelFontSize,
                fontWeight: FontWeight.w600,
                color: fg.withValues(alpha: 0.56),
                height: 1.0,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 显卡图标：PCIe 挡板 + 卡身 + 风扇环 + 散热孔（evenodd 挖洞）。
class _GpuIconPainter extends CustomPainter {
  _GpuIconPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()..fillType = PathFillType.evenOdd;
    path.addRect(const Rect.fromLTWH(2.5, 4, 2.5, 13.5));
    path.addRRect(RRect.fromRectAndRadius(
        const Rect.fromLTWH(6, 7, 16, 10), const Radius.circular(1.5)));
    path.addOval(Rect.fromCircle(center: const Offset(11.5, 12), radius: 3));
    path.addOval(
        Rect.fromCircle(center: const Offset(11.5, 12), radius: 1.3));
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
  Record? _lastSig;
  double _animCpu = -1;
  double _animMem = -1;
  double _animGpu = -1;
  double _animDisk = -1;

  static bool _shouldAnimate(double prev, double next) =>
      next >= 0 && (prev < 0 || (next - prev).abs() >= 3.0);

  /// 最近一次快照。通道失败时保留旧值。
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
    _timer = ctx.interval(_tick, 2000);
    ctx.onCleanup(() => ctx.clearTimer(_timer!));
  }

  @override
  void onSettingsChange() {
    _lastSig = null;
    _draw();
  }

  @override
  void onThemeChange() => _draw();

  Future<void> _tick() async {
    Map<String, Object?>? s;
    try {
      s = await NativeBridge.perfSnapshot();
    } catch (_) {
      // 通道失败时下一轮自然重试
    }
    if (s != null) _last = s;
    _draw();
  }

  void _draw() {
    final s = _last!;
    final cpu = (s['cpu'] as num?)?.toDouble() ?? -1;
    final gpu = (s['gpu'] as num?)?.toDouble() ?? -1;
    final disk = (s['disk'] as num?)?.toDouble() ?? -1;
    final memUsed = (s['memUsed'] as num?)?.toDouble() ?? 0;
    final memTotal = (s['memTotal'] as num?)?.toDouble() ?? 0;
    final memPct = memTotal > 0 ? (memUsed / memTotal * 100) : -1.0;
    final down = (s['down'] as num?)?.toDouble();
    final up = (s['up'] as num?)?.toDouble();
    final showNet = ctx.settings['net'] != false;

    final sig = (
      cpu.round(),
      gpu.round(),
      disk.round(),
      memPct.round(),
      perfFormatMem(memUsed),
      perfFormatMem(memTotal),
      showNet ? perfFormatSpeed(down) : '',
      showNet ? perfFormatSpeed(up) : '',
      ctx.themeAccent,
      ctx.size,
      ctx.animate,
    );
    if (sig == _lastSig) return;
    _lastSig = sig;

    final animCpu = ctx.animate && _shouldAnimate(_animCpu, cpu);
    final animMem = ctx.animate && _shouldAnimate(_animMem, memPct);
    final animGpu = ctx.animate && _shouldAnimate(_animGpu, gpu);
    final animDisk = ctx.animate && _shouldAnimate(_animDisk, disk);
    if (animCpu || (_animCpu < 0 && cpu >= 0)) _animCpu = cpu;
    if (animMem || (_animMem < 0 && memPct >= 0)) _animMem = memPct;
    if (animGpu || (_animGpu < 0 && gpu >= 0)) _animGpu = gpu;
    if (animDisk || (_animDisk < 0 && disk >= 0)) _animDisk = disk;

    ctx.renderWidget(Builder(builder: (context) {
      final fg = DefaultTextStyle.of(context).style.color ?? Colors.white;
      return _body(fg, animCpu, animMem, animGpu, animDisk);
    }));
  }

  static Color _loadColor(double pct, Color accent, Color fg) {
    if (pct < 0) return fg.withValues(alpha: 0.45);
    if (pct >= 90) return const Color(0xFFFF7A6B);
    if (pct >= 70) return const Color(0xFFFFB74D);
    return accent;
  }

  Widget _body(
    Color fg,
    bool animCpu,
    bool animMem,
    bool animGpu,
    bool animDisk,
  ) {
    final s = _last!;
    final cpu = (s['cpu'] as num?)?.toDouble() ?? -1;
    final gpu = (s['gpu'] as num?)?.toDouble() ?? -1;
    final disk = (s['disk'] as num?)?.toDouble() ?? -1;
    final memUsed = (s['memUsed'] as num?)?.toDouble() ?? 0;
    final memTotal = (s['memTotal'] as num?)?.toDouble() ?? 0;
    final memPct = memTotal > 0 ? (memUsed / memTotal * 100) : -1.0;
    final down = (s['down'] as num?)?.toDouble();
    final up = (s['up'] as num?)?.toDouble();

    final accent = nodeColor(ctx.themeAccent ?? '#7CC7FF');
    final showNet = ctx.settings['net'] != false;

    return LayoutBuilder(
      builder: (context, constraints) {
        final rawW = constraints.hasBoundedWidth && constraints.maxWidth > 0
            ? constraints.maxWidth
            : (ctx.size.width > 0 ? ctx.size.width : 240.0);
        final rawH = constraints.hasBoundedHeight && constraints.maxHeight > 0
            ? constraints.maxHeight
            : (ctx.size.height > 0 ? ctx.size.height : 160.0);

        final isWide = rawW >= 230 && rawH < rawW * 0.82;
        final showMemDetail = rawH >= 220 && memTotal > 0;

        final availW = math.max(80.0, rawW - 4);
        final availH = math.max(80.0, rawH - 4);
        final netChrome = showNet ? 28.0 : 0.0;
        final memChrome = showMemDetail ? 20.0 : 0.0;
        final gridH = math.max(44.0, availH - netChrome - memChrome);

        final double ring = (isWide
                ? math.min(gridH - 2, (availW - 24) / 4)
                : math.min((gridH - 8) / 2, (availW - 12) / 2))
            .clamp(38.0, 148.0);

        final iconColor = fg.withValues(alpha: 0.46);
        final gauges = [
          _PerfGauge(
            key: const ValueKey('CPU'),
            ring: ring,
            label: 'CPU',
            pct: cpu,
            color: _loadColor(cpu, accent, fg),
            fg: fg,
            animate: animCpu,
            iconBuilder: (sz) =>
                Icon(Icons.memory_rounded, size: sz, color: iconColor),
          ),
          _PerfGauge(
            key: const ValueKey('内存'),
            ring: ring,
            label: '内存',
            pct: memPct,
            color: _loadColor(memPct, accent, fg),
            fg: fg,
            animate: animMem,
            iconBuilder: (sz) =>
                Icon(Icons.view_module_rounded, size: sz, color: iconColor),
          ),
          _PerfGauge(
            key: const ValueKey('GPU'),
            ring: ring,
            label: 'GPU',
            pct: gpu,
            color: _loadColor(gpu, accent, fg),
            fg: fg,
            animate: animGpu,
            iconBuilder: (sz) => CustomPaint(
              size: Size.square(sz),
              painter: _GpuIconPainter(color: iconColor),
            ),
          ),
          _PerfGauge(
            key: const ValueKey('磁盘'),
            ring: ring,
            label: '磁盘',
            pct: disk,
            color: _loadColor(disk, accent, fg),
            fg: fg,
            animate: animDisk,
            iconBuilder: (sz) =>
                Icon(Icons.storage_rounded, size: sz, color: iconColor),
          ),
        ];

        final Widget grid = isWide
            ? Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: gauges,
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [gauges[0], gauges[1]],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [gauges[2], gauges[3]],
                  ),
                ],
              );

        final children = <Widget>[grid];

        if (showMemDetail) {
          children.add(
            Text(
              '内存 ${perfFormatMem(memUsed)} / ${perfFormatMem(memTotal)}',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: fg.withValues(alpha: 0.52),
                height: 1.0,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          );
        }

        if (showNet) {
          children.add(
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: BoxDecoration(
                color: fg.withValues(alpha: 0.07),
                borderRadius: BorderRadius.circular(999),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.south_rounded, size: 12, color: accent),
                    const SizedBox(width: 2),
                    Text(
                      perfFormatSpeed(down),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: nodeWeight(600),
                        color: fg,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Icon(
                      Icons.north_rounded,
                      size: 12,
                      color: fg.withValues(alpha: 0.48),
                    ),
                    const SizedBox(width: 2),
                    Text(
                      perfFormatSpeed(up),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: nodeWeight(600),
                        color: fg,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: withGaps(children, 6),
            ),
          ),
        );
      },
    );
  }
}

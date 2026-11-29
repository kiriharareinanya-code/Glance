/// 自研 GPU GLSL 液态玻璃（Liquid Glass）背景渲染器。
///
/// 通过 [shaders/liquid_glass.frag] 在片段着色器内一次完成：
///   1. 圆角 SDF 抗锯齿轮廓与边缘厚玻璃凸透镜折射 + 轻微棱镜色散；
///   2. 基于多层域扭曲 fBM 的内部流体自然流动与焦散柔光；
///   3. 菲涅尔玻璃倒角高光与莫奈底色融合。
///
/// 由外部 `TickerMode`（桌面遮挡时自动冻结）与全局 `animations` 开关控制帧驱动，
/// 遮挡或关闭动画时零 GPU 刷新开销。
library;

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../core/logger.dart';
import 'wallpaper.dart';

class LiquidGlassBackground extends StatefulWidget {
  const LiquidGlassBackground({
    super.key,
    required this.image,
    this.sharpImage,
    required this.width,
    required this.height,
    required this.radius,
    required this.cardOrigin,
    required this.tintColor,
    required this.bright,
    required this.animate,
    required this.flowAngleDeg,
    this.originListenable,
  });

  final ui.Image image;
  final ui.Image? sharpImage;
  final double width;
  final double height;
  final double radius;
  final Offset cardOrigin;
  final Color tintColor;
  final bool bright;
  final bool animate;
  final double flowAngleDeg;
  final ValueListenable<Offset>? originListenable;

  static ui.FragmentProgram? _program;
  static Future<void>? _loading;
  static final ValueNotifier<int> programRevision = ValueNotifier<int>(0);

  static void ensureLoaded() {
    if (_program != null || _loading != null) return;
    _loading = ui.FragmentProgram.fromAsset('shaders/liquid_glass.frag')
        .then((program) {
      _program = program;
      programRevision.value++;
    }).catchError((Object e) {
      Log.w('liquid', '液态玻璃着色器加载失败，将使用静态贴图兜底: $e');
    });
  }

  @override
  State<LiquidGlassBackground> createState() => _LiquidGlassBackgroundState();
}

class _LiquidGlassBackgroundState extends State<LiquidGlassBackground>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final ValueNotifier<double> _time = ValueNotifier<double>(0.0);
  double _lastEmitSec = -1.0;
  ui.FragmentShader? _shader;
  late Listenable _repaint;

  @override
  void initState() {
    super.initState();
    LiquidGlassBackground.ensureLoaded();
    LiquidGlassBackground.programRevision.addListener(_onProgramLoaded);
    _initShader();
    _rebuildRepaintListenable();
    _ticker = createTicker((elapsed) {
      final nowSec = elapsed.inMicroseconds / 1000000.0;
      if (_lastEmitSec < 0 || nowSec < _lastEmitSec || nowSec - _lastEmitSec >= 0.033) {
        _lastEmitSec = nowSec;
        _time.value = nowSec;
      }
    });
    if (widget.animate) {
      _ticker.start();
    }
  }

  void _onProgramLoaded() {
    if (!mounted) return;
    _initShader();
    setState(() {});
  }

  void _initShader() {
    if (_shader != null) return;
    final prog = LiquidGlassBackground._program;
    if (prog != null) {
      _shader = prog.fragmentShader();
    }
  }

  void _rebuildRepaintListenable() {
    final origin = widget.originListenable;
    _repaint = origin == null ? _time : Listenable.merge([_time, origin]);
  }

  @override
  void didUpdateWidget(covariant LiquidGlassBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.originListenable != widget.originListenable) {
      _rebuildRepaintListenable();
    }
    if (widget.animate != oldWidget.animate) {
      if (widget.animate) {
        if (!_ticker.isActive) _ticker.start();
      } else {
        _ticker.stop();
      }
    }
  }

  @override
  void dispose() {
    LiquidGlassBackground.programRevision.removeListener(_onProgramLoaded);
    _ticker.dispose();
    _time.dispose();
    _shader?.dispose();
    _shader = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox(
        width: widget.width,
        height: widget.height,
        child: CustomPaint(
          painter: _LiquidGlassPainter(
            shader: _shader,
            image: widget.image,
            sharpImage: widget.sharpImage,
            radius: widget.radius,
            cardOrigin: widget.cardOrigin,
            originListenable: widget.originListenable,
            tintColor: widget.tintColor,
            bright: widget.bright,
            flowAngleDeg: widget.flowAngleDeg,
            time: _time,
            repaint: _repaint,
          ),
        ),
      ),
    );
  }
}

class _LiquidGlassPainter extends CustomPainter {
  _LiquidGlassPainter({
    required this.shader,
    required this.image,
    required this.sharpImage,
    required this.radius,
    required this.cardOrigin,
    required this.originListenable,
    required this.tintColor,
    required this.bright,
    required this.flowAngleDeg,
    required this.time,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final ui.FragmentShader? shader;
  final ui.Image image;
  final ui.Image? sharpImage;
  final double radius;
  final Offset cardOrigin;
  final ValueListenable<Offset>? originListenable;
  final Color tintColor;
  final bool bright;
  final double flowAngleDeg;
  final ValueNotifier<double> time;

  @override
  void paint(Canvas canvas, Size size) {
    final origin = originListenable?.value ?? cardOrigin;
    final fs = shader;
    if (fs == null) {
      _paintFallback(canvas, size, origin);
      return;
    }

    final k = Wallpaper.scale;
    final logical = Wallpaper.imageLogicalSize;
    final wallW = !logical.isEmpty ? logical.width : image.width / k;
    final wallH = !logical.isEmpty ? logical.height : image.height / k;
    final sharpImg = sharpImage ?? image;
    fs
      ..setFloat(0, size.width)
      ..setFloat(1, size.height)
      ..setFloat(2, origin.dx)
      ..setFloat(3, origin.dy)
      ..setFloat(4, wallW)
      ..setFloat(5, wallH)
      ..setFloat(6, radius)
      ..setFloat(7, time.value)
      ..setFloat(8, tintColor.r)
      ..setFloat(9, tintColor.g)
      ..setFloat(10, tintColor.b)
      ..setFloat(11, tintColor.a)
      ..setFloat(12, bright ? 1.0 : 0.0)
      ..setFloat(13, flowAngleDeg * math.pi / 180.0)
      ..setFloat(14, sharpImg.width.toDouble())
      ..setFloat(15, sharpImg.height.toDouble())
      ..setFloat(16, image.width.toDouble())
      ..setFloat(17, image.height.toDouble())
      ..setImageSampler(0, image)
      ..setImageSampler(1, sharpImg);

    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = fs
        ..filterQuality = FilterQuality.medium,
    );
  }

  void _paintFallback(Canvas canvas, Size size, Offset origin) {
    final rrect =
        RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    if (radius > 0) {
      canvas.save();
      canvas.clipRRect(rrect);
    }
    final k = Wallpaper.scale;
    final full =
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
    final src = Rect.fromLTWH(
      origin.dx * k,
      origin.dy * k,
      size.width * k,
      size.height * k,
    ).intersect(full);
    if (!src.isEmpty) {
      final dst = Rect.fromLTWH(
        src.left / k - origin.dx,
        src.top / k - origin.dy,
        src.width / k,
        src.height / k,
      );
      canvas.drawImageRect(
        image,
        src,
        dst,
        Paint()..filterQuality = FilterQuality.medium,
      );
    }
    canvas.drawRect(Offset.zero & size, Paint()..color = tintColor);
    if (radius > 0) {
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_LiquidGlassPainter old) =>
      old.shader != shader ||
      old.image != image ||
      old.sharpImage != sharpImage ||
      old.radius != radius ||
      old.cardOrigin != cardOrigin ||
      old.originListenable != originListenable ||
      old.tintColor != tintColor ||
      old.bright != bright ||
      old.flowAngleDeg != flowAngleDeg;
}

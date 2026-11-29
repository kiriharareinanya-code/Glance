/// 数字纵滚淡入过渡（Odometer Roll + Cross-fade）。
///
/// 在透明毛玻璃 / 云母卡片上摒弃硬生生的中线切割翻页，改用 Pixel / iOS
/// 锁屏同款「逐位纵向轻滚 + 交叉淡入 + 轻微缩放」：旧数字向上轻推微缩淡出，
/// 新数字从下方柔和滚入放大就位，全程无裁剪、无黑块、无中线错位。
library;

import 'package:flutter/material.dart';

/// 一次数字滚动切换的时长（320ms 配合非对称 Emphasized 曲线，秒针连续跳动也不拥堵）。
const Duration kFlipDuration = Duration(milliseconds: 320);

const Curve _kExitCurve = Cubic(0.3, 0.0, 0.8, 0.15);
const Curve _kEnterCurve = Cubic(0.05, 0.7, 0.1, 1.0);

/// 值变化时做纵向滚动 + 交叉淡入缩放过渡。
class FlipTransition extends StatefulWidget {
  const FlipTransition({
    super.key,
    required this.value,
    required this.textBuilder,
    this.animate = true,
    this.duration = kFlipDuration,
  });

  final String value;
  final Widget Function(String value) textBuilder;

  /// 跟随全局"动画效果"开关：关掉时直接换值，不做过渡。
  final bool animate;
  final Duration duration;

  @override
  State<FlipTransition> createState() => _FlipTransitionState();
}

class _FlipTransitionState extends State<FlipTransition>
    with SingleTickerProviderStateMixin {
  late AnimationController _ac;
  late String _shown;

  /// 正在退场的旧值。null 表示处于静止态。
  String? _prev;

  @override
  void initState() {
    super.initState();
    _shown = widget.value;
    _ac = AnimationController(vsync: this, duration: widget.duration)
      ..addStatusListener((s) {
        if (s == AnimationStatus.completed && mounted) {
          setState(() => _prev = null);
        }
      });
  }

  @override
  void didUpdateWidget(FlipTransition old) {
    super.didUpdateWidget(old);
    if (!widget.animate) {
      _ac.stop();
      _prev = null;
      _shown = widget.value;
      return;
    }
    if (widget.value == old.value) return;
    _prev = _shown;
    _shown = widget.value;
    _ac
      ..duration = widget.duration
      ..forward(from: 0);
  }

  @override
  void dispose() {
    _ac.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final prev = _prev;
    if (!widget.animate || prev == null || prev == _shown) {
      return widget.textBuilder(_shown);
    }

    final oldText = widget.textBuilder(prev);
    final newText = widget.textBuilder(_shown);

    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _ac,
        builder: (context, _) {
          final raw = _ac.value;
          final tOut = _kExitCurve.transform(raw);
          final tIn = _kEnterCurve.transform(raw);
          final outOpacity = (1.0 - tOut * 1.25).clamp(0.0, 1.0);
          final inOpacity = ((tIn - 0.05) / 0.95).clamp(0.0, 1.0);

          return Stack(
            alignment: Alignment.center,
            clipBehavior: Clip.none,
            children: [
              Opacity(opacity: 0, child: newText),
              if (outOpacity > 0.001)
                FractionalTranslation(
                  translation: Offset(0, -0.42 * tOut),
                  child: Transform.scale(
                    scale: 1.0 - 0.10 * tOut,
                    child: Opacity(opacity: outOpacity, child: oldText),
                  ),
                ),
              if (inOpacity > 0.001)
                FractionalTranslation(
                  translation: Offset(0, 0.42 * (1.0 - tIn)),
                  child: Transform.scale(
                    scale: 0.90 + 0.10 * tIn,
                    child: Opacity(opacity: inOpacity, child: newText),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

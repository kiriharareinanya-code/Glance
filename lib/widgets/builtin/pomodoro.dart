/// 内置组件：番茄钟。
///
/// 专注 / 短休息 / 长休息三阶段循环计时器（每 4 轮专注触发一次长休）。
/// 暂停状态下零后台定时器；开始计时后以目标结束时间戳作校准，避免 timer 漂移；
/// 今日完成的番茄数按日期记入本地存储。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../catalog.dart';
import '../kit.dart' show HoverIconBtn, TapFeedback, nodeColor, nodeWeight;

enum PomodoroPhase { focus, shortBreak, longBreak }

extension PomodoroPhaseLabel on PomodoroPhase {
  String get label => switch (this) {
        PomodoroPhase.focus => '专注',
        PomodoroPhase.shortBreak => '短休息',
        PomodoroPhase.longBreak => '长休息',
      };
}

/// 将剩余秒数格式化为 `MM:SS`。
String pomodoroFormatClock(int totalSeconds) {
  final safe = totalSeconds < 0 ? 0 : totalSeconds;
  final m = safe ~/ 60;
  final s = safe % 60;
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

class _PomodoroRingPainter extends CustomPainter {
  _PomodoroRingPainter({
    required this.frac,
    required this.track,
    required this.fill,
  });

  final double frac;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = (size.shortestSide * 0.085).clamp(3.5, 9.0);
    final radius = (size.shortestSide - stroke) / 2 - 1;
    if (radius <= 0) return;
    final rect =
        Rect.fromCircle(center: size.center(Offset.zero), radius: radius);

    final trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = track;
    canvas.drawCircle(size.center(Offset.zero), radius, trackPaint);

    final f = frac.clamp(0.0, 1.0);
    if (f > 0.002) {
      final arcPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..color = fill;
      canvas.drawArc(rect, -math.pi / 2, math.pi * 2 * f, false, arcPaint);
    }
  }

  @override
  bool shouldRepaint(_PomodoroRingPainter old) =>
      old.frac != frac || old.track != track || old.fill != fill;
}

class PomodoroWidget extends BuiltinController {
  PomodoroWidget(super.ctx, {DateTime Function()? now})
      : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  String? _timer;

  PomodoroPhase _phase = PomodoroPhase.focus;
  bool _running = false;
  DateTime? _endAt;
  late int _remainingSec = _phaseSeconds(_phase);
  int _completedToday = 0;
  String _statsDate = '';

  static const _font = 'TsukushiBMaru';

  static String _dayKey(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  int _phaseSeconds(PomodoroPhase phase) {
    final focusMin = ((ctx.settings['focusMin'] as num?)?.toInt() ?? 25).clamp(1, 120);
    final shortMin = ((ctx.settings['shortBreakMin'] as num?)?.toInt() ?? 5).clamp(1, 60);
    final longMin = ((ctx.settings['longBreakMin'] as num?)?.toInt() ?? 15).clamp(1, 90);
    return switch (phase) {
      PomodoroPhase.focus => focusMin * 60,
      PomodoroPhase.shortBreak => shortMin * 60,
      PomodoroPhase.longBreak => longMin * 60,
    };
  }

  @override
  void mount() {
    _loadStats();
    _remainingSec = _phaseSeconds(_phase);
    ctx.onCleanup(_stopTimer);
    draw();
  }

  @override
  void onSettingsChange() {
    if (!_running) {
      _remainingSec = _phaseSeconds(_phase);
    }
    draw();
  }

  @override
  void onThemeChange() => draw();

  void _loadStats() {
    final today = _dayKey(_now());
    _statsDate = today;
    final saved = ctx.storageGetLocal('stats', null);
    if (saved is Map && saved['date'] == today) {
      _completedToday = (saved['count'] as num?)?.toInt() ?? 0;
    } else {
      _completedToday = 0;
    }
  }

  void _saveStats() {
    final today = _dayKey(_now());
    if (_statsDate != today) {
      _statsDate = today;
      _completedToday = 0;
    }
    ctx.storageSetLocal('stats', {'date': today, 'count': _completedToday});
  }

  void _stopTimer() {
    if (_timer != null) {
      ctx.clearTimer(_timer!);
      _timer = null;
    }
    _running = false;
    _endAt = null;
  }

  void toggleRun() {
    if (_running) {
      if (_endAt != null) {
        final left = _endAt!.difference(_now()).inSeconds;
        _remainingSec = left > 0 ? left : 0;
      }
      _stopTimer();
      draw();
      return;
    }
    if (_remainingSec <= 0) {
      _remainingSec = _phaseSeconds(_phase);
    }
    _running = true;
    _endAt = _now().add(Duration(seconds: _remainingSec));
    _timer ??= ctx.interval(_tick, 1000);
    draw();
  }

  void reset() {
    _stopTimer();
    _remainingSec = _phaseSeconds(_phase);
    draw();
  }

  void skipPhase() {
    _stopTimer();
    _advancePhase(countFocus: false);
    draw();
  }

  void _tick() {
    if (!_running || _endAt == null) return;
    final left = (_endAt!.difference(_now()).inMilliseconds / 1000.0).ceil();
    if (left <= 0) {
      _stopTimer();
      _advancePhase(countFocus: true);
    } else {
      _remainingSec = left;
    }
    draw();
  }

  void _advancePhase({required bool countFocus}) {
    if (_phase == PomodoroPhase.focus) {
      if (countFocus) {
        final today = _dayKey(_now());
        if (_statsDate != today) {
          _statsDate = today;
          _completedToday = 0;
        }
        _completedToday++;
        _saveStats();
      }
      _phase = (_completedToday > 0 && _completedToday % 4 == 0)
          ? PomodoroPhase.longBreak
          : PomodoroPhase.shortBreak;
    } else {
      _phase = PomodoroPhase.focus;
    }
    _remainingSec = _phaseSeconds(_phase);
  }

  PomodoroPhase get phase => _phase;
  bool get isRunning => _running;
  int get remainingSeconds => _remainingSec;
  int get completedToday => _completedToday;

  void draw() {
    final accent = nodeColor(ctx.themeAccent ?? '#7CC7FF');
    final ringColor =
        _phase == PomodoroPhase.focus ? accent : const Color(0xFF7CE38B);
    final total = _phaseSeconds(_phase);
    final frac = total > 0 ? (_remainingSec / total).clamp(0.0, 1.0) : 0.0;

    ctx.renderWidget(Builder(builder: (context) {
      final fg = DefaultTextStyle.of(context).style.color ?? Colors.white;
      return _body(fg, ringColor, frac);
    }));
  }

  Widget _body(Color fg, Color ringColor, double frac) {
    final timeText = pomodoroFormatClock(_remainingSec);

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.hasBoundedWidth && constraints.maxWidth > 0
            ? constraints.maxWidth
            : (ctx.size.width > 0 ? ctx.size.width : 240.0);
        final h = constraints.hasBoundedHeight && constraints.maxHeight > 0
            ? constraints.maxHeight
            : (ctx.size.height > 0 ? ctx.size.height : 180.0);

        final isWide = w >= 230 && h < w * 0.85;
        final ringSize = isWide
            ? math.min(h - 8, w * 0.44).clamp(64.0, 150.0)
            : (math.min(w, h - 42)).clamp(58.0, 148.0);

        final ring = SizedBox(
          width: ringSize,
          height: ringSize,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Positioned.fill(
                child: TweenAnimationBuilder<double>(
                  tween: Tween<double>(end: frac),
                  duration: ctx.animate
                      ? const Duration(milliseconds: 360)
                      : Duration.zero,
                  curve: const Cubic(0.05, 0.7, 0.1, 1.0),
                  builder: (context, v, _) => CustomPaint(
                    painter: _PomodoroRingPainter(
                      frac: v,
                      track: fg.withValues(alpha: 0.12),
                      fill: ringColor,
                    ),
                  ),
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    timeText,
                    style: TextStyle(
                      fontFamily: _font,
                      fontSize: (ringSize * 0.25).clamp(14.0, 34.0),
                      fontWeight: nodeWeight(800),
                      color: fg,
                      height: 1.0,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    _phase.label,
                    style: TextStyle(
                      fontSize: (ringSize * 0.12).clamp(10.0, 13.0),
                      fontWeight: FontWeight.w600,
                      color: ringColor,
                      height: 1.0,
                    ),
                  ),
                ],
              ),
            ],
          ),
        );

        final playBtn = MouseRegion(
          cursor: SystemMouseCursors.click,
          child: TapFeedback(
            animate: ctx.animate,
            onTap: toggleRun,
            child: Container(
              padding: EdgeInsets.symmetric(
                horizontal: isWide ? 14 : 11,
                vertical: isWide ? 6 : 5,
              ),
              decoration: BoxDecoration(
                color: ringColor.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: ringColor.withValues(alpha: 0.24),
                  width: 1,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _running ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: 15,
                    color: ringColor,
                  ),
                  if (isWide) ...[
                    const SizedBox(width: 4),
                    Text(
                      _running ? '暂停' : '开始',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: ringColor,
                        height: 1.0,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );

        final controls = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            HoverIconBtn(
              icon: 'refresh',
              size: 14,
              color: fg,
              animate: ctx.animate,
              idleAlpha: 0.65,
              hitW: 26,
              hitH: 24,
              onTap: reset,
            ),
            const SizedBox(width: 6),
            playBtn,
            const SizedBox(width: 6),
            HoverIconBtn(
              icon: 'next',
              size: 14,
              color: fg,
              animate: ctx.animate,
              idleAlpha: 0.65,
              hitW: 26,
              hitH: 24,
              onTap: skipPhase,
            ),
          ],
        );

        if (isWide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              ring,
              const SizedBox(width: 14),
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: ringColor.withValues(alpha: 0.11),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '${_phase.label}中 · $_completedToday 轮',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: ringColor,
                            height: 1.0,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '今日完成 $_completedToday 个番茄',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: fg.withValues(alpha: 0.52),
                        ),
                      ),
                      const SizedBox(height: 12),
                      controls,
                    ],
                  ),
                ),
              ),
            ],
          );
        }

        final showCount = h >= 200;
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ring,
              if (showCount) ...[
                const SizedBox(height: 6),
                Text(
                  '今日 $_completedToday 轮',
                  style: TextStyle(
                    fontSize: 11,
                    color: fg.withValues(alpha: 0.50),
                    height: 1.0,
                  ),
                ),
              ],
              const SizedBox(height: 6),
              controls,
            ],
          ),
        );
      },
    );
  }
}

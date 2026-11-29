/// 内置组件：倒数日 / 纪念日。
///
/// 支持「倒数日」（距离目标日期还有多少天 / 已过多少天）与「纪念日」
/// （累计已过多少天 + 可选每年重复的下一周年倒计时），全本地 UTC 日历天数计算，
/// 不受夏令时 23 小时偏移影响。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../catalog.dart';
import '../kit.dart' show nodeColor, nodeWeight;

/// 倒数日计算结果（纯数据，便于单测验证）。
class CountdownInfo {
  const CountdownInfo({
    required this.days,
    required this.label,
    required this.formattedDate,
    required this.isAnniversary,
    required this.isToday,
    required this.isPast,
    this.nextAnnualDays,
  });

  /// 主展示天数（非负整数）。
  final int days;

  /// 状态标签：如 `还有`、`已过`、`就是今天`、`已相伴` 等。
  final String label;

  /// 格式化目标日期 `YYYY.MM.DD`。
  final String formattedDate;
  final bool isAnniversary;
  final bool isToday;
  final bool isPast;

  /// 纪念日开启每年重复时，距下一个纪念日的天数（0 表示今天就是纪念日）。
  final int? nextAnnualDays;
}

DateTime _utcDate(int y, int m, int d) => DateTime.utc(y, m, d);

int _daysInMonth(int year, int month) => DateTime.utc(year, month + 1, 0).day;

DateTime _annualOnYear(int year, int month, int day) =>
    _utcDate(year, month, math.min(day, _daysInMonth(year, month)));

DateTime? _parseYmd(String raw) {
  final m = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})$').firstMatch(raw.trim());
  if (m == null) return null;
  final y = int.tryParse(m.group(1)!);
  final mo = int.tryParse(m.group(2)!);
  final d = int.tryParse(m.group(3)!);
  if (y == null || mo == null || d == null) return null;
  if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  final dt = _utcDate(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return dt;
}

DateTime _nextOccurrence(DateTime todayUtc, int month, int day) {
  var next = _annualOnYear(todayUtc.year, month, day);
  if (next.isBefore(todayUtc)) {
    next = _annualOnYear(todayUtc.year + 1, month, day);
  }
  return next;
}

/// 计算倒数日或纪念日的天数、状态与下次周年天数（全部使用 UTC 日界计算）。
CountdownInfo computeCountdown({
  required DateTime today,
  required String dateStr,
  required String mode,
  required bool annualRepeat,
}) {
  final todayUtc = _utcDate(today.year, today.month, today.day);
  final baseUtc = _parseYmd(dateStr) ?? todayUtc;
  final fmt =
      '${baseUtc.year}.${baseUtc.month.toString().padLeft(2, '0')}.${baseUtc.day.toString().padLeft(2, '0')}';

  if (mode == 'anniversary') {
    final diff = todayUtc.difference(baseUtc).inDays;
    final int? nextAnnual = annualRepeat
        ? _nextOccurrence(todayUtc, baseUtc.month, baseUtc.day)
            .difference(todayUtc)
            .inDays
        : null;
    if (diff >= 0) {
      return CountdownInfo(
        days: diff,
        label: diff == 0 ? '就是今天' : '已过',
        formattedDate: fmt,
        isAnniversary: true,
        isToday: diff == 0,
        isPast: diff > 0,
        nextAnnualDays: nextAnnual,
      );
    }
    return CountdownInfo(
      days: -diff,
      label: '还有',
      formattedDate: fmt,
      isAnniversary: true,
      isToday: false,
      isPast: false,
      nextAnnualDays: nextAnnual,
    );
  }

  final targetUtc = annualRepeat
      ? _nextOccurrence(todayUtc, baseUtc.month, baseUtc.day)
      : baseUtc;
  final diff = targetUtc.difference(todayUtc).inDays;
  if (diff > 0) {
    return CountdownInfo(
      days: diff,
      label: '还有',
      formattedDate: fmt,
      isAnniversary: false,
      isToday: false,
      isPast: false,
    );
  }
  if (diff == 0) {
    return CountdownInfo(
      days: 0,
      label: '就是今天',
      formattedDate: fmt,
      isAnniversary: false,
      isToday: true,
      isPast: false,
    );
  }
  return CountdownInfo(
    days: -diff,
    label: '已过',
    formattedDate: fmt,
    isAnniversary: false,
    isToday: false,
    isPast: true,
  );
}

class CountdownWidget extends BuiltinController {
  CountdownWidget(super.ctx, {DateTime Function()? now})
      : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  String? _timer;
  Record? _lastSig;

  static const _font = 'TsukushiBMaru';

  @override
  void mount() {
    draw();
    _timer = ctx.interval(draw, 60000);
    ctx.onCleanup(() => ctx.clearTimer(_timer!));
  }

  @override
  void onSettingsChange() {
    _lastSig = null;
    draw();
  }

  @override
  void onThemeChange() => draw();

  void draw() {
    final now = _now();
    final title = (ctx.settings['title'] as String? ?? '新年').trim();
    final dateStr = (ctx.settings['date'] as String? ?? '2027-01-01').trim();
    final mode = ctx.settings['mode'] as String? ?? 'countdown';
    final annual = ctx.settings['annualRepeat'] == true;

    final sig = (
      now.year,
      now.month,
      now.day,
      title,
      dateStr,
      mode,
      annual,
      ctx.themeAccent,
      ctx.size,
      ctx.grid,
    );
    if (sig == _lastSig) return;
    _lastSig = sig;

    final info = computeCountdown(
      today: now,
      dateStr: dateStr,
      mode: mode,
      annualRepeat: annual,
    );
    final accent = nodeColor(ctx.themeAccent ?? '#7CC7FF');
    final displayTitle = title.isEmpty ? '重要日子' : title;

    ctx.renderWidget(Builder(builder: (context) {
      final fg = DefaultTextStyle.of(context).style.color ?? Colors.white;
      return _body(fg, accent, displayTitle, info);
    }));
  }

  Widget _body(
    Color fg,
    Color accent,
    String title,
    CountdownInfo info,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.hasBoundedWidth && constraints.maxWidth > 0
            ? constraints.maxWidth
            : (ctx.size.width > 0 ? ctx.size.width : 180.0);
        final h = constraints.hasBoundedHeight && constraints.maxHeight > 0
            ? constraints.maxHeight
            : (ctx.size.height > 0 ? ctx.size.height : 180.0);

        final isWide = w >= 240 && h < w * 0.85;
        final badgeIcon = info.isAnniversary
            ? Icons.favorite_rounded
            : Icons.hourglass_bottom_rounded;
        final badgeText = info.isAnniversary ? '纪念日' : '倒数日';

        final pill = Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.11),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(badgeIcon, size: 12, color: accent),
              const SizedBox(width: 5),
              Text(
                '$badgeText · ${info.label}',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: accent,
                  height: 1.0,
                ),
              ),
            ],
          ),
        );

        final heroFontSize = isWide
            ? (h * 0.36).clamp(28.0, 64.0)
            : (math.min(w, h) * 0.29).clamp(26.0, 64.0);

        final hero = FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: info.isToday
              ? Text(
                  '今天',
                  style: TextStyle(
                    fontFamily: _font,
                    fontSize: heroFontSize * 0.78,
                    fontWeight: nodeWeight(800),
                    color: accent,
                    height: 1.0,
                  ),
                )
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(
                      '${info.days}',
                      style: TextStyle(
                        fontFamily: _font,
                        fontSize: heroFontSize,
                        fontWeight: nodeWeight(800),
                        color: accent,
                        height: 1.0,
                        letterSpacing: -1.0,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '天',
                      style: TextStyle(
                        fontFamily: _font,
                        fontSize: (heroFontSize * 0.34).clamp(12.0, 18.0),
                        fontWeight: nodeWeight(600),
                        color: fg.withValues(alpha: 0.52),
                      ),
                    ),
                  ],
                ),
        );

        final nextText = info.nextAnnualDays != null
            ? (info.nextAnnualDays == 0
                ? '今天就是周年纪念'
                : '下个周年还有 ${info.nextAnnualDays} 天')
            : null;

        final footer = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: isWide ? 15.5 : 14.5,
                fontWeight: nodeWeight(700),
                color: fg.withValues(alpha: 0.94),
                height: 1.2,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              nextText != null ? '${info.formattedDate} · $nextText' : info.formattedDate,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                color: fg.withValues(alpha: 0.48),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        );

        if (isWide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    pill,
                    const SizedBox(height: 10),
                    footer,
                  ],
                ),
              ),
              const SizedBox(width: 12),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: w * 0.44),
                child: hero,
              ),
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            pill,
            Flexible(child: Align(alignment: Alignment.centerLeft, child: hero)),
            footer,
          ],
        );
      },
    );
  }
}

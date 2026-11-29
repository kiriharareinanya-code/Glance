/// 倒数日 / 纪念日与番茄钟组件的纯逻辑、注册契约与多尺寸适配测试。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/core/grid.dart';
import 'package:vectra/model/card.dart';
import 'package:vectra/store/store.dart';
import 'package:vectra/widgets/builtin/countdown.dart';
import 'package:vectra/widgets/builtin/pomodoro.dart';
import 'package:vectra/widgets/context.dart';
import 'package:vectra/widgets/spec.dart';

WidgetContext _makeCtx(
  String id,
  GridSize grid,
  Size size,
  Map<String, Object?> settings,
) {
  return WidgetContext(
    store: Store('.'),
    card: WidgetCard(
      id: 'test-$id-${grid.toString()}',
      pluginId: id,
      x: 0,
      y: 0,
      size: grid.toString(),
      z: 0,
    ),
    pluginId: id,
    onRequestSize: (_) {},
    onOpenSettings: () {},
    settings: settings,
    grid: grid,
    size: size,
  )..animate = false;
}

void main() {
  group('computeCountdown', () {
    test('倒数日：未来、今天、已过天数精确计算（UTC 日界）', () {
      final today = DateTime(2026, 11, 29, 23, 50);

      final future = computeCountdown(
        today: today,
        dateStr: '2026-12-09',
        mode: 'countdown',
        annualRepeat: false,
      );
      expect(future.days, 10);
      expect(future.label, '还有');
      expect(future.isToday, isFalse);
      expect(future.isPast, isFalse);

      final sameDay = computeCountdown(
        today: today,
        dateStr: '2026-11-29',
        mode: 'countdown',
        annualRepeat: false,
      );
      expect(sameDay.days, 0);
      expect(sameDay.label, '就是今天');
      expect(sameDay.isToday, isTrue);

      final past = computeCountdown(
        today: today,
        dateStr: '2026-11-19',
        mode: 'countdown',
        annualRepeat: false,
      );
      expect(past.days, 10);
      expect(past.label, '已过');
      expect(past.isPast, isTrue);
    });

    test('倒数日开启每年重复时自动滚动到下一年，且兼容闰年 2 月 29 日', () {
      final today = DateTime(2026, 11, 29);
      final rolled = computeCountdown(
        today: today,
        dateStr: '2020-02-29',
        mode: 'countdown',
        annualRepeat: true,
      );
      // 2027-02-28 距 2026-11-29：11月剩1天 + 12月31天 + 1月31天 + 2月28天 = 91天
      expect(rolled.days, 91);
      expect(rolled.label, '还有');
    });

    test('纪念日模式：计算累计天数与下个周年天数', () {
      final today = DateTime(2026, 11, 29);
      final ann = computeCountdown(
        today: today,
        dateStr: '2024-12-01',
        mode: 'anniversary',
        annualRepeat: true,
      );
      expect(ann.isAnniversary, isTrue);
      expect(ann.days, 728);
      expect(ann.label, '已过');
      expect(ann.nextAnnualDays, 2);
    });

    test('非法日期字符串优雅兜底为当天', () {
      final today = DateTime(2026, 11, 29);
      final info = computeCountdown(
        today: today,
        dateStr: 'not-a-date',
        mode: 'countdown',
        annualRepeat: false,
      );
      expect(info.days, 0);
      expect(info.isToday, isTrue);
    });
  });

  group('pomodoroFormatClock & spec 注册', () {
    test('格式化与内置声明齐全', () {
      expect(pomodoroFormatClock(1500), '25:00');
      expect(pomodoroFormatClock(249), '04:09');
      expect(pomodoroFormatClock(-3), '00:00');

      final cd = builtinSpecById('countdown');
      expect(cd, isNotNull);
      expect(cd!.name, '倒数日');
      expect(cd.defaultSettings()['mode'], 'countdown');

      final pm = builtinSpecById('pomodoro');
      expect(pm, isNotNull);
      expect(pm!.name, '番茄钟');
      expect(pm.defaultSettings()['focusMin'], 25);
    });
  });

  group('多尺寸组件布局与交互', () {
    final sizes = <(String, GridSize, Size)>[
      ('2x2', const GridSize(2, 2), const Size(180, 180)),
      ('3x2', const GridSize(3, 2), const Size(270, 180)),
      ('4x2', const GridSize(4, 2), const Size(360, 180)),
      ('3x3', const GridSize(3, 3), const Size(270, 270)),
    ];

    testWidgets('CountdownWidget 在 4 种尺寸下零溢出', (tester) async {
      for (final (name, grid, box) in sizes) {
        final ctx = _makeCtx('countdown', grid, box, {
          'title': '春节假期',
          'date': '2027-02-06',
          'mode': 'countdown',
          'annualRepeat': false,
        });
        final ctrl = CountdownWidget(ctx, now: () => DateTime(2026, 11, 29));
        ctrl.mount();
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: Center(
                child: SizedBox(
                  width: box.width,
                  height: box.height,
                  child: DefaultTextStyle(
                    style: const TextStyle(color: Colors.white),
                    child: ValueListenableBuilder<Widget?>(
                      valueListenable: ctx.widget,
                      builder: (c, w, _) => w ?? const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('春节假期'), findsOneWidget, reason: name);
          expect(find.text('69'), findsOneWidget, reason: name);
          expect(tester.takeException(), isNull, reason: '$name 无溢出');
        } finally {
          ctrl.unmount();
        }
      }
    });

    testWidgets('PomodoroWidget 在 4 种尺寸下零溢出且计时/重置/跳阶段正常', (tester) async {
      for (final (name, grid, box) in sizes) {
        final ctx = _makeCtx('pomodoro', grid, box, {
          'focusMin': 25,
          'shortBreakMin': 5,
          'longBreakMin': 15,
        });
        var now = DateTime(2026, 11, 29, 10, 0, 0);
        final ctrl = PomodoroWidget(ctx, now: () => now);
        ctrl.mount();
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: Center(
                child: SizedBox(
                  width: box.width,
                  height: box.height,
                  child: DefaultTextStyle(
                    style: const TextStyle(color: Colors.white),
                    child: ValueListenableBuilder<Widget?>(
                      valueListenable: ctx.widget,
                      builder: (c, w, _) => w ?? const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('25:00'), findsOneWidget, reason: name);
          expect(tester.takeException(), isNull, reason: '$name 无溢出');

          if (name == '3x2') {
            ctrl.toggleRun();
            now = now.add(const Duration(seconds: 2));
            await tester.pump(const Duration(seconds: 2));
            expect(ctrl.remainingSeconds, 1498);

            ctrl.reset();
            await tester.pump();
            expect(ctrl.remainingSeconds, 1500);
            expect(ctrl.isRunning, isFalse);

            ctrl.skipPhase();
            await tester.pump();
            expect(ctrl.phase, PomodoroPhase.shortBreak);
            expect(ctrl.remainingSeconds, 300);
          }
        } finally {
          ctrl.unmount();
        }
      }
    });
  });
}

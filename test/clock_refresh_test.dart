import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/core/grid.dart';
import 'package:vectra/model/card.dart';
import 'package:vectra/store/store.dart';
import 'package:vectra/widgets/builtin/basic.dart';
import 'package:vectra/widgets/context.dart';
import 'package:vectra/widgets/flip_transition.dart';

class _ClockContext extends WidgetContext {
  _ClockContext()
    : super(
        store: Store('.'),
        card: WidgetCard(
          id: 'clock-refresh-test',
          pluginId: 'clock',
          x: 0,
          y: 0,
          size: const GridSize(2, 2).toString(),
          z: 0,
        ),
        pluginId: 'clock',
        onRequestSize: (_) {},
        onOpenSettings: () {},
        settings: {'seconds': false, 'hour24': true},
        grid: const GridSize(2, 2),
        size: const Size(240, 200),
      );

  int renders = 0;

  @override
  void renderWidget(Widget w) {
    renders++;
    super.renderWidget(w);
  }
}

void main() {
  late _ClockContext context;
  late ClockWidget clock;
  late DateTime now;
  late int nowReads;

  setUp(() {
    context = _ClockContext();
    now = DateTime(2026, 11, 22, 13, 15, 10);
    nowReads = 0;
    clock = ClockWidget(
      context,
      now: () {
        nowReads++;
        return now;
      },
    );
  });

  tearDown(() => clock.unmount());

  void testClock(String description, WidgetTesterCallback body) {
    testWidgets(description, (tester) async {
      try {
        await body(tester);
      } finally {
        clock.unmount();
      }
    });
  }

  testClock('same minute multiple ticks do not render but still poll at 1Hz', (
    tester,
  ) async {
    clock.mount();
    expect(context.renders, 1);
    final initialWidget = context.widget.value;

    for (var i = 0; i < 5; i++) {
      now = now.add(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(context.renders, 1);
      expect(context.widget.value, same(initialWidget));
    }
    expect(nowReads, 6);
    clock.draw();
    expect(context.renders, 1);
  });

  testClock('minute and hour changes render once each', (tester) async {
    clock.mount();
    now = DateTime(2026, 11, 22, 13, 16);
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, 2);

    now = DateTime(2026, 11, 22, 14, 16);
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, 3);
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, 3);
  });

  testClock('midnight, date and weekday changes render', (tester) async {
    now = DateTime(2026, 12, 31, 23, 59, 59);
    clock.mount();
    var expectedRenders = 1;
    for (final date in [
      DateTime(2027, 1, 1),
      DateTime(2027, 1, 2),
      // Same displayed month/day/time, but a different weekday.
      DateTime(2028, 1, 2),
    ]) {
      now = date;
      await tester.pump(const Duration(seconds: 1));
      expect(context.renders, ++expectedRenders);
      await tester.pump(const Duration(seconds: 1));
      expect(context.renders, expectedRenders);
    }
  });

  testClock('12-hour AM/PM changes render even with equal hour digits', (
    tester,
  ) async {
    context.settings['hour24'] = false;
    now = DateTime(2026, 11, 22, 1, 15);
    clock.mount();
    now = DateTime(2026, 11, 22, 13, 15);
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, 2);
  });

  testClock('theme accent changes are picked up by the next tick', (
    tester,
  ) async {
    clock.mount();
    context.themeAccent = '#123456';
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, 2);

    context.themeAccent = String.fromCharCodes('#123456'.codeUnits);
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, 2);

    context.themeAccent = null;
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, 3);
  });

  testClock('seconds, hour24 and animation setting changes render', (
    tester,
  ) async {
    clock.mount();
    var expectedRenders = 1;
    for (final change in <VoidCallback>[
      () => context.settings['seconds'] = true,
      () => context.settings['seconds'] = false,
      () => context.settings['hour24'] = false,
      () => context.settings['hour24'] = true,
      () => context.animate = false,
      () => context.animate = true,
    ]) {
      change();
      await tester.pump(const Duration(seconds: 1));
      expect(context.renders, ++expectedRenders);
      await tester.pump(const Duration(seconds: 1));
      expect(context.renders, expectedRenders);
    }

    context.settings = {'seconds': false, 'hour24': true, 'unrelated': true};
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, expectedRenders);
  });

  testClock('grid columns, rows, width and height changes render', (
    tester,
  ) async {
    clock.mount();
    var expectedRenders = 1;
    for (final change in <VoidCallback>[
      () => context.grid = const GridSize(3, 2),
      () => context.grid = const GridSize(3, 3),
      () => context.size = const Size(180, 200),
      () => context.size = const Size(180, 240),
    ]) {
      change();
      await tester.pump(const Duration(seconds: 1));
      expect(context.renders, ++expectedRenders);
      await tester.pump(const Duration(seconds: 1));
      expect(context.renders, expectedRenders);
    }
    // Equal values in new objects must not invalidate the signature.
    context.grid = GridSize(3, 3);
    context.size = Size(180, 240);
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, expectedRenders);
  });

  testClock('seconds enabled renders each new second but not subsecond', (
    tester,
  ) async {
    context.settings['seconds'] = true;
    clock.mount();
    now = now.add(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 1));
    expect(context.renders, 1);

    for (var i = 0; i < 4; i++) {
      now = now.add(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(context.renders, i + 2);
    }
  });

  testClock('unmount stops polling and rendering', (tester) async {
    context.settings['seconds'] = true;
    clock.mount();
    clock.unmount();
    now = now.add(const Duration(minutes: 1));
    context.themeAccent = '#123456';
    await tester.pump(const Duration(seconds: 3));
    expect(nowReads, 1);
    expect(context.renders, 1);
    expect(tester.takeException(), isNull);
  });

  testClock('default constructor remains compatible', (tester) async {
    final defaultClock = ClockWidget(context);
    defaultClock.mount();
    expect(context.renders, 1);
    defaultClock.unmount();
  });


  group('FlipTransition', () {
    Widget buildFlip(String v, {bool animate = true}) => MaterialApp(
      home: Center(
        child: FlipTransition(
          value: v,
          animate: animate,
          textBuilder: (val) => Text(val, style: const TextStyle(fontSize: 48)),
        ),
      ),
    );

    final noBox = find.descendant(
      of: find.byType(FlipTransition),
      matching: find.byType(ColoredBox),
    );
    final noClip = find.descendant(
      of: find.byType(FlipTransition),
      matching: find.byType(ClipRect),
    );

    testWidgets('纵滚过渡过程中不绘制黑色遮罩或裁剪且顺利完成', (tester) async {
      await tester.pumpWidget(buildFlip('5'));
      await tester.pumpWidget(buildFlip('6'));

      // 过渡中段：无 ColoredBox 黑块、无 ClipRect 半页切割
      await tester.pump(const Duration(milliseconds: 140));
      expect(noBox, findsNothing);
      expect(noClip, findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pumpAndSettle();
      expect(find.text('6'), findsOneWidget);
      expect(find.text('5'), findsNothing);
    });

    testWidgets('中途关闭 animate 立即停止动画并切到新值', (tester) async {
      await tester.pumpWidget(buildFlip('8'));
      await tester.pumpWidget(buildFlip('9'));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.pumpWidget(buildFlip('9', animate: false));
      await tester.pump();
      expect(find.text('9'), findsOneWidget);
      expect(find.text('8'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}

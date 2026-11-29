import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vectra/core/grid.dart';
import 'package:vectra/model/card.dart';
import 'package:vectra/store/store.dart';
import 'package:vectra/widgets/builtin/lrc.dart';
import 'package:vectra/widgets/builtin/lyrics.dart';
import 'package:vectra/widgets/context.dart';
import 'package:vectra/widgets/spec.dart';

LyricsWidget _makeController(String dir, List<LrcLine> lines) {
  final spec = kBuiltinSpecs.firstWhere((s) => s.id == 'lyrics');
  final ctx = WidgetContext(
    store: Store(dir),
    card: WidgetCard(
      id: 'perf',
      pluginId: 'lyrics',
      x: 0,
      y: 0,
      size: const GridSize(4, 4).toString(),
      z: 0,
    ),
    pluginId: 'lyrics',
    onRequestSize: (_) {},
    onOpenSettings: () {},
    settings: spec.defaultSettings(),
    grid: const GridSize(4, 4),
    size: const Size(420, 460),
  );
  return LyricsWidget(ctx)..debugSetLyrics(lines);
}

void main() {
  testWidgets('200-line song mounts only a small virtualized window inside Flow',
      (tester) async {
    final dir = p.join(Directory.systemTemp.path, 'glance-lyrics-perf-1');
    final lines = [
      for (var i = 0; i < 200; i++) LrcLine(t: i * 1000, s: '第${i + 1}行性能测试'),
    ];
    final w = _makeController(dir, lines);
    w.debugPublishFull(150);

    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Center(
        child: SizedBox(
          width: 420,
          height: 460,
          child: DefaultTextStyle(
            style: const TextStyle(fontSize: 14, color: Colors.white),
            child: ValueListenableBuilder<Widget?>(
              valueListenable: w.debugWidgetChannel,
              builder: (_, child, _) => child ?? const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();

    // 使用 GPU Flow 视口渲染，并且整首 200 行只实例化当前窗口附近的少量 Text 节点
    expect(find.byType(Flow), findsOneWidget);
    final lyricTexts = tester
        .widgetList<Text>(find.byType(Text))
        .where((t) => (t.data ?? '').contains('行性能测试'))
        .toList();
    expect(lyricTexts.length, greaterThanOrEqualTo(6));
    expect(lyricTexts.length, lessThanOrEqualTo(20));

    // 完整保留正在唱的 nodeGlow 辉光，且仅当前行带有 shadows
    final active = lyricTexts
        .where((t) => t.data == '第151行性能测试')
        .toList();
    expect(active, hasLength(1));
    expect(active.first.style?.shadows ?? const [], isNotEmpty);

    final othersWithShadow = lyricTexts
        .where((t) =>
            t.data != '第151行性能测试' && (t.style?.shadows ?? const []).isNotEmpty)
        .toList();
    expect(othersWithShadow, isEmpty);
  });

  testWidgets('scrolling via wheel never replaces root ctx.widget',
      (tester) async {
    final dir = p.join(Directory.systemTemp.path, 'glance-lyrics-perf-2');
    final lines = [
      for (var i = 0; i < 60; i++) LrcLine(t: i * 1000, s: '第${i + 1}行本地推进'),
    ];
    final w = _makeController(dir, lines);
    w.debugPublishFull(10);

    var rootReplaces = 0;
    w.debugWidgetChannel.addListener(() => rootReplaces++);

    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Center(
        child: SizedBox(
          width: 420,
          height: 460,
          child: DefaultTextStyle(
            style: const TextStyle(fontSize: 14, color: Colors.white),
            child: ValueListenableBuilder<Widget?>(
              valueListenable: w.debugWidgetChannel,
              builder: (_, child, _) => child ?? const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();

    expect(rootReplaces, 0);
    w.debugWheel(120);
    await tester.pump();
    w.debugWheel(120);
    await tester.pump();
    expect(rootReplaces, 0);
  });
}

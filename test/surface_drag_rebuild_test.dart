/// 拖拽卡片时的重建范围。
///
/// 这组测试盯的是一次性能改造的**回归护栏**，不是功能：以前拖一张卡会
/// setState 整个 surface，于是每来一个 pointer move 都要重建全部 N 张卡的
/// 插件正文；改成"每张卡自带位置信号、只有被拖的那张重建"之后，必须证明
/// 重建范围真的收窄了——否则这个优化等于没做，而且退回去也没人会发现。
///
/// 顺带钉住两件容易踩的事：
///   - Stack 的直接子节点换成了 ValueListenableBuilder，里面才是
///     AnimatedPositioned。这条组合必须成立（ParentDataWidget 不能被夹在
///     会产出 RenderObject 的 widget 中间），否则整面墙起不来。
///   - 一次拖拽里"其余卡片矩形"只在按下时算一次，所以必须证明第二轮拖拽
///     拿到的是新一轮的矩形，而不是上一场拖拽留下的。
library;

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:vectra/core/grid.dart';
import 'package:vectra/model/card.dart';
import 'package:vectra/model/settings.dart';
import 'package:vectra/store/store.dart';
import 'package:vectra/ui/card_view.dart';
import 'package:vectra/ui/surface.dart';

/// 每个插件正文被 build 了几次。重建范围就是这里的计数。
class _BuildTally {
  final Map<String, int> counts = <String, int>{};

  int of(String id) => counts[id] ?? 0;

  void clear() => counts.clear();
}

class _Env {
  _Env(this.state, this.store, this.tally);

  final AppState state;
  final Store store;
  final _BuildTally tally;
  final List<Size> bodySizes = <Size>[];
  String bodyLabel = 'initial';

  PxSize get cardSize =>
      sizeToPx('2x2', state.settings.gridCell, state.settings.gridGap);

  Offset centerOf(int index) {
    final c = state.cards[index];
    return Offset(c.x + cardSize.w / 2, c.y + cardSize.h / 2);
  }
}

Widget _surface(_Env env) => MaterialApp(
  home: DesktopSurface(
    state: env.state,
    store: env.store,
    buildPluginBody: (card, size) {
      env.tally.counts[card.id] = (env.tally.counts[card.id] ?? 0) + 1;
      env.bodySizes.add(size);
      return Text('${env.bodyLabel}:${card.id}:${size.width}x${size.height}');
    },
  ),
);

Future<_Env> _pumpSurface(WidgetTester tester, {int cardCount = 3}) async {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('vectra/native'),
        (call) async => null,
      );
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('vectra/native'), null);
  });

  // 拖完会走 Store.save（去抖 300ms）。给个临时目录，别把 config.json
  // 写进仓库里；顺带这个去抖 Timer 也需要在测试里等掉，否则会以
  // "还有未完成的 Timer" 让整条测试失败。
  final tmp = Directory.systemTemp.createTempSync('vectra_surface_test');
  addTearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });
  final store = Store(tmp.path);

  // 一行铺开，互不重叠，免得吸附/防重叠把它们推来推去
  const stride = 250.0;
  final state = AppState(
    settings: AppSettings(),
    cards: [
      for (var i = 0; i < cardCount; i++)
        WidgetCard(
          id: 'c$i',
          pluginId: 'demo',
          x: i * stride,
          y: 0,
          size: '2x2',
          z: i,
        ),
    ],
  );
  final env = _Env(state, store, _BuildTally());

  await tester.pumpWidget(_surface(env));
  await tester.pump();

  return env;
}

/// 拖一次，并返回**移动阶段**各张卡的重建次数。
///
/// 按下和松手各有一次全量重建（按下要抬 z、松手要把位移动画恢复回去），
/// 那两次是一次性的开销，不是我们要盯的东西——真正要盯的是"每来一个
/// pointer move 重建了几棵树"。所以计数窗口只框住中间那段。
Future<Map<String, int>> _dragAndCount(
  _Env env,
  WidgetTester tester,
  Offset from,
  Offset to, {
  int steps = 8,
}) async {
  final g = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
  await tester.pump(); // pointer down：命中 → 抬 z → 进入拖拽
  env.tally.clear(); // 计数窗口从"开始移动"算起

  for (var i = 1; i <= steps; i++) {
    await g.moveTo(Offset.lerp(from, to, i / steps)!);
    await tester.pump();
  }
  final during = Map<String, int>.from(env.tally.counts);

  await g.up();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400)); // 等掉存盘去抖
  return during;
}

Finder _tilePosition(WidgetTester tester, String id) => find.ancestor(
  of: find.descendant(
    of: find.byKey(ValueKey<String>(id)),
    matching: find.byType(CardView),
  ),
  matching: find.byType(AnimatedPositioned),
);

void main() {
  testWidgets('拖一张卡：移动过程中插件正文不额外构建且位置跟随', (tester) async {
    final env = await _pumpSurface(tester, cardCount: 3);

    // 往下拖：c0 下方是空的，不会被防重叠挡住
    final from = env.centerOf(0);
    final during = await _dragAndCount(
      env,
      tester,
      from,
      from + const Offset(0, 160),
    );

    expect(
      during.values.fold<int>(0, (sum, n) => sum + n),
      0,
      reason: '位置更新只构建 AnimatedPositioned，不应重建任何插件正文',
    );
    final position = tester.widget<AnimatedPositioned>(
      _tilePosition(tester, 'c0'),
    );
    expect(position.left, env.state.cards[0].x);
    expect(position.top, env.state.cards[0].y);
  });

  testWidgets('移动阶段所有插件正文都不构建，卡片数量不影响重建次数', (tester) async {
    final env = await _pumpSurface(tester, cardCount: 5);

    final from = env.centerOf(0);
    final during = await _dragAndCount(
      env,
      tester,
      from,
      from + const Offset(0, 200),
      steps: 10,
    );

    final bodyBuilds = during.values.fold<int>(
      0,
      (sum, builds) => sum + builds,
    );
    expect(bodyBuilds, 0, reason: '10 帧位置更新期间所有卡片的插件正文都应保持不变');
  });

  testWidgets('尺寸、设置和编辑变化仍更新卡片正文', (tester) async {
    final env = await _pumpSurface(tester, cardCount: 1);
    final card = env.state.cards.single;

    env.tally.clear();
    card.size = '3x2';
    await tester.pumpWidget(_surface(env));
    await tester.pump();

    expect(env.tally.of(card.id), greaterThan(0), reason: '卡片尺寸变化需更新正文');
    var expectedSize = card.pxSize(
      env.state.settings.gridCell,
      env.state.settings.gridGap,
    );
    expect(
      env.bodySizes.last,
      Size(
        expectedSize.w - CardView.contentPadding.horizontal,
        expectedSize.h - CardView.contentPadding.vertical,
      ),
    );

    env.tally.clear();
    env.state.settings.gridCell += 8;
    await tester.pumpWidget(_surface(env));
    await tester.pump();

    expect(env.tally.of(card.id), greaterThan(0), reason: '网格设置变化需更新正文');
    expectedSize = card.pxSize(
      env.state.settings.gridCell,
      env.state.settings.gridGap,
    );
    expect(
      env.bodySizes.last,
      Size(
        expectedSize.w - CardView.contentPadding.horizontal,
        expectedSize.h - CardView.contentPadding.vertical,
      ),
    );

    env.state.settings.animations = false;
    await tester.pumpWidget(_surface(env));
    await tester.pump();
    expect(
      tester
          .widget<AnimatedPositioned>(_tilePosition(tester, card.id))
          .duration,
      Duration.zero,
    );
    expect(
      tester
          .widget<AnimatedSize>(
            find.ancestor(
              of: find.descendant(
                of: find.byKey(ValueKey<String>(card.id)),
                matching: find.byType(CardView),
              ),
              matching: find.byType(AnimatedSize),
            ),
          )
          .duration,
      Duration.zero,
    );

    env.tally.clear();
    final touch = await tester.startGesture(
      env.centerOf(0),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();

    expect(env.tally.of(card.id), greaterThan(0), reason: '编辑状态变化需更新正文');
    expect(tester.widget<CardView>(find.byType(CardView)).editing, isTrue);

    await touch.up();
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('落点写进了卡片数据', (tester) async {
    final env = await _pumpSurface(tester, cardCount: 2);
    final c0 = env.state.cards.first;
    final before = Offset(c0.x, c0.y);

    final from = env.centerOf(0);
    await _dragAndCount(env, tester, from, from + const Offset(0, 150));

    expect(Offset(c0.x, c0.y), isNot(before), reason: '落点必须写进数据');
  });

  testWidgets('第二轮拖拽拿的是新一轮的矩形，不吃上一场的缓存', (tester) async {
    final env = await _pumpSurface(tester, cardCount: 2);

    // 第一场：把 c0 拖到下方
    var from = env.centerOf(0);
    await _dragAndCount(env, tester, from, from + const Offset(0, 150));
    // 第二场：拖 c1。位置应能继续更新，但正文不应因位置变化重建。
    from = env.centerOf(1);
    final before = Offset(env.state.cards[1].x, env.state.cards[1].y);
    final during = await _dragAndCount(
      env,
      tester,
      from,
      from + const Offset(0, 150),
    );

    expect(
      Offset(env.state.cards[1].x, env.state.cards[1].y),
      isNot(before),
      reason: '第二轮应使用更新后的卡片矩形并能正常拖动',
    );
    expect(during['c1'] ?? 0, 0, reason: '位置变化不应重建被拖卡片正文');
    expect(during['c0'] ?? 0, 0, reason: 'c0 静止了，第二场拖拽不该重建它（矩形缓存串味会在这里露馅）');
  });
}

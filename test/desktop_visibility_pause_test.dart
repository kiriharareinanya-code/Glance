/// 桌面遮挡（不在桌面）时暂停组件周期调度、回到桌面立即补刷新与卸载清理测试。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/core/grid.dart';
import 'package:vectra/model/card.dart';
import 'package:vectra/native/native_bridge.dart';
import 'package:vectra/store/store.dart';
import 'package:vectra/widgets/context.dart';

void main() {
  tearDown(() {
    NativeBridge.desktopVisible.value = true;
  });

  WidgetContext makeCtx() => WidgetContext(
        store: Store('.'),
        card: WidgetCard(
          id: 'vis-test',
          pluginId: 'clock',
          x: 0,
          y: 0,
          size: const GridSize(2, 2).toString(),
          z: 0,
        ),
        pluginId: 'clock',
        onRequestSize: (_) {},
        onOpenSettings: () {},
        settings: {},
        grid: const GridSize(2, 2),
        size: const Size(200, 200),
      );

  testWidgets('桌面被遮挡时周期定时器停止触发，回到桌面瞬间补跑一次并恢复',
      (tester) async {
    final ctx = makeCtx();
    var ticks = 0;
    ctx.interval(() => ticks++, 100);

    await tester.pump(const Duration(milliseconds: 250));
    expect(ticks, 2);

    NativeBridge.desktopVisible.value = false;
    await tester.pump(const Duration(milliseconds: 500));
    expect(ticks, 2);

    // 回到桌面瞬间立即补触发一次
    NativeBridge.desktopVisible.value = true;
    expect(ticks, 3);

    // 之后按原周期正常触发
    await tester.pump(const Duration(milliseconds: 110));
    expect(ticks, 4);

    ctx.unmount();
    NativeBridge.desktopVisible.value = false;
    NativeBridge.desktopVisible.value = true;
    await tester.pump(const Duration(milliseconds: 300));
    expect(ticks, 4);
  });
}

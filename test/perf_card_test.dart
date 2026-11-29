/// 性能磁贴的纯函数与注册契约。
///
/// 控制器本体依赖 MethodChannel，这里只测能脱离通道的部分：网速/内存
/// 格式化的边界（首拍 -1、回绕 -1、单位进位、宽度稳定），以及 spec
/// 声明与工厂能对上号。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/core/grid.dart';
import 'package:vectra/model/card.dart';
import 'package:vectra/store/store.dart';
import 'package:vectra/widgets/builtin/perf.dart';
import 'package:vectra/widgets/context.dart';
import 'package:vectra/widgets/spec.dart';

void main() {
  group('perfFormatSpeed', () {
    test('负值与 null（首拍/计数器回绕）显示破折号', () {
      expect(perfFormatSpeed(null), '—');
      expect(perfFormatSpeed(-1), '—');
      expect(perfFormatSpeed(-0.5), '—');
    });

    test('字节级取整显示', () {
      expect(perfFormatSpeed(0), '0 B/s');
      expect(perfFormatSpeed(512.4), '512 B/s');
      expect(perfFormatSpeed(1023.9), '1024 B/s');
    });

    test('单位进位：KB/MB/GB，100 以上取整、以下 1 位小数', () {
      expect(perfFormatSpeed(1024), '1.0 KB/s');
      expect(perfFormatSpeed(1536), '1.5 KB/s');
      expect(perfFormatSpeed(1024 * 1024 * 3.5), '3.5 MB/s');
      expect(perfFormatSpeed(1024 * 1024 * 120.4), '120 MB/s');
      expect(perfFormatSpeed(1024.0 * 1024 * 1024 * 2), '2.0 GB/s');
    });

    test('封顶 TB，不无限进位', () {
      expect(perfFormatSpeed(1024.0 * 1024 * 1024 * 1024 * 5),
          '5.0 TB/s');
    });
  });

  group('perfFormatMem', () {
    test('不足 1 GB 用 MB 取整', () {
      expect(perfFormatMem(512 * 1024 * 1024), '512 MB');
      expect(perfFormatMem(1023 * 1024 * 1024), '1023 MB');
    });

    test('GB 保留 1 位小数', () {
      expect(perfFormatMem(1.5 * 1024 * 1024 * 1024), '1.5 GB');
      expect(perfFormatMem(16.0 * 1024 * 1024 * 1024), '16.0 GB');
    });
  });

  group('spec 注册', () {
    test('perf 组件已声明，默认设置齐全', () {
      final spec = builtinSpecById('perf');
      expect(spec, isNotNull);
      expect(spec!.name, '性能');
      expect(spec.sizes, contains('3x2'));
      expect(spec.defaultSettings()['net'], true);
      // 工厂分支（catalog.dart case 'perf'）由 analyze + 编译保证存在，
      // 这里不再构造——WidgetContext 要真 Store，纯单测不值得。
    });
  });

  group('PerfWidget 布局适配', () {
    testWidgets('在 2x2 / 3x2 / 4x2 / 3x3 尺寸下均显示完整标签且零溢出', (tester) async {
      final sizes = <(String, GridSize, Size)>[
        ('2x2', const GridSize(2, 2), const Size(180, 180)),
        ('3x2', const GridSize(3, 2), const Size(270, 180)),
        ('4x2', const GridSize(4, 2), const Size(360, 180)),
        ('3x3', const GridSize(3, 3), const Size(270, 270)),
      ];

      for (final (name, grid, box) in sizes) {
        final ctx = WidgetContext(
          store: Store('.'),
          card: WidgetCard(
            id: 'perf-layout-$name',
            pluginId: 'perf',
            x: 0,
            y: 0,
            size: grid.toString(),
            z: 0,
          ),
          pluginId: 'perf',
          onRequestSize: (_) {},
          onOpenSettings: () {},
          settings: {'net': true},
          grid: grid,
          size: box,
        )..animate = false;
        final ctrl = PerfWidget(ctx);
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
                      builder: (context, w, _) => w ?? const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('CPU'), findsOneWidget, reason: '$name CPU');
          expect(find.text('内存'), findsOneWidget, reason: '$name 内存');
          expect(find.text('GPU'), findsOneWidget, reason: '$name GPU');
          expect(find.text('磁盘'), findsOneWidget, reason: '$name 磁盘');
          expect(tester.takeException(), isNull, reason: '$name 无溢出或异常');
        } finally {
          ctrl.unmount();
        }
      }
    });
  });
}

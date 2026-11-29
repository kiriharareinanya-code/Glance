/// 首次使用引导（OOBE）的设置持久化与 MD3E 向导交互测试。
library;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/model/card.dart';
import 'package:vectra/model/settings.dart';
import 'package:vectra/store/store.dart';
import 'package:vectra/ui/oobe.dart';
import 'package:vectra/ui/panel_theme.dart';

Widget _wrapOobe({
  required AppState state,
  required Store store,
  required Size size,
  VoidCallback? onSettingsChanged,
  void Function(Set<String>)? onComplete,
  VoidCallback? onSkip,
}) {
  final colors = PanelColors.resolve(
    light: state.settings.theme == 'light',
    schemeId: state.settings.panelScheme,
  );
  return FluentApp(
    home: Center(
      child: SizedBox(
        width: size.width,
        height: size.height,
        child: ScaffoldPage(
          padding: EdgeInsets.zero,
          content: OobeFlow(
            key: ValueKey(size),
            state: state,
            store: store,
            colors: colors,
            showWindowChrome: false,
            onSettingsChanged: onSettingsChanged ?? () {},
            onComplete: onComplete ?? (_) {},
            onSkip: onSkip ?? () {},
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('AppSettings.oobeCompleted', () {
    test('默认为 false 且 JSON 序列化往返正确', () {
      final def = AppSettings.fromJson(const {});
      expect(def.oobeCompleted, isFalse);

      final done = AppSettings(oobeCompleted: true);
      final json = done.toJson();
      expect(json['oobeCompleted'], isTrue);
      expect(AppSettings.fromJson(json).oobeCompleted, isTrue);
    });
  });

  group('OobeFlow MD3E 向导', () {
    testWidgets('在最小尺寸 720x520 与默认尺寸 900x640 下均能无溢出完成 4 步引导',
        (tester) async {
      for (final size in const [Size(720, 520), Size(900, 640)]) {
        final state = AppState(
          settings: AppSettings(animations: false),
          cards: [
            WidgetCard(
              id: 'c1',
              pluginId: 'clock',
              x: 0,
              y: 0,
              size: '2x2',
              z: 0,
            ),
          ],
        );
        final store = Store('.');
        var changedCount = 0;
        Set<String>? completedPlugins;

        await tester.pumpWidget(
          _wrapOobe(
            state: state,
            store: store,
            size: size,
            onSettingsChanged: () => changedCount++,
            onComplete: (ids) => completedPlugins = ids,
          ),
        );
        await tester.pump();

        // Step 0: 欢迎
        expect(find.text('欢迎使用 Glance · 一瞥'), findsOneWidget);
        expect(find.text('第 1 / 4 步'), findsOneWidget);
        await tester.tap(find.text('下一步'));
        await tester.pump();

        // Step 1: 视觉风格
        expect(find.text('定制你的桌面质感'), findsOneWidget);
        expect(find.text('第 2 / 4 步'), findsOneWidget);
        await tester.tap(find.text('云母'));
        await tester.pump();
        await tester.tap(find.text('深色'));
        await tester.pump();
        expect(state.settings.material, 'mica');
        expect(state.settings.theme, 'dark');
        expect(changedCount, greaterThanOrEqualTo(2));

        await tester.tap(find.text('下一步'));
        await tester.pump();

        // Step 2: 挑选小组件
        expect(find.text('挑选桌面小组件'), findsOneWidget);
        expect(find.text('第 3 / 4 步'), findsOneWidget);
        await tester.tap(find.text('天气（推荐 3x2）'));
        await tester.pump();

        await tester.tap(find.text('下一步'));
        await tester.pump();

        // Step 3: 就绪
        expect(find.text('一切准备就绪'), findsOneWidget);
        expect(find.text('第 4 / 4 步'), findsOneWidget);
        await tester.tap(find.text('开始使用'));
        await tester.pump();

        expect(completedPlugins, containsAll(const ['clock', 'weather']));
        expect(tester.takeException(), isNull, reason: 'size=$size 无溢出异常');
      }
    });

    testWidgets('点击跳过触发 onSkip 回调', (tester) async {
      final state = AppState(settings: AppSettings(animations: false), cards: []);
      var skipped = false;

      await tester.pumpWidget(
        _wrapOobe(
          state: state,
          store: Store('.'),
          size: const Size(900, 640),
          onSkip: () => skipped = true,
        ),
      );
      await tester.pump();

      await tester.tap(find.text('跳过'));
      await tester.pump();
      expect(skipped, isTrue);
      expect(tester.takeException(), isNull);
    });
  });
}

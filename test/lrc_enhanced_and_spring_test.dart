/// 增强型 LRC 行内时间戳剥离与真物理弹簧滚动回归测试。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/lyrics/models/file_info.dart';
import 'package:vectra/lyrics/models/line_info.dart';
import 'package:vectra/lyrics/models/lyrics_data.dart';
import 'package:vectra/lyrics/models/lyrics_types.dart';
import 'package:vectra/widgets/builtin/lrc.dart';
import 'package:vectra/widgets/lyrics_view.dart';
import 'package:vectra/widgets/spring_transition.dart';

void main() {
  group('增强型 LRC 行内时间戳剥离', () {
    test('Lrc.parse 剥离行内 <mm:ss.xxx> 逐字时间戳', () {
      const raw = '''
[00:22.200]<00:22.200> 它把我向上推<00:24.140>
[00:24.140]<00:24.140> 跨过尘与灰<00:25.460>
[00:25.460]<00:25.460> 不停不停歌不停歌<00:27.400>
''';
      final lines = Lrc.parse(raw);
      expect(lines.length, 3);
      expect(lines[0].s, '它把我向上推');
      expect(lines[1].s, '跨过尘与灰');
      expect(lines[2].s, '不停不停歌不停歌');
      expect(lines.any((l) => l.s.contains('<')), isFalse);
    });

    test('LyricsView.fromData 剥离正文与译文行内时间戳并跳过纯标签空行', () {
      final data = LyricsData()
        ..file = (FileInfo()..type = LyricsTypes.lrc)
        ..lines = [
          FullTextLineInfo.fromLine(
            TextLineInfo('<00:24.140> 跨过尘与灰<00:25.460>', 24140, 25460),
          )..translations = {'zh': '<00:24.140>跨越尘埃与灰烬<00:25.460>'},
          TextLineInfo('<00:25.460><00:26.000>', 25460),
          TextLineInfo('<00:27.400> 向着光亮飞去<00:29.100>', 27400),
        ];

      final view = LyricsView.fromData(data, wantTranslation: true);
      expect(view.lines.length, 2);
      expect(view.lines[0].text, '跨过尘与灰');
      expect(view.lines[0].trans, '跨越尘埃与灰烬');
      expect(view.lines[1].text, '向着光亮飞去');
    });
  });

  group('SpringSlide 真物理弹簧滚动', () {
    Widget buildSpring(double offset, {bool animate = true}) => MaterialApp(
      home: Center(
        child: SpringSlide(
          offset: offset,
          animate: animate,
          child: const SizedBox(width: 100, height: 30, child: Text('歌词行')),
        ),
      ),
    );

    double currentDy(WidgetTester tester) {
      final t = tester.widget<Transform>(
        find.descendant(
          of: find.byType(SpringSlide),
          matching: find.byType(Transform),
        ),
      );
      return t.transform.getTranslation().y;
    }

    testWidgets('中途连换目标可继承速度平滑衔接并稳定落位', (tester) async {
      await tester.pumpWidget(buildSpring(0));
      expect(currentDy(tester), 0.0);

      await tester.pumpWidget(buildSpring(-120));
      await tester.pump(const Duration(milliseconds: 80));
      final mid = currentDy(tester);
      expect(mid, lessThan(-10));
      expect(mid, greaterThan(-120));

      // 中途打断切换到新目标，应平稳收敛到 -240
      await tester.pumpWidget(buildSpring(-240));
      await tester.pumpAndSettle();
      expect(currentDy(tester), closeTo(-240, 0.5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('关闭 animate 时立即停止弹簧并落到目标位移', (tester) async {
      await tester.pumpWidget(buildSpring(0));
      await tester.pumpWidget(buildSpring(-100));
      await tester.pump(const Duration(milliseconds: 50));

      await tester.pumpWidget(buildSpring(-180, animate: false));
      await tester.pump();
      expect(currentDy(tester), -180.0);
      expect(tester.takeException(), isNull);
    });
  });
}

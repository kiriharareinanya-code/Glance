import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/ui/wallpaper.dart';

void main() {
  tearDown(Wallpaper.debugClearLumaGrid);

  test('localLuminance returns null before grid is recorded', () {
    Wallpaper.debugClearLumaGrid();
    expect(Wallpaper.localLuminance(const ui.Rect.fromLTWH(0, 0, 200, 200)),
        isNull);
  });

  test('split wallpaper distinguishes dark, light, and straddling cards', () {
    // 左半暗 (0.12)、右半亮 (0.88) 的 16x9 亮度网格，模拟分割壁纸
    const gw = 16;
    const gh = 9;
    final grid = List<double>.generate(gw * gh, (i) {
      final x = i % gw;
      return x < gw ~/ 2 ? 0.12 : 0.88;
    });
    Wallpaper.debugSetLumaGrid(
      grid: grid,
      width: gw,
      height: gh,
      screenLogical: const ui.Size(1920, 1080),
    );

    final darkCard =
        Wallpaper.localLuminance(const ui.Rect.fromLTWH(80, 120, 320, 320));
    expect(darkCard, isNotNull);
    expect(darkCard!.mean, closeTo(0.12, 0.01));
    expect(darkCard.stdDev, lessThan(0.02));

    final lightCard =
        Wallpaper.localLuminance(const ui.Rect.fromLTWH(1300, 120, 360, 280));
    expect(lightCard, isNotNull);
    expect(lightCard!.mean, closeTo(0.88, 0.01));
    expect(lightCard.stdDev, lessThan(0.02));

    // 横跨屏幕中线 x=960 的卡片应有高标准差以触发自适应磨砂保护
    final straddlingCard =
        Wallpaper.localLuminance(const ui.Rect.fromLTWH(720, 600, 480, 360));
    expect(straddlingCard, isNotNull);
    expect(straddlingCard!.mean, closeTo(0.50, 0.05));
    expect(straddlingCard.stdDev, greaterThan(0.30));

    // 越界矩形应安全夹紧到网格边界而不是抛 RangeError
    final edgeCard =
        Wallpaper.localLuminance(const ui.Rect.fromLTWH(-120, -40, 200, 180));
    expect(edgeCard, isNotNull);
    expect(edgeCard!.mean, closeTo(0.12, 0.01));
  });
}

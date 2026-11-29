import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart' show Color;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_color_utilities/material_color_utilities.dart';
import 'package:vectra/ui/monet.dart';

Uint8List _makeSolidRgba(int count, int r, int g, int b, {int a = 255}) {
  final out = Uint8List(count * 4);
  for (var i = 0; i < count; i++) {
    final o = i * 4;
    out[o] = r;
    out[o + 1] = g;
    out[o + 2] = b;
    out[o + 3] = a;
  }
  return out;
}

Uint8List _makeTwoToneRgba({
  required int count1,
  required (int, int, int) rgb1,
  required int count2,
  required (int, int, int) rgb2,
}) {
  final out = Uint8List((count1 + count2) * 4);
  for (var i = 0; i < count1; i++) {
    final o = i * 4;
    out[o] = rgb1.$1;
    out[o + 1] = rgb1.$2;
    out[o + 2] = rgb1.$3;
    out[o + 3] = 255;
  }
  for (var i = 0; i < count2; i++) {
    final o = (count1 + i) * 4;
    out[o] = rgb2.$1;
    out[o + 1] = rgb2.$2;
    out[o + 2] = rgb2.$3;
    out[o + 3] = 255;
  }
  return out;
}

double _contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final hi = math.max(la, lb);
  final lo = math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

double _hueDiff(double a, double b) {
  final d = (a - b).abs() % 360.0;
  return d > 180.0 ? 360.0 - d : d;
}

void main() {
  group('Monet.extractFromRgba (Pixel MCU Glass Tint)', () {
    test('深色双主色壁纸（深蓝 + 暖橙）：输出清透中亮高彩度玻璃色，不压暗发灰', () async {
      const blue = (20, 62, 168);
      const orange = (212, 102, 32);
      final rgba = _makeTwoToneRgba(
        count1: 2400,
        rgb1: blue,
        count2: 1400,
        rgb2: orange,
      );

      final pal = await Monet.extractFromRgba(rgba);
      expect(pal.swatches.length, 5);
      expect(pal.swatches.map((c) => c.toARGB32()).toSet().length, 5);

      final blueHue =
          Hct.fromInt(Color.fromARGB(255, blue.$1, blue.$2, blue.$3).toARGB32())
              .hue;
      final orangeHue =
          Hct.fromInt(
            Color.fromARGB(255, orange.$1, orange.$2, orange.$3).toARGB32(),
          ).hue;

      final mainHct = Hct.fromInt(pal.swatches[0].toARGB32());
      final secHct = Hct.fromInt(pal.swatches[3].toARGB32());

      expect(_hueDiff(mainHct.hue, blueHue), lessThan(25.0));
      expect(_hueDiff(secHct.hue, orangeHue), lessThan(25.0));
      expect(mainHct.chroma, greaterThanOrEqualTo(28.0));

      // 5 个玻璃染色色板应处于通透的中等 HCT 明度区间（35..62）
      for (final s in pal.swatches) {
        final tone = Hct.fromInt(s.toARGB32()).tone;
        expect(tone, inInclusiveRange(35.0, 62.0));
      }

      // 面板专用 seed 保留鲜活 HCT 彩度与主色相
      final seedHct = Hct.fromInt(pal.seed.toARGB32());
      expect(seedHct.chroma, greaterThanOrEqualTo(25.0));
      expect(_hueDiff(seedHct.hue, blueHue), lessThan(25.0));
    });

    test('浅色壁纸（浅天蓝 + 嫩绿）：5色处于浅亮通透玻璃区间且前景色为深字', () async {
      final rgba = _makeTwoToneRgba(
        count1: 2600,
        rgb1: (188, 224, 248),
        count2: 1400,
        rgb2: (184, 232, 178),
      );

      final pal = await Monet.extractFromRgba(rgba);
      expect(pal.swatches.length, 5);
      expect(pal.swatches.map((c) => c.toARGB32()).toSet().length, 5);

      for (final s in pal.swatches) {
        final tone = Hct.fromInt(s.toARGB32()).tone;
        expect(tone, inInclusiveRange(70.0, 92.0));
      }
      expect(pal.foreground.computeLuminance(), lessThan(0.15));
      expect(_contrastRatio(pal.foreground, pal.swatches[0]), greaterThanOrEqualTo(4.5));
    });

    test('纯灰与纯黑壁纸：稳健兜底到低彩度中性雾面玻璃，不回退到饱和蓝', () async {
      for (final gray in const [(28, 28, 28), (220, 220, 220)]) {
        final rgba = _makeSolidRgba(1024, gray.$1, gray.$2, gray.$3);
        final pal = await Monet.extractFromRgba(rgba);
        expect(pal.swatches.length, 5);
        expect(pal.swatches.map((c) => c.toARGB32()).toSet().length, 5);
        expect(Hct.fromInt(pal.swatches[0].toARGB32()).chroma, lessThan(12.0));
        expect(Hct.fromInt(pal.seed.toARGB32()).chroma, lessThan(16.0));
      }
    });

    test('Monet.foregroundFor 在深/浅背景各色相下均满足 WCAG ≥ 4.5', () {
      const darkTints = [
        Color(0xFF1F2A3C),
        Color(0xFF3A2422),
        Color(0xFF1E3228),
        Color(0xFF202020),
      ];
      for (final bg in darkTints) {
        final fg = Monet.foregroundFor(tint: bg, bright: false);
        expect(_contrastRatio(fg, bg), greaterThanOrEqualTo(4.5));
      }

      const lightTints = [
        Color(0xFFE3ECF5),
        Color(0xFFF3E4DE),
        Color(0xFFE0EFE6),
        Color(0xFFF2F2F5),
      ];
      for (final bg in lightTints) {
        final fg = Monet.foregroundFor(tint: bg, bright: true);
        expect(_contrastRatio(fg, bg), greaterThanOrEqualTo(4.5));
      }
    });

    test('Monet.borderFor 生成极细低透明莫奈边框且保留 HCT 原色相', () {
      const tint = Color(0xFF284870);
      final tintHue = Hct.fromInt(tint.toARGB32()).hue;

      final darkBorder = Monet.borderFor(tint: tint, bright: false);
      final darkHct = Hct.fromInt(darkBorder.toARGB32());
      expect(darkBorder.a, inInclusiveRange(0.10, 0.22));
      expect(_hueDiff(darkHct.hue, tintHue), lessThan(10.0));
      expect(darkHct.tone, greaterThan(65.0));

      final lightBorder = Monet.borderFor(tint: tint, bright: true);
      final lightHct = Hct.fromInt(lightBorder.toARGB32());
      expect(lightBorder.a, inInclusiveRange(0.06, 0.20));
      expect(_hueDiff(lightHct.hue, tintHue), lessThan(10.0));
      expect(lightHct.tone, lessThan(50.0));

      final grayDark = Monet.borderFor(
        tint: const Color(0xFF242424),
        bright: false,
      );
      expect(grayDark.a, inInclusiveRange(0.10, 0.22));
      expect(Hct.fromInt(grayDark.toARGB32()).chroma, lessThan(5.0));

      final grayLight = Monet.borderFor(
        tint: const Color(0xFFF0F0F0),
        bright: true,
      );
      expect(grayLight.a, inInclusiveRange(0.06, 0.20));
      expect(Hct.fromInt(grayLight.toARGB32()).chroma, lessThan(5.0));
    });

    test('MonetPalette.sets 生成 5 套完整语义套色并支持 JSON 往返', () async {
      final rgba = _makeTwoToneRgba(
        count1: 2400,
        rgb1: (20, 62, 168),
        count2: 1400,
        rgb2: (212, 102, 32),
      );
      final pal = await Monet.extractFromRgba(rgba);
      expect(pal.sets.length, 5);
      for (var i = 0; i < 5; i++) {
        final s = pal.sets[i];
        expect(s.surfaceTint.toARGB32(), pal.swatches[i].toARGB32());
        expect(s.label, MonetPalette.labels[i]);
        expect(s.foreground.computeLuminance(), greaterThan(0.8));
        expect(
          _contrastRatio(s.foreground, s.surfaceTint),
          greaterThanOrEqualTo(3.0),
        );
        expect(Hct.fromInt(s.accent.toARGB32()).tone, greaterThan(60.0));
        final restored = MonetThemeSet.fromJson(s.toJson());
        expect(restored, isNotNull);
        expect(restored!.surfaceTint.toARGB32(), s.surfaceTint.toARGB32());
        expect(restored.accent.toARGB32(), s.accent.toARGB32());
        expect(restored.foreground.toARGB32(), s.foreground.toARGB32());
        expect(restored.border.toARGB32(), s.border.toARGB32());
      }
    });
  });
}

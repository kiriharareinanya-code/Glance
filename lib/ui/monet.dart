/// Pixel / Android 12+ Material You 莫奈取色（基于 Google `material_color_utilities`）。
///
/// 使用 Pixel 原生 `QuantizerCelebi` 聚类 + `Score.score` HCT 评分提取壁纸种子色，
/// 并针对桌面半透明毛玻璃与云母卡片特性映射为高通透、中高彩度的 HCT 玻璃染色色板。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart' show Color;
import 'package:material_color_utilities/material_color_utilities.dart';

/// 一套完整的桌面磁贴莫奈语义配色。
///
/// 同一套方案同时提供卡片背景染色（[surfaceTint]）、内部强调色（[accent]，
/// 用于番茄钟圆环/按钮、倒数日数字、性能仪表、时钟分钟等）、辅助点缀色（[secondaryAccent]）、
/// 主文字前景色（[foreground]）与内缩细边框色（[border]），保证所有组件成套协调。
class MonetThemeSet {
  const MonetThemeSet({
    required this.label,
    required this.surfaceTint,
    required this.accent,
    required this.secondaryAccent,
    required this.foreground,
    required this.border,
  });

  final String label;
  final Color surfaceTint;
  final Color accent;
  final Color secondaryAccent;
  final Color foreground;
  final Color border;

  Map<String, Object?> toJson() => {
        'label': label,
        'surface': surfaceTint.toARGB32(),
        'accent': accent.toARGB32(),
        'secondaryAccent': secondaryAccent.toARGB32(),
        'fg': foreground.toARGB32(),
        'border': border.toARGB32(),
      };

  static MonetThemeSet? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final surface = raw['surface'];
    final accent = raw['accent'];
    final sec = raw['secondaryAccent'];
    final fg = raw['fg'];
    final border = raw['border'];
    if (surface is! int ||
        accent is! int ||
        sec is! int ||
        fg is! int ||
        border is! int) {
      return null;
    }
    return MonetThemeSet(
      label: '${raw['label'] ?? ''}',
      surfaceTint: Color(surface),
      accent: Color(accent),
      secondaryAccent: Color(sec),
      foreground: Color(fg),
      border: Color(border),
    );
  }
}

/// 莫奈取色输出的完整卡片配色方案。
class MonetPalette {
  const MonetPalette({
    required this.primary,
    required this.seed,
    required this.foreground,
    required this.swatches,
    required this.sets,
  });

  final Color primary;

  /// 保留壁纸真实彩度的主色种子，供控制面板动态主题使用（不受卡片表面染色调整影响）。
  final Color seed;
  final Color foreground;
  final List<Color> swatches;

  /// 与 [swatches] 一一对应的 5 套完整语义配色。
  final List<MonetThemeSet> sets;

  /// 与 [swatches] / [sets] 一一对应的语义标签。
  static const List<String> labels = [
    '清透主色',
    '鲜活主色',
    '柔和雾色',
    '邻近柔彩',
    '通透点缀',
  ];
}

/// Pixel 原生莫奈壁纸取色与卡片前景色算法。
class Monet {
  Monet._();

  static const int _neutralFallbackArgb = 0xFF7A8294;

  /// 从 raw RGBA 字节流提取 Pixel 种子并生成清透玻璃染色配色方案。
  static Future<MonetPalette> extractFromRgba(
    Uint8List rgba, {
    double? avgBrightness,
  }) async {
    final lum = avgBrightness ?? _computeAvgBrightness(rgba);
    final dark = lum < 0.48;

    final pixels = <int>[];
    for (var i = 0; i + 3 < rgba.length; i += 4) {
      if (rgba[i + 3] < 128) continue;
      pixels.add(
        0xFF000000 | (rgba[i] << 16) | (rgba[i + 1] << 8) | rgba[i + 2],
      );
    }

    var achromatic = true;
    var seeds = const <int>[_neutralFallbackArgb];

    if (pixels.isNotEmpty) {
      final quantized = await QuantizerCelebi().quantize(pixels, 128);
      final hasChromatic = quantized.colorToCount.keys.any(
        (argb) => Hct.fromInt(argb).chroma >= 5.0,
      );
      if (hasChromatic) {
        achromatic = false;
        seeds = Score.score(quantized.colorToCount, desired: 4, filter: true);
      }
    }

    final List<MonetThemeSet> sets;
    if (achromatic) {
      const neutralHue = 225.0;
      final tones = dark
          ? const [44.0, 52.0, 36.0, 58.0, 30.0]
          : const [84.0, 78.0, 90.0, 72.0, 94.0];
      final chroma = dark ? 6.0 : 5.0;
      sets = [
        for (var i = 0; i < tones.length; i++)
          buildSet(
            label: MonetPalette.labels[i],
            surfaceTint: _glassTint(neutralHue, chroma, tones[i]),
            accentHue: neutralHue,
            accentChroma: 8.0,
            dark: dark,
            achromatic: true,
          ),
      ];
    } else {
      final s0 = Hct.fromInt(seeds[0]);
      final h0 = s0.hue;
      final c0 = s0.chroma;

      final double h1, c1;
      if (seeds.length >= 2) {
        final s1 = Hct.fromInt(seeds[1]);
        h1 = s1.hue;
        c1 = s1.chroma;
      } else {
        h1 = MathUtils.sanitizeDegreesDouble(h0 + 42.0);
        c1 = c0;
      }

      final double h2, c2;
      if (seeds.length >= 3) {
        final s2 = Hct.fromInt(seeds[2]);
        h2 = s2.hue;
        c2 = s2.chroma;
      } else {
        h2 = MathUtils.sanitizeDegreesDouble(h0 - 42.0);
        c2 = c0;
      }

      if (dark) {
        sets = [
          buildSet(
            label: MonetPalette.labels[0],
            surfaceTint: _glassTint(h0, c0.clamp(32.0, 52.0), 48.0),
            accentHue: h0,
            accentChroma: c0,
            dark: true,
          ),
          buildSet(
            label: MonetPalette.labels[1],
            surfaceTint: _glassTint(h0, c0.clamp(48.0, 68.0), 56.0),
            accentHue: h0,
            accentChroma: math.max(c0, 56.0),
            dark: true,
          ),
          buildSet(
            label: MonetPalette.labels[2],
            surfaceTint: _glassTint(h0, (c0 * 0.55).clamp(18.0, 28.0), 40.0),
            accentHue: h0,
            accentChroma: (c0 * 0.85).clamp(32.0, 52.0),
            dark: true,
          ),
          buildSet(
            label: MonetPalette.labels[3],
            surfaceTint:
                _glassTint(h1, c1.clamp(30.0, 50.0), 50.0, fixDisliked: true),
            accentHue: h1,
            accentChroma: c1,
            dark: true,
          ),
          buildSet(
            label: MonetPalette.labels[4],
            surfaceTint:
                _glassTint(h2, c2.clamp(30.0, 50.0), 54.0, fixDisliked: true),
            accentHue: h2,
            accentChroma: c2,
            dark: true,
          ),
        ];
      } else {
        sets = [
          buildSet(
            label: MonetPalette.labels[0],
            surfaceTint: _glassTint(h0, c0.clamp(24.0, 40.0), 82.0),
            accentHue: h0,
            accentChroma: c0,
            dark: false,
          ),
          buildSet(
            label: MonetPalette.labels[1],
            surfaceTint: _glassTint(h0, c0.clamp(36.0, 56.0), 74.0),
            accentHue: h0,
            accentChroma: math.max(c0, 56.0),
            dark: false,
          ),
          buildSet(
            label: MonetPalette.labels[2],
            surfaceTint: _glassTint(h0, (c0 * 0.50).clamp(14.0, 22.0), 88.0),
            accentHue: h0,
            accentChroma: (c0 * 0.85).clamp(32.0, 52.0),
            dark: false,
          ),
          buildSet(
            label: MonetPalette.labels[3],
            surfaceTint:
                _glassTint(h1, c1.clamp(26.0, 42.0), 80.0, fixDisliked: true),
            accentHue: h1,
            accentChroma: c1,
            dark: false,
          ),
          buildSet(
            label: MonetPalette.labels[4],
            surfaceTint:
                _glassTint(h2, c2.clamp(26.0, 42.0), 78.0, fixDisliked: true),
            accentHue: h2,
            accentChroma: c2,
            dark: false,
          ),
        ];
      }
    }

    final swatches = [for (final s in sets) s.surfaceTint];
    final fg = sets[0].foreground;
    final seed =
        achromatic ? const Color(_neutralFallbackArgb) : Color(seeds[0]);
    return MonetPalette(
      primary: swatches[0],
      seed: seed,
      foreground: fg,
      swatches: swatches,
      sets: sets,
    );
  }

  /// 由卡片染色底色与强调色相构建一套协调的莫奈语义配色。
  static MonetThemeSet buildSet({
    required String label,
    required Color surfaceTint,
    required double accentHue,
    required double accentChroma,
    required bool dark,
    bool achromatic = false,
  }) {
    final hue = MathUtils.sanitizeDegreesDouble(accentHue);
    var accentHct = Hct.from(
      hue,
      achromatic ? 8.0 : accentChroma.clamp(52.0, 76.0),
      dark ? 80.0 : 52.0,
    );
    if (!achromatic) {
      accentHct = DislikeAnalyzer.fixIfDisliked(accentHct);
    }
    final accent = Color(accentHct.toInt());

    var secHct = Hct.from(
      MathUtils.sanitizeDegreesDouble(hue + 36.0),
      achromatic ? 6.0 : accentChroma.clamp(38.0, 60.0),
      dark ? 78.0 : 54.0,
    );
    if (!achromatic) {
      secHct = DislikeAnalyzer.fixIfDisliked(secHct);
    }
    final secondaryAccent = Color(secHct.toInt());

    return MonetThemeSet(
      label: label,
      surfaceTint: surfaceTint,
      accent: accent,
      secondaryAccent: secondaryAccent,
      foreground: foregroundFor(tint: surfaceTint, bright: !dark),
      border: borderFor(tint: surfaceTint, bright: !dark),
    );
  }

  /// 根据卡片底色 HCT 色相与实际表面明暗推导高对比度前景色（确保 WCAG ≥ 4.5:1）。
  static Color foregroundFor({required Color tint, required bool bright}) {
    final hct = Hct.fromInt(tint.toARGB32());
    if (hct.chroma < 6.0) {
      return bright ? const Color(0xFF141619) : const Color(0xFFF6F8FA);
    }
    final pal = TonalPalette.of(
      hct.hue,
      (hct.chroma * 0.30).clamp(6.0, 12.0),
    );
    return Color(pal.get(bright ? 10 : 98));
  }

  /// 根据卡片 HCT 色相与实际表面明暗生成 1px 自然融合莫奈边框色。
  static Color borderFor({required Color tint, required bool bright}) {
    final hct = Hct.fromInt(tint.toARGB32());
    if (hct.chroma < 6.0) {
      return bright
          ? const Color.fromRGBO(0, 0, 0, 0.08)
          : const Color.fromRGBO(255, 255, 255, 0.11);
    }
    final pal = TonalPalette.of(
      hct.hue,
      (hct.chroma * 0.6).clamp(8.0, 20.0),
    );
    return Color(
      pal.get(bright ? 35 : 75),
    ).withValues(alpha: bright ? 0.14 : 0.16);
  }

  static Color _glassTint(
    double hue,
    double chroma,
    double tone, {
    bool fixDisliked = false,
  }) {
    var hct = Hct.from(MathUtils.sanitizeDegreesDouble(hue), chroma, tone);
    if (fixDisliked) {
      hct = DislikeAnalyzer.fixIfDisliked(hct);
    }
    return Color(hct.toInt());
  }

  static double _computeAvgBrightness(Uint8List rgba) {
    var sum = 0.0;
    var n = 0;
    for (var i = 0; i + 2 < rgba.length; i += 4) {
      sum +=
          (0.2126 * rgba[i] + 0.7152 * rgba[i + 1] + 0.0722 * rgba[i + 2]) /
              255.0;
      n++;
    }
    if (n == 0) return 0.5;
    return sum / n;
  }
}

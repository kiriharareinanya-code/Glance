import 'dart:math' as math;

import 'package:flutter/material.dart' show Color;
import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/model/settings.dart';
import 'package:vectra/ui/panel_theme.dart';

double _contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final hi = math.max(la, lb);
  final lo = math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  group('PanelColors', () {
    test('相同明暗与种子色返回同一个缓存实例，避免每次访问重新解算 MCU', () {
      const seed = Color(0xFF3E8E7E);
      final a = PanelColors.fromSeed(light: false, seed: seed);
      final b = PanelColors.fromSeed(light: false, seed: seed);
      expect(identical(a, b), isTrue);
      expect(identical(a, PanelColors.fromSeed(light: true, seed: seed)),
          isFalse);
    });

    test('7 套预设方案在深浅模式下均可解析且各自拥有不同的主色', () {
      for (final light in const [false, true]) {
        final primaries = <int>{};
        for (final preset in kPanelSchemePresets) {
          final seed =
              preset.id == 'monet' ? const Color(0xFF3E8E7E) : preset.seed;
          final c = PanelColors.resolve(
            light: light,
            schemeId: preset.id,
            wallpaperSeed: seed,
          );
          expect(c.light, light);
          primaries.add(c.primary.toARGB32());
        }
        expect(primaries.length, kPanelSchemePresets.length);
      }
    });

    test('所有预设在深浅模式下关键文字与容器对比度均满足 ≥ 4.5', () {
      for (final light in const [false, true]) {
        for (final preset in kPanelSchemePresets) {
          final seed =
              preset.id == 'monet' ? const Color(0xFF4678A8) : preset.seed;
          final c = PanelColors.resolve(
            light: light,
            schemeId: preset.id,
            wallpaperSeed: seed,
          );
          final surfaceOpaque = c.surfaceContainer.withValues(alpha: 1.0);
          expect(
            _contrastRatio(c.onSurface, surfaceOpaque),
            greaterThanOrEqualTo(4.5),
            reason: '${preset.id} light=$light onSurface vs surfaceContainer',
          );
          expect(
            _contrastRatio(c.onPrimary, c.primary),
            greaterThanOrEqualTo(4.5),
            reason: '${preset.id} light=$light onPrimary vs primary',
          );
          expect(
            _contrastRatio(c.onPrimaryContainer, c.primaryContainer),
            greaterThanOrEqualTo(4.5),
            reason:
                '${preset.id} light=$light onPrimaryContainer vs primaryContainer',
          );
        }
      }
    });
  });

  group('AppSettings panelScheme', () {
    test('默认值与 JSON 序列化往返正确', () {
      final def = AppSettings.fromJson(const {});
      expect(def.panelScheme, 'monet');

      final s = AppSettings(panelScheme: 'sage');
      final json = s.toJson();
      expect(json['panelScheme'], 'sage');
      final restored = AppSettings.fromJson(json);
      expect(restored.panelScheme, 'sage');
    });
  });
}

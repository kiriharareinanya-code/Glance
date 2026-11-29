/// 控制面板的 Material Design 3 Expressive（MD3E）视觉 Token 与通用组件。
///
/// 采用 MD3E Tonal Surface 色彩层级、分段大圆角设置组（外圆 22px / 内圆 6px）、
/// 胶囊导航与开关、Tonal 胶囊按钮、独立状态隔离拖动滑块与统一动效系统。
library;

import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter/services.dart';
import 'package:material_color_utilities/material_color_utilities.dart';

/// MD3E 卡片与英雄容器外圆角
const double kMd3CardRadius = 24;

/// MD3E 分组项外端大圆角 / 相邻内侧小圆角
const double kMd3OuterRadius = 22;
const double kMd3InnerRadius = 6;

/// MD3E 统一动效常量（Material 3 Emphasized 非线性加减速 + 可控弹簧回稳）
const Duration kMd3Fast = Duration(milliseconds: 180);
const Duration kMd3Medium = Duration(milliseconds: 280);
const Duration kMd3Slow = Duration(milliseconds: 400);
const Curve kMd3Curve = Cubic(0.05, 0.7, 0.1, 1.0);
const Curve kMd3ExitCurve = Cubic(0.3, 0.0, 0.8, 0.15);
const Curve kMd3SpringCurve = Cubic(0.22, 1.16, 0.36, 1.0);

/// 控制面板预设配色项。
class PanelSchemePreset {
  const PanelSchemePreset({
    required this.id,
    required this.label,
    required this.seed,
  });

  final String id;
  final String label;
  final Color seed;
}

/// 控制面板可选配色方案（首项跟随壁纸莫奈，其余为静态精选方案）。
const List<PanelSchemePreset> kPanelSchemePresets = [
  PanelSchemePreset(id: 'monet', label: '壁纸莫奈', seed: Color(0xFF8B74E8)),
  PanelSchemePreset(id: 'violet', label: '暮雾紫', seed: Color(0xFF8B74E8)),
  PanelSchemePreset(id: 'sage', label: '松烟绿', seed: Color(0xFF4E9A78)),
  PanelSchemePreset(id: 'amber', label: '琥珀金', seed: Color(0xFFD4924A)),
  PanelSchemePreset(id: 'rose', label: '绯樱粉', seed: Color(0xFFD46E8A)),
  PanelSchemePreset(id: 'teal', label: '青岚蓝', seed: Color(0xFF3D95A8)),
  PanelSchemePreset(id: 'slate', label: '极简石墨', seed: Color(0xFF7A8294)),
];

/// MD3E Tonal Surface 色彩系统（由 Google `material_color_utilities` HCT 动态派生）。
class PanelColors {
  const PanelColors._({
    required this.light,
    required this.canvasBg,
    required this.sidebarBg,
    required this.surfaceContainer,
    required this.surfaceContainerHigh,
    required this.surfaceContainerHighest,
    required this.outlineVariant,
    required this.onSurface,
    required this.onSurfaceVariant,
    required this.onSurfaceMuted,
    required this.primary,
    required this.onPrimary,
    required this.primaryContainer,
    required this.onPrimaryContainer,
    required this.secondaryContainer,
    required this.onSecondaryContainer,
    required this.tertiaryContainer,
    required this.onTertiaryContainer,
    required this.hoverOverlay,
    required this.error,
    required this.errorContainer,
    required this.onErrorContainer,
    required this.success,
    required this.warning,
  });

  factory PanelColors(bool light) =>
      PanelColors.fromSeed(light: light, seed: kPanelSchemePresets[1].seed);

  /// 根据明暗与 [seed] 色在 Pixel HCT 空间生成标准 Material 3 动态色彩层级。
  ///
  /// 结果按 (明暗, 种子色) 缓存：面板里 `_c` 每次访问都会走到这里，一次
  /// build 几百次。MCU 的 DynamicScheme 逐色解算比旧的 OKLCH 公式重得多，
  /// 不缓存的话每帧都在重复解算，直接把入场/切页/展开动画的帧率拖没了。
  factory PanelColors.fromSeed({required bool light, required Color seed}) {
    final key = (seed.toARGB32() << 1) | (light ? 1 : 0);
    final hit = _cache[key];
    if (hit != null) return hit;
    if (_cache.length >= 64) _cache.clear();
    return _cache[key] = _compute(light: light, seed: seed);
  }

  static final Map<int, PanelColors> _cache = <int, PanelColors>{};

  static PanelColors _compute({required bool light, required Color seed}) {
    final hct = Hct.fromInt(seed.toARGB32());
    final DynamicScheme scheme = hct.chroma < 12.0
        ? SchemeNeutral(
            sourceColorHct: hct,
            isDark: !light,
            contrastLevel: 0.0,
          )
        : SchemeTonalSpot(
            sourceColorHct: hct,
            isDark: !light,
            contrastLevel: 0.0,
          );

    return PanelColors._(
      light: light,
      canvasBg: Color(scheme.surface).withValues(alpha: light ? 0.88 : 0.86),
      sidebarBg: Color(
        scheme.surfaceContainerLow,
      ).withValues(alpha: light ? 0.91 : 0.89),
      surfaceContainer: Color(
        scheme.surfaceContainer,
      ).withValues(alpha: light ? 0.96 : 0.92),
      surfaceContainerHigh: Color(
        scheme.surfaceContainerHigh,
      ).withValues(alpha: light ? 1.0 : 0.95),
      surfaceContainerHighest: Color(scheme.surfaceContainerHighest),
      outlineVariant: Color(scheme.outlineVariant),
      onSurface: Color(scheme.onSurface),
      onSurfaceVariant: Color(scheme.onSurfaceVariant),
      onSurfaceMuted: Color(scheme.outline),
      primary: Color(scheme.primary),
      onPrimary: Color(scheme.onPrimary),
      primaryContainer: Color(scheme.primaryContainer),
      onPrimaryContainer: Color(scheme.onPrimaryContainer),
      secondaryContainer: Color(scheme.secondaryContainer),
      onSecondaryContainer: Color(scheme.onSecondaryContainer),
      tertiaryContainer: Color(scheme.tertiaryContainer),
      onTertiaryContainer: Color(scheme.onTertiaryContainer),
      hoverOverlay: Color(scheme.onSurface).withValues(
        alpha: light ? 0.05 : 0.07,
      ),
      error: Color(scheme.error),
      errorContainer: Color(scheme.errorContainer),
      onErrorContainer: Color(scheme.onErrorContainer),
      success: light ? const Color(0xFF146C2E) : const Color(0xFF81D88A),
      warning: light ? const Color(0xFF8A5000) : const Color(0xFFFFD97D),
    );
  }

  /// 按方案 id 与壁纸主色解析目标 [PanelColors]。
  static PanelColors resolve({
    required bool light,
    required String schemeId,
    Color? wallpaperSeed,
  }) {
    if (schemeId == 'monet') {
      return PanelColors.fromSeed(
        light: light,
        seed: wallpaperSeed ?? kPanelSchemePresets.first.seed,
      );
    }
    for (final preset in kPanelSchemePresets) {
      if (preset.id == schemeId) {
        return PanelColors.fromSeed(light: light, seed: preset.seed);
      }
    }
    return PanelColors.fromSeed(light: light, seed: kPanelSchemePresets[1].seed);
  }

  final bool light;
  final Color canvasBg;
  final Color sidebarBg;
  final Color surfaceContainer;
  final Color surfaceContainerHigh;
  final Color surfaceContainerHighest;
  final Color outlineVariant;
  final Color onSurface;
  final Color onSurfaceVariant;
  final Color onSurfaceMuted;
  final Color primary;
  final Color onPrimary;
  final Color primaryContainer;
  final Color onPrimaryContainer;
  final Color secondaryContainer;
  final Color onSecondaryContainer;
  final Color tertiaryContainer;
  final Color onTertiaryContainer;
  final Color hoverOverlay;
  final Color error;
  final Color errorContainer;
  final Color onErrorContainer;
  final Color success;
  final Color warning;
}

enum Md3BannerTone { info, warning, error, success }

enum Md3PillVariant { filled, tonal, dangerTonal }

/// 平滑展开/收起容器：收起时平滑压平高度并淡出，受 [animate] 控制。
class Md3Expandable extends StatelessWidget {
  const Md3Expandable({
    super.key,
    required this.expanded,
    required this.child,
    this.animate = true,
  });

  final bool expanded;
  final Widget child;
  final bool animate;

  @override
  Widget build(BuildContext context) {
    final dur = animate ? kMd3Medium : Duration.zero;
    return ClipRect(
      child: AnimatedSize(
        duration: dur,
        curve: kMd3Curve,
        alignment: Alignment.topCenter,
        child: AnimatedOpacity(
          duration: animate ? kMd3Fast : Duration.zero,
          curve: kMd3Curve,
          opacity: expanded ? 1.0 : 0.0,
          child: expanded
              ? child
              : const SizedBox(width: double.infinity, height: 0),
        ),
      ),
    );
  }
}

/// 仅在首次挂载时播放一次的轻量入场动效（后续 setState 不会重播）。
class Md3Entrance extends StatefulWidget {
  const Md3Entrance({
    super.key,
    required this.child,
    this.index = 0,
    this.animate = true,
  });

  final Widget child;
  final int index;
  final bool animate;

  @override
  State<Md3Entrance> createState() => _Md3EntranceState();
}

class _Md3EntranceState extends State<Md3Entrance>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: kMd3Medium,
  );
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _ctrl,
    curve: kMd3Curve,
  );
  late final Animation<double> _slide = CurvedAnimation(
    parent: _ctrl,
    curve: kMd3Curve,
  );
  Timer? _delayTimer;

  @override
  void initState() {
    super.initState();
    _ctrl.addStatusListener((s) {
      if (s == AnimationStatus.completed && mounted) {
        setState(() {});
      }
    });
    if (!widget.animate) {
      _ctrl.value = 1.0;
      return;
    }
    final delayMs = (widget.index.clamp(0, 4)) * 32;
    if (delayMs == 0) {
      _ctrl.forward();
    } else {
      _delayTimer = Timer(Duration(milliseconds: delayMs), () {
        if (mounted) _ctrl.forward();
      });
    }
  }

  @override
  void didUpdateWidget(covariant Md3Entrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.animate && _ctrl.value < 1.0) {
      _delayTimer?.cancel();
      _ctrl.value = 1.0;
    }
  }

  @override
  void dispose() {
    _delayTimer?.cancel();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.animate || _ctrl.isCompleted) return widget.child;
    return AnimatedBuilder(
      animation: _ctrl,
      child: RepaintBoundary(child: widget.child),
      builder: (context, child) => Opacity(
        opacity: _opacity.value,
        child: Transform.translate(
          offset: Offset(0, 10 * (1 - _slide.value)),
          child: child,
        ),
      ),
    );
  }
}

/// MD3 Expressive 分段圆角设置组：
/// 每项独立底色、3px 间隙，按首/中/末位置赋予 22px 与 6px 组合圆角。
class Md3Section extends StatelessWidget {
  const Md3Section({
    super.key,
    required this.colors,
    required this.title,
    this.icon,
    this.trailing,
    required this.children,
  });

  final PanelColors colors;
  final String title;
  final IconData? icon;
  final Widget? trailing;
  final List<Widget> children;

  static BorderRadius radiusFor(int index, int count) {
    if (count <= 1) {
      return BorderRadius.circular(kMd3OuterRadius);
    }
    if (index == 0) {
      return const BorderRadius.vertical(
        top: Radius.circular(kMd3OuterRadius),
        bottom: Radius.circular(kMd3InnerRadius),
      );
    }
    if (index == count - 1) {
      return const BorderRadius.vertical(
        top: Radius.circular(kMd3InnerRadius),
        bottom: Radius.circular(kMd3OuterRadius),
      );
    }
    return BorderRadius.circular(kMd3InnerRadius);
  }

  @override
  Widget build(BuildContext context) {
    final count = children.length;
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 0, 6, 10),
            child: Row(
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 16, color: colors.primary),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.15,
                      color: colors.primary,
                    ),
                  ),
                ),
                ?trailing,
              ],
            ),
          ),
          for (var i = 0; i < count; i++) ...[
            if (i > 0) const SizedBox(height: 3),
            Container(
              decoration: BoxDecoration(
                color: colors.surfaceContainer,
                borderRadius: radiusFor(i, count),
              ),
              clipBehavior: Clip.antiAlias,
              child: children[i],
            ),
          ],
        ],
      ),
    );
  }
}

/// 标准 MD3E 设置行：可选左侧 36px 图标容器 + 标题/说明 + 右侧控件 + 底部插槽。
class Md3SettingRow extends StatelessWidget {
  const Md3SettingRow({
    super.key,
    required this.colors,
    required this.title,
    this.subtitle,
    this.icon,
    this.trailing,
    this.bottom,
    this.padding = const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
    this.minHeight = 58,
  });

  final PanelColors colors;
  final String title;
  final String? subtitle;
  final IconData? icon;
  final Widget? trailing;
  final Widget? bottom;
  final EdgeInsetsGeometry padding;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: Padding(
        padding: padding,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (icon != null) ...[
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: colors.secondaryContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      icon,
                      size: 18,
                      color: colors.onSecondaryContainer,
                    ),
                  ),
                  const SizedBox(width: 14),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: colors.onSurface,
                        ),
                      ),
                      if (subtitle != null && subtitle!.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          subtitle!,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.45,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (trailing != null) ...[
                  const SizedBox(width: 16),
                  trailing!,
                ],
              ],
            ),
            if (bottom != null) ...[
              const SizedBox(height: 12),
              bottom!,
            ],
          ],
        ),
      ),
    );
  }
}

/// MD3 Expressive 开关（52×32 全胶囊轨道 + 按压拉伸回弹 + 放大勾选圆柄）。
class Md3Switch extends StatefulWidget {
  const Md3Switch({
    super.key,
    required this.colors,
    required this.value,
    required this.onChanged,
  });

  final PanelColors colors;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  State<Md3Switch> createState() => _Md3SwitchState();
}

class _Md3SwitchState extends State<Md3Switch> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    final on = widget.value;
    final thumbW = _pressed
        ? (on ? 28.0 : 22.0)
        : (on ? 24.0 : (_hover ? 18.0 : 16.0));
    final thumbH = on ? 24.0 : (_hover || _pressed ? 18.0 : 16.0);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _pressed = false;
      }),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: () => widget.onChanged(!on),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          curve: kMd3Curve,
          width: 52,
          height: 32,
          padding: EdgeInsets.symmetric(horizontal: on ? 4 : 7),
          decoration: BoxDecoration(
            color: on ? c.primary : c.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(999),
            border: on
                ? null
                : Border.all(
                    color: _hover ? c.onSurfaceVariant : c.outlineVariant,
                    width: 1.5,
                  ),
          ),
          alignment: on ? Alignment.centerRight : Alignment.centerLeft,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: kMd3SpringCurve,
            width: thumbW,
            height: thumbH,
            decoration: BoxDecoration(
              color: on ? c.onPrimary : c.onSurfaceVariant,
              borderRadius: BorderRadius.circular(999),
            ),
            alignment: Alignment.center,
            child: AnimatedSwitcher(
              duration: kMd3Fast,
              transitionBuilder: (child, anim) => ScaleTransition(
                scale: anim,
                child: FadeTransition(opacity: anim, child: child),
              ),
              child: on
                  ? Icon(
                      Icons.check_rounded,
                      key: const ValueKey('on'),
                      size: 15,
                      color: c.primary,
                    )
                  : const SizedBox.shrink(key: ValueKey('off')),
            ),
          ),
        ),
      ),
    );
  }
}

/// MD3 Expressive 全胶囊按钮（带悬停变色与按压微缩回弹）。
class Md3PillButton extends StatefulWidget {
  const Md3PillButton({
    super.key,
    required this.colors,
    required this.label,
    this.icon,
    this.variant = Md3PillVariant.tonal,
    this.onPressed,
  });

  final PanelColors colors;
  final String label;
  final IconData? icon;
  final Md3PillVariant variant;
  final VoidCallback? onPressed;

  @override
  State<Md3PillButton> createState() => _Md3PillButtonState();
}

class _Md3PillButtonState extends State<Md3PillButton> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    final enabled = widget.onPressed != null;

    final (Color bg, Color fg) = switch (widget.variant) {
      Md3PillVariant.filled => (c.primary, c.onPrimary),
      Md3PillVariant.tonal => (c.secondaryContainer, c.onSecondaryContainer),
      Md3PillVariant.dangerTonal => (c.errorContainer, c.onErrorContainer),
    };

    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _pressed = false;
      }),
      child: GestureDetector(
        onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
        onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
        onTapCancel: enabled ? () => setState(() => _pressed = false) : null,
        onTap: widget.onPressed,
        child: AnimatedScale(
          scale: enabled && _pressed ? 0.95 : 1.0,
          duration: const Duration(milliseconds: 110),
          curve: kMd3Curve,
          child: AnimatedOpacity(
            duration: kMd3Fast,
            opacity: enabled ? 1.0 : 0.45,
            child: AnimatedContainer(
              duration: kMd3Fast,
              curve: kMd3Curve,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              decoration: BoxDecoration(
                color: enabled && _hover
                    ? Color.alphaBlend(
                        fg.withValues(alpha: 0.08),
                        bg,
                      )
                    : bg,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.icon != null) ...[
                    Icon(widget.icon, size: 15, color: fg),
                    const SizedBox(width: 6),
                  ],
                  Text(
                    widget.label,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// MD3E 胶囊选择 Chip，选中态平滑展开左侧对勾与按压回弹。
class Md3ChoiceChip extends StatefulWidget {
  const Md3ChoiceChip({
    super.key,
    required this.colors,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final PanelColors colors;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<Md3ChoiceChip> createState() => _Md3ChoiceChipState();
}

class _Md3ChoiceChipState extends State<Md3ChoiceChip> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    final selected = widget.selected;
    final bg = selected
        ? c.primaryContainer
        : (_hover ? c.surfaceContainerHighest : c.surfaceContainerHigh);
    final fg = selected ? c.onPrimaryContainer : c.onSurfaceVariant;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _pressed = false;
      }),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _pressed ? 0.95 : 1.0,
          duration: const Duration(milliseconds: 110),
          curve: kMd3Curve,
          child: AnimatedContainer(
            duration: kMd3Fast,
            curve: kMd3Curve,
            padding: EdgeInsets.fromLTRB(selected ? 10 : 13, 6, 13, 6),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(999),
              border: selected
                  ? null
                  : Border.all(color: c.outlineVariant, width: 1),
            ),
            child: AnimatedSize(
              duration: kMd3Fast,
              curve: kMd3Curve,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (selected) ...[
                    Icon(Icons.check_rounded, size: 14, color: fg),
                    const SizedBox(width: 5),
                  ],
                  Text(
                    widget.label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: fg,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// MD3E 大圆角三选一卡片（主题 / 材质），带按压微缩与选中对勾缩放。
class Md3ChoiceCard extends StatefulWidget {
  const Md3ChoiceCard({
    super.key,
    required this.colors,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
    this.tag,
  });

  final PanelColors colors;
  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;
  final String? tag;

  @override
  State<Md3ChoiceCard> createState() => _Md3ChoiceCardState();
}

class _Md3ChoiceCardState extends State<Md3ChoiceCard> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    final selected = widget.selected;
    final bg = selected
        ? c.primaryContainer
        : (_hover ? c.surfaceContainerHighest : c.surfaceContainerHigh);
    final titleColor = selected ? c.onPrimaryContainer : c.onSurface;
    final subColor = selected
        ? c.onPrimaryContainer.withValues(alpha: 0.78)
        : c.onSurfaceVariant;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _pressed = false;
      }),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _pressed ? 0.98 : 1.0,
          duration: const Duration(milliseconds: 110),
          curve: kMd3Curve,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 190),
            curve: kMd3Curve,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(20),
              border: selected
                  ? Border.all(
                      color: c.primary.withValues(alpha: 0.45),
                      width: 1.5,
                    )
                  : null,
            ),
            child: Row(
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 190),
                  curve: kMd3Curve,
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: selected ? c.primary : c.surfaceContainerHighest,
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    widget.icon,
                    size: 19,
                    color: selected ? c.onPrimary : c.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    widget.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      color: titleColor,
                                    ),
                                  ),
                                ),
                                if (widget.tag != null) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1.5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: c.warning.withValues(
                                        alpha: c.light ? 0.14 : 0.18,
                                      ),
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(
                                        color: c.warning.withValues(
                                          alpha: c.light ? 0.34 : 0.40,
                                        ),
                                        width: 0.75,
                                      ),
                                    ),
                                    child: Text(
                                      widget.tag!,
                                      maxLines: 1,
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                        height: 1.15,
                                        color: c.warning,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: 4),
                          AnimatedSwitcher(
                            duration: kMd3Fast,
                            transitionBuilder: (child, anim) => ScaleTransition(
                              scale: anim,
                              child: FadeTransition(
                                opacity: anim,
                                child: child,
                              ),
                            ),
                            child: selected
                                ? Icon(
                                    Icons.check_circle_rounded,
                                    key: const ValueKey('checked'),
                                    size: 16,
                                    color: c.primary,
                                  )
                                : const SizedBox.shrink(
                                    key: ValueKey('unchecked'),
                                  ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        widget.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: subColor,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// MD3E 内联 tonal 提示横幅。
class Md3Banner extends StatelessWidget {
  const Md3Banner({
    super.key,
    required this.colors,
    required this.message,
    this.tone = Md3BannerTone.info,
  });

  final PanelColors colors;
  final String message;
  final Md3BannerTone tone;

  @override
  Widget build(BuildContext context) {
    final (IconData icon, Color fg, Color bg) = switch (tone) {
      Md3BannerTone.info => (
          Icons.info_outline_rounded,
          colors.onSecondaryContainer,
          colors.secondaryContainer,
        ),
      Md3BannerTone.warning => (
          Icons.warning_amber_rounded,
          colors.warning,
          colors.warning.withValues(alpha: colors.light ? 0.14 : 0.16),
        ),
      Md3BannerTone.error => (
          Icons.error_outline_rounded,
          colors.onErrorContainer,
          colors.errorContainer,
        ),
      Md3BannerTone.success => (
          Icons.check_circle_outline_rounded,
          colors.success,
          colors.success.withValues(alpha: colors.light ? 0.14 : 0.16),
        ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 17, color: fg),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12,
                height: 1.45,
                color: fg,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 单行中间省略路径框 + 悬停完整路径 + 胶囊复制按钮。
class Md3PathBox extends StatefulWidget {
  const Md3PathBox({
    super.key,
    required this.colors,
    required this.path,
  });

  final PanelColors colors;
  final String path;

  @override
  State<Md3PathBox> createState() => _Md3PathBoxState();
}

class _Md3PathBoxState extends State<Md3PathBox> {
  bool _copied = false;
  Timer? _resetTimer;

  @override
  void dispose() {
    _resetTimer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.path));
    if (!mounted) return;
    setState(() => _copied = true);
    _resetTimer?.cancel();
    _resetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  static String _elideMiddle(String s, int max) {
    if (s.runes.length <= max) return s;
    final chars = s.runes.map(String.fromCharCode).toList();
    final head = (max - 1) ~/ 2;
    final tail = max - 1 - head;
    return '${chars.take(head).join()}…${chars.skip(chars.length - tail).join()}';
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
      decoration: BoxDecoration(
        color: c.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(Icons.folder_outlined, size: 16, color: c.onSurfaceVariant),
          const SizedBox(width: 10),
          Expanded(
            child: Tooltip(
              message: widget.path,
              child: Text(
                _elideMiddle(widget.path, 62),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.clip,
                style: TextStyle(
                  fontSize: 12,
                  color: c.onSurface,
                  height: 1.35,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Md3PillButton(
            colors: c,
            icon: _copied ? Icons.check_rounded : Icons.content_copy_rounded,
            label: _copied ? '已复制' : '复制',
            variant: _copied ? Md3PillVariant.filled : Md3PillVariant.tonal,
            onPressed: _copy,
          ),
        ],
      ),
    );
  }
}

/// 独立拖动草稿状态隔离滑块，配合 MD3E 胶囊数值徽章。
class Md3DragSlider extends StatefulWidget {
  const Md3DragSlider({
    super.key,
    required this.colors,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.format,
    required this.onChanged,
    required this.onCommit,
    this.label,
    this.subtitle,
    this.valueWidth = 60,
  });

  final PanelColors colors;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final String Function(double) format;
  final ValueChanged<double> onChanged;
  final VoidCallback onCommit;
  final String? label;
  final String? subtitle;
  final double valueWidth;

  @override
  State<Md3DragSlider> createState() => _Md3DragSliderState();
}

class _Md3DragSliderState extends State<Md3DragSlider> {
  double? _dragging;

  void _handleChanged(double v) {
    setState(() => _dragging = v);
    widget.onChanged(v);
  }

  void _handleEnd() {
    setState(() => _dragging = null);
    widget.onCommit();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    final v = (_dragging ?? widget.value).clamp(widget.min, widget.max);
    final badge = Container(
      constraints: BoxConstraints(minWidth: widget.valueWidth),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: c.secondaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      alignment: Alignment.center,
      child: Text(
        widget.format(v),
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: c.onSecondaryContainer,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );

    if (widget.label == null) {
      return Row(
        children: [
          Expanded(
            child: Slider(
              value: v,
              min: widget.min,
              max: widget.max,
              divisions: widget.divisions,
              onChanged: _handleChanged,
              onChangeEnd: (_) => _handleEnd(),
            ),
          ),
          const SizedBox(width: 8),
          badge,
        ],
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            flex: 5,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.label!,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: c.onSurface,
                  ),
                ),
                if (widget.subtitle != null && widget.subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    widget.subtitle!,
                    style: TextStyle(
                      fontSize: 12,
                      color: c.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            flex: 6,
            child: Row(
              children: [
                Expanded(
                  child: Slider(
                    value: v,
                    min: widget.min,
                    max: widget.max,
                    divisions: widget.divisions,
                    onChanged: _handleChanged,
                    onChangeEnd: (_) => _handleEnd(),
                  ),
                ),
                const SizedBox(width: 10),
                badge,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 组件库卡片悬停反馈：轻微上浮、微缩放与 MD3E 柔和投影。
class Md3TileHover extends StatefulWidget {
  const Md3TileHover({
    super.key,
    required this.colors,
    required this.child,
    this.animate = true,
  });

  final PanelColors colors;
  final Widget child;
  final bool animate;

  @override
  State<Md3TileHover> createState() => _Md3TileHoverState();
}

class _Md3TileHoverState extends State<Md3TileHover> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    final dur = widget.animate ? const Duration(milliseconds: 180) : Duration.zero;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedScale(
        scale: _hover ? 1.012 : 1.0,
        duration: dur,
        curve: kMd3Curve,
        child: AnimatedContainer(
          duration: dur,
          curve: kMd3Curve,
          transform: Matrix4.translationValues(0, _hover ? -4 : 0, 0),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(kMd3CardRadius),
            boxShadow: [
              if (_hover)
                BoxShadow(
                  color: c.light
                      ? const Color(0x1E191C24)
                      : const Color(0x46000000),
                  blurRadius: 22,
                  offset: const Offset(0, 8),
                ),
            ],
          ),
          child: widget.child,
        ),
      ),
    );
  }
}

/// 管理 TextEditingController 生命周期的文本框封装。
class Md3TextBox extends StatefulWidget {
  const Md3TextBox({
    super.key,
    required this.initial,
    this.placeholder,
    this.onSubmitted,
  });

  final String initial;
  final String? placeholder;
  final ValueChanged<String>? onSubmitted;

  @override
  State<Md3TextBox> createState() => _Md3TextBoxState();
}

class _Md3TextBoxState extends State<Md3TextBox> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextBox(
      controller: _controller,
      placeholder: widget.placeholder,
      onSubmitted: widget.onSubmitted,
    );
  }
}

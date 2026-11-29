/// 首次使用引导（OOBE）：Material Design 3 Expressive（MD3E）4 步交互向导。
///
/// 在独立设置窗口内以柔和 Tonal 表面、动态莫奈配色、大圆角卡片与水平滑动过渡
/// 引导用户完成：欢迎介绍 → 材质与莫奈主题 → 桌面小组件勾选 → 启动与排版就绪。
library;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/material.dart' show Icons;

import '../model/settings.dart';
import '../native/native_bridge.dart';
import '../store/store.dart';
import '../widgets/kit.dart' show iconDataFor;
import '../widgets/spec.dart';
import 'panel_app.dart' show panelThemeRevision;
import 'panel_theme.dart';
import 'wallpaper.dart';
import 'window_chrome.dart';

class OobeFlow extends StatefulWidget {
  const OobeFlow({
    super.key,
    required this.state,
    required this.store,
    required this.colors,
    required this.onSettingsChanged,
    required this.onComplete,
    required this.onSkip,
    this.onCloseWindow,
    this.showWindowChrome = true,
  });

  final AppState state;
  final Store store;
  final PanelColors colors;
  final VoidCallback onSettingsChanged;
  final void Function(Set<String> selectedPluginIds) onComplete;
  final VoidCallback onSkip;
  final VoidCallback? onCloseWindow;
  final bool showWindowChrome;

  @override
  State<OobeFlow> createState() => _OobeFlowState();
}

class _OobeFlowState extends State<OobeFlow> {
  static const int _totalSteps = 4;

  int _step = 0;
  bool _forward = true;
  bool _autoStart = false;

  late final Set<String> _selectedPlugins = () {
    final current = widget.state.cards.map((c) => c.pluginId).toSet();
    return current.isEmpty ? {'clock', 'weather', 'todo'} : current;
  }();

  AppSettings get _s => widget.state.settings;
  PanelColors get _c => widget.colors;
  bool get _anim => _s.animations;

  @override
  void initState() {
    super.initState();
    _loadAutoStart();
  }

  Future<void> _loadAutoStart() async {
    try {
      final on = await NativeBridge.isAutoStart();
      if (mounted) setState(() => _autoStart = on);
    } catch (_) {
      // 测试环境或无原生通道时保持默认 false
    }
  }

  Future<void> _toggleAutoStart(bool v) async {
    setState(() => _autoStart = v);
    try {
      await NativeBridge.setAutoStart(v);
    } catch (_) {}
  }

  void _goStep(int next) {
    final clamped = next.clamp(0, _totalSteps - 1);
    if (clamped == _step) return;
    setState(() {
      _forward = clamped > _step;
      _step = clamped;
    });
  }

  void _updateSettings(VoidCallback mutate, {bool bumpTheme = false}) {
    setState(mutate);
    if (bumpTheme) panelThemeRevision.value++;
    widget.onSettingsChanged();
  }

  @override
  Widget build(BuildContext context) {
    final content = Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: _c.canvasBg),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _topBar(),
            Expanded(
              child: AnimatedSwitcher(
                duration: _anim ? kMd3Medium : Duration.zero,
                reverseDuration: _anim ? kMd3Fast : Duration.zero,
                switchInCurve: kMd3Curve,
                switchOutCurve: kMd3ExitCurve,
                transitionBuilder: (child, animation) {
                  if (!_anim) return child;
                  final isIncoming = child.key == ValueKey('oobe_step_$_step');
                  final beginDx = isIncoming
                      ? (_forward ? 0.05 : -0.05)
                      : (_forward ? -0.05 : 0.05);
                  final slide = CurvedAnimation(
                    parent: animation,
                    curve: kMd3Curve,
                  );
                  return FadeTransition(
                    opacity: animation,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: Offset(beginDx, 0),
                        end: Offset.zero,
                      ).animate(slide),
                      child: child,
                    ),
                  );
                },
                child: KeyedSubtree(
                  key: ValueKey('oobe_step_$_step'),
                  child: _buildStepBody(),
                ),
              ),
            ),
            _bottomBar(),
          ],
        ),
      ],
    );

    if (!widget.showWindowChrome) return content;

    return Stack(
      fit: StackFit.expand,
      children: [
        content,
        ...resizeHandles(NativeWindow.panel),
        Positioned.fill(
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: const BorderRadius.all(Radius.circular(12)),
                border: Border.fromBorderSide(
                  BorderSide(color: _c.outlineVariant),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _topBar() {
    return SizedBox(
      height: 54,
      child: Stack(
        children: [
          Positioned.fill(
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: widget.showWindowChrome
                  ? (e) => beginWindowDrag(NativeWindow.panel, e)
                  : null,
              child: Row(
                children: [
                  const SizedBox(width: 20),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: Image.asset(
                      'assets/logo.png',
                      width: 20,
                      height: 20,
                      filterQuality: FilterQuality.medium,
                      errorBuilder: (_, _, _) => Icon(
                        Icons.auto_awesome_rounded,
                        size: 18,
                        color: _c.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    'Glance · 一瞥',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: _c.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
          Align(
            alignment: Alignment.center,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < _totalSteps; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  AnimatedContainer(
                    duration: _anim ? kMd3Fast : Duration.zero,
                    curve: kMd3Curve,
                    width: i == _step ? 28 : (i < _step ? 12 : 8),
                    height: 8,
                    decoration: BoxDecoration(
                      color: i == _step
                          ? _c.primary
                          : i < _step
                              ? _c.primary.withValues(alpha: 0.45)
                              : _c.outlineVariant,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ],
              ],
            ),
          ),
          Positioned(
            right: 6,
            top: 4,
            bottom: 4,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Md3PillButton(
                  colors: _c,
                  label: '跳过',
                  variant: Md3PillVariant.tonal,
                  onPressed: widget.onSkip,
                ),
                if (widget.showWindowChrome) ...[
                  const SizedBox(width: 6),
                  WindowButton(
                    icon: Icons.remove_rounded,
                    tooltip: '最小化',
                    light: _c.light,
                    onTap: () => NativeWindow.panel.minimize(),
                  ),
                  WindowButton(
                    icon: Icons.close_rounded,
                    tooltip: '关闭',
                    light: _c.light,
                    danger: true,
                    onTap: widget.onCloseWindow ??
                        () => NativeWindow.panel.hide(),
                  ),
                ] else
                  const SizedBox(width: 12),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _stepContainer({required Widget child}) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 36, vertical: 16),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: (constraints.maxHeight - 32).clamp(0.0, double.infinity),
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 740),
              child: child,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStepBody() => switch (_step) {
        0 => _welcomeStep(),
        1 => _appearanceStep(),
        2 => _widgetsStep(),
        _ => _readyStep(),
      };

  // ---------------- Step 0: 欢迎 ----------------

  Widget _welcomeStep() {
    const features = [
      (
        Icons.palette_outlined,
        'Pixel 莫奈取色',
        '自动提取壁纸清透色板，面板与卡片浑然一体',
      ),
      (
        Icons.blur_on_rounded,
        '毛玻璃与云母',
        '实时采样壁纸模糊，支持自定义染色与圆角',
      ),
      (
        Icons.grid_view_rounded,
        '智能桌面排版',
        '自动避让桌面图标，轻量常驻不打扰工作',
      ),
    ];

    return _stepContainer(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 96,
            height: 96,
            decoration: BoxDecoration(
              color: _c.primaryContainer,
              borderRadius: BorderRadius.circular(32),
            ),
            alignment: Alignment.center,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: Image.asset(
                'assets/logo.png',
                width: 58,
                height: 58,
                filterQuality: FilterQuality.medium,
                errorBuilder: (_, _, _) => Icon(
                  Icons.widgets_rounded,
                  size: 46,
                  color: _c.onPrimaryContainer,
                ),
              ),
            ),
          ),
          const SizedBox(height: 22),
          Text(
            '欢迎使用 Glance · 一瞥',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 28,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.3,
              color: _c.onSurface,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '为 Windows 桌面而生的轻量动态小组件，融于壁纸、一瞥即得。',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13.5,
              height: 1.5,
              color: _c.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 28),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < features.length; i++) ...[
                if (i > 0) const SizedBox(width: 12),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: _c.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(22),
                      border: Border.all(color: _c.outlineVariant, width: 1),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(
                            color: _c.secondaryContainer,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          alignment: Alignment.center,
                          child: Icon(
                            features[i].$1,
                            size: 19,
                            color: _c.onSecondaryContainer,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          features[i].$2,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: _c.onSurface,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          features[i].$3,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.45,
                            color: _c.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  // ---------------- Step 1: 视觉风格 ----------------

  Widget _appearanceStep() {
    final monetOn =
        _s.autoColorFromWallpaper || _s.autoForegroundFromWallpaper;
    return _stepContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '定制你的桌面质感',
            style: TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w700,
              color: _c.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '以下改动会实时同步到桌面卡片与当前窗口。',
            style: TextStyle(fontSize: 13, color: _c.onSurfaceVariant),
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              Expanded(
                child: Md3ChoiceCard(
                  colors: _c,
                  icon: Icons.blur_on_rounded,
                  title: '毛玻璃',
                  subtitle: '柔和桌面模糊',
                  selected: _s.material == 'acrylic',
                  onTap: () => _updateSettings(() => _s.material = 'acrylic'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Md3ChoiceCard(
                  colors: _c,
                  icon: Icons.water_drop_outlined,
                  title: '液态玻璃',
                  subtitle: '折射与自然流动',
                  tag: '高算力占用',
                  selected: _s.material == 'liquid',
                  onTap: () => _updateSettings(() => _s.material = 'liquid'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Md3ChoiceCard(
                  colors: _c,
                  icon: Icons.layers_outlined,
                  title: '云母',
                  subtitle: '轻量静态壁纸',
                  selected: _s.material == 'mica',
                  onTap: () => _updateSettings(() => _s.material = 'mica'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Md3Section(
            colors: _c,
            title: '配色与明暗',
            icon: Icons.palette_outlined,
            children: [
              Md3SettingRow(
                colors: _c,
                icon: Icons.brightness_6_outlined,
                title: '窗口明暗主题',
                subtitle: '控制设置向导界面明暗，桌面卡片会自动适配壁纸亮度。',
                trailing: Wrap(
                  spacing: 8,
                  children: [
                    for (final item in const [
                      ('auto', '跟随系统'),
                      ('light', '浅色'),
                      ('dark', '深色'),
                    ])
                      Md3ChoiceChip(
                        colors: _c,
                        label: item.$2,
                        selected: _s.theme == item.$1,
                        onTap: () => _updateSettings(
                          () => _s.theme = item.$1,
                          bumpTheme: true,
                        ),
                      ),
                  ],
                ),
              ),
              Md3SettingRow(
                colors: _c,
                icon: Icons.color_lens_outlined,
                title: '壁纸莫奈取色',
                subtitle: '自动跟随当前桌面壁纸提取清透卡片底色与文字色相。',
                trailing: Md3Switch(
                  colors: _c,
                  value: monetOn,
                  onChanged: (v) => _updateSettings(() {
                    _s.autoColorFromWallpaper = v;
                    _s.autoForegroundFromWallpaper = v;
                  }),
                ),
                bottom: Md3Expandable(
                  expanded: monetOn,
                  animate: _anim,
                  child: AnimatedBuilder(
                    animation: Listenable.merge(
                        [Wallpaper.themeSets, Wallpaper.palette]),
                    builder: (context, _) {
                      final sets = Wallpaper.themeSets.value;
                      final fallback = Wallpaper.palette.value;
                      final count =
                          sets.isNotEmpty ? sets.length : fallback.length;
                      if (count == 0) return const SizedBox.shrink();
                      return Row(
                        children: [
                          Text(
                            '当前壁纸套色',
                            style: TextStyle(
                              fontSize: 12,
                              color: _c.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 10),
                          for (var i = 0; i < count; i++) ...[
                            Container(
                              width: 20,
                              height: 20,
                              margin: const EdgeInsets.only(right: 6),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  stops: const [0.5, 0.5],
                                  colors: [
                                    i < sets.length
                                        ? sets[i].surfaceTint
                                        : fallback[i],
                                    i < sets.length
                                        ? sets[i].accent
                                        : fallback[i],
                                  ],
                                ),
                                border: Border.all(
                                  color: _s.paletteIndex == i
                                      ? _c.primary
                                      : _c.outlineVariant,
                                  width: _s.paletteIndex == i ? 2 : 1,
                                ),
                              ),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ),
              Md3SettingRow(
                colors: _c,
                icon: Icons.auto_fix_high_outlined,
                title: '面板主题色',
                subtitle: '选择控制面板的预设色调，或跟随桌面壁纸莫奈色。',
                bottom: AnimatedBuilder(
                  animation: Listenable.merge([
                    Wallpaper.dominantSeed,
                    Wallpaper.dominantColor,
                  ]),
                  builder: (context, _) {
                    final wallColor = Wallpaper.dominantSeed.value ??
                        Wallpaper.dominantColor.value;
                    return Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final preset in kPanelSchemePresets)
                          _schemePill(
                            preset,
                            preset.id == 'monet'
                                ? (wallColor ?? preset.seed)
                                : preset.seed,
                          ),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _schemePill(PanelSchemePreset preset, Color dotColor) {
    final selected = _s.panelScheme == preset.id;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => _updateSettings(
          () => _s.panelScheme = preset.id,
          bumpTheme: true,
        ),
        child: AnimatedContainer(
          duration: _anim ? kMd3Fast : Duration.zero,
          curve: kMd3Curve,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: selected ? _c.primaryContainer : _c.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected ? _c.primary : _c.outlineVariant,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 7),
              Text(
                preset.label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? _c.onPrimaryContainer : _c.onSurface,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------- Step 2: 挑选小组件 ----------------

  Widget _widgetsStep() {
    return _stepContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '挑选桌面小组件',
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w700,
                        color: _c.onSurface,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '勾选想立即摆上桌面的卡片，之后随时可在控制面板增删或改尺寸。',
                      style: TextStyle(
                        fontSize: 13,
                        color: _c.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: _c.secondaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '已选 ${_selectedPlugins.length} 项',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: _c.onSecondaryContainer,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          LayoutBuilder(
            builder: (context, constraints) {
              final twoCol = constraints.maxWidth >= 520;
              final itemW = twoCol
                  ? (constraints.maxWidth - 12) / 2
                  : constraints.maxWidth;
              return Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final spec in kBuiltinSpecs)
                    SizedBox(
                      width: itemW,
                      child: Md3ChoiceCard(
                        colors: _c,
                        icon: iconDataFor(spec.icon),
                        title: '${spec.name}（推荐 ${spec.defaultSize}）',
                        subtitle: spec.description,
                        selected: _selectedPlugins.contains(spec.id),
                        onTap: () {
                          setState(() {
                            if (!_selectedPlugins.add(spec.id)) {
                              _selectedPlugins.remove(spec.id);
                            }
                          });
                        },
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  // ---------------- Step 3: 准备就绪 ----------------

  Widget _readyStep() {
    return _stepContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(
                color: _c.primaryContainer,
                borderRadius: BorderRadius.circular(28),
              ),
              alignment: Alignment.center,
              child: Icon(
                Icons.auto_awesome_rounded,
                size: 38,
                color: _c.primary,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            '一切准备就绪',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 25,
              fontWeight: FontWeight.w700,
              color: _c.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '随时右键桌面卡片调整设置，或点击系统托盘图标打开控制面板。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: _c.onSurfaceVariant),
          ),
          const SizedBox(height: 22),
          Md3Section(
            colors: _c,
            title: '快速偏好',
            icon: Icons.tune_outlined,
            children: [
              Md3SettingRow(
                colors: _c,
                icon: Icons.rocket_launch_outlined,
                title: '开机自动启动',
                subtitle: '随 Windows 登录后自动常驻桌面，仅对当前用户生效。',
                trailing: Md3Switch(
                  colors: _c,
                  value: _autoStart,
                  onChanged: _toggleAutoStart,
                ),
              ),
              Md3SettingRow(
                colors: _c,
                icon: Icons.grid_on_rounded,
                title: '自动避让桌面图标',
                subtitle: '添加或刷新布局时优先选择空白桌面格子，避免遮挡图标。',
                trailing: Md3Switch(
                  colors: _c,
                  value: _s.avoidDesktopIcons,
                  onChanged: (v) =>
                      _updateSettings(() => _s.avoidDesktopIcons = v),
                ),
              ),
            ],
          ),
          Md3Banner(
            colors: _c,
            tone: Md3BannerTone.info,
            message: '提示：拖动卡片可自由排列；右键卡片即可打开对应设置与尺寸调整。',
          ),
        ],
      ),
    );
  }

  Widget _bottomBar() {
    final isLast = _step == _totalSteps - 1;
    return Container(
      padding: const EdgeInsets.fromLTRB(28, 12, 28, 18),
      decoration: BoxDecoration(
        color: _c.sidebarBg,
        border: Border(top: BorderSide(color: _c.outlineVariant, width: 1)),
      ),
      child: Row(
        children: [
          if (_step > 0)
            Md3PillButton(
              colors: _c,
              icon: Icons.arrow_back_rounded,
              label: '上一步',
              variant: Md3PillVariant.tonal,
              onPressed: () => _goStep(_step - 1),
            )
          else
            const SizedBox(width: 84),
          const Spacer(),
          Text(
            '第 ${_step + 1} / $_totalSteps 步',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: _c.onSurfaceVariant,
            ),
          ),
          const Spacer(),
          Md3PillButton(
            colors: _c,
            icon: isLast ? Icons.check_rounded : Icons.arrow_forward_rounded,
            label: isLast ? '开始使用' : '下一步',
            variant: Md3PillVariant.filled,
            onPressed: isLast
                ? () => widget.onComplete(Set<String>.from(_selectedPlugins))
                : () => _goStep(_step + 1),
          ),
        ],
      ),
    );
  }
}

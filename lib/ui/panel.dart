/// 控制面板：组件库 / 已放置 / 外观 / 其他 / 关于。
///
/// 采用 Material Design 3 Expressive（MD3E）设计风格：色调表面层级、
/// 全胶囊导航指示器与按钮、分段大圆角设置组、全屏居中限宽并保持滚动条贴边。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

import '../core/app_version.dart' show appVersion;
import '../core/logger.dart';
import '../core/paths.dart';
import '../core/theme.dart';
import '../model/card.dart';
import '../model/settings.dart';
import '../native/native_bridge.dart';
import '../store/store.dart';
import '../widgets/kit.dart' show iconDataFor;
import '../widgets/spec.dart';
import 'card_view.dart';
import 'monet.dart';
import 'panel_app.dart' show panelOobeRequest, panelThemeRevision;
import 'panel_preview.dart';
import 'panel_theme.dart';
import 'wallpaper.dart';
import 'window_chrome.dart';

/// 搜索框的关键词容器：焦点变化时也通过 [ping] 驱动结果浮层显隐。
class _SearchQuery extends ValueNotifier<String> {
  _SearchQuery(super.value);

  void ping() => notifyListeners();
}

class ControlPanel extends StatefulWidget {
  const ControlPanel({
    super.key,
    required this.state,
    required this.store,
    required this.onClose,
    required this.onChanged,
    required this.onAdd,
    required this.onRemove,
    this.canAdd,
    this.focusCardId,
    this.initialTab,
    this.embedded = true,
  });

  final bool embedded;
  final AppState state;
  final Store store;
  final VoidCallback onClose;
  final VoidCallback onChanged;
  final void Function(BuiltinSpec plugin) onAdd;
  final void Function(WidgetCard card) onRemove;
  final bool Function(String pluginId)? canAdd;
  final String? focusCardId;
  final int? initialTab;

  @override
  State<ControlPanel> createState() => _ControlPanelState();
}

class _ControlPanelState extends State<ControlPanel> {
  late int _tab = widget.initialTab ?? (widget.focusCardId != null ? 1 : 0);
  late int _prevTab = _tab;

  void _selectTab(int index) {
    if (_tab == index) return;
    setState(() {
      _prevTab = _tab;
      _tab = index;
    });
  }

  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final _SearchQuery _query = _SearchQuery('');
  final Map<int, ScrollController> _pageScroll = {};

  bool _autoScrolling = false;
  Offset? _autoScrollOrigin;
  double _autoScrollBase = 0;

  PackageInfo? _pkgInfo;
  Color? _pickedColor;
  bool? _autoStart;
  String? _backupHint;
  bool _backupFailed = false;
  Brightness? _lastBrightness;

  /// 已放置页面展开状态的卡片 id 集合。
  late final Set<String> _expandedCards = _initialExpandedCards();

  Map<String, Object?> _settingsSnapshot = const {};
  Timer? _commitTimer;

  final Map<String, bool> _bgFiles = {};
  final Set<String> _bgStatsInFlight = <String>{};

  static const double _sideMin = 196;
  static const double _sideMax = 340;
  static const double _sideHandleHit = 7;

  late final ValueNotifier<double> _sideW =
      ValueNotifier<double>(_s.sidebarWidth.clamp(_sideMin, _sideMax));

  double? _sideDragStartX;
  double _sideDragStartW = 0;

  AppSettings get _s => widget.state.settings;

  PanelColors get _c => PanelColors.resolve(
        light: effectiveBrightness(_s) == Brightness.light,
        schemeId: _s.panelScheme,
        wallpaperSeed:
            Wallpaper.dominantSeed.value ?? Wallpaper.dominantColor.value,
      );

  Set<String> _initialExpandedCards() {
    final cards = widget.state.cards;
    if (cards.isEmpty) return <String>{};
    if (widget.focusCardId != null) {
      return {widget.focusCardId!};
    }
    if (cards.length <= 2) {
      return {for (final c in cards) c.id};
    }
    return {cards.first.id};
  }

  @override
  void initState() {
    super.initState();
    _lastBrightness = effectiveBrightness(_s);
    _settingsSnapshot = widget.state.settings.toJson();
    _searchFocus.addListener(_onSearchFocusChanged);
    _primeBgFileCache();
    Log.i('panel', '打开设置窗口（页 $_tab）');
    PackageInfo.fromPlatform().then((info) {
      if (mounted) setState(() => _pkgInfo = info);
    });
    NativeBridge.isAutoStart().then((on) {
      if (mounted) setState(() => _autoStart = on);
    });
  }

  void _onSearchFocusChanged() {
    if (mounted) _query.ping();
  }

  void _logSettingsDiff() {
    final now = widget.state.settings.toJson();
    if (_settingsSnapshot.isEmpty) {
      _settingsSnapshot = now;
      return;
    }
    final changed = describeSettingsDiff(_settingsSnapshot, now);
    if (changed.isNotEmpty) {
      Log.i('panel', '改设置 ${changed.join("；")}');
    }
    _settingsSnapshot = now;
  }

  void _commit() {
    _commitLive();
    setState(() {});
  }

  void _commitLive() {
    _logSettingsDiff();
    widget.store.save(widget.state);
    _maybeBumpThemeRevision();
    _commitTimer?.cancel();
    _commitTimer = Timer(const Duration(milliseconds: 260), () {
      _commitTimer = null;
      _maybeBumpThemeRevision();
      if (mounted) widget.onChanged();
    });
  }

  void _maybeBumpThemeRevision() {
    final now = effectiveBrightness(_s);
    if (now != _lastBrightness) {
      _lastBrightness = now;
      panelThemeRevision.value++;
    }
  }

  @override
  void didUpdateWidget(covariant ControlPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncSideWidthFromSettings();
    if (widget.focusCardId != null &&
        widget.focusCardId != oldWidget.focusCardId) {
      _expandedCards
        ..clear()
        ..add(widget.focusCardId!);
    }
  }

  @override
  void dispose() {
    if (_commitTimer?.isActive ?? false) {
      _commitTimer!.cancel();
      widget.onChanged();
    }
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _sideW.dispose();
    _query.dispose();
    for (final c in _pageScroll.values) {
      c.dispose();
    }
    super.dispose();
  }

  // ---------------- 背景图异步缓存 ----------------

  void _primeBgFileCache() {
    final dir = p.join(widget.store.dir, 'bg');
    for (final card in widget.state.cards) {
      final name = card.settings['bgImage'] as String?;
      if (name == null || name.isEmpty) continue;
      _bgFiles[name] = File(p.join(dir, name)).existsSync();
    }
  }

  bool _bgFileReady(String name) {
    final cached = _bgFiles[name];
    if (cached != null) return cached;
    if (!_bgStatsInFlight.add(name)) return false;
    File(p.join(widget.store.dir, 'bg', name)).exists().then((ok) {
      _bgStatsInFlight.remove(name);
      if (!mounted || _bgFiles[name] == ok) return;
      _bgFiles[name] = ok;
      setState(() {});
    });
    return false;
  }

  // ---------------- 窗口框架与导航 ----------------

  /// 导航元数据（索引顺序与外部跳转契约一致，不可重排）。
  static const List<(int, IconData, String)> _navItems = [
    (0, Icons.widgets_outlined, '组件库'),
    (1, Icons.dashboard_customize_outlined, '已放置'),
    (2, Icons.palette_outlined, '外观'),
    (3, Icons.tune_outlined, '其他'),
  ];

  @override
  Widget build(BuildContext context) {
    final body = Column(
      children: [
        if (!widget.embedded) _titleBar(),
        Expanded(child: _navigation()),
      ],
    );

    final layered = Stack(
      fit: StackFit.expand,
      children: [
        if (!widget.embedded) ColoredBox(color: _c.canvasBg),
        body,
        if (!widget.embedded) _searchResultsPanel(),
      ],
    );

    if (!widget.embedded) {
      return Stack(
        fit: StackFit.expand,
        children: [
          layered,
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

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            onTap: widget.onClose,
            child: const ColoredBox(color: Color(0x99000000)),
          ),
        ),
        Center(
          child: Container(
            width: 820,
            height: 600,
            decoration: BoxDecoration(
              color: _c.canvasBg.withValues(alpha: 1.0),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: _c.outlineVariant),
            ),
            clipBehavior: Clip.antiAlias,
            child: body,
          ),
        ),
      ],
    );
  }

  Widget _navigation() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sidebar(),
        _sidebarResizer(),
        Expanded(child: _pageSwitcher()),
      ],
    );
  }

  // ---------------- 侧栏与拖拽调节 ----------------

  void _onSideDragStart(DragStartDetails d) {
    _sideDragStartX = d.globalPosition.dx;
    _sideDragStartW = _sideW.value;
  }

  void _onSideDragUpdate(DragUpdateDetails d) {
    final x0 = _sideDragStartX;
    if (x0 == null) return;
    final next = (_sideDragStartW + (d.globalPosition.dx - x0))
        .clamp(_sideMin, _sideMax);
    if (next != _sideW.value) _sideW.value = next;
  }

  void _onSideDragEnd(DragEndDetails d) {
    _sideDragStartX = null;
    _s.sidebarWidth = _sideW.value;
    widget.onChanged();
  }

  void _resetSideWidth() {
    _sideW.value = kSidebarWidthDefault.clamp(_sideMin, _sideMax);
    _s.sidebarWidth = _sideW.value;
    widget.onChanged();
  }

  void _syncSideWidthFromSettings() {
    final next = _s.sidebarWidth.clamp(_sideMin, _sideMax);
    if (next != _sideW.value) _sideW.value = next;
  }

  Widget _sidebarResizer() {
    return ValueListenableBuilder<double>(
      valueListenable: _sideW,
      builder: (context, _, _) {
        final hot = _sideDragStartX != null;
        return MouseRegion(
          cursor: SystemMouseCursors.resizeLeftRight,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragStart: _onSideDragStart,
            onHorizontalDragUpdate: _onSideDragUpdate,
            onHorizontalDragEnd: _onSideDragEnd,
            onDoubleTap: _resetSideWidth,
            child: SizedBox(
              width: _sideHandleHit,
              child: Center(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  curve: kMd3Curve,
                  width: hot ? 2.5 : 1,
                  color: hot ? _c.primary : _c.outlineVariant,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _sidebar() {
    return ValueListenableBuilder<double>(
      valueListenable: _sideW,
      builder: (context, sideW, child) => SizedBox(
        width: sideW,
        child: ColoredBox(color: _c.sidebarBg, child: child),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _brandCard(),
          const SizedBox(height: 6),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              children: [
                for (final (index, icon, title) in _navItems)
                  _navItem(
                    index,
                    icon,
                    title,
                    badgeCount:
                        index == 1 && widget.state.cards.isNotEmpty
                            ? widget.state.cards.length
                            : null,
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 14),
            child: _navItem(4, Icons.info_outline_rounded, '关于'),
          ),
        ],
      ),
    );
  }

  Widget _brandCard() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: _c.surfaceContainer,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Image.asset(
                'assets/logo.png',
                width: 38,
                height: 38,
                filterQuality: FilterQuality.medium,
              ),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Glance · 一瞥',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: _c.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '$appVersion · 桌面组件',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: _c.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// MD3 Navigation Drawer 胶囊导航项。
  Widget _navItem(
    int index,
    IconData icon,
    String title, {
    int? badgeCount,
  }) {
    final selected = _tab == index;
    final animDur = _s.animations ? kMd3Fast : Duration.zero;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: HoverButton(
        onPressed: () => _selectTab(index),
        builder: (context, states) {
          final hovered = states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.pressed);
          final Color bg;
          if (selected) {
            bg = _c.primaryContainer;
          } else if (hovered) {
            bg = _c.hoverOverlay;
          } else {
            bg = Colors.transparent;
          }
          final fg = selected ? _c.onPrimaryContainer : _c.onSurfaceVariant;
          return AnimatedContainer(
            duration: animDur,
            curve: kMd3Curve,
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              children: [
                AnimatedScale(
                  scale: selected ? 1.08 : 1.0,
                  duration: animDur,
                  curve: kMd3SpringCurve,
                  child: Icon(icon, size: 19, color: fg),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight:
                          selected ? FontWeight.w600 : FontWeight.w500,
                      color: selected ? _c.onPrimaryContainer : _c.onSurface,
                    ),
                  ),
                ),
                AnimatedSwitcher(
                  duration: animDur,
                  transitionBuilder: (child, anim) => ScaleTransition(
                    scale: anim,
                    child: FadeTransition(opacity: anim, child: child),
                  ),
                  child: badgeCount == null
                      ? const SizedBox.shrink(key: ValueKey('no-badge'))
                      : Container(
                          key: ValueKey('badge:$badgeCount:$selected'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: selected
                                ? _c.primary
                                : _c.secondaryContainer,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '$badgeCount',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: selected
                                  ? _c.onPrimary
                                  : _c.onSecondaryContainer,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  // ---------------- 搜索 ----------------

  static const List<(String, int, String, IconData)> _searchIndex = [
    ('组件 插件 磁贴 添加 组件库 市场 预览 第三方 倒数日 纪念日 倒计时 番茄钟 专注', 0, '组件库', Icons.widgets_outlined),
    (
      '已放置 卡片 磁贴 尺寸 移除 删除 布局 背景 歌词 天气 时钟 日历 待办 性能 倒数日 纪念日 倒计时 番茄钟 专注',
      1,
      '已放置',
      Icons.dashboard_customize_outlined,
    ),
    (
      '外观 网格 间距 吸附 对齐 锁定 动画 材质 毛玻璃 云母 圆角 透明度 染色 染色程度 '
          '底色 颜色 取色 莫奈 主题 深色 浅色 壁纸 刷新 模糊 图标 避开 避让 桌面网格',
      2,
      '外观',
      Icons.palette_outlined,
    ),
    (
      '面板配色 配色 主题色 莫奈 壁纸莫奈 自启 开机启动 启动 引导 向导 oobe 日志 备份 导出 导入 恢复 配置',
      3,
      '其他',
      Icons.tune_outlined,
    ),
    ('关于 版本 作者 数据目录', 4, '关于', Icons.info_outline_rounded),
  ];

  List<(String, int, IconData)> _searchResults(String q0) {
    final q = q0.trim().toLowerCase();
    if (q.isEmpty) return const [];
    return [
      for (final (keywords, tab, label, icon) in _searchIndex)
        if (keywords.toLowerCase().contains(q) ||
            label.toLowerCase().contains(q))
          (label, tab, icon),
    ];
  }

  Widget _searchBox() {
    return ValueListenableBuilder<String>(
      valueListenable: _query,
      builder: (context, text, _) {
        return SizedBox(
          width: 340,
          height: 34,
          child: TextBox(
            controller: _searchCtrl,
            focusNode: _searchFocus,
            placeholder: '查找设置',
            prefix: Padding(
              padding: const EdgeInsets.only(left: 12),
              child: Icon(
                Icons.search_rounded,
                size: 16,
                color: _c.onSurfaceVariant,
              ),
            ),
            suffix: AnimatedSwitcher(
              duration: _s.animations ? kMd3Fast : Duration.zero,
              transitionBuilder: (child, anim) => ScaleTransition(
                scale: anim,
                child: FadeTransition(opacity: anim, child: child),
              ),
              child: text.isEmpty
                  ? const SizedBox.shrink(key: ValueKey('empty'))
                  : GestureDetector(
                      key: const ValueKey('clear'),
                      onTap: () {
                        _searchCtrl.clear();
                        _query.value = '';
                      },
                      child: Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: Icon(
                          Icons.close_rounded,
                          size: 15,
                          color: _c.onSurfaceVariant,
                        ),
                      ),
                    ),
            ),
            decoration: WidgetStateProperty.all(
              BoxDecoration(
                color: _c.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(999),
                border: _searchFocus.hasFocus
                    ? Border.all(
                        color: _c.primary.withValues(alpha: 0.7),
                        width: 1.5,
                      )
                    : null,
              ),
            ),
            style: TextStyle(fontSize: 13, color: _c.onSurface),
            onChanged: (v) => _query.value = v,
          ),
        );
      },
    );
  }

  Widget _searchResultsPanel() {
    return ValueListenableBuilder<String>(
      valueListenable: _query,
      builder: (context, query, _) {
        final results = _searchResults(query);
        if (results.isEmpty || !_searchFocus.hasFocus) {
          return const SizedBox.shrink();
        }
        return Positioned(
          top: 54,
          left: 0,
          right: 0,
          child: Center(
            child: TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: 1),
              duration: const Duration(milliseconds: 160),
              curve: kMd3Curve,
              builder: (context, t, child) => Opacity(
                opacity: t,
                child: Transform.translate(
                  offset: Offset(0, -6 * (1 - t)),
                  child: child,
                ),
              ),
              child: Container(
                width: 360,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: _c.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: _c.outlineVariant),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x3D000000),
                      blurRadius: 24,
                      offset: Offset(0, 10),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (label, tab, icon) in results)
                      _searchResultRow(label, tab, icon),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _searchResultRow(String label, int tab, IconData icon) {
    return HoverButton(
      onPressed: () {
        _selectTab(tab);
        _query.value = '';
        _searchCtrl.clear();
        _searchFocus.unfocus();
      },
      builder: (context, states) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: states.contains(WidgetState.hovered)
              ? _c.hoverOverlay
              : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: _c.secondaryContainer,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: Icon(icon, size: 15, color: _c.onSecondaryContainer),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Text(
                label,
                style: TextStyle(fontSize: 13, color: _c.onSurface),
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              size: 16,
              color: _c.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );
  }

  // ---------------- 标题栏与全屏自适应页面骨架 ----------------

  Widget _titleBar() {
    return SizedBox(
      height: 52,
      child: Stack(
        children: [
          Positioned.fill(
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) => beginWindowDrag(NativeWindow.panel, e),
              child: Row(
                children: [
                  const SizedBox(width: 18),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(5),
                    child: Image.asset(
                      'assets/logo.png',
                      width: 18,
                      height: 18,
                      filterQuality: FilterQuality.medium,
                    ),
                  ),
                  const SizedBox(width: 9),
                  Text(
                    'Glance 设置',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: _c.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
          Align(alignment: Alignment.center, child: _searchBox()),
          Positioned(
            right: 8,
            top: 0,
            bottom: 0,
            child: Row(
              children: [
                WindowButton(
                  icon: Icons.minimize_rounded,
                  tooltip: '最小化',
                  light: _c.light,
                  onTap: () => NativeWindow.panel.minimize(),
                ),
                WindowButton(
                  icon: Icons.crop_square_rounded,
                  tooltip: '最大化 / 还原',
                  light: _c.light,
                  onTap: () => NativeWindow.panel.toggleMaximize(),
                ),
                WindowButton(
                  icon: Icons.close_rounded,
                  tooltip: '关闭',
                  light: _c.light,
                  danger: true,
                  onTap: widget.onClose,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _currentPage() => switch (_tab) {
        0 => _pageFrame(
            '组件库',
            '浏览并添加内置桌面组件',
            _library(1360),
            maxWidth: 1360,
          ),
        1 => _pageFrame(
            '已放置',
            '管理桌面上的组件尺寸、背景与选项',
            _placed(880),
            maxWidth: 880,
            headerTrailing: _placedHeaderActions(),
          ),
        2 => _pageFrame(
            '外观',
            '自定义主题、卡片材质、配色与桌面网格布局',
            _appearance(880),
            maxWidth: 880,
          ),
        3 => _pageFrame(
            '其他',
            '管理启动项、运行日志与配置备份',
            _other(880),
            maxWidth: 880,
          ),
        _ => _pageFrame(
            '关于',
            null,
            _about(680),
            maxWidth: 680,
            centerHeader: true,
          ),
      };

  Widget _pageSwitcher() {
    final forward = _tab >= _prevTab;
    return ScrollbarTheme(
      data: const ScrollbarThemeData(
        thickness: 5,
        hoveringThickness: 9,
        crossAxisMargin: 8,
        hoveringCrossAxisMargin: 8,
        mainAxisMargin: 6,
        hoveringMainAxisMargin: 6,
        radius: Radius.circular(999),
        hoveringRadius: Radius.circular(999),
        minThumbLength: 48,
        expandContractAnimationDuration: Duration(milliseconds: 120),
        contractDelay: Duration(milliseconds: 200),
      ),
      child: AnimatedSwitcher(
        duration: _s.animations ? kMd3Medium : Duration.zero,
        reverseDuration:
            _s.animations ? const Duration(milliseconds: 110) : Duration.zero,
        switchInCurve: kMd3Curve,
        switchOutCurve: kMd3ExitCurve,
        transitionBuilder: (child, animation) {
          if (!_s.animations) return child;
          final isIncoming = child.key == ValueKey('page:$_tab');
          final dy = isIncoming ? (forward ? 0.025 : -0.025) : 0.0;
          final slide = CurvedAnimation(
            parent: animation,
            curve: kMd3Curve,
          );
          return FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: Offset(0, dy),
                end: Offset.zero,
              ).animate(slide),
              child: child,
            ),
          );
        },
        child: KeyedSubtree(
          key: ValueKey('page:$_tab'),
          child: _currentPage(),
        ),
      ),
    );
  }

  /// 页面骨架：页头与 ListView 内条目分别居中限宽，ListView 自身占满全宽以固定滚动条在最右缘。
  Widget _pageFrame(
    String title,
    String? subtitle,
    Widget content, {
    required double maxWidth,
    Widget? headerTrailing,
    bool centerHeader = false,
  }) {
    return PrimaryScrollController(
      controller: _pageScroll.putIfAbsent(_tab, ScrollController.new),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 20, 32, 14),
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxWidth),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: centerHeader
                            ? CrossAxisAlignment.center
                            : CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: 28,
                              fontWeight: FontWeight.w600,
                              color: _c.onSurface,
                              letterSpacing: -0.4,
                            ),
                          ),
                          if (subtitle != null) ...[
                            const SizedBox(height: 4),
                            Text(
                              subtitle,
                              style: TextStyle(
                                fontSize: 13,
                                color: _c.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    ?headerTrailing,
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: MouseRegion(
              cursor: _autoScrolling
                  ? SystemMouseCursors.grabbing
                  : MouseCursor.defer,
              child: Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: _onAutoScrollDown,
                onPointerMove: _onAutoScrollMove,
                onPointerUp: _onAutoScrollEnd,
                onPointerCancel: _onAutoScrollEnd,
                child: content,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _centeredSlot(double maxWidth, Widget child) {
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: child,
      ),
    );
  }

  // ---------------- 中键自动滚动 ----------------

  void _onAutoScrollDown(PointerDownEvent e) {
    if ((e.buttons & 4) == 0) return;
    final ctrl = _pageScroll[_tab];
    if (ctrl == null || !ctrl.hasClients) return;
    setState(() {
      _autoScrolling = true;
      _autoScrollOrigin = e.position;
      _autoScrollBase = ctrl.position.pixels;
    });
  }

  void _onAutoScrollMove(PointerMoveEvent e) {
    if (!_autoScrolling || _autoScrollOrigin == null) return;
    final ctrl = _pageScroll[_tab];
    if (ctrl == null || !ctrl.hasClients) return;
    final dy = e.position.dy - _autoScrollOrigin!.dy;
    final target = _autoScrollBase + dy * 1.8;
    ctrl.jumpTo(
      target.clamp(
        ctrl.position.minScrollExtent,
        ctrl.position.maxScrollExtent,
      ),
    );
  }

  void _onAutoScrollEnd(PointerEvent e) {
    if (!_autoScrolling) return;
    setState(() {
      _autoScrolling = false;
      _autoScrollOrigin = null;
    });
  }

  // ---------------- 组件库 ----------------

  Widget _library(double maxWidth) {
    final plugins = builtinCatalog();
    final placedBy = <String, int>{};
    for (final c in widget.state.cards) {
      placedBy[c.pluginId] = (placedBy[c.pluginId] ?? 0) + 1;
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(32, 4, 32, 32),
      children: [
        _centeredSlot(
          maxWidth,
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (plugins.isEmpty)
                _emptyBox(Icons.widgets_outlined, '暂无可用组件')
              else
                LayoutBuilder(
                  builder: (context, box) {
                    final cols = box.maxWidth > 1100
                        ? 4
                        : (box.maxWidth > 780
                            ? 3
                            : (box.maxWidth > 480 ? 2 : 1));
                    const gap = 16.0;
                    const infoH = 122.0;
                    final tileW = (box.maxWidth - (cols - 1) * gap) / cols;
                    final previewH = (tileW * 0.72).clamp(176.0, 290.0);

                    return Wrap(
                      spacing: gap,
                      runSpacing: gap,
                      children: [
                        for (var i = 0; i < plugins.length; i++)
                          SizedBox(
                            width: tileW,
                            height: previewH + infoH,
                            child: Md3Entrance(
                              index: i,
                              animate: _s.animations,
                              child: _pluginCard(plugins[i], placedBy),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              const SizedBox(height: 18),
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: Text(
                  '所有组件均为内置，随应用更新。',
                  style: TextStyle(color: _c.onSurfaceMuted, fontSize: 12),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _pluginCard(BuiltinSpec p, Map<String, int> placedBy) {
    final placed = placedBy[p.id] ?? 0;
    final screenFull = !(widget.canAdd?.call(p.id) ?? true);
    return Md3TileHover(
      colors: _c,
      animate: _s.animations,
      child: Container(
        decoration: BoxDecoration(
          color: _c.surfaceContainer,
          borderRadius: BorderRadius.circular(kMd3CardRadius),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Container(
                margin: const EdgeInsets.fromLTRB(10, 10, 10, 0),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: _c.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(18),
                ),
                child: ClipRect(
                  child: SizedBox.expand(
                    child: FittedBox(
                      fit: BoxFit.contain,
                      child: BuiltinPreview(
                        key: ValueKey('preview:${p.id}'),
                        spec: p,
                        light: _c.light,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(
              height: 122,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: _c.secondaryContainer,
                            shape: BoxShape.circle,
                          ),
                          alignment: Alignment.center,
                          child: Icon(
                            iconDataFor(p.icon),
                            size: 15,
                            color: _c.onSecondaryContainer,
                          ),
                        ),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Text(
                            p.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              color: _c.onSurface,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        _miniTag('v${p.version}'),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      p.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        color: _c.onSurfaceVariant,
                      ),
                    ),
                    const Spacer(),
                    Row(
                      children: [
                        if (placed > 0)
                          _miniTag('已放置 $placed', highlighted: true),
                        const Spacer(),
                        Tooltip(
                          message:
                              screenFull ? '每块屏幕最多放置一个' : '添加到桌面',
                          child: Md3PillButton(
                            colors: _c,
                            label: screenFull ? '每屏上限' : '添加',
                            icon: screenFull ? null : Icons.add_rounded,
                            variant: screenFull
                                ? Md3PillVariant.tonal
                                : Md3PillVariant.filled,
                            onPressed: screenFull
                                ? null
                                : () {
                                    widget.onAdd(p);
                                    if (mounted) setState(() {});
                                  },
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------- 已放置 ----------------

  Widget? _placedHeaderActions() {
    final cards = widget.state.cards;
    if (cards.length <= 1) return null;
    final allExpanded = cards.every((c) => _expandedCards.contains(c.id));
    return Md3PillButton(
      colors: _c,
      icon: allExpanded
          ? Icons.unfold_less_rounded
          : Icons.unfold_more_rounded,
      label: allExpanded ? '全部收起' : '全部展开',
      variant: Md3PillVariant.tonal,
      onPressed: () {
        setState(() {
          if (allExpanded) {
            _expandedCards.clear();
          } else {
            _expandedCards
              ..clear()
              ..addAll(cards.map((c) => c.id));
          }
        });
      },
    );
  }

  Widget _placed(double maxWidth) {
    final cards = widget.state.cards;
    if (cards.isEmpty) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(32, 4, 32, 32),
        children: [
          _centeredSlot(
            maxWidth,
            _emptyBox(
              Icons.dashboard_customize_outlined,
              '尚未添加任何组件',
              actionLabel: '前往组件库添加',
              onAction: () => _selectTab(0),
            ),
          ),
        ],
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(32, 4, 32, 32),
      itemCount: cards.length,
      itemBuilder: (context, i) => _centeredSlot(
        maxWidth,
        Md3Entrance(
          key: ValueKey('placed:${cards[i].id}'),
          index: i,
          animate: _s.animations,
          child: _cardRow(cards[i]),
        ),
      ),
    );
  }

  Widget _cardRow(WidgetCard card) {
    final plugin = builtinSpecById(card.pluginId);
    final focused = widget.focusCardId == card.id;
    final expanded = _expandedCards.contains(card.id);
    final hasCustomBg = (card.settings['bgImage'] as String?)?.isNotEmpty == true;

    final detailRows = <Widget>[
      if (plugin != null) _sizeRow(card, plugin),
      _bgPickerRow(card),
      if (plugin != null)
        for (final f in plugin.settings) _settingField(card, f),
    ];

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      decoration: BoxDecoration(
        color: _c.surfaceContainer,
        borderRadius: BorderRadius.circular(kMd3CardRadius),
        border: focused
            ? Border.all(color: _c.primary.withValues(alpha: 0.65), width: 1.5)
            : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          HoverButton(
            onPressed: () {
              setState(() {
                if (expanded) {
                  _expandedCards.remove(card.id);
                } else {
                  _expandedCards.add(card.id);
                }
              });
            },
            builder: (context, states) {
              final hover = states.contains(WidgetState.hovered);
              return Container(
                padding: const EdgeInsets.fromLTRB(18, 14, 14, 14),
                color: hover ? _c.hoverOverlay : Colors.transparent,
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: focused
                            ? _c.primaryContainer
                            : _c.secondaryContainer,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        iconDataFor(plugin?.icon),
                        size: 20,
                        color: focused
                            ? _c.onPrimaryContainer
                            : _c.onSecondaryContainer,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                plugin?.name ?? card.pluginId,
                                style: TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w600,
                                  color: _c.onSurface,
                                ),
                              ),
                              const SizedBox(width: 8),
                              _miniTag(card.size, highlighted: focused),
                              if (hasCustomBg) ...[
                                const SizedBox(width: 6),
                                _miniTag('自定义背景'),
                              ],
                            ],
                          ),
                          if (plugin != null &&
                              plugin.description.isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Text(
                              plugin.description,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: _c.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    Tooltip(
                      message: '移除组件',
                      child: IconButton(
                        icon: Icon(
                          Icons.delete_outline_rounded,
                          size: 18,
                          color: _c.onSurfaceVariant,
                        ),
                        onPressed: () {
                          _expandedCards.remove(card.id);
                          widget.onRemove(card);
                          if (mounted) setState(() {});
                        },
                      ),
                    ),
                    const SizedBox(width: 4),
                    AnimatedRotation(
                      turns: expanded ? 0.5 : 0.0,
                      duration: _s.animations ? kMd3Medium : Duration.zero,
                      curve: kMd3Curve,
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 22,
                        color: _c.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
          Md3Expandable(
            expanded: expanded,
            animate: _s.animations,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < detailRows.length; i++) ...[
                    if (i > 0) const SizedBox(height: 3),
                    Container(
                      decoration: BoxDecoration(
                        color: _c.surfaceContainerHigh,
                        borderRadius: Md3Section.radiusFor(
                          i,
                          detailRows.length,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: detailRows[i],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _miniTag(String text, {bool highlighted = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: highlighted ? _c.primaryContainer : _c.secondaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: highlighted ? _c.onPrimaryContainer : _c.onSecondaryContainer,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  Widget _sizeRow(WidgetCard card, BuiltinSpec plugin) {
    return Md3SettingRow(
      colors: _c,
      title: '组件尺寸',
      subtitle: '调整该卡片在桌面网格中占据的行列大小',
      trailing: Flexible(
        flex: 0,
        child: Wrap(
          spacing: 6,
          runSpacing: 6,
          alignment: WrapAlignment.end,
          children: [
            for (final s in plugin.sizes)
              Md3ChoiceChip(
                colors: _c,
                label: s,
                selected: card.size == s,
                onTap: () {
                  card.size = s;
                  _commit();
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _bgPickerRow(WidgetCard card) {
    final current = card.settings['bgImage'] as String?;
    final file = current == null || current.isEmpty
        ? null
        : (_bgFileReady(current)
            ? File(p.join(widget.store.dir, 'bg', current))
            : null);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                color: _c.surfaceContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: file != null
                  ? Image.file(file, fit: BoxFit.cover, gaplessPlayback: true)
                  : Center(
                      child: Icon(
                        Icons.image_outlined,
                        size: 20,
                        color: _c.onSurfaceVariant,
                      ),
                    ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '背景图片',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: _c.onSurface,
                  ),
                ),
                const SizedBox(height: 3),
                ValueListenableBuilder<int>(
                  valueListenable: CardView.bgRevision,
                  builder: (context, _, _) {
                    String status;
                    if (file == null) {
                      status = '使用主题材质';
                    } else {
                      final l = CardView.bgLuminance(file.path);
                      final adapt = l == null
                          ? ''
                          : (l > 0.5 ? ' · 已适配深色文字' : ' · 已适配浅色文字');
                      status = '$current$adapt';
                    }
                    return Text(
                      status,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: _c.onSurfaceVariant,
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Md3PillButton(
            colors: _c,
            icon: Icons.image_outlined,
            label: current == null ? '选择图片' : '更换',
            variant: Md3PillVariant.tonal,
            onPressed: () async {
              final picked = await FilePicker.pickFiles(type: FileType.image);
              if (picked.isEmpty) return;
              final path = picked.single.path;
              if (path == null) return;
              final dir = Directory(p.join(widget.store.dir, 'bg'));
              await dir.create(recursive: true);
              final ext = path.split('.').last.toLowerCase();
              final name = '${card.id}.$ext';
              if (current != null && current != name) {
                final old = File(p.join(dir.path, current));
                if (old.existsSync()) old.deleteSync();
                _bgFiles.remove(current);
              }
              await File(path).copy(p.join(dir.path, name));
              _bgFiles[name] = true;
              card.settings['bgImage'] = name;
              _commit();
              if (mounted) setState(() {});
            },
          ),
          if (current != null)
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Md3PillButton(
                colors: _c,
                label: '清除',
                variant: Md3PillVariant.dangerTonal,
                onPressed: () {
                  final old = File(p.join(widget.store.dir, 'bg', current));
                  if (old.existsSync()) old.deleteSync();
                  _bgFiles.remove(current);
                  card.settings.remove('bgImage');
                  _commit();
                  if (mounted) setState(() {});
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _settingField(WidgetCard card, Map<String, Object?> f) {
    final key = f['key'] as String;
    final label = f['label'] as String? ?? key;
    final desc = f['desc'] as String?;
    final plugin = builtinSpecById(card.pluginId);
    final current = card.settings.containsKey(key)
        ? card.settings[key]
        : (plugin?.defaultSettings()[key] ?? f['default']);

    final Widget control;
    switch (f['type']) {
      case 'boolean':
        control = Md3Switch(
          colors: _c,
          value: current == true,
          onChanged: (v) {
            card.settings[key] = v;
            _commit();
          },
        );
      case 'select':
        final options = (f['options'] as List? ?? const [])
            .whereType<Map>()
            .map((o) => o.cast<String, Object?>())
            .toList();
        control = ComboBox<String>(
          value: options.any((o) => '${o['value']}' == '$current')
              ? '$current'
              : null,
          items: [
            for (final o in options)
              ComboBoxItem(
                value: '${o['value']}',
                child: Text('${o['label'] ?? o['value']}'),
              ),
          ],
          onChanged: (v) {
            if (v == null) return;
            card.settings[key] = v;
            _commit();
          },
        );
      case 'number':
        final min = (f['min'] as num?)?.toDouble() ?? 0;
        final max = (f['max'] as num?)?.toDouble() ?? 100;
        final step = (f['step'] as num?)?.toDouble() ?? 1;
        final v = ((current as num?)?.toDouble() ?? min).clamp(min, max);
        control = SizedBox(
          width: 220,
          child: Md3DragSlider(
            colors: _c,
            value: v,
            min: min,
            max: max,
            divisions: ((max - min) / step).round().clamp(1, 1000),
            format: (dv) => formatNumber(
              snapNumber(dv, min, step).toDouble(),
              step,
            ),
            valueWidth: 44,
            onChanged: (nv) {
              card.settings[key] = snapNumber(nv, min, step);
              _commitLive();
            },
            onCommit: _commit,
          ),
        );
      default:
        control = SizedBox(
          width: 220,
          child: Md3TextBox(
            initial: '${current ?? ''}',
            placeholder: f['placeholder'] as String?,
            onSubmitted: (v) {
              card.settings[key] = v;
              _commit();
            },
          ),
        );
    }

    return Md3SettingRow(
      colors: _c,
      title: label,
      subtitle: desc,
      trailing: control,
    );
  }

  // ---------------- 外观 ----------------

  Widget _appearance(double maxWidth) {
    final anim = _s.animations;
    final transparentWarn = _s.glassTint < 0.01;

    final materialExtraItems = <Widget>[
      _sliderRow(
        '染色程度',
        _s.glassTint,
        0,
        1,
        0.05,
        (v) {
          _s.glassTint = v;
          _commit();
        },
        percent: true,
        bottom: Md3Expandable(
          expanded: transparentWarn,
          animate: anim,
          child: Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Md3Banner(
              colors: _c,
              tone: Md3BannerTone.warning,
              message: '染色程度为 0% 时卡片底色与壁纸取色不可见，调高染色程度即可显色。',
            ),
          ),
        ),
      ),
      _sliderRow('模糊强度', _s.glassBlur, 0, 40, 1, (v) {
        _s.glassBlur = v;
        _commit();
      }, suffix: 'px'),
      if (_s.material == 'liquid')
        _sliderRow(
          '流动方向',
          _s.liquidFlowAngle,
          0,
          360,
          5,
          (v) {
            _s.liquidFlowAngle = v;
            _commit();
          },
          suffix: '°',
          bottom: Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final dir in const [
                  (0.0, '→ 右'),
                  (45.0, '↘ 右下'),
                  (90.0, '↓ 下'),
                  (135.0, '↙ 左下'),
                  (180.0, '← 左'),
                  (225.0, '↖ 左上'),
                  (270.0, '↑ 上'),
                  (315.0, '↗ 右上'),
                ])
                  Md3ChoiceChip(
                    colors: _c,
                    label: dir.$2,
                    selected: (_s.liquidFlowAngle - dir.$1).abs() < 2.5,
                    onTap: () {
                      _s.liquidFlowAngle = dir.$1;
                      _commit();
                    },
                  ),
              ],
            ),
          ),
        ),
      if (_s.material != 'mica')
        _liveRefreshRow()
      else
        Padding(
          padding: const EdgeInsets.all(14),
          child: Md3Banner(
            colors: _c,
            message: '云母仅跟随桌面壁纸，无需实时刷新；如需动态模糊请切换为毛玻璃。',
          ),
        ),
      Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: 20,
          vertical: 14,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ValueListenableBuilder<String>(
                  valueListenable: Wallpaper.source,
                  builder: (context, src, _) => _miniTag('壁纸来源：$src'),
                ),
                if (_s.liveRefreshMs > 0)
                  ValueListenableBuilder<int>(
                    valueListenable: Wallpaper.lastFrameMs,
                    builder: (context, ms, _) {
                      final target = _s.liveRefreshMs;
                      final ok = ms <= target;
                      return _miniTag(
                        '帧耗时 $ms ms${ok ? "" : "（已自动降频）"}',
                        highlighted: ok,
                      );
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '毛玻璃支持实时模糊动态壁纸，需将刷新频率设为非「静态」。',
              style: TextStyle(
                fontSize: 12,
                color: _c.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    ];

    return ListView(
      padding: const EdgeInsets.fromLTRB(32, 4, 32, 32),
      children: [
        _centeredSlot(
          maxWidth,
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Md3Entrance(
                index: 0,
                animate: anim,
                child: Md3Section(
                  colors: _c,
                  title: '主题',
                  icon: Icons.light_mode_outlined,
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _themePicker(),
                          const SizedBox(height: 10),
                          Text(
                            '控制设置窗口明暗，卡片文字将根据背景亮度自动适配对比度。',
                            style: TextStyle(
                              fontSize: 12,
                              color: _c.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Md3Entrance(
                index: 1,
                animate: anim,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(6, 0, 6, 10),
                        child: Row(
                          children: [
                            Icon(
                              Icons.blur_on_outlined,
                              size: 16,
                              color: _c.primary,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '卡片材质',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0.15,
                                color: _c.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        decoration: BoxDecoration(
                          color: _c.surfaceContainer,
                          borderRadius: Md3Section.radiusFor(0, 2),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Padding(
                          padding: const EdgeInsets.all(18),
                          child: _materialPicker(),
                        ),
                      ),
                      const SizedBox(height: 3),
                      Container(
                        decoration: BoxDecoration(
                          color: _c.surfaceContainer,
                          borderRadius: BorderRadius.circular(kMd3InnerRadius),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: _sliderRow('圆角', _s.cardRadius, 0, 40, 1, (v) {
                          _s.cardRadius = v;
                          _commit();
                        }, suffix: 'px'),
                      ),
                      for (var i = 0; i < materialExtraItems.length; i++) ...[
                        const SizedBox(height: 3),
                        Container(
                          decoration: BoxDecoration(
                            color: _c.surfaceContainer,
                            borderRadius: i == materialExtraItems.length - 1
                                ? Md3Section.radiusFor(1, 2)
                                : BorderRadius.circular(kMd3InnerRadius),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: materialExtraItems[i],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Md3Entrance(
                index: 2,
                animate: anim,
                child: Md3Section(
                  colors: _c,
                  title: '卡片底色',
                  icon: Icons.color_lens_outlined,
                  children: [
                    Md3SettingRow(
                      colors: _c,
                      title: '跟随壁纸取色',
                      subtitle: '开启后自动提取壁纸主题色作为卡片底色，关闭后恢复下方手动配色。',
                      trailing: Md3Switch(
                        colors: _c,
                        value: _s.autoColorFromWallpaper,
                        onChanged: (v) {
                          _s.autoColorFromWallpaper = v;
                          _commit();
                        },
                      ),
                      bottom: Md3Expandable(
                        expanded: _s.autoColorFromWallpaper || transparentWarn,
                        animate: anim,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Md3Expandable(
                              expanded: transparentWarn,
                              animate: anim,
                              child: Padding(
                                padding: const EdgeInsets.only(bottom: 10),
                                child: Md3Banner(
                                  colors: _c,
                                  tone: Md3BannerTone.warning,
                                  message:
                                      '当前染色程度为 0%，底色设置不可见；请先在「卡片材质」中调高染色程度。',
                                ),
                              ),
                            ),
                            Md3Expandable(
                              expanded: _s.autoColorFromWallpaper,
                              animate: anim,
                              child: _paletteStrip(),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Md3SettingRow(
                      colors: _c,
                      title: '文字跟随壁纸取色',
                      subtitle: '为文字叠加柔和的壁纸色相并保持可读对比度，可与底色取色独立开启。',
                      trailing: Md3Switch(
                        colors: _c,
                        value: _s.autoForegroundFromWallpaper,
                        onChanged: (v) {
                          _s.autoForegroundFromWallpaper = v;
                          _commit();
                        },
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '预设底色与自定义',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: _c.onSurface,
                            ),
                          ),
                          const SizedBox(height: 12),
                          IgnorePointer(
                            ignoring: _s.autoColorFromWallpaper,
                            child: AnimatedOpacity(
                              opacity: _s.autoColorFromWallpaper ? 0.35 : 1.0,
                              duration: anim ? kMd3Fast : Duration.zero,
                              curve: kMd3Curve,
                              child: Wrap(
                                spacing: 12,
                                runSpacing: 12,
                                children: [
                                  for (final c in const [
                                    0xFF2A2A2E,
                                    0xFF1C1C20,
                                    0xFF23303A,
                                    0xFF2E2436,
                                    0xFF203029,
                                    0xFF3A2A2A,
                                    0xFFF2F2F5,
                                  ])
                                    _presetColorSwatch(c),
                                  _customColorSwatch(),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            _s.autoColorFromWallpaper
                                ? '已开启跟随壁纸取色，手动配色暂不生效。'
                                : '选择预设底色，或点击取色按钮自定义颜色。',
                            style: TextStyle(
                              fontSize: 12,
                              color: _c.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Md3Entrance(
                index: 3,
                animate: anim,
                child: Md3Section(
                  colors: _c,
                  title: '布局与对齐',
                  icon: Icons.grid_view_outlined,
                  children: [
                    _sliderRow('网格尺寸', _s.gridCell.toDouble(), 72, 180, 4, (v) {
                      _s.gridCell = v.round();
                      _commit();
                    }, suffix: 'px'),
                    _sliderRow('网格间距', _s.gridGap.toDouble(), 0, 32, 2, (v) {
                      _s.gridGap = v.round();
                      _commit();
                    }, suffix: 'px'),
                    _sliderRow('吸附距离', _s.snapThreshold, 2, 40, 1, (v) {
                      _s.snapThreshold = v;
                      _commit();
                    }, suffix: 'px'),
                    _switchRow('磁吸对齐', _s.snapEnabled, (v) {
                      _s.snapEnabled = v;
                      _commit();
                    }),
                    _switchRow(
                      '自动避开桌面图标',
                      _s.avoidDesktopIcons,
                      (v) {
                        _s.avoidDesktopIcons = v;
                        _commit();
                      },
                      subtitle: '新增或拖动组件时自动避让 Windows 桌面图标，避免遮挡',
                    ),
                    _switchRow(
                      '对齐 Windows 桌面网格',
                      _s.alignDesktopGrid,
                      (v) {
                        _s.alignDesktopGrid = v;
                        _commit();
                      },
                      subtitle: '拖动与放置组件时自动贴齐系统桌面图标网格',
                    ),
                    _switchRow('锁定布局（禁止拖动与缩放）', _s.locked, (v) {
                      _s.locked = v;
                      _commit();
                    }),
                    _switchRow('界面动画', _s.animations, (v) {
                      _s.animations = v;
                      _commit();
                    }),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _sliderRow('侧栏宽度', _sideW.value, _sideMin, _sideMax, 4,
                            (v) {
                          _sideW.value = v;
                          _s.sidebarWidth = v;
                          _commitLive();
                        }, suffix: 'px'),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '也可拖动侧栏分隔线调整，双击恢复默认。',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: _c.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              Md3PillButton(
                                colors: _c,
                                label: '重置',
                                variant: Md3PillVariant.tonal,
                                onPressed: _resetSideWidth,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Md3Entrance(
                index: 4,
                animate: anim,
                child: Md3Section(
                  colors: _c,
                  title: '桌面与数据目录',
                  icon: Icons.folder_outlined,
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '组件固定于桌面底层，显示桌面时可见。数据保存在程序目录内，复制该文件夹即可迁移配置。',
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.5,
                              color: _c.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 12),
                          Md3PathBox(colors: _c, path: widget.store.dir),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _paletteStrip() {
    return AnimatedBuilder(
      animation: Listenable.merge([Wallpaper.themeSets, Wallpaper.palette]),
      builder: (context, _) {
        final sets = Wallpaper.themeSets.value;
        final fallback = Wallpaper.palette.value;
        final count = sets.isNotEmpty ? sets.length : fallback.length;
        if (count == 0) {
          return Text(
            '正在提取壁纸配色…',
            style: TextStyle(fontSize: 12, color: _c.onSurfaceVariant),
          );
        }
        return Row(
          children: [
            Text(
              '推荐套色',
              style: TextStyle(fontSize: 12, color: _c.onSurfaceVariant),
            ),
            const SizedBox(width: 12),
            for (var i = 0; i < count; i++)
              Builder(builder: (context) {
                final set = i < sets.length ? sets[i] : null;
                final surface = set?.surfaceTint ?? fallback[i];
                final accent = set?.accent ?? surface;
                final label = set != null
                    ? '${set.label}（底色 + 强调色）'
                    : (i < MonetPalette.labels.length
                        ? MonetPalette.labels[i]
                        : '套色 ${i + 1}');
                final selected = _s.paletteIndex == i;
                return Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: Tooltip(
                    message: label,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        onTap: () {
                          _s.paletteIndex = i;
                          _commit();
                        },
                        child: AnimatedScale(
                          scale: selected ? 1.12 : 1.0,
                          duration: _s.animations ? kMd3Fast : Duration.zero,
                          curve: kMd3SpringCurve,
                          child: AnimatedContainer(
                            duration: _s.animations ? kMd3Fast : Duration.zero,
                            width: 30,
                            height: 30,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                stops: const [0.5, 0.5],
                                colors: [surface, accent],
                              ),
                              border: Border.all(
                                color: selected ? _c.primary : _c.outlineVariant,
                                width: selected ? 2.5 : 1,
                              ),
                            ),
                            child: AnimatedSwitcher(
                              duration: _s.animations ? kMd3Fast : Duration.zero,
                              transitionBuilder: (child, anim) => ScaleTransition(
                                scale: anim,
                                child: FadeTransition(opacity: anim, child: child),
                              ),
                              child: selected
                                  ? Icon(
                                      Icons.check_rounded,
                                      key: const ValueKey('checked'),
                                      size: 15,
                                      color: surface.computeLuminance() > 0.5
                                          ? const Color(0xBB000000)
                                          : Colors.white,
                                    )
                                  : const SizedBox.shrink(
                                      key: ValueKey('unchecked'),
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }),
          ],
        );
      },
    );
  }

  Widget _presetColorSwatch(int c) {
    final selected = _s.cardColor == c;
    final dur = _s.animations ? kMd3Fast : Duration.zero;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () {
          _s.cardColor = c;
          _commit();
        },
        child: AnimatedScale(
          scale: selected ? 1.1 : 1.0,
          duration: dur,
          curve: kMd3SpringCurve,
          child: AnimatedContainer(
            duration: dur,
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: Color(c),
              shape: BoxShape.circle,
              border: Border.all(
                color: selected ? _c.primary : _c.outlineVariant,
                width: selected ? 2.5 : 1,
              ),
            ),
            child: AnimatedSwitcher(
              duration: dur,
              transitionBuilder: (child, anim) => ScaleTransition(
                scale: anim,
                child: FadeTransition(opacity: anim, child: child),
              ),
              child: selected
                  ? Icon(
                      Icons.check_rounded,
                      key: const ValueKey('checked'),
                      size: 18,
                      color: Color(c).computeLuminance() > 0.5
                          ? const Color(0x99000000)
                          : Colors.white,
                    )
                  : const SizedBox.shrink(key: ValueKey('unchecked')),
            ),
          ),
        ),
      ),
    );
  }

  Widget _themePicker() {
    const options = [
      ('auto', '跟随系统', '匹配 Windows 主题', Icons.brightness_auto_outlined),
      ('light', '浅色', '明亮通透界面', Icons.light_mode_outlined),
      ('dark', '深色', '柔和护眼暗底', Icons.dark_mode_outlined),
    ];
    return Row(
      children: [
        for (var i = 0; i < options.length; i++) ...[
          if (i > 0) const SizedBox(width: 12),
          Expanded(
            child: Md3ChoiceCard(
              colors: _c,
              icon: options[i].$4,
              title: options[i].$2,
              subtitle: options[i].$3,
              selected: _s.theme == options[i].$1,
              onTap: () {
                _s.theme = options[i].$1;
                _commit();
              },
            ),
          ),
        ],
      ],
    );
  }

  Widget _materialPicker() {
    const options = [
      ('acrylic', '毛玻璃', '实时采样桌面背景模糊', Icons.blur_on_rounded, null),
      ('liquid', '液态玻璃', '光学边缘折射与内部流动', Icons.water_drop_outlined, '高算力占用'),
      ('mica', '云母', '轻量壁纸纹理，静态省电', Icons.layers_outlined, null),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '材质类型',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w500,
            color: _c.onSurface,
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            for (var i = 0; i < options.length; i++) ...[
              if (i > 0) const SizedBox(width: 12),
              Expanded(
                child: Md3ChoiceCard(
                  colors: _c,
                  icon: options[i].$4,
                  title: options[i].$2,
                  subtitle: options[i].$3,
                  tag: options[i].$5,
                  selected: _s.material == options[i].$1,
                  onTap: () {
                    _s.material = options[i].$1;
                    _commit();
                  },
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _liveRefreshRow() {
    const options = [
      (0, '静态'),
      (1000, '1 秒'),
      (200, '5 fps'),
      (66, '15 fps'),
      (33, '30 fps'),
      (16, '60 fps'),
    ];
    return Md3SettingRow(
      colors: _c,
      title: '动态壁纸刷新',
      subtitle: '静态壁纸建议保持「静态」以节省资源',
      trailing: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final o in options)
            Md3ChoiceChip(
              colors: _c,
              label: o.$2,
              selected: _s.liveRefreshMs == o.$1,
              onTap: () {
                _s.liveRefreshMs = o.$1;
                _commit();
              },
            ),
        ],
      ),
    );
  }

  // ---------------- 自定义底色 ----------------

  Widget _customColorSwatch() {
    final current = Color(_s.cardColor);
    const presets = <int>[
      0xFF2A2A2E,
      0xFF1C1C20,
      0xFF23303A,
      0xFF2E2436,
      0xFF203029,
      0xFF3A2A2A,
      0xFFF2F2F5,
    ];
    final inPreset = presets.contains(_s.cardColor);
    final glyphColor = current.computeLuminance() > 0.5
        ? const Color(0xB3000000)
        : _c.onSurface;
    final dur = _s.animations ? kMd3Fast : Duration.zero;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: _openColorPicker,
        child: Tooltip(
          message: inPreset ? '自定义底色' : '自定义底色（点击调整）',
          child: AnimatedScale(
            scale: inPreset ? 1.0 : 1.1,
            duration: dur,
            curve: kMd3SpringCurve,
            child: AnimatedContainer(
              duration: dur,
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: current,
                shape: BoxShape.circle,
                border: Border.all(
                  color: inPreset ? _c.outlineVariant : _c.primary,
                  width: inPreset ? 1 : 2.5,
                ),
              ),
              child: Icon(Icons.colorize_rounded, size: 17, color: glyphColor),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openColorPicker() async {
    setState(() => _pickedColor = Color(_s.cardColor));
    final result = await showDialog<bool>(
      context: context,
      builder: (_) => _buildColorDialog(),
    );
    if (mounted) setState(() => _pickedColor = null);
    if (result == true && mounted) _commit();
  }

  Widget _buildColorDialog() {
    return StatefulBuilder(
      builder: (BuildContext context, StateSetter setDialogState) {
        final draft = _pickedColor ?? Color(_s.cardColor);
        return ContentDialog(
          constraints: const BoxConstraints(maxWidth: 520),
          title: Text(
            '自定义卡片底色',
            style: TextStyle(
              fontSize: 16,
              color: _c.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
          content: Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
            child: ColorPicker(
              key: ValueKey('picker:${_c.light}'),
              color: draft,
              onChanged: (c) {
                setDialogState(() => _pickedColor = c);
              },
              orientation: Axis.vertical,
              isColorPreviewVisible: true,
              isMoreButtonVisible: false,
              isColorSliderVisible: true,
              isColorChannelTextInputVisible: false,
              isHexInputVisible: true,
              isAlphaEnabled: false,
              isAlphaSliderVisible: false,
              isAlphaTextInputVisible: false,
            ),
          ),
          actions: [
            Button(
              child: const Text('取消'),
              onPressed: () => Navigator.pop(context, false),
            ),
            FilledButton(
              child: const Text('应用'),
              onPressed: () {
                final finalColor = _pickedColor ?? draft;
                _s.cardColor = finalColor.toARGB32();
                Navigator.pop(context, true);
              },
            ),
          ],
        );
      },
    );
  }

  // ---------------- 其他 ----------------

  Widget _other(double maxWidth) {
    final anim = _s.animations;
    return ListView(
      padding: const EdgeInsets.fromLTRB(32, 4, 32, 32),
      children: [
        _centeredSlot(
          maxWidth,
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Md3Entrance(
                index: 0,
                animate: anim,
                child: _panelSchemeSection(),
              ),
              Md3Entrance(
                index: 1,
                animate: anim,
                child: Md3Section(
                  colors: _c,
                  title: '启动',
                  icon: Icons.power_settings_new_rounded,
                  children: [
                    Md3SettingRow(
                      colors: _c,
                      icon: Icons.rocket_launch_outlined,
                      title: '开机自动启动',
                      subtitle: '仅对当前用户生效，无需管理员权限；移动便携版目录后会自动更新路径。',
                      trailing: _autoStart == null
                          ? Text(
                              '正在读取状态…',
                              style: TextStyle(
                                fontSize: 12,
                                color: _c.onSurfaceVariant,
                              ),
                            )
                          : Md3Switch(
                              colors: _c,
                              value: _autoStart!,
                              onChanged: _toggleAutoStart,
                            ),
                    ),
                    Md3SettingRow(
                      colors: _c,
                      icon: Icons.auto_awesome_outlined,
                      title: '首次使用引导',
                      subtitle: '重新打开初始化向导，快速配置材质、莫奈配色与常用桌面小组件。',
                      trailing: Md3PillButton(
                        colors: _c,
                        icon: Icons.play_arrow_rounded,
                        label: '重新体验',
                        variant: Md3PillVariant.tonal,
                        onPressed: () => panelOobeRequest.value = true,
                      ),
                    ),
                  ],
                ),
              ),
              Md3Entrance(
                index: 2,
                animate: anim,
                child: Md3Section(
                  colors: _c,
                  title: '日志',
                  icon: Icons.description_outlined,
                  children: [
                    Md3SettingRow(
                      colors: _c,
                      icon: Icons.receipt_long_outlined,
                      title: '启用运行日志',
                      subtitle: '按天保存最近 7 天的运行日志，便于排查问题；不影响崩溃上报。',
                      trailing: Md3Switch(
                        colors: _c,
                        value: _s.logEnabled,
                        onChanged: (v) {
                          _s.logEnabled = v;
                          Log.setEnabled(v);
                          _commit();
                        },
                      ),
                      bottom: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Md3PathBox(colors: _c, path: AppPaths.logsDir),
                          const SizedBox(height: 12),
                          Md3PillButton(
                            colors: _c,
                            icon: Icons.folder_open_outlined,
                            label: '打开日志目录',
                            variant: Md3PillVariant.tonal,
                            onPressed: () =>
                                NativeBridge.openLogDir(AppPaths.logsDir),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Md3Entrance(
                index: 3,
                animate: anim,
                child: Md3Section(
                  colors: _c,
                  title: '配置备份',
                  icon: Icons.backup_outlined,
                  children: [
                    Md3SettingRow(
                      colors: _c,
                      icon: Icons.save_alt_rounded,
                      title: '导出与恢复',
                      subtitle: '包含组件布局与外观设置，不含缓存数据，可用于跨设备迁移或重装恢复。',
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Md3PillButton(
                            colors: _c,
                            icon: Icons.file_upload_outlined,
                            label: '导出备份',
                            variant: Md3PillVariant.tonal,
                            onPressed: _exportBackup,
                          ),
                          const SizedBox(width: 8),
                          Md3PillButton(
                            colors: _c,
                            icon: Icons.file_download_outlined,
                            label: '导入备份',
                            variant: Md3PillVariant.filled,
                            onPressed: _importBackup,
                          ),
                        ],
                      ),
                      bottom: Md3Expandable(
                        expanded: _backupHint != null,
                        animate: anim,
                        child: _backupHint == null
                            ? const SizedBox.shrink()
                            : Padding(
                                padding: const EdgeInsets.only(top: 10),
                                child: Md3Banner(
                                  colors: _c,
                                  tone: _backupFailed
                                      ? Md3BannerTone.error
                                      : Md3BannerTone.success,
                                  message: _backupHint!,
                                ),
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _panelSchemeSection() {
    final dur = _s.animations ? kMd3Fast : Duration.zero;
    return Md3Section(
      colors: _c,
      title: '面板配色',
      icon: Icons.palette_outlined,
      children: [
        Padding(
          padding: const EdgeInsets.all(18),
          child: AnimatedBuilder(
            animation: Listenable.merge([
              Wallpaper.dominantSeed,
              Wallpaper.dominantColor,
            ]),
            builder: (context, _) {
              final wallColor =
                  Wallpaper.dominantSeed.value ?? Wallpaper.dominantColor.value;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '为控制面板选择预设色调，或随当前桌面壁纸实时莫奈取色。',
                    style: TextStyle(
                      fontSize: 12,
                      color: _c.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      for (final preset in kPanelSchemePresets)
                        _panelSchemePill(
                          preset: preset,
                          previewColor: preset.id == 'monet'
                              ? (wallColor ?? preset.seed)
                              : preset.seed,
                          duration: dur,
                        ),
                    ],
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _panelSchemePill({
    required PanelSchemePreset preset,
    required Color previewColor,
    required Duration duration,
  }) {
    final selected = _s.panelScheme == preset.id;
    final starColor = previewColor.computeLuminance() > 0.5
        ? const Color(0xCC000000)
        : Colors.white;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () {
          _s.panelScheme = preset.id;
          panelThemeRevision.value++;
          _commit();
        },
        child: AnimatedScale(
          scale: selected ? 1.03 : 1.0,
          duration: duration,
          curve: kMd3SpringCurve,
          child: AnimatedContainer(
            duration: duration,
            curve: kMd3Curve,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            decoration: BoxDecoration(
              color: selected ? _c.primaryContainer : _c.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: selected ? _c.primary : _c.outlineVariant,
                width: selected ? 1.5 : 1.0,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 16,
                  height: 16,
                  decoration: BoxDecoration(
                    color: previewColor,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: const Color(0x33FFFFFF),
                      width: 0.75,
                    ),
                  ),
                  child: preset.id == 'monet'
                      ? Icon(Icons.auto_awesome, size: 10, color: starColor)
                      : null,
                ),
                const SizedBox(width: 8),
                Text(
                  preset.label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? _c.onPrimaryContainer : _c.onSurface,
                  ),
                ),
                if (selected) ...[
                  const SizedBox(width: 6),
                  Icon(Icons.check_rounded, size: 14, color: _c.primary),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _toggleAutoStart(bool on) async {
    setState(() => _autoStart = on);
    Log.i('panel', '开机自启 -> $on');
    try {
      final actual = await NativeBridge.setAutoStart(on);
      if (actual != on) {
        Log.w('panel', '开机自启写入后回读为 $actual，与请求的 $on 不一致');
      }
      if (mounted) setState(() => _autoStart = actual);
    } catch (e) {
      Log.e('panel', '修改开机自启失败: $e');
      if (!mounted) return;
      setState(() {
        _autoStart = !on;
        _backupFailed = true;
        _backupHint = '无法更新开机启动设置：$e';
      });
    }
  }

  Future<void> _exportBackup() async {
    try {
      final stamp = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final name = 'glance-backup-${stamp.year}${two(stamp.month)}'
          '${two(stamp.day)}-${two(stamp.hour)}${two(stamp.minute)}.json';
      final uri = await FilePicker.saveFile(
        dialogTitle: '导出配置备份',
        fileName: name,
        mimeType: 'application/json',
        bytes: utf8.encode(widget.store.encodeConfig(widget.state)),
      );
      if (uri == null) return;
      final path = uri.scheme == 'file' ? uri.toFilePath() : uri.toString();
      Log.i('panel', '导出备份 ${widget.state.cards.length} 张卡片 -> $path');
      if (!mounted) return;
      setState(() {
        _backupFailed = false;
        _backupHint = '备份已导出至 $path';
      });
    } catch (e) {
      Log.e('panel', '导出备份失败: $e');
      if (!mounted) return;
      setState(() {
        _backupFailed = true;
        _backupHint = '导出失败：$e';
      });
    }
  }

  Future<void> _importBackup() async {
    try {
      final picked = await FilePicker.pickFiles(
        dialogTitle: '选择要导入的备份',
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      if (picked.isEmpty) return;
      final path = picked.single.path;
      if (path == null) return;

      final incoming =
          widget.store.decodeConfig(await File(path).readAsString());
      if (!mounted) return;

      final ok = await _confirmImport(incoming.cards.length);
      if (ok != true || !mounted) return;

      widget.state.settings = incoming.settings;
      widget.state.cards = incoming.cards;
      _expandedCards
        ..clear()
        ..addAll(_initialExpandedCards());

      await widget.store.saveNow(widget.state);
      Log.i(
        'panel',
        '导入备份 ${incoming.cards.length} 张卡片（来自 $path），布局已整体替换',
      );
      _settingsSnapshot = widget.state.settings.toJson();
      if (!mounted) return;
      setState(() {
        _backupFailed = false;
        _backupHint = '已导入 ${incoming.cards.length} 个组件，配置已恢复。';
      });
      _maybeBumpThemeRevision();
      widget.onChanged();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _backupFailed = true;
        _backupHint = '导入失败：$e';
      });
    }
  }

  Future<bool?> _confirmImport(int cardCount) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => ContentDialog(
        constraints: const BoxConstraints(maxWidth: 420),
        title: Text(
          '确认导入备份',
          style: TextStyle(
            fontSize: 16,
            color: _c.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: Text(
          '该备份包含 $cardCount 个组件。继续导入将覆盖当前的 ${widget.state.cards.length} 个组件及外观设置，且无法撤销。',
          style: TextStyle(
            fontSize: 13,
            color: _c.onSurfaceVariant,
            height: 1.6,
          ),
        ),
        actions: [
          Button(
            child: const Text('取消'),
            onPressed: () => Navigator.pop(ctx, false),
          ),
          FilledButton(
            child: const Text('确认覆盖'),
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    );
  }

  // ---------------- 关于 ----------------

  Widget _about(double maxWidth) {
    final anim = _s.animations;
    final info = _pkgInfo;
    final version =
        info == null ? '获取中…' : 'v${info.version}.${info.buildNumber}';
    return ListView(
      padding: const EdgeInsets.fromLTRB(32, 8, 32, 32),
      children: [
        _centeredSlot(
          maxWidth,
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Md3Entrance(
                index: 0,
                animate: anim,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 34,
                  ),
                  decoration: BoxDecoration(
                    color: _c.surfaceContainer,
                    borderRadius: BorderRadius.circular(28),
                  ),
                  child: Column(
                    children: [
                      _AboutHeroLogo(colors: _c, animate: anim),
                      const SizedBox(height: 16),
                      Text(
                        'Glance · 一瞥',
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w600,
                          color: _c.onSurface,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Windows 桌面组件',
                        style: TextStyle(
                          fontSize: 13.5,
                          color: _c.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        alignment: WrapAlignment.center,
                        children: [
                          _miniTag(version, highlighted: true),
                          _miniTag(appVersion),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Md3Entrance(
                index: 1,
                animate: anim,
                child: Md3Section(
                  colors: _c,
                  title: '应用信息',
                  icon: Icons.info_outline_rounded,
                  children: [
                    Md3SettingRow(
                      colors: _c,
                      title: '作者',
                      trailing: Text(
                        'KiriharaReina © 2026',
                        style: TextStyle(
                          fontSize: 13,
                          color: _c.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Md3SettingRow(
                      colors: _c,
                      title: '数据目录',
                      bottom: Md3PathBox(colors: _c, path: widget.store.dir),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ---------------- 辅助行控件 ----------------

  Widget _emptyBox(
    IconData icon,
    String message, {
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 52),
      decoration: BoxDecoration(
        color: _c.surfaceContainer,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: _c.secondaryContainer,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: 24, color: _c.onSecondaryContainer),
          ),
          const SizedBox(height: 16),
          Text(
            message,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w500,
              color: _c.onSurface,
            ),
          ),
          if (actionLabel != null && onAction != null) ...[
            const SizedBox(height: 16),
            Md3PillButton(
              colors: _c,
              label: actionLabel,
              variant: Md3PillVariant.filled,
              onPressed: onAction,
            ),
          ],
        ],
      ),
    );
  }

  Widget _sliderRow(
    String label,
    double value,
    double min,
    double max,
    double step,
    ValueChanged<double> onChanged, {
    String suffix = '',
    bool percent = false,
    int decimals = 0,
    Widget? bottom,
  }) {
    String shown(double v) {
      if (percent) return '${(v * 100).round()}%';
      if (decimals > 0) return v.toStringAsFixed(decimals);
      return '${v.round()}$suffix';
    }

    final slider = Md3DragSlider(
      colors: _c,
      label: label,
      value: value.clamp(min, max),
      min: min,
      max: max,
      divisions: ((max - min) / step).round(),
      format: shown,
      onChanged: onChanged,
      onCommit: _commit,
    );
    if (bottom == null) return slider;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        slider,
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
          child: bottom,
        ),
      ],
    );
  }

  Widget _switchRow(
    String label,
    bool value,
    ValueChanged<bool> onChanged, {
    String? subtitle,
  }) {
    return Md3SettingRow(
      colors: _c,
      title: label,
      subtitle: subtitle,
      trailing: Md3Switch(colors: _c, value: value, onChanged: onChanged),
    );
  }
}

class _AboutHeroLogo extends StatefulWidget {
  const _AboutHeroLogo({required this.colors, required this.animate});

  final PanelColors colors;
  final bool animate;

  @override
  State<_AboutHeroLogo> createState() => _AboutHeroLogoState();
}

class _AboutHeroLogoState extends State<_AboutHeroLogo> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedScale(
        scale: _hover ? 1.06 : 1.0,
        duration: widget.animate ? kMd3Medium : Duration.zero,
        curve: kMd3SpringCurve,
        child: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                c.primary.withValues(alpha: c.light ? 0.2 : 0.28),
                Colors.transparent,
              ],
            ),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: Image.asset(
              'assets/logo.png',
              width: 76,
              height: 76,
              filterQuality: FilterQuality.medium,
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------- 插件 number 设置项的取值 ----------------

@visibleForTesting
num snapNumber(double raw, double min, double step) {
  if (step <= 0) return raw;
  final snapped = min + ((raw - min) / step).round() * step;
  final decimals = decimalsOf(step);
  final fixed = double.parse(snapped.toStringAsFixed(decimals));
  return decimals == 0 ? fixed.toInt() : fixed;
}

@visibleForTesting
int decimalsOf(double step) {
  if (step == step.roundToDouble()) return 0;
  final s = step.toString();
  final dot = s.indexOf('.');
  return dot < 0 ? 0 : (s.length - dot - 1).clamp(0, 4);
}

@visibleForTesting
String formatNumber(double v, double step) {
  final d = decimalsOf(step);
  return d == 0 ? '${v.round()}' : v.toStringAsFixed(d);
}

// ---------------- 设置改动的可读描述 ----------------

@visibleForTesting
List<String> describeSettingsDiff(
  Map<String, Object?> before,
  Map<String, Object?> after,
) {
  final changed = <String>[];
  after.forEach((key, value) {
    final old = before[key];
    if (old != value) changed.add('$key: $old -> $value');
  });
  return changed;
}

/// 独立磁贴窗口的 Flutter 视图宿主与视图注册表。
///
/// 每张桌面磁贴独占一个原生 [TileWindow]（对应一个 [ui.FlutterView]），
/// 通过 [TileViewRegistry] 统一管理激活视图、空闲视图池与拖拽对齐辅助线。
/// 这样只有发生重绘的那一张卡片会提交自己的小窗口帧缓冲，其余静止卡片
/// 零重建、零光栅化、零 DWM 全屏重合成开销。
library;

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kPrimaryButton, kSecondaryButton;
import 'package:flutter/material.dart';

import '../core/grid.dart';
import '../core/logger.dart';
import '../core/snap.dart' as snap;
import '../model/card.dart';
import '../model/settings.dart';
import '../native/cursor_pos.dart';
import '../native/native_bridge.dart';
import '../store/store.dart';
import '../widgets/kit.dart' show NodePointer;
import 'app_root.dart';
import 'card_view.dart';

/// 活跃卡片条目：持有对应 FlutterView 与卡片逻辑坐标信号。
typedef ActiveTileEntry = ({ui.FlutterView view, ValueNotifier<Offset> pos});

/// 管理所有独立磁贴视图及空闲池的注册表。
class TileViewRegistry extends ChangeNotifier {
  final Map<String, ActiveTileEntry> _activeTiles = {};
  final List<ui.FlutterView> _pooledViews = [];

  /// 当前正在拖拽时展示的吸附辅助线（画在隐藏/按需显示的主覆盖层上）。
  final ValueNotifier<List<snap.Guide>> activeGuides =
      ValueNotifier<List<snap.Guide>>(const []);

  Map<String, ActiveTileEntry> get activeTiles => _activeTiles;
  List<ui.FlutterView> get pooledViews => _pooledViews;
  Iterable<String> get activeCardIds => _activeTiles.keys;

  bool hasActive(String cardId) => _activeTiles.containsKey(cardId);

  void activate(String cardId, ui.FlutterView view, Offset pos) {
    _pooledViews.removeWhere((v) => v.viewId == view.viewId);
    final existing = _activeTiles[cardId];
    if (existing != null) {
      existing.pos.value = pos;
      if (existing.view.viewId == view.viewId) return;
      _pooledViews.add(existing.view);
    }
    _activeTiles[cardId] = (view: view, pos: ValueNotifier<Offset>(pos));
  }

  void updatePos(String cardId, Offset pos) {
    final entry = _activeTiles[cardId];
    if (entry != null && entry.pos.value != pos) {
      entry.pos.value = pos;
    }
  }

  void release(String cardId) {
    final removed = _activeTiles.remove(cardId);
    if (removed == null) return;
    removed.pos.dispose();
    if (!_pooledViews.any((v) => v.viewId == removed.view.viewId)) {
      _pooledViews.add(removed.view);
    }
  }

  void notifyChanged() => notifyListeners();

  @override
  void dispose() {
    for (final entry in _activeTiles.values) {
      entry.pos.dispose();
    }
    _activeTiles.clear();
    _pooledViews.clear();
    activeGuides.dispose();
    super.dispose();
  }
}

/// 单个独立磁贴窗口内的 Flutter 根组件。
class TileCardHost extends StatefulWidget {
  const TileCardHost({
    super.key,
    required this.card,
    required this.state,
    required this.store,
    required this.appKey,
    required this.registry,
    required this.position,
    required this.revision,
  });

  final WidgetCard card;
  final AppState state;
  final Store store;
  final GlobalKey<AppRootState> appKey;
  final TileViewRegistry registry;
  final ValueNotifier<Offset> position;
  final int revision;

  @override
  State<TileCardHost> createState() => _TileCardHostState();
}

class _TileCardHostState extends State<TileCardHost> {
  int? _dragPointer;
  Offset _grabOffset = Offset.zero;
  bool _moved = false;
  bool _guidesActive = false;
  List<snap.Rect> _dragOthers = const [];
  List<snap.Rect> _dragObstacles = const [];
  Size _dragBounds = Size.zero;

  AppSettings get _settings => widget.state.settings;

  PxSize get _px => widget.card.pxSize(_settings.gridCell, _settings.gridGap);

  Offset _pointerLogical(PointerEvent e) {
    final cur = getCursorPos();
    final app = widget.appKey.currentState;
    if (cur != null && app != null) {
      final wr = app.lastWindowRect;
      final dpr = app.effectiveDpr;
      final vx = wr?.x.toDouble() ?? 0.0;
      final vy = wr?.y.toDouble() ?? 0.0;
      return Offset((cur.x - vx) / dpr, (cur.y - vy) / dpr);
    }
    return Offset(widget.card.x, widget.card.y) + e.localPosition;
  }

  void _onPointerDown(PointerDownEvent e) {
    if (NodePointer.isGrabbed(e.pointer)) return;

    final isTouch =
        e.kind == PointerDeviceKind.touch || e.kind == PointerDeviceKind.stylus;
    final app = widget.appKey.currentState;

    if (!isTouch && (e.buttons & kSecondaryButton) != 0) {
      app?.openPanel(cardId: widget.card.id);
      return;
    }
    if (!isTouch && (e.buttons & kPrimaryButton) == 0) return;
    if (_settings.locked) return;

    _beginDrag(e);
  }

  void _beginDrag(PointerEvent e) {
    final card = widget.card;
    final app = widget.appKey.currentState;
    final s = _settings;

    _dragPointer = e.pointer;
    _moved = false;
    _grabOffset = _pointerLogical(e) - Offset(card.x, card.y);

    _dragOthers = [
      for (final c in widget.state.cards)
        if (c.id != card.id)
          snap.Rect(
            c.x,
            c.y,
            c.pxSize(s.gridCell, s.gridGap).w,
            c.pxSize(s.gridCell, s.gridGap).h,
          ),
    ];
    _dragObstacles = [
      ..._dragOthers,
      if (s.avoidDesktopIcons && app != null) ...app.desktopIcons,
    ];
    app?.refreshDesktopLayout();
    _dragBounds = app?.desktopBounds ?? MediaQuery.sizeOf(context);
    if (s.snapEnabled) {
      _guidesActive = true;
      NativeBridge.setGuidesOverlay(true);
    }
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (_dragPointer != e.pointer) return;
    if (e.buttons == 0 && e.kind == PointerDeviceKind.mouse) {
      _endDrag();
      return;
    }

    final card = widget.card;
    final size = _px;
    final target = _pointerLogical(e) - _grabOffset;
    final app = widget.appKey.currentState;
    final activeGrid = _settings.alignDesktopGrid ? app?.desktopGrid : null;

    late final snap.SnapResult r;
    if (_settings.snapEnabled) {
      r = snap.resolve(
        snap.Rect(target.dx, target.dy, size.w, size.h),
        _dragOthers,
        threshold: _settings.snapThreshold,
        gutter: _settings.gridGap.toDouble(),
        bounds: (w: _dragBounds.width, h: _dragBounds.height),
        desktopGrid: activeGrid,
      );
    } else if (activeGrid != null) {
      final g = snap.snapToDesktopGrid(
        target.dx,
        target.dy,
        activeGrid,
        minX: 0,
        minY: 0,
        maxX: math.max(0, _dragBounds.width - size.w),
        maxY: math.max(0, _dragBounds.height - size.h),
      );
      r = snap.SnapResult(
        x: g.x,
        y: g.y,
        guides: const [],
        snappedX: true,
        snappedY: true,
      );
    } else {
      r = snap.SnapResult(
        x: snap.clamp(target.dx, 0, _dragBounds.width - size.w),
        y: snap.clamp(target.dy, 0, _dragBounds.height - size.h),
        guides: const [],
        snappedX: false,
        snappedY: false,
      );
    }

    var nx = r.x;
    var ny = r.y;
    bool overlapped(double x, double y) {
      final t = snap.Rect(x, y, size.w, size.h);
      for (final o in _dragObstacles) {
        if (t.x < o.right &&
            t.right > o.x &&
            t.y < o.bottom &&
            t.bottom > o.y) {
          return true;
        }
      }
      return false;
    }

    if (!overlapped(card.x, card.y) && overlapped(nx, ny)) {
      if (!overlapped(nx, card.y)) {
        ny = card.y;
      } else if (!overlapped(card.x, ny)) {
        nx = card.x;
      } else {
        nx = card.x;
        ny = card.y;
      }
    }
    final stuck = nx != r.x || ny != r.y;

    card.x = nx;
    card.y = ny;
    widget.position.value = Offset(nx, ny);
    _moved = true;

    if (app != null) {
      final wr = app.lastWindowRect;
      final dpr = app.effectiveDpr;
      final vx = wr?.x ?? 0;
      final vy = wr?.y ?? 0;
      NativeBridge.tileUpdateBounds(
        id: card.id,
        x: vx + (nx * dpr).round(),
        y: vy + (ny * dpr).round(),
        w: (size.w * dpr).round().clamp(1, 16384),
        h: (size.h * dpr).round().clamp(1, 16384),
        radius: (_settings.cardRadius * dpr).round(),
      );
    }
    widget.registry.activeGuides.value = stuck ? const [] : r.guides;
  }

  void _onPointerUp(PointerEvent e) {
    if (_dragPointer == e.pointer) _endDrag();
  }

  void _endDrag() {
    final moved = _moved;
    _dragPointer = null;
    _moved = false;
    _dragOthers = const [];
    _dragObstacles = const [];

    widget.registry.activeGuides.value = const [];
    if (_guidesActive) {
      _guidesActive = false;
      NativeBridge.setGuidesOverlay(false);
    }

    if (moved) {
      widget.appKey.currentState?.anchorCard(widget.card);
      widget.store.save(widget.state);
      Log.i(
        'tile',
        '拖动 ${widget.card.pluginId}(${widget.card.id}) 落到 '
            '${widget.card.x.round()},${widget.card.y.round()}',
      );
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = _px;
    final contentSize = Size(
      math.max(0, size.w - CardView.contentPadding.horizontal),
      math.max(0, size.h - CardView.contentPadding.vertical),
    );
    final body = widget.appKey.currentState?.buildCardBody(
          widget.card,
          contentSize,
        ) ??
        const SizedBox.shrink();

    return MaterialApp(
      debugShowCheckedModeBanner: false,
      color: Colors.transparent,
      theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        fontFamily: 'TsukushiBMaru',
      ),
      home: Scaffold(
        backgroundColor: Colors.transparent,
        body: ValueListenableBuilder<bool>(
          valueListenable: NativeBridge.desktopVisible,
          builder: (context, visible, child) => TickerMode(
            enabled: visible,
            child: child!,
          ),
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: _onPointerUp,
            onPointerCancel: _onPointerUp,
            child: Align(
              alignment: Alignment.topLeft,
              child: CardView(
                card: widget.card,
                settings: _settings,
                dataDir: widget.store.dir,
                width: size.w,
                height: size.h,
                editing: false,
                originListenable: widget.position,
                child: body,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

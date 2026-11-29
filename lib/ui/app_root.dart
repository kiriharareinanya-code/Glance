/// 应用根节点：桌面层 + 控制面板 + 托盘。
///
/// 设置面板已经搬进任务栏里那个独立窗口（见 panel_app.dart / panel_window.h），
/// 所以这个窗口现在只干一件事：画磁贴、沉在 Z 序最底、只在卡片上接收输入。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:tray_manager/tray_manager.dart';

import '../core/grid.dart';
import '../core/logger.dart';
import '../core/monitor.dart';
import '../core/snap.dart' as snap;
import '../core/theme.dart';
import '../model/card.dart';
import '../native/native_bridge.dart';
import '../widgets/spec.dart';
import '../widgets/builtin_card_body.dart';
import '../store/store.dart';
import 'guides.dart';
import 'panel_app.dart';
import 'tile_card_host.dart';
import 'wallpaper.dart';
import 'surface.dart';

class AppRoot extends StatefulWidget {
  const AppRoot({
    super.key,
    required this.state,
    required this.store,
    this.openPanel = false,
    this.tileRegistry,
  });

  final AppState state;
  final Store store;

  /// 启动即打开面板（--panel），供验证与自检使用
  final bool openPanel;

  /// 非空时启用每张卡片独立原生小窗（多视图）模式；测试环境传 null 沿用单画布 DesktopSurface。
  final TileViewRegistry? tileRegistry;

  @override
  State<AppRoot> createState() => AppRootState();
}

class AppRootState extends State<AppRoot> with TrayListener, WidgetsBindingObserver {
  /// 直接拿到桌面层，用于确定性地重推命中区
  final GlobalKey<DesktopSurfaceState> _surfaceKey = GlobalKey();

  /// 改了它就会让所有卡片重建（尺寸/圆角等全局设置变化时需要）
  /// 布局对账信号：只负责让 build 重新执行（卡片位置/显示器变化后
  /// 重算命中区等）。不再参与卡片 key——卡片重建的触发条件见
  /// buildPluginBody 里的 key 注释。
  int _revision = 0;

  /// 最近一次见过的显示器集合。显示器插拔时和新的比对，
  /// 用来判断"某张卡原来在的那块屏被拔了没有"。
  List<MonitorRect> _lastMonitors = const [];

  /// 磁贴窗口在虚拟屏里的位置。显示器矩形是虚拟屏坐标、卡片是窗口内坐标，
  /// 两者换算就靠它。和 _lastMonitors 同时更新。
  ///
  /// [dpi] 一并留着：卡片锚定时要用窗口的 DPI 换算，跟对账时用的是同一个口径。
  ({int x, int y, int w, int h, int dpi})? _lastWindowRect;

  /// 有一次显示器变化还没完成对账。
  ///
  /// 显示器插拔/改缩放时，Windows 和 Flutter 的度量不是同时更新的：
  /// native 侧已经是新值，Flutter 侧还是旧值。这时候去换算卡片位置，
  /// 算出来的结果是错的，而且会被存盘固化 —— 卡片就再也回不去了。
  ///
  /// 所以对不上就推迟，等 [didChangeMetrics] 到了再对账。
  bool _pendingDisplaySync = false;

  /// 兜底重试的次数上限。防止"推迟 → 重试 → 还是推迟"变成永动机。
  int _displaySyncRetries = 0;

  /// 本次推迟是否已经记过日志。避免重试期间把日志刷爆。
  bool _deferredLogged = false;

  /// Windows 桌面图标矩形与桌面网格（窗口逻辑像素）。
  List<snap.Rect> _desktopIcons = const [];
  snap.DesktopGrid? _desktopGrid;
  bool _lastAvoidIcons = true;
  bool _lastAlignGrid = false;

  /// 卡片设置指纹签名：仅在设置内容改变时更新组件 key，避免每次 build 都 jsonEncode。
  static final Map<String, ({int refHash, String sig})> _settingsSigCache = {};

  String _settingsSig(WidgetCard card) {
    final h = Object.hashAllUnordered(
      card.settings.entries.map((e) => Object.hash(e.key, e.value)),
    );
    final hit = _settingsSigCache[card.id];
    if (hit != null && hit.refHash == h) return hit.sig;
    final sig = jsonEncode(card.settings);
    _settingsSigCache[card.id] = (refHash: h, sig: sig);
    return sig;
  }

  List<snap.Rect> get desktopIcons => _desktopIcons;
  snap.DesktopGrid? get desktopGrid => _desktopGrid;
  ({int x, int y, int w, int h, int dpi})? get lastWindowRect => _lastWindowRect;
  double get effectiveDpr =>
      _authoritativeDpr ??
      (mounted ? MediaQuery.of(context).devicePixelRatio : 1.0);
  Size get desktopBounds => mounted ? MediaQuery.of(context).size : Size.zero;

  Future<void> refreshDesktopLayout() => _refreshDesktopLayout();

  bool _syncingTiles = false;
  bool _resyncTilesQueued = false;

  Future<void> _syncTileWindows() async {
    final registry = widget.tileRegistry;
    if (registry == null || !mounted) return;
    if (_syncingTiles) {
      _resyncTilesQueued = true;
      return;
    }
    _syncingTiles = true;
    try {
      do {
        _resyncTilesQueued = false;
        await _doSyncTileWindows(registry);
      } while (_resyncTilesQueued && mounted);
    } finally {
      _syncingTiles = false;
    }
  }

  Future<void> _doSyncTileWindows(TileViewRegistry registry) async {
    if (!mounted) return;
    final wr = _lastWindowRect;
    final dpr = effectiveDpr;
    final vx = wr?.x ?? 0;
    final vy = wr?.y ?? 0;
    final s = widget.state.settings;
    final cards = List<WidgetCard>.of(widget.state.cards);
    final aliveIds = {for (final c in cards) c.id};

    final removed =
        registry.activeCardIds.where((id) => !aliveIds.contains(id)).toList();
    for (final id in removed) {
      registry.release(id);
      await NativeBridge.tileRelease(id);
    }

    var changed = removed.isNotEmpty;
    for (final card in cards) {
      final size = card.pxSize(s.gridCell, s.gridGap);
      final px = vx + (card.x * dpr).round();
      final py = vy + (card.y * dpr).round();
      final pw = (size.w * dpr).round().clamp(1, 16384);
      final ph = (size.h * dpr).round().clamp(1, 16384);
      final pr = (s.cardRadius * dpr).round();

      if (registry.hasActive(card.id)) {
        registry.updatePos(card.id, Offset(card.x, card.y));
        await NativeBridge.tileUpdateBounds(
          id: card.id,
          x: px,
          y: py,
          w: pw,
          h: ph,
          radius: pr,
        );
      } else {
        final engineId = ui.PlatformDispatcher.instance.engineId;
        if (engineId == null) continue;
        final viewId = await NativeBridge.tileAcquire(
          id: card.id,
          engineId: engineId,
          x: px,
          y: py,
          w: pw,
          h: ph,
          radius: pr,
        );
        if (viewId < 0 || !mounted) continue;
        ui.FlutterView? view;
        for (var i = 0; i < 40; i++) {
          for (final v in ui.PlatformDispatcher.instance.views) {
            if (v.viewId == viewId) {
              view = v;
              break;
            }
          }
          if (view != null) break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        if (view != null && mounted) {
          registry.activate(card.id, view, Offset(card.x, card.y));
          changed = true;
        }
      }
    }

    if (mounted && (changed || cards.isNotEmpty)) {
      registry.notifyChanged();
    }
  }

  /// 上一次真正重抓过壁纸时的那组设置。见 [_loadWallpaper]。
  ({
    String material,
    int liveMs,
    double blur,
    double sat,
    bool autoColor,
    bool autoFg,
    bool panelMonet,
  })? _lastWallpaperSig;
  Timer? _wallpaperDebounce;
  StreamSubscription<FileSystemEvent>? _wallpaperWatchSub;

  @override
  void initState() {
    super.initState();
    _lastAvoidIcons = widget.state.settings.avoidDesktopIcons;
    _lastAlignGrid = widget.state.settings.alignDesktopGrid;
    trayManager.addListener(this);
    // 显示器插拔：native 已重摆窗口，这里迁移卡片、刷壁纸
    NativeBridge.onDisplayChanged(_onDisplayChanged);
    NativeBridge.onWallpaperChanged(_onWallpaperChanged);
    _startWallpaperWatcher();
    // Flutter 度量变化（dpr / 窗口尺寸）：这是"可以安全对账"的准确时刻。
    // 之前靠固定延时去猜，猜早了就在旧 dpr 上换算位置，还把错的存了盘。
    WidgetsBinding.instance.addObserver(this);
    // 深浅色：读系统主题，切换时卡片文字自动翻转
    initSystemTheme();
    _initTray();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _applyMaterial();
      _loadWallpaper();
      _initMonitors();
    });
  }

  @override
  void dispose() {
    trayManager.removeListener(this);
    WidgetsBinding.instance.removeObserver(this);
    // native 把回调存在 static 字段里，不清的话这个闭包会连着 _surfaceKey
    // 一起把已经 dispose 的 State 一直吊住（热重载时尤其明显）。
    NativeBridge.onDisplayChanged(null);
    NativeBridge.onWallpaperChanged(null);
    _wallpaperDebounce?.cancel();
    _wallpaperWatchSub?.cancel();
    Wallpaper.stop();
    super.dispose();
  }

  void _startWallpaperWatcher() {
    try {
      final appData = Platform.environment['APPDATA'];
      if (appData == null || appData.isEmpty) return;
      final themesDir =
          Directory(p.join(appData, 'Microsoft', 'Windows', 'Themes'));
      if (!themesDir.existsSync()) return;
      _wallpaperWatchSub = themesDir
          .watch(
            events: FileSystemEvent.create |
                FileSystemEvent.modify |
                FileSystemEvent.move,
          )
          .listen(
            (event) {
              if (p.basename(event.path).toLowerCase() ==
                  'transcodedwallpaper') {
                _onWallpaperChanged();
              }
            },
            onError: (_) {},
          );
    } catch (e) {
      Log.w('wallpaper', '启动壁纸目录监听失败: $e');
    }
  }

  void _onWallpaperChanged() {
    if (!mounted) return;
    _wallpaperDebounce?.cancel();
    _wallpaperDebounce = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      Log.i('wallpaper', '检测到系统壁纸变更，自动刷新壁纸模糊与取色');
      Wallpaper.invalidateWallpaperPath();
      _lastWallpaperSig = null;
      _loadWallpaper();
    });
  }

  /// 毛玻璃用的是预模糊壁纸，不是系统材质 —— 系统材质按整个窗口矩形绘制，
  /// 会把整个桌面糊掉（见 wallpaper.dart 里的实测记录）。
  Future<void> _applyMaterial() async {
    // 确保系统材质是关的，避免旧配置留下的状态
    await NativeBridge.setBackdrop(1);
  }

  void _loadWallpaper() {
    final s = widget.state.settings;
    // 取色是刷新链路上最贵的一环，两个开关都关着时算出来没人读——在这里
    // 一次性告诉 Wallpaper 该不该算，别让它每帧白烧。面板改设置会走
    // onPanelChanged 再进这里，所以开关一切换就能同步上。
    Wallpaper.colorExtraction = s.autoColorFromWallpaper ||
        s.autoForegroundFromWallpaper ||
        s.panelScheme == 'monet';

    // 只要这组"壁纸相关"的设置没动，就别重抓。
    //
    // _loadWallpaper 往下走是一次**全桌面捕获 + 高斯模糊 + 缩略图回读 +
    // 莫奈取色**，几百毫秒起步。而 onPanelChanged（面板里改**任何**一项设置
    // 都触发，滑块松手 260ms 后）会无条件调它——于是"改网格间距"、"改吸附
    // 阈值"、"改侧栏宽度"这些跟壁纸八竿子打不着的操作，也会白抓一次整屏，
    // 表现就是松手后面板卡住一下。
    final mica = s.material == 'mica';
    final sat = mica
        ? ((1.0 - 0.45 * s.glassTint.clamp(0.0, 1.0)) * 20).round() / 20.0
        : 1.0;
    final blurSigma = s.glassBlur;

    final sig = (
      material: s.material,
      liveMs: s.liveRefreshMs,
      blur: s.glassBlur,
      sat: sat,
      autoColor: s.autoColorFromWallpaper,
      autoFg: s.autoForegroundFromWallpaper,
      panelMonet: s.panelScheme == 'monet',
    );
    if (sig == _lastWallpaperSig) return;
    _lastWallpaperSig = sig;

    // 【诊断】莫奈取色开关走到这里才算真正生效，记一笔便于对照链路
    Log.i('wallpaper', '刷新壁纸链路: 取色开关 color=${s.autoColorFromWallpaper} '
        'fg=${s.autoForegroundFromWallpaper} → extraction='
        '${Wallpaper.colorExtraction} 材质=${s.material}');
    if (!mounted) return;
    Wallpaper.startAutoRefresh(
      MediaQuery.of(context).size,
      // 云母是静态材质：真正的 Windows 云母只跟壁纸走，窗口在它上面移动时
      // 底子不变。所以这里不跟随动态壁纸刷新，也就没有那份持续开销。
      ms: mica ? 0 : s.liveRefreshMs,
      sigma: blurSigma,
      // 云母的去饱和度随 glassTint 联动：100% 透明时不去色，避免发灰。
      saturation: sat,
    );
  }

  // ---------------- 多显示器适配 ----------------

  /// 启动时先认一遍屏，再立刻对一次账。
  ///
  /// 光记不对账是不够的：卡片存的是窗口坐标，而窗口原点就是虚拟屏原点，
  /// 关掉程序、在主屏左边接一块屏、再打开——原点从 0 变成了 -1920，所有卡片
  /// 于是整体偏到左边那块屏上去。这种"上次退出到这次启动之间布局变了"的情况
  /// 收不到任何 WM_DISPLAYCHANGE，只能启动时自己对一次。
  Future<void> _initMonitors() async {
    try {
      final monitors = await NativeBridge.getMonitors();
      final winRect = await NativeBridge.getWindowRect();
      if (monitors.isNotEmpty) _lastMonitors = monitors;
      _lastWindowRect = winRect;
      Log.i('app',
          '显示器 ${monitors.length} 块'
          '${monitors.map((m) => " ${m.id} ${m.w}x${m.h}@${m.x},${m.y}").join()}');
    } catch (e) {
      Log.w('app', '显示器初始化失败: $e');
    }
    await _syncCardsWithDisplays();
  }

  /// 记下这张卡现在在哪块屏的哪个位置。
  ///
  /// 放好位置的每条路径都要调一次（加卡、拖拽落点、改尺寸），否则下次布局一变，
  /// 卡片会按**旧**的家被钉回去，看起来就是"自己跑了"。
  ///
  /// 这里写下的 relX/relY 是**永久锚点**（存盘、不可逆），所以换算必须用
  /// 跟对账完全一致的口径：dpr 用 [_authoritativeDpr]，窗口原点用
  /// [_lastWindowRect]。两边只要有一个是旧的，算出来的锚点就永久错了。
  void anchorCard(WidgetCard c) {
    final wr = _lastWindowRect;
    if (!mounted || _lastMonitors.isEmpty || wr == null) return;
    final s = widget.state.settings;
    final size = c.pxSize(s.gridCell, s.gridGap);
    final dpr = _authoritativeDpr;
    if (dpr == null) {
      // 坐标系还没同步，这时候写下的锚点是错的，宁可不写。
      // 之后对账成功时会用正确的口径重新认领一遍。
      return;
    }
    final home = homeOf(
      _lastMonitors,
      physicalCenter(wr.x.toDouble(), c.x, size.w, dpr),
      physicalCenter(wr.y.toDouble(), c.y, size.h, dpr),
    );
    if (home == null) return;
    c.anchorTo(monitorId: home.id, relX: home.relX, relY: home.relY);
  }

  /// 当前该用的 dpr：Windows 已生效、Flutter 也已跟上的那个。
  ///
  /// 拿不到（度量还没同步）时返回 null —— 调用方必须**放弃**这次换算，
  /// 而不是退而求其次用 MediaQuery 的值：那个值在这一刻可能是旧的，
  /// 算出来的位置会错，而错的位置会被存盘固化。
  double? get _authoritativeDpr {
    final wr = _lastWindowRect;
    if (wr == null || !mounted) return null;
    final mediaDpr = MediaQuery.of(context).devicePixelRatio;
    final nativeDpr = wr.dpi / 96.0;
    // 两边对不上 = Flutter 还没跟上，这会儿换算必错。
    if ((nativeDpr - mediaDpr).abs() > 0.01) return null;
    return nativeDpr;
  }

  /// 面板里改过东西（尺寸、网格）之后，把所有卡片的家刷新一遍。
  ///
  /// **跳过"家暂时不在"的卡片**：那种卡片正被临时摆在别的屏上
  /// （屏被切走/拔掉了），这时候重算锚点会把"临时位置"固化成新家，
  /// 等原来的屏回来就再也回不去了 —— 正是「切换显示器后位置变样」的另一条路径。
  ///
  /// 用户真想让它归到新屏，拖一下就行（拖拽走 [anchorCard]，不受这条限制）。
  void _anchorAll() {
    for (final c in widget.state.cards) {
      if (monitorById(_lastMonitors, c.monitorId) == null) continue;
      anchorCard(c);
    }
  }

  /// 显示器插拔后：native 已把磁贴窗口重摆到新虚拟屏，这里等 Flutter 把
  /// 新尺寸画出来，再迁移卡片、刷壁纸。
  ///
  /// 等待方式不是"睡固定时间"，而是**等 Flutter 自己的度量更新完**：
  /// `didChangeMetrics` 在 devicePixelRatio / 窗口尺寸变化时会触发，
  /// 那才是"Flutter 已经知道新布局了"的准确时刻。
  /// 之前靠 `Future.delayed(120ms)` 猜时间，猜早了就在旧 dpr 上换算位置，
  /// 换算错的还会存盘固化 —— 这就是「一切换显示器卡片就乱飞」的根因。
  void _onDisplayChanged() {
    if (!mounted) return;
    _pendingDisplaySync = true;
    // 先立刻试一次：如果度量已经是最新的（纯分辨率变化、缩放没变），
    // 这一轮就能直接完成，不必等下一帧。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncCardsWithDisplays();
    });
    WidgetsBinding.instance.scheduleFrame();
    // 兜底：万一 didChangeMetrics 因为各种原因不再触发，对账不能就这么丢掉。
    _scheduleDisplaySyncRetry();
  }

  @override
  void didChangeMetrics() {
    // Flutter 的度量变了（dpr 或窗口尺寸）。这才是可以安全对账的时刻。
    super.didChangeMetrics();
    if (!mounted) return;
    _pendingDisplaySync = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncCardsWithDisplays();
    });
  }

  /// 对账被推迟时的兜底重试。
  ///
  /// 推迟说明 Flutter 的度量还没跟上。这个时刻 `didChangeMetrics` 通常
  /// 马上就会来，但"通常"不能当保证 —— 显示器插拔的路径上消息顺序本来
  /// 就乱（实测 WM_DISPLAYCHANGE 和 WM_DPICHANGED 会连着来两轮）。
  /// 所以额外排一个稍晚的重试：真对上了就收工，没对上就再排一次，
  /// 有上限，别变成永动机。
  void _scheduleDisplaySyncRetry() {
    if (!_pendingDisplaySync) return;
    if (_displaySyncRetries >= 20) {
      Log.w('app',
          '对账重试 20 次仍未成功，放弃这一轮。'
          '卡片会停在旧位置等下次布局变化，但**不会**把可疑的位置存盘。');
      return;
    }
    _displaySyncRetries++;
    Future<void>.delayed(const Duration(milliseconds: 120)).then((_) {
      if (!mounted || !_pendingDisplaySync) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncCardsWithDisplays();
      });
      WidgetsBinding.instance.scheduleFrame();
      _scheduleDisplaySyncRetry();
    });
  }

  /// 把卡片和当前的显示器布局对一次账。启动时和显示器插拔时都走这里。
  ///
  /// 三种情况，按顺序判：
  ///   1. 卡片记得自己的家，那块屏还在 → 按屏内相对位置钉回去。
  ///      **这条是多显示器错位的正解**：窗口原点（虚拟屏原点）会因为接上/拔掉
  ///      左边或上面的屏而移动，缩放比例变了也会让同一个逻辑坐标落到别处；
  ///      而屏本身的矩形不会因此改变，所以锚在屏上算出来的位置才是稳的。
  ///      位置和家对得上就什么都不做——不然浮点误差会让每次启动都存一次盘。
  ///   2. 家没了（那块屏被拔了）→ 迁到最近的屏，保持相对位置，再认新家。
  ///   3. 压根没记过家（老配置）→ 按当前位置认领一块屏，位置不动。
  /// 最后无论如何都夹回可视区，保证卡片不会丢在屏幕外。
  Future<void> _syncCardsWithDisplays() async {
    try {
      final monitors = await NativeBridge.getMonitors();
      final winRect = await NativeBridge.getWindowRect();
      if (!mounted || monitors.isEmpty) return;
      final dpr = MediaQuery.of(context).devicePixelRatio;
      final vx = winRect.x.toDouble(), vy = winRect.y.toDouble();
      final bounds = MediaQuery.of(context).size;

      // 【守卫】两套坐标系必须同步，否则绝不能换算位置。
      //
      // native 报的 dpi 是 Windows 已经生效的值；MediaQuery 的 dpr 是 Flutter
      // embedder 自己维护的值。改分辨率/缩放的那一刻，两者会差一拍：
      // Windows 那边已经变了，Flutter 这边还没跟上。
      //
      // 这时候如果照旧换算，会按错误的 dpr 把逻辑坐标转成物理坐标，
      // 卡片落到别处 —— 而且这一轮的结果会被存盘固化，之后每次启动都错。
      //
      // 所以对不上就**放弃这一轮**，等 didChangeMetrics 到了再来。
      // 判定逻辑在 core/monitor.dart 的 coordsInSync（有单测钉着）。
      if (!coordsInSync(
        mediaDpr: dpr,
        nativeDpi: winRect.dpi,
        mediaWidth: bounds.width,
        mediaHeight: bounds.height,
        windowW: winRect.w,
        windowH: winRect.h,
      )) {
        // 只在**第一次**推迟时记一笔：重试期间会连续命中同一处，
        // 每 100ms 打一条会把日志淹掉，真出问题反而看不见。
        if (!_deferredLogged) {
          _deferredLogged = true;
          Log.i('app',
              '对账推迟：坐标系不同步（MediaQuery dpr=$dpr '
              '${bounds.width.toStringAsFixed(1)}x${bounds.height.toStringAsFixed(1)} '
              'native dpi=${winRect.dpi} ${winRect.w}x${winRect.h}），'
              '等 Flutter 度量更新后重来');
        }
        _pendingDisplaySync = true;
        return;
      }
      _deferredLogged = false;
      final nativeDpr = winRect.dpi / 96.0;
      _pendingDisplaySync = false;
      _displaySyncRetries = 0;
      // 守卫过了：此刻两套坐标系同步。换算一律用权威 dpr，
      // 跟 [anchorCard] 用的是同一个值，两边算出来的锚点才自洽。
      final dprSync = nativeDpr;

      Log.i('app',
          '对账口径 dpr=$dpr MediaQuery=${bounds.width.toStringAsFixed(1)}x${bounds.height.toStringAsFixed(1)} '
          'winRect=$vx,$vy ${winRect.w}x${winRect.h} '
          '虚拟屏原生=${monitors.map((m) => "${m.x},${m.y} ${m.w}x${m.h}").join(" ")}');
      var moved = 0, claimed = 0;
      for (final c in widget.state.cards) {
        final size = c.pxSize(widget.state.settings.gridCell,
            widget.state.settings.gridGap);
        final before = (c.x, c.y);

        // 对账逻辑全在 resolvePlacement 里（纯函数，有单测钉着）。
        // 这里只负责把结果写回卡片、统计有没有变化。
        final placement = resolvePlacement(
          x: c.x,
          y: c.y,
          cardW: size.w,
          cardH: size.h,
          anchor: (monitorId: c.monitorId, relX: c.relX, relY: c.relY),
          monitors: monitors,
          lastMonitors: _lastMonitors,
          windowX: vx,
          windowY: vy,
          dpr: dprSync,
          boundsW: bounds.width,
          boundsH: bounds.height,
        );

        c.x = placement.x;
        c.y = placement.y;
        if (placement.newAnchor != null) {
          final a = placement.newAnchor!;
          c.anchorTo(monitorId: a.monitorId!, relX: a.relX!, relY: a.relY!);
          claimed++;
        }
        if ((c.x - before.$1).abs() > kAnchorEpsilon ||
            (c.y - before.$2).abs() > kAnchorEpsilon) {
          moved++;
        }
      }

      _lastMonitors = monitors;
      _lastWindowRect = winRect;
      if (moved > 0 || claimed > 0) {
        widget.store.save(widget.state);
        if (mounted) setState(() => _revision++);
        _surfaceKey.currentState?.pushRegion();
        Log.i(
            'app',
            '按显示器布局对账：'
            '${moved > 0 ? "重摆 $moved 张" : ""}'
            '${moved > 0 && claimed > 0 ? "，" : ""}'
            '${claimed > 0 ? "认领 $claimed 张" : ""}');
      }
      // 显示器变了，虚拟屏尺寸也跟着变，壁纸必须按新尺寸重抓一遍——
      // 这跟"设置有没有改"无关，所以先把记账抹掉，别让 [_loadWallpaper] 短路。
      _lastWallpaperSig = null;
      _loadWallpaper();
      await _refreshDesktopLayout(adjustExisting: true);
      await _syncTileWindows();
    } catch (e) {
      Log.w('app', '显示器适配失败: $e');
    }
  }

  /// 查询 Windows 桌面图标与桌面网格并换算为窗口逻辑坐标。
  /// [adjustExisting] 为 true 时，按当前开关将与图标重叠或未贴齐网格的卡片就近移开。
  Future<void> _refreshDesktopLayout({bool adjustExisting = false}) async {
    try {
      final layout = await NativeBridge.getDesktopLayout();
      if (!mounted || layout == null) return;
      final wr = _lastWindowRect;
      final dpr = _authoritativeDpr;
      if (wr == null || dpr == null) return;

      final nextIcons = <snap.Rect>[
        for (final rc in layout.icons)
          snap.Rect(
            (rc.x - wr.x) / dpr,
            (rc.y - wr.y) / dpr,
            rc.w / dpr,
            rc.h / dpr,
          ),
      ];
      final nextGrid = (layout.gridW > 0 && layout.gridH > 0)
          ? snap.DesktopGrid(
              originX: (layout.originX - wr.x) / dpr,
              originY: (layout.originY - wr.y) / dpr,
              stepX: layout.gridW / dpr,
              stepY: layout.gridH / dpr,
            )
          : null;

      final iconsChanged = nextIcons.length != _desktopIcons.length;
      _desktopIcons = nextIcons;
      _desktopGrid = nextGrid;

      final s = widget.state.settings;
      var relocated = 0;
      if (adjustExisting && (s.avoidDesktopIcons || s.alignDesktopGrid)) {
        final bounds = MediaQuery.of(context).size;
        final mons = _monitorRects();
        final activeGrid = s.alignDesktopGrid ? _desktopGrid : null;

        for (var i = 0; i < widget.state.cards.length; i++) {
          final c = widget.state.cards[i];
          final size = c.pxSize(s.gridCell, s.gridGap);
          final cx = c.x + size.w / 2;
          final cy = c.y + size.h / 2;
          snap.Rect area = snap.Rect(0, 0, bounds.width, bounds.height);
          for (final m in mons) {
            if (cx >= m.rect.x &&
                cx < m.rect.right &&
                cy >= m.rect.y &&
                cy < m.rect.bottom) {
              area = m.rect;
              break;
            }
          }

          final obstacles = <snap.Rect>[
            for (var j = 0; j < widget.state.cards.length; j++)
              if (j != i)
                snap.Rect(
                  widget.state.cards[j].x,
                  widget.state.cards[j].y,
                  widget.state.cards[j].pxSize(s.gridCell, s.gridGap).w,
                  widget.state.cards[j].pxSize(s.gridCell, s.gridGap).h,
                ),
            if (s.avoidDesktopIcons) ..._desktopIcons,
          ];

          final moved = snap.relocateOffObstacles(
            snap.Rect(c.x, c.y, size.w, size.h),
            obstacles,
            area,
            desktopGrid: activeGrid,
          );
          if (moved != null) {
            c.x = moved.x;
            c.y = moved.y;
            anchorCard(c);
            relocated++;
          }
        }
      }

      if (relocated > 0) {
        widget.store.save(widget.state);
        Log.i('app', '按桌面图标/网格调整了 $relocated 张卡片');
      }
      if (relocated > 0 || iconsChanged) {
        if (mounted) setState(() => _revision++);
        _surfaceKey.currentState?.pushRegion();
        await _syncTileWindows();
      }
    } catch (e) {
      Log.w('app', '读取桌面图标布局失败: $e');
    }
  }

  Future<void> _initTray() async {
    try {
      await trayManager.setIcon('assets/tray.ico');
    } catch (_) {
      // 图标缺失不该让应用起不来
    }
    await trayManager.setToolTip('Glance · 一瞥');
    await _rebuildTrayMenu();
  }

  Future<void> _rebuildTrayMenu() async {
    await trayManager.setContextMenu(Menu(items: [
      MenuItem(key: 'panel', label: '控制面板'),
      MenuItem.separator(),
      MenuItem.checkbox(
          key: 'lock', label: '锁定布局', checked: widget.state.settings.locked),
      MenuItem(key: 'refreshWall', label: '刷新壁纸模糊'),
      MenuItem(key: 'restart', label: '重启'),
      MenuItem.separator(),
      MenuItem(key: 'quit', label: '退出'),
    ]));
  }

  @override
  void onTrayIconMouseDown() => openPanel();

  @override
  void onTrayIconRightMouseDown() => trayManager.popUpContextMenu();

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    // 托盘是用户操作里最"没有痕迹"的一类：点完就没了，事后全靠猜。
    Log.i('tray', '点击菜单项 ${menuItem.key}');
    switch (menuItem.key) {
      case 'panel':
        openPanel();
      case 'lock':
        widget.state.settings.locked = !widget.state.settings.locked;
        Log.i('tray', '锁定桌面 -> ${widget.state.settings.locked}');
        widget.store.save(widget.state);
        await _rebuildTrayMenu();
        setState(() {});
      case 'refreshWall':
        // 用户明确说"重抓"，所以要连注册表里那条缓存一起作废，
        // 否则换了壁纸但路径没变时，重抓的还是旧图。
        Wallpaper.invalidateWallpaperPath();
        _lastWallpaperSig = null;
        _loadWallpaper();
      case 'restart':
        await _restartApp();
      case 'quit':
        await quitAndExit();
    }
  }

  /// 退出前的收尾序列：刷配置、刷插件数据、刷日志。
  ///
  /// 托盘「退出」和应用更新安装共用——两条路都必须把去抖窗口内的改动
  /// 落盘，更新重启丢用户数据比崩溃还糟。
  Future<void> _flushBeforeExit() async {
    // saveNow 而不是 save：去抖的 300ms 还没到就退出会丢掉最后一次改动。
    // 插件数据是各自去抖的（待办勾选完立刻退出就会丢），一并刷盘。
    await widget.store.saveNow(widget.state);
    await widget.store.flushPluginData();
    // 日志也是攒一批再写的，不刷这一下最后几行就随进程一起没了——
    // 而"退出前发生了什么"恰恰是最需要看的那几行。
    await Log.flushLogs();
  }

  Future<void> quitAndExit() async {
    await _flushBeforeExit();
    Log.i('app', '退出');
    await trayManager.destroy();
    exit(0);
  }

  /// 重启：拉起一个新的自己，再把当前进程交出去。
  ///
  /// 新实例带 --wait-restart 接力棒，先等 2 秒让旧进程走干净——主要是在
  /// 等 Ctrl+Alt+Space 全局热键的注册权释放，否则新实例会注册失败。
  /// 不走 bat/PowerShell 中转：detached 的 cmd 会闪黑框，等待逻辑放
  /// Dart 里同样可靠（见 main.dart 的 --wait-restart 处理）。
  Future<void> _restartApp() async {
    final exe = Platform.resolvedExecutable;
    Log.i('app', '重启：$exe');
    try {
      await Process.start(
        exe,
        const ['--wait-restart'],
        workingDirectory: File(exe).parent.path,
        mode: ProcessStartMode.detached,
      );
    } catch (e) {
      Log.e('app', '重启失败：新进程拉起不了 $e');
      return;
    }
    await quitAndExit();
  }

  /// 打开设置窗口（任务栏里那个独立窗口），可指定停在哪页/定位到哪张卡片。
  ///
  /// 面板不再画在磁贴这个窗口里，所以这里**不需要**再把磁贴窗口顶到最前、
  /// 也不需要临时放开窗口区域——过去那套 setPanelMode 正是磁贴被顶到浏览器
  /// 上面去的根源，现在整块删掉了。
  void openPanel({String? cardId, int? tab}) {
    panelCardRequest.value = cardId;
    panelTabRequest.value = tab ?? (cardId != null ? 1 : 0);
    Log.i('app',
        '打开设置窗口${cardId == null ? "" : "（定位卡片 $cardId）"}');
    NativeWindow.panel.show();
  }

  void hidePanelWindow() {
    Log.i('app', '关闭设置窗口');
    NativeWindow.panel.hide();
    // 设置可能改了，让卡片按新参数重建
    setState(() => _revision++);
    _syncTileWindows();
  }

  /// 面板里改了设置。和过去那个内嵌面板的 onChanged 是同一件事。
  void onPanelChanged() {
    _loadWallpaper();
    final s = widget.state.settings;
    final turnedOnLayout =
        (s.avoidDesktopIcons && !_lastAvoidIcons) ||
        (s.alignDesktopGrid && !_lastAlignGrid);
    _lastAvoidIcons = s.avoidDesktopIcons;
    _lastAlignGrid = s.alignDesktopGrid;
    // 面板能改卡片尺寸和网格大小，两者都会挪动卡片中心，家要跟着刷新
    _anchorAll();
    setState(() => _revision++);
    _syncTileWindows();
    if (turnedOnLayout) {
      _refreshDesktopLayout(adjustExisting: true);
    }
  }

  // ---------------- 卡片增删 ----------------

  /// 各显示器在磁贴窗口坐标系里的矩形（逻辑像素）。
  ///
  /// 磁贴窗口是一整块盖住整个虚拟屏的窗口，卡片的 x/y 是相对它的逻辑像素；
  /// 而 native 给的显示器矩形是虚拟屏物理像素，两者要换算一次才能比。
  /// 拿不到显示器信息时退化成"整个窗口就是一块屏"，功能照常。
  List<({String id, snap.Rect rect})> _monitorRects() {
    final size = MediaQuery.of(context).size;
    if (_lastMonitors.isEmpty || _lastWindowRect == null) {
      return [(id: '@window', rect: snap.Rect(0, 0, size.width, size.height))];
    }
    final dpr = MediaQuery.of(context).devicePixelRatio;
    final w = _lastWindowRect!;
    return [
      for (final m in _lastMonitors)
        (
          id: m.id,
          rect: snap.Rect((m.x - w.x) / dpr, (m.y - w.y) / dpr, m.w / dpr,
              m.h / dpr),
        )
    ];
  }

  /// 还有没有哪块屏没放这种组件。面板据此禁用「添加」按钮。
  bool canAddPlugin(String pluginId) => _freeMonitorFor(pluginId) != null;

  /// 挑第一块还没有这种组件的屏。规则本身是纯几何，放在 snap 里便于测试，
  /// 这里只负责把卡片换算成矩形。
  snap.Rect? _freeMonitorFor(String pluginId) {
    final s = widget.state.settings;
    final mons = _monitorRects();
    final occupied = [
      for (final c in widget.state.cards)
        if (c.pluginId == pluginId)
          snap.Rect(c.x, c.y, c.pxSize(s.gridCell, s.gridGap).w,
              c.pxSize(s.gridCell, s.gridGap).h)
    ];
    final i = snap.firstFreeMonitor([for (final m in mons) m.rect], occupied);
    return i == null ? null : mons[i].rect;
  }

  void syncOobePlugins(Set<String> selectedPluginIds) {
    final existing = widget.state.cards.map((c) => c.pluginId).toSet();
    final toRemove = widget.state.cards
        .where((c) => !selectedPluginIds.contains(c.pluginId))
        .toList();
    for (final c in toRemove) {
      removeCard(c);
    }
    for (final spec in kBuiltinSpecs) {
      if (selectedPluginIds.contains(spec.id) && !existing.contains(spec.id)) {
        addCard(spec);
      }
    }
  }

  void addCard(BuiltinSpec plugin) {
    final s = widget.state.settings;
    final size = sizeToPx(plugin.defaultSize, s.gridCell, s.gridGap);

    // 一种组件每块屏最多一个：挑一块还空着的，没有就别加
    final target = _freeMonitorFor(plugin.id);
    if (target == null) {
        Log.i('app', '${plugin.id} 每块屏都已放置，忽略本次添加');
      return;
    }

    final others = [
      for (final c in widget.state.cards)
        snap.Rect(c.x, c.y, c.pxSize(s.gridCell, s.gridGap).w,
            c.pxSize(s.gridCell, s.gridGap).h),
      if (s.avoidDesktopIcons) ..._desktopIcons,
    ];
    final spot = snap.findFreeSpot(
      snap.PxRect(size.w, size.h),
      others,
      target,
      desktopGrid: s.alignDesktopGrid ? _desktopGrid : null,
    );
    final maxZ = widget.state.cards.fold<int>(0, (m, c) => math.max(m, c.z));
    final card = WidgetCard(
      id: '${plugin.id}-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}',
      pluginId: plugin.id,
      x: spot.x,
      y: spot.y,
      size: plugin.defaultSize,
      z: maxZ + 1,
      settings: plugin.defaultSettings(),
    );
    widget.state.cards.add(card);
    // 新卡片当场认家，否则下次布局一变它就没有依据、只能被夹回可视区
    anchorCard(card);
    Log.i('app',
        '添加组件 ${plugin.id} 于 ${card.x.round()},${card.y.round()} '
        '(${card.size})，现有 ${widget.state.cards.length} 张');
    widget.store.save(widget.state);
    setState(() => _revision++);
    _syncTileWindows();
  }

  void removeCard(WidgetCard card) {
    widget.state.cards.removeWhere((c) => c.id == card.id);
    _settingsSigCache.remove(card.id);
    widget.tileRegistry?.release(card.id);
    Log.i('app',
        '移除组件 ${card.pluginId}(${card.id})，剩 ${widget.state.cards.length} 张');
    widget.store.save(widget.state);
    setState(() => _revision++);
    _syncTileWindows();
  }

  Widget buildCardBody(WidgetCard card, Size size) => BuiltinCardBody(
        // 卡片 key 只编码"会改变运行时行为"的量：卡片 id、尺寸、
        // 本卡片的设置。
        key: ValueKey('${card.id}:${card.size}:${_settingsSig(card)}:'),
        card: card,
        size: size,
        store: widget.store,
        state: widget.state,
        onRequestSize: (s) {
          card.size = s;
          // 尺寸变了中心也就变了，家要跟着刷新：不然下次布局变化时
          // 会按旧中心把卡片钉回去，看起来像自己挪了半个身位
          anchorCard(card);
          widget.store.save(widget.state);
          setState(() => _revision++);
          _syncTileWindows();
        },
        onOpenSettings: () => openPanel(cardId: card.id),
      );

  @override
  Widget build(BuildContext context) {
    if (widget.tileRegistry != null) {
      // 独立磁贴小窗模式：隐式主窗口仅在拖拽时绘制对齐辅助线，静止时 0 组件、0 重绘
      return ValueListenableBuilder<List<snap.Guide>>(
        valueListenable: widget.tileRegistry!.activeGuides,
        builder: (context, guides, _) => GuidesLayer(guides: guides),
      );
    }

    return Stack(
      children: [
        DesktopSurface(
          key: _surfaceKey,
          state: widget.state,
          store: widget.store,
          desktopIcons: _desktopIcons,
          desktopGrid: _desktopGrid,
          onRefreshDesktopLayout: () => _refreshDesktopLayout(),
          onCardSecondaryTap: (card) => openPanel(cardId: card.id),
          onCardAnchor: anchorCard,
          buildPluginBody: buildCardBody,
        ),
      ],
    );
  }
}

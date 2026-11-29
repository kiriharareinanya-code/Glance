/// 与 runner 里那段 C++ 的唯一通道。
///
/// C++ 侧只做两件事：按传下来的矩形设置窗口区域、在命中查询时查一下。
/// 所有业务判断都留在 Dart，native 不参与决策。
library;

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart';

import '../core/hit.dart';
import '../core/logger.dart';
import '../core/monitor.dart';
import '../core/snap.dart' as snap;

typedef DesktopLayoutData = ({
  int gridW,
  int gridH,
  int originX,
  int originY,
  List<({int x, int y, int w, int h})> icons,
});

class NativeBridge {
  static const MethodChannel _channel = MethodChannel('vectra/native');

  /// 设置窗口区域。
  ///
  /// [cards] 既进区域也进命中判定（圆角矩形）。
  /// [extra] 只进区域、不进命中判定 —— 拖拽辅助线属于这类：需要被画出来，
  ///         但点上去应该穿透到桌面，而不是被我们接住。
  /// 返回值现在恒为 false（早年用来回传 panel_mode 做诊断，面板搬走后作废）
  static Future<bool> setRegion({
    required List<HitRect> cards,
    required List<snap.Rect> extra,
    required double radius,
    required double devicePixelRatio,
  }) {
    final d = devicePixelRatio;
    return _channel.invokeMethod<bool>('setRegion', {
      'cards': [
        for (final r in cards)
          {
            'x': r.x * d,
            'y': r.y * d,
            'w': r.w * d,
            'h': r.h * d,
            // 每个矩形可以带自己的半径；不带就用统一值
            'radius': (r.radius ?? radius) * d
          }
      ],
      'extra': [
        for (final r in extra)
          {'x': r.x * d, 'y': r.y * d, 'w': r.w * d, 'h': r.h * d, 'radius': 0.0}
      ],
    }).then((v) => v ?? false);
  }

  /// Windows 11 系统背景材质。返回是否设置成功（旧系统会失败，需回退不透明）。
  /// 0=自动 1=无 2=云母 3=亚克力
  static Future<bool> setBackdrop(int type) async =>
      await _channel.invokeMethod<bool>('setBackdrop', type) ?? false;

  /// 抓取桌面（壁纸层）实际像素，BGRA 顺序。返回 null 表示抓取失败，
  /// 调用方应回退到读壁纸文件。
  static Future<Uint8List?> captureDesktop(int w, int h) =>
      _channel.invokeMethod<Uint8List>('captureDesktop', {'w': w, 'h': h});

  /// 拖拽模式：拖动期间暂停区域裁剪，避免每帧 SetWindowRgn 造成的残影。
  static Future<void> setDragging(bool on) =>
      _channel.invokeMethod<void>('setDragging', on);

  /// 获取或复用一张卡片对应的独立原生小窗，返回其 Flutter viewId（失败返回 -1）。
  static Future<int> tileAcquire({
    required String id,
    required int engineId,
    required int x,
    required int y,
    required int w,
    required int h,
    required int radius,
  }) async =>
      await _channel.invokeMethod<int>('tileAcquire', {
        'id': id,
        'engineId': engineId,
        'x': x,
        'y': y,
        'w': w,
        'h': h,
        'radius': radius,
      }) ??
      -1;

  /// 更新已激活卡片小窗的物理像素边界与圆角。
  static Future<void> tileUpdateBounds({
    required String id,
    required int x,
    required int y,
    required int w,
    required int h,
    required int radius,
  }) =>
      _channel.invokeMethod<void>('tileUpdateBounds', {
        'id': id,
        'x': x,
        'y': y,
        'w': w,
        'h': h,
        'radius': radius,
      });

  /// 释放卡片小窗（隐藏并回收到原生空闲池，不销毁 FlutterView）。
  static Future<void> tileRelease(String id) =>
      _channel.invokeMethod<void>('tileRelease', id);

  /// 控制全屏对齐辅助线覆盖层的显隐（仅拖拽时显示，全程鼠标穿透）。
  static Future<void> setGuidesOverlay(bool show) =>
      _channel.invokeMethod<void>('setGuidesOverlay', show);

  /// 显示器插拔后 native 通知这边（磁贴窗口已重摆到新虚拟屏），
  /// 用来迁移卡片、刷新壁纸。
  ///
  /// 传 null 表示注销。回调存在 static 字段里，持有 State 的强引用，
  /// 所以 State 销毁时**必须**来清一次，否则热重载/重建后旧 State 一直被吊着。
  static void onDisplayChanged(VoidCallback? handler) {
    if (handler != null) _ensureHandler();
    _onDisplayChanged = handler;
  }

  /// 系统深浅色切换（native 的 WM_SETTINGCHANGE 推过来）。
  static void onThemeChanged(VoidCallback? handler) {
    if (handler != null) _ensureHandler();
    _onThemeChanged = handler;
  }

  /// 系统壁纸变更（native 的 WM_SETTINGCHANGE / SPI_SETDESKWALLPAPER 推过来）。
  static void onWallpaperChanged(VoidCallback? handler) {
    if (handler != null) _ensureHandler();
    _onWallpaperChanged = handler;
  }

  /// 当前系统是否浅色（读注册表 AppsUseLightTheme）。
  static Future<bool> getSystemTheme() async =>
      await _channel.invokeMethod<bool>('getSystemTheme') ?? false;

  /// 桌面磁贴是否可见（未被前景窗口完全遮挡）。不可见时冻结桌面层动画与周期任务。
  static final ValueNotifier<bool> desktopVisible = ValueNotifier(true);

  static VoidCallback? _onDisplayChanged;
  static VoidCallback? _onThemeChanged;
  static VoidCallback? _onWallpaperChanged;
  static bool _handlerInstalled = false;

  /// 通道只有一个 method call handler，多个回调登记到这里统一分发，
  /// 免得后登记的覆盖掉先登记的。
  static void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'displayChanged':
          _onDisplayChanged?.call();
        case 'themeChanged':
          _onThemeChanged?.call();
        case 'wallpaperChanged':
          _onWallpaperChanged?.call();
        case 'desktopVisibility':
          final v = call.arguments == true;
          if (desktopVisible.value != v) {
            desktopVisible.value = v;
          }
        case 'windowHidden':
          final key = call.arguments as String?;
          if (key != null) NativeWindow._markHidden(key);
        case 'log':
          // C++ 侧的日志。native 自己不落盘（发布版没有控制台，printf 全丢），
          // 统一转到 Dart 这边进同一个日志文件。
          Log.native('${call.arguments ?? ''}');
      }
      return null;
    });
  }

  /// 在资源管理器里打开日志目录（面板"关于"页那个按钮）。
  ///
  /// 不能复用插件的 openExternal：那条只放行 http/https，本地目录会被挡掉。
  static Future<void> openLogDir(String dir) =>
      _channel.invokeMethod<void>('openLogDir', dir);

  /// 打开系统文件选择对话框，返回选中的文件路径。
  /// [filter] 是过滤器描述，如 "可执行文件"；[ext] 是扩展名列表，如 ["exe","lnk"]。
  /// 用户取消时返回 null。
  static Future<String?> pickFile({
    String title = '选择文件',
    List<String> ext = const [],
  }) async =>
      _channel.invokeMethod<String>('pickFile', {
        'title': title,
        'ext': ext,
      });

  /// 启动本地程序（exe/lnk/bat/cmd/msc）。路径与扩展名的白名单在插件宿主
  /// 层把关，这里只转发。返回是否启动成功。
  static Future<bool> launchApp(String path) async =>
      await _channel.invokeMethod<bool>('launchApp', path) ?? false;

  /// 当前所有显示器的物理矩形 + 设备名。多显示器适配用。
  static Future<List<MonitorRect>> getMonitors() async {
    final list =
        await _channel.invokeListMethod<Map<dynamic, dynamic>>('getMonitors');
    return [
      for (final m in list ?? const [])
        (
          id: '${m['id'] ?? ''}',
          devName: '${m['devName'] ?? m['id'] ?? ''}',
          x: (m['x'] as num?)?.toInt() ?? 0,
          y: (m['y'] as num?)?.toInt() ?? 0,
          w: (m['w'] as num?)?.toInt() ?? 0,
          h: (m['h'] as num?)?.toInt() ?? 0,
        )
    ];
  }

  /// 系统媒体控件（SMTC）的当前快照。
  ///
  /// 取的是"按音量键弹出的那个正在播放浮层"背后的数据，任何支持 SMTC 的
  /// 播放器都算数（实测 Spotify 会给全标题/歌手/专辑/封面/进度，且允许 seek）。
  /// 第一次调用时 native 才起轮询线程，没人用就不占资源。
  static Future<Map<String, Object?>?> smtcState() =>
      _channel.invokeMapMethod<String, Object?>('smtcState');

  /// 取封面原始字节（JPEG/PNG）。[artId] 与快照里的对不上会返回 null——
  /// 版本号就是为了让封面每首歌只搬一次，而不是每次轮询都搬十几万字节。
  static Future<Uint8List?> smtcArt(int artId) =>
      _channel.invokeMethod<Uint8List>('smtcArt', {'id': artId});

  /// 播放控制。cmd: play / pause / toggle / next / prev / seek
  /// 返回值只表示命令已排队，不代表播放器真的照做了（有的播放器不支持 seek）。
  static Future<bool> smtcControl(String cmd, {int posMs = 0}) async =>
      await _channel
          .invokeMethod<bool>('smtcControl', {'cmd': cmd, 'posMs': posMs}) ??
      false;

  /// 系统性能快照：cpu/gpu/disk（占用率 0-100，首次调用为 -1）、
  /// memUsed/memTotal（字节）、down/up（自上次调用以来的网速 B/s，首次
  /// 或计数器回绕为 -1）。
  ///
  /// 差分在原生侧算（见 runner/perf_monitor.h），单次调用只有几个内核
  /// API。返回 null 表示通道调用失败（极少），调用方保持上一次的显示。
  static Future<Map<String, Object?>?> perfSnapshot() =>
      _channel.invokeMapMethod<String, Object?>('getPerfSnapshot');

  /// 启动幕布的加载进度。ready/total 是"已就绪的卡片数 / 总卡片数"。
  static Future<void> splashProgress(int ready, int total) =>
      _channel.invokeMethod<void>(
          'splashProgress', {'ready': ready, 'total': total});

  /// 全部就绪，让启动幕布收尾淡出。
  static Future<void> splashFinish() =>
      _channel.invokeMethod<void>('splashFinish');

  /// 是否已登记开机自启（HKCU 的 Run 键，不需要管理员权限）。
  /// 便携版被搬走后 native 会顺手把登记的路径修正到当前 exe。
  static Future<bool> isAutoStart() async =>
      await _channel.invokeMethod<bool>('isAutoStart') ?? false;

  /// 开关开机自启，返回写完之后的实际状态。
  static Future<bool> setAutoStart(bool on) async =>
      await _channel.invokeMethod<bool>('setAutoStart', on) ?? false;

  /// 主显示器工作区（物理像素，已排除任务栏）。取不到时返回 null。
  static Future<({int x, int y, int w, int h})?> getWorkArea() async {
    final m = await _channel.invokeMapMethod<String, int>('getWorkArea');
    if (m == null) return null;
    return (x: m['x'] ?? 0, y: m['y'] ?? 0, w: m['w'] ?? 0, h: m['h'] ?? 0);
  }

  /// Windows 桌面图标矩形列表及桌面图标网格尺寸/原点（虚拟屏物理像素）。
  static Future<DesktopLayoutData?> getDesktopLayout() async {
    try {
      final m = await _channel.invokeMapMethod<String, Object?>(
        'getDesktopLayout',
      );
      if (m == null) return null;
      final rawIcons = (m['icons'] as List?) ?? const [];
      final icons = <({int x, int y, int w, int h})>[];
      for (final item in rawIcons) {
        if (item is! Map) continue;
        final w = (item['w'] as num?)?.toInt() ?? 0;
        final h = (item['h'] as num?)?.toInt() ?? 0;
        if (w <= 0 || h <= 0) continue;
        icons.add((
          x: (item['x'] as num?)?.toInt() ?? 0,
          y: (item['y'] as num?)?.toInt() ?? 0,
          w: w,
          h: h,
        ));
      }
      return (
        gridW: (m['gridW'] as num?)?.toInt() ?? 0,
        gridH: (m['gridH'] as num?)?.toInt() ?? 0,
        originX: (m['originX'] as num?)?.toInt() ?? 0,
        originY: (m['originY'] as num?)?.toInt() ?? 0,
        icons: icons,
      );
    } catch (_) {
      return null;
    }
  }

  /// 窗口在虚拟屏幕中的物理像素范围。
  /// 磁贴窗口在虚拟屏里的位置（物理像素）+ 它当前的 DPI。
  ///
  /// [dpi] 是 Windows 报给这个窗口的 DPI（`GetDpiForWindow`）。它跟 Flutter
  /// 的 `MediaQuery.devicePixelRatio` 在显示器插拔/改缩放的那一刻会**差一拍**：
  /// Windows 已经把新 DPI 应用到窗口上了，我们立刻读就是新值；而 embedder
  /// 那边的度量要等它处理完消息才更新，此刻还是旧值。
  ///
  /// 所以这个 dpr 是「权威口径」——Dart 侧拿它跟 MediaQuery 里的对一下，
  /// 不一致就说明 Flutter 还没跟上，这一轮不能拿它换算卡片位置。
  static Future<({int x, int y, int w, int h, int dpi})> getWindowRect() async {
    final m = await _channel.invokeMapMethod<String, int>('getWindowRect');
    return (
      x: m?['x'] ?? 0,
      y: m?['y'] ?? 0,
      w: m?['w'] ?? 0,
      h: m?['h'] ?? 0,
      dpi: m?['dpi'] ?? 96,
    );
  }
}

/// 任务栏里那些次级窗口（设置、插件市场）的遥控器。
///
/// 每个窗口在 native 侧是同一个类的不同实例（见 view_window.h），靠这里的
/// [key] 区分。做成实例而不是一堆 `showXxxWindow` 静态方法：加一个窗口时
/// native 和 Dart 都不用再抄一遍七个方法，只要多一个常量。
class NativeWindow {
  const NativeWindow(this.key);

  /// 与 native 侧 ViewWindow::ForKey 认的字符串一一对应
  final String key;

  /// 设置窗口
  static const panel = NativeWindow('panel');

  static const MethodChannel _channel = MethodChannel('vectra/native');

  /// 窗口可见性（show/hide 时更新）。隐藏窗口的内容树据此挂起：
  /// 设置/市场窗口不显示时，里面的整棵 widget 树（含组件库的 5 个
  /// 实时预览运行时和它们的定时器）没有必要继续活着。
  static final Map<String, ValueNotifier<bool>> _visibility = {
    for (final w in const [panel]) w.key: ValueNotifier(false),
  };

  static ValueNotifier<bool> visibilityOf(NativeWindow window) {
    NativeBridge._ensureHandler();
    return _visibility[window.key] ?? ValueNotifier(false);
  }

  static void _markHidden(String key) {
    _visibility[key]?.value = false;
  }

  /// 先让 native 窗口真正显示出来，**再**把可见性置 true 去挂载内容树。
  ///
  /// 顺序不能反：内容树一挂载，入场动画（Md3Entrance 等）就开始计时。
  /// 如果先置 true，动画会在窗口还藏着的时候跑完，用户看到窗口时
  /// 已经是播完的静止画面——表现就是"控制面板的动画没了"。
  Future<void> show() async {
    await _channel.invokeMethod<void>('windowShow', key);
    _visibility[key]?.value = true;
  }

  Future<void> hide() {
    _visibility[key]?.value = false;
    return _channel.invokeMethod<void>('windowHide', key);
  }

  /// 在**同一个引擎**上再开一个视图，挂到这个窗口上。
  ///
  /// 要把 Dart 侧的 engineId 报给 native：C++ 拿不到
  /// flutter::FlutterEngine 内部那个 FlutterDesktopEngineRef（私有成员）。
  /// 返回视图 id，-1 表示失败。
  Future<int> createView(int engineId) async =>
      await _channel
          .invokeMethod<int>('createView', {'key': key, 'engineId': engineId}) ??
      -1;

  /// 无边框窗口的标题栏操作：拖动 / 最小化 / 最大化切换。
  Future<void> dragMove() => _channel.invokeMethod<void>('windowDragMove', key);

  Future<void> minimize() => _channel.invokeMethod<void>('windowMinimize', key);

  Future<void> toggleMaximize() =>
      _channel.invokeMethod<void>('windowToggleMaximize', key);

  /// 窗口级深浅色（DWM 画的那圈边框、系统阴影、Alt+Space 窗口菜单的观感）。
  ///
  /// 面板里的"主题"改了、或系统深浅色翻转时推一次。不推的话窗口会停在
  /// 建窗时那个状态——浅色面板配深色边框，一眼就不对。
  Future<void> setDarkMode(bool dark) =>
      _channel.invokeMethod<void>('windowSetDarkMode', {'key': key, 'dark': dark});

  /// 从窗口某条边/某个角开始缩放。
  ///
  /// 传的是 Win32 的命中码（HTLEFT=10 那一套，见 WindowEdge）。窗口没有系统
  /// 缩放边框，也没法靠 WM_NCHITTEST——Flutter 子窗口把鼠标消息全吃了，
  /// 所以由 Flutter 侧的边缘手柄按下时喊一声，native 再交给系统去拖。
  Future<void> resizeFrom(int edge) =>
      _channel.invokeMethod<void>('windowResize', {'key': key, 'edge': edge});
}

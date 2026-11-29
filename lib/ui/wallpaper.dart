/// 卡片背后那层模糊的来源。
///
/// 为什么不用系统的亚克力/云母：两者都按**整个窗口矩形**绘制，不受
/// SetWindowRgn 裁剪。我们的窗口覆盖整个虚拟屏幕，开了之后整个桌面会被糊掉
/// （DWMWA_SYSTEMBACKDROP_TYPE 是灰的，SetWindowCompositionAttribute 的
/// 亚克力是黑的），实测两条都不行。
///
/// 来源优先读**壁纸文件**（注册表 → TranscodedWallpaper 缓存）：Mica 语义
/// 上"壁纸"就该是那张图本身。以前优先抓桌面窗口（PrintWindow Progman），
/// 实测会把**桌面图标一起拍进来**——图标层画在 Progman 里，模糊之后设置
/// 窗口的背景上就浮着一排彩色图标鬼影。读不到文件时才退回抓屏（Wallpaper
/// Engine 这类动态壁纸也会把当前壁纸写进注册表，一般都能覆盖到；抓屏只
/// 适合最后兜底，代价是图标一起被拍进来）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import '../core/logger.dart';
import '../core/paths.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Color;
import 'package:path/path.dart' as p;

import '../native/native_bridge.dart';
import 'monet.dart';

class Wallpaper {
  /// 预模糊后的图，尺寸为屏幕逻辑尺寸的 [scale] 倍（长边超上限时等比再缩）
  static final ValueNotifier<ui.Image?> image = ValueNotifier(null);

  /// 未模糊的清晰壁纸图（按 cover 铺满屏幕），供液态玻璃边缘高折射采样使用。
  static final ValueNotifier<ui.Image?> sharpImage = ValueNotifier(null);

  /// [image] 对应的虚拟屏逻辑尺寸，供切片绘制换算真实缩放比例（避免长边限幅后坐标错位）。
  static ui.Size imageLogicalSize = ui.Size.zero;

  /// 相对屏幕逻辑尺寸的缩放。模糊本来就丢细节，半分辨率足够，且省一半显存。
  ///
  /// 0.4：模糊 sigma 在 _blur 里也乘这个系数（sigma * scale），图缩了模糊
  /// 半径跟着缩，观感上"糊的程度"几乎不变，但抓屏/回读/纹理这几块的开销
  /// 按平方降（0.4²/0.5² = 64%）。2560x1440 下位图从 3.7MB 降到 2.4MB。
  static const double scale = 0.4;

  /// 最近一次是走捕获还是读文件，面板里显示给用户看
  static final ValueNotifier<String> source = ValueNotifier('未加载');

  static bool _busy = false;
  static Timer? _timer;

  /// 循环代际。stop() 只把 _looping 置 false 是不够的：旧循环挂在 await 上，
  /// 新循环把标志置回 true 之后它会复活，于是多个循环并存、互相撞 _busy 守卫
  /// 直接返回，帧耗时被记成 0-4ms，测量结果整个失真。
  /// 每次启动换一个代际号，旧循环发现代际变了就退出。
  static int _generation = 0;

  /// 最近一次刷新的耗时，面板里显示实测帧时间
  static final ValueNotifier<int> lastFrameMs = ValueNotifier(0);

  /// 整图平均亮度（0..1，Rec.709 加权）。玻璃卡片的文字颜色按它翻转，
  /// 亮壁纸用深字、暗壁纸用浅字，保证可读性。
  static final ValueNotifier<double> brightness = ValueNotifier(0.5);

  static Float32List? _lumaGrid;
  static int _lumaW = 0;
  static int _lumaH = 0;
  static ui.Size _screenLogical = ui.Size.zero;

  /// 按屏幕逻辑矩形采样壁纸局部亮度均值与标准差（用于分割/双色调壁纸的每张卡片独立判断）。
  /// 网格尚未生成或屏幕尺寸无效时返回 null，调用方回退到全局平均 [brightness]。
  static ({double mean, double stdDev})? localLuminance(
      ui.Rect cardScreenRect) {
    final grid = _lumaGrid;
    final gw = _lumaW;
    final gh = _lumaH;
    final sw = _screenLogical.width;
    final sh = _screenLogical.height;
    if (grid == null || gw <= 0 || gh <= 0 || sw <= 0 || sh <= 0) return null;

    final gwf = gw.toDouble();
    final ghf = gh.toDouble();
    // 与 _blur 相同的 cover 映射：网格按比例放大铺满屏幕后居中对齐
    final s = (sw / gwf) > (sh / ghf) ? (sw / gwf) : (sh / ghf);
    final dx = (sw - gwf * s) / 2;
    final dy = (sh - ghf * s) / 2;
    final x0 = ((cardScreenRect.left - dx) / s).floor().clamp(0, gw - 1);
    final x1 = ((cardScreenRect.right - dx) / s).ceil().clamp(x0 + 1, gw);
    final y0 = ((cardScreenRect.top - dy) / s).floor().clamp(0, gh - 1);
    final y1 = ((cardScreenRect.bottom - dy) / s).ceil().clamp(y0 + 1, gh);

    double sum = 0;
    double sumSq = 0;
    var count = 0;
    for (var y = y0; y < y1; y++) {
      final row = y * gw;
      for (var x = x0; x < x1; x++) {
        final v = grid[row + x];
        sum += v;
        sumSq += v * v;
        count++;
      }
    }
    if (count == 0) return null;
    final mean = sum / count;
    final variance = math.max(0.0, sumSq / count - mean * mean);
    return (mean: mean, stdDev: math.sqrt(variance));
  }

  @visibleForTesting
  static void debugSetLumaGrid({
    required List<double> grid,
    required int width,
    required int height,
    required ui.Size screenLogical,
  }) {
    assert(grid.length == width * height);
    _lumaGrid = Float32List.fromList(grid);
    _lumaW = width;
    _lumaH = height;
    _screenLogical = screenLogical;
  }

  @visibleForTesting
  static void debugClearLumaGrid() {
    _lumaGrid = null;
    _lumaW = 0;
    _lumaH = 0;
    _screenLogical = ui.Size.zero;
  }

  /// 从壁纸算出来的代表色（"莫奈取色"）。算法跟 Android 12 Material You
  /// 同源——Flutter 的 `ColorScheme.fromImageProvider` 内部就是用
  /// material_color_utilities 对图片做量化取色，不是另起一套。
  /// null 表示还没算出来（刚启动、或者这次刷新取色失败），用的人自己兜底。
  static final ValueNotifier<Color?> dominantColor = ValueNotifier(null);

  /// 保留壁纸真实彩度的主色种子，供控制面板动态主题使用。
  static final ValueNotifier<Color?> dominantSeed = ValueNotifier(null);

  /// 配 [dominantColor] 用的前景色（对应 Material You 的 onPrimary）：
  /// 算法已经保证跟 [dominantColor] 有足够对比度，不用再另外套
  /// "亮底黑字/暗底白字"那套二选一的老逻辑。同样是 null-until-computed。
  static final ValueNotifier<Color?> dominantForeground = ValueNotifier(null);

  /// 取色给出的候选色（primary / secondary / tertiary / container / tint）。
  static final ValueNotifier<List<Color>> palette =
      ValueNotifier(const <Color>[]);

  /// 5 套完整莫奈语义配色（底色 + 强调色 + 前景色 + 边框）。
  static final ValueNotifier<List<MonetThemeSet>> themeSets =
      ValueNotifier(const <MonetThemeSet>[]);

  /// 按用户选中的索引返回当前激活的完整配色方案。
  static MonetThemeSet? activeThemeSet(int paletteIndex) {
    final sets = themeSets.value;
    if (sets.isEmpty) return null;
    if (paletteIndex >= 0 && paletteIndex < sets.length) {
      return sets[paletteIndex];
    }
    return sets.first;
  }

  // ---- 取色结果缓存 ----
  //
  // 取色（ColorScheme.fromImageProvider）是整条壁纸链路里最贵的一步，
  // 而绝大多数启动里壁纸根本没换。按缩略图的**像素指纹**缓存：指纹一致就
  // 直接用上次的颜色，跳过 PNG 编码与 Material You 量化（那两步才是
  // "打开开关要等十几秒"的主因）。
  static const String _cacheFileName = 'wallpaper_color.json';
  static const int _cacheVersion = 9;
  static String? _cacheFingerprint;
  static Map<String, Object?>? _cache;
  static bool _cacheLoaded = false;

  static File get _cacheFile => File(p.join(AppPaths.root, _cacheFileName));

  /// 缩略图像素指纹：按固定步长采样若干个点。
  /// 壁纸换了必然变，而缩放/模糊造成的细微差异不会误判成"换了"。
  static String _fingerprintOf(ByteData data) {
    final bytes =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final n = bytes.length;
    if (n < 64) return '';
    final step = (n ~/ 256) * 4;
    if (step <= 0) return '';
    var h = 17;
    for (var i = 0; i + 3 < n; i += step) {
      h = (h * 31 + bytes[i]) & 0x7fffffff;
      h = (h * 31 + bytes[i + 1]) & 0x7fffffff;
      h = (h * 31 + bytes[i + 2]) & 0x7fffffff;
    }
    return '$n-$h';
  }

  static void _ensureCacheLoaded() {
    if (_cacheLoaded) return;
    _cacheLoaded = true;
    try {
      final f = _cacheFile;
      if (!f.existsSync()) return;
      final j = jsonDecode(f.readAsStringSync());
      if (j is Map<String, dynamic> && j['v'] == _cacheVersion) {
        _cacheFingerprint = j['fp'] as String?;
        _cache = j;
      }
    } catch (e) {
      Log.w('wallpaper', '取色缓存读取失败: $e');
    }
  }

  /// 指纹命中：把缓存里的颜色（含候选色）直接贴回来。
  static void _applyCached() {
    final c = _cache;
    if (c == null) return;
    final p1 = c['primary'];
    if (p1 is int) dominantColor.value = Color(p1);
    final s1 = c['seed'];
    if (s1 is int) dominantSeed.value = Color(s1);
    final fg = c['fg'];
    if (fg is int) dominantForeground.value = Color(fg);
    final pal = c['palette'];
    if (pal is List) {
      palette.value = [
        for (final v in pal)
          if (v is int) Color(v),
      ];
    }
    final rawSets = c['sets'];
    if (rawSets is List) {
      themeSets.value = [
        for (final item in rawSets) ?MonetThemeSet.fromJson(item),
      ];
    }
  }

  static void _saveCache(String fingerprint) {
    _cacheFingerprint = fingerprint;
    final data = <String, Object?>{
      'v': _cacheVersion,
      'fp': fingerprint,
      'primary': dominantColor.value?.toARGB32(),
      'seed': dominantSeed.value?.toARGB32(),
      'fg': dominantForeground.value?.toARGB32(),
      'palette': [for (final c in palette.value) c.toARGB32()],
      'sets': [for (final s in themeSets.value) s.toJson()],
    };
    _cache = data;
    try {
      _cacheFile.writeAsStringSync(jsonEncode(data));
    } catch (e) {
      Log.w('wallpaper', '取色缓存写入失败: $e');
    }
  }

  /// 要不要算"莫奈取色"。由 app_root 按两个开关（卡片底色取色 / 前景色
  /// 取色）的并集设置。
  ///
  /// 这是整条刷新链路上最贵的一环——量化 + 构建整套 ColorScheme，而两个
  /// 开关都关着时算出来的颜色根本没人读。以前是无条件算的（注释还写着
  /// "常驻算不影响性能"，那是想当然），动态壁纸下等于每帧白烧一遍。
  static bool colorExtraction = false;

  /// 分段耗时，用于定位瓶颈
  static int lastCaptureMs = 0;
  static int lastBlurMs = 0;

  /// 加载一次。
  ///
  /// [sigma] 模糊强度。
  /// [saturation] 饱和度，1 = 原样，0 = 完全灰。云母材质靠它做出"褪色的
  /// 壁纸"那种质感——真正的 Windows 云母也是把壁纸去色再压暗。
  static Future<void> refresh(ui.Size screenLogical,
      {double sigma = 18, double saturation = 1.0}) async {
    if (_busy) return;
    _busy = true;
    // 声明在 try 外面：catch 里的兜底 dispose 要够得着它
    ui.Image? src;
    try {
      final w0 = (screenLogical.width * scale).round();
      final h0 = (screenLogical.height * scale).round();
      // 模糊输入的长边上限。模糊本身会抹掉细节，sigma 18+ 时 768 长边的
      // 输入和全分辨率肉眼无差，但位图从 2.4MB/帧降到 ~1.3MB——动态壁纸
      // 按 10fps 刷新时这是每秒十几 MB 的 GC churn 差距。
      const kMaxBlurEdge = 768.0;
      var w = w0, h = h0;
      final longest = w > h ? w : h;
      if (longest > kMaxBlurEdge) {
        final k = kMaxBlurEdge / longest;
        w = (w * k).round();
        h = (h * k).round();
      }
      if (w <= 0 || h <= 0) return;

      const kMaxSharpEdge = 1920.0;
      var sharpW = screenLogical.width.round();
      var sharpH = screenLogical.height.round();
      final sharpLongest = sharpW > sharpH ? sharpW : sharpH;
      if (sharpLongest > kMaxSharpEdge) {
        final ks = kMaxSharpEdge / sharpLongest;
        sharpW = (sharpW * ks).round();
        sharpH = (sharpH * ks).round();
      }
      if (sharpW <= 0 || sharpH <= 0) return;

      final swCap = Stopwatch()..start();
      var from = '壁纸文件';
      src = await _decodeWallpaperFile(sharpW);
      if (src == null) {
        from = '桌面捕获';
        src = await _captureDesktop(w, h);
      }
      swCap.stop();
      lastCaptureMs = swCap.elapsedMilliseconds;
      if (src == null) {
        source.value = '失败：既抓不到桌面，也读不到壁纸文件';
        // 两条路都走不通是反常的——要么 DWM 出了问题，要么壁纸文件被删了。
        // 用户看到的是"卡片没有毛玻璃"，而我们只靠这条日志知道发生了什么。
        Log.e('wallpaper', '桌面捕获与壁纸文件都失败');
        return;
      }

      final swBlur = Stopwatch()..start();
      final sharp = await _blur(src, sharpW, sharpH, 0.0, 1.0);
      final blurred = await _blur(src, w, h, sigma, saturation);
      swBlur.stop();
      lastBlurMs = swBlur.elapsedMilliseconds;

      imageLogicalSize = screenLogical;
      sharpImage.value?.dispose();
      sharpImage.value = sharp;
      image.value?.dispose();
      image.value = blurred;
      source.value = from;
      // 使用原始未模糊、未去饱和的 src 做亮度统计与莫奈取色，避免云母去饱和导致色相发灰
      await _updateDerived(src, screenLogical: screenLogical);
      src.dispose();
      // 动态壁纸下这条会按刷新间隔反复打，归 debug：默认级别看不到，
      // 需要时用 --verbose 打开
      Log.d('wallpaper', '来源=$from '
          '尺寸=${blurred.width}x${blurred.height} '
          '(抓取${lastCaptureMs}ms 模糊${lastBlurMs}ms)');
    } catch (e) {
      Log.w('wallpaper', '刷新失败: $e');
      // 异常路径兜底：捕获/解码出来的源位图不能跟着异常一起漏掉
      try {
        src?.dispose();
      } catch (_) {}
    } finally {
      _busy = false;
    }
  }

  /// 纯色模式下仅做一次壁纸取色（不产生模糊背景图）。
  static Future<void> refreshColorsOnly() async {
    if (_busy || !colorExtraction) return;
    _busy = true;
    ui.Image? src;
    try {
      src = await _decodeWallpaperFile(256) ?? await _captureDesktop(256, 144);
      if (src == null) return;
      await _updateDerived(src);
      src.dispose();
    } catch (e) {
      Log.w('wallpaper', '纯色模式取色失败: $e');
      try {
        src?.dispose();
      } catch (_) {}
    } finally {
      _busy = false;
    }
  }

  static const int _thumbSide = 112;

  /// 亮度统计和莫奈取色都从同一张原始壁纸缩略图上算（单次回读 rawRgba，无 PNG 编解码）。
  static Future<void> _updateDerived(ui.Image src,
      {ui.Size? screenLogical}) async {
    ui.Image? thumb;
    try {
      thumb = await _thumbnail(src, _thumbSide);
      final data = await thumb.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return;
      if (screenLogical != null && !screenLogical.isEmpty) {
        _screenLogical = screenLogical;
      }
      final avgLum = _recordLumaGridAndAvg(data, thumb.width, thumb.height);
      brightness.value = avgLum;
      // 两个取色开关都关着时，算出来的颜色没有任何人读，直接省掉整段
      if (colorExtraction) {
        _ensureCacheLoaded();
        // 指纹复用上面那次 toByteData 回读，不额外花开销
        final fp = _fingerprintOf(data);
        if (fp.isNotEmpty && fp == _cacheFingerprint) {
          _applyCached();
          Log.i('wallpaper', '取色命中缓存（壁纸未换）→ '
              '#${(dominantColor.value?.toARGB32() ?? 0).toRadixString(16).padLeft(8, '0')}');
        } else {
          try {
            final bytes = data.buffer
                .asUint8List(data.offsetInBytes, data.lengthInBytes);
            final pal = await Monet.extractFromRgba(bytes, avgBrightness: avgLum);
            themeSets.value = pal.sets;
            dominantColor.value = pal.primary;
            dominantSeed.value = pal.seed;
            dominantForeground.value = pal.foreground;
            palette.value = pal.swatches;
            if (fp.isNotEmpty) _saveCache(fp);
          } catch (e) {
            Log.w('wallpaper', '取色抛异常: $e');
          }
        }
      } else {
        Log.i('wallpaper', '取色跳过（两个开关都关着）');
      }
    } catch (e) {
      Log.w('wallpaper', '派生数据计算失败: $e');
    } finally {
      thumb?.dispose();
    }
  }

  /// 按长边缩到 [maxSide]，保持宽高比。源图本来就更小时原样复制一份，
  /// 不做放大（放大既没信息量又浪费）。
  static Future<ui.Image> _thumbnail(ui.Image src, int maxSide) async {
    final longest = src.width > src.height ? src.width : src.height;
    final scale = longest <= maxSide ? 1.0 : maxSide / longest;
    final w = (src.width * scale).round().clamp(1, maxSide);
    final h = (src.height * scale).round().clamp(1, maxSide);

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      src,
      ui.Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()),
      ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
      ui.Paint()..filterQuality = ui.FilterQuality.low,
    );
    final picture = recorder.endRecording();
    final out = await picture.toImage(w, h);
    picture.dispose();
    return out;
  }

  /// 按间隔持续刷新（动态壁纸用）。[ms] 为 0 时只刷一次。
  ///
  /// 用自调度循环而不是 Timer.periodic：抓一帧 + 模糊的耗时可能超过间隔，
  /// periodic 会让回调不断堆积。这里永远是"画完上一帧再排下一帧"，
  /// 达不到目标帧率时自动降速，而不是越积越多。
  static void startAutoRefresh(ui.Size screenLogical,
      {required int ms, required double sigma, double saturation = 1.0}) {
    stop();
    if (ms <= 0) {
      refresh(screenLogical, sigma: sigma, saturation: saturation);
      return;
    }
    final gen = ++_generation;
    Future<void> loop() async {
      var frames = 0;
      var totalMs = 0;
      final wall = Stopwatch()..start();
      while (gen == _generation) {
        final sw = Stopwatch()..start();
        await refresh(screenLogical, sigma: sigma, saturation: saturation);
        sw.stop();
        lastFrameMs.value = sw.elapsedMilliseconds;
        frames++;
        totalMs += sw.elapsedMilliseconds;
        if (frames % 60 == 0) {
          final fps = frames * 1000 / wall.elapsedMilliseconds;
          Log.d('wallpaper', '目标 ${ms}ms  实测 '
              '${(totalMs / frames).toStringAsFixed(1)}ms/帧  '
              '实际 ${fps.toStringAsFixed(1)} fps  '
              '(抓取 ${lastCaptureMs}ms / 模糊 ${lastBlurMs}ms)');
        }
        final rest = ms - sw.elapsedMilliseconds;
        await Future<void>.delayed(
            Duration(milliseconds: rest > 0 ? rest : 0));
      }
    }

    loop();
  }

  static void stop() {
    _generation++;
    _timer?.cancel();
    _timer = null;
  }

  // ------------------------------------------------------------------

  static Future<ui.Image?> _captureDesktop(int w, int h) async {
    try {
      final bytes = await NativeBridge.captureDesktop(w, h);
      if (bytes == null || bytes.length != w * h * 4) return null;

      // alpha 由 C++ 侧填好了：高刷新率下在这里再拷一遍并遍历 1.6MB 是纯浪费。
      final completer = Completer<ui.Image>();
      ui.decodeImageFromPixels(
          bytes, w, h, ui.PixelFormat.bgra8888, completer.complete);
      return await completer.future;
    } catch (e) {
      Log.w('wallpaper', '桌面捕获失败: $e');
      return null;
    }
  }

  static Future<ui.Image?> _decodeWallpaperFile(int targetWidth) async {
    final path = await _wallpaperPath();
    if (path == null) return null;
    try {
      final bytes = await File(path).readAsBytes();
      final codec =
          await ui.instantiateImageCodec(bytes, targetWidth: targetWidth);
      return (await codec.getNextFrame()).image;
    } catch (_) {
      return null;
    }
  }

  /// 壁纸文件的路径。
  ///
  /// 查一次要 fork 一个 `reg.exe` 出来——一次进程创建（Windows 上通常
  /// 10~30ms，还带一堆 DLL 加载和杀软扫描）已经抵得上大半帧预算。而它以前
  /// 是每次 [refresh] 都查一遍，动态壁纸下刷新间隔可以调到几十毫秒，等于
  /// 每一帧都在拉起一个 reg.exe，能跑到的帧率先被进程创建卡死。
  ///
  /// 壁纸路径只在用户真的换了壁纸（或托盘「刷新壁纸模糊」）时才会变，
  /// 所以记一份缓存，刷新时显式作废。
  static String? _wallpaperPathCache;

  /// 让下一帧重新去查注册表。托盘「刷新壁纸模糊」走这里。
  static void invalidateWallpaperPath() => _wallpaperPathCache = null;

  static Future<String?> _wallpaperPath() async {
    final cached = _wallpaperPathCache;
    if (cached != null) return cached;
    try {
      final r = await Process.run(
          'reg', ['query', r'HKCU\Control Panel\Desktop', '/v', 'WallPaper']);
      final m = RegExp(r'WallPaper\s+REG_SZ\s+(.+)')
          .firstMatch(r.stdout.toString());
      final path = m?.group(1)?.trim();
      if (path != null && path.isNotEmpty && await File(path).exists()) {
        return _wallpaperPathCache = path;
      }
    } catch (_) {}

    // 幻灯片/裁剪模式下注册表里的路径可能不存在，Windows 会把当前实际使用的
    // 那张缓存成这个无扩展名的文件（内容其实是 JPEG）
    final appData = Platform.environment['APPDATA'];
    if (appData != null) {
      final cachedFile = File(p.join(
          appData, 'Microsoft', 'Windows', 'Themes', 'TranscodedWallpaper'));
      if (await cachedFile.exists()) {
        return _wallpaperPathCache = cachedFile.path;
      }
    }
    return null;
  }

  /// 饱和度矩阵。s=1 原样，s=0 全灰。
  /// 亮度权重用 Rec.709，和人眼感知一致——直接三分之一平均会让红色发暗。
  ///
  /// 矩阵只跟 s 有关，而 s 是设置里的常量，所以按值记一份：动态壁纸下
  /// 每一帧都会走到这里，原来每帧 new 一个 16 元素的 List 再交给
  /// ColorFilter，白白制造 GC 压力。
  static final _matrices = <double, List<double>>{};

  static List<double> _saturationMatrix(double s) {
    return _matrices.putIfAbsent(s, () {
      const lr = 0.2126, lg = 0.7152, lb = 0.0722;
      final r = (1 - s) * lr, g = (1 - s) * lg, b = (1 - s) * lb;
      return <double>[
        r + s, g, b, 0, 0, //
        r, g + s, b, 0, 0, //
        r, g, b + s, 0, 0, //
        0, 0, 0, 1, 0, //
      ];
    });
  }

  /// 把模糊（和可选的去饱和）一次性烘焙进离屏图，之后每帧只是普通贴图
  static Future<ui.Image> _blur(
      ui.Image src, int w, int h, double sigma, double saturation) async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.medium;
    if (sigma > 0.01) {
      paint.imageFilter = ui.ImageFilter.blur(
          sigmaX: sigma * scale,
          sigmaY: sigma * scale,
          tileMode: ui.TileMode.clamp);
    }
    if (saturation < 0.999) {
      paint.colorFilter = ui.ColorFilter.matrix(_saturationMatrix(saturation));
    }

    // 按 cover 铺满，避免源图比例与屏幕不一致时留边。
    // Windows 10/11 默认填充（WallpaperStyle=10）在壁纸比屏幕更“高”时
    // （如 16:10 默认壁纸 3840x2400 铺到 16:9 屏幕 2560x1440）采用上 1/3、
    // 下 2/3 裁剪，而非 50/50 居中；水平方向保持居中。
    final sw = src.width.toDouble(), sh = src.height.toDouble();
    final s = (w / sw) > (h / sh) ? (w / sw) : (h / sh);
    final dw = sw * s, dh = sh * s;
    final dx = (w - dw) / 2;
    final dy = dh > h ? (h - dh) / 3 : (h - dh) / 2;
    canvas.drawImageRect(
      src,
      ui.Rect.fromLTWH(0, 0, sw, sh),
      ui.Rect.fromLTWH(dx, dy, dw, dh),
      paint,
    );

    final picture = recorder.endRecording();
    final out = await picture.toImage(w, h);
    picture.dispose();
    return out;
  }

  /// 平均亮度（Rec.709 加权）与局部亮度网格。传进来的是 [_updateDerived] 已经
  /// 回读好的缩略图像素，单遍同时填好局部采样网格与整图均值。
  ///
  /// 均值**量化到 0.01**（原因见 [brightness] 监听防抖说明），而 [_lumaGrid]
  /// 保留原始浮点数以便按卡片矩形精确统计局部均值与标准差。
  static double _recordLumaGridAndAvg(ByteData data, int w, int h) {
    final bytes =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final total = w * h;
    if (total <= 0 || bytes.length < total * 4) return 0.5;
    final grid = Float32List(total);
    double sum = 0;
    // 缩略图本来就只有一万来个像素，逐像素统计即可，不用再跳采样
    for (var i = 0; i < total; i++) {
      final off = i * 4;
      final luma = (0.2126 * bytes[off] +
              0.7152 * bytes[off + 1] +
              0.0722 * bytes[off + 2]) /
          255;
      grid[i] = luma;
      sum += luma;
    }
    _lumaGrid = grid;
    _lumaW = w;
    _lumaH = h;
    return ((sum / total) * 100).round() / 100;
  }
}

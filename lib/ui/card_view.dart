/// 一张磁贴的外观。扁平：不透明纯色 + 圆角，**没有阴影**。
///
/// 为什么没有阴影：窗口用 SetWindowRgn 把区域裁成卡片圆角矩形的并集，
/// 区域之外的像素不属于本窗口（这正是点击能穿透到桌面的原因），
/// 而投影恰好落在区域之外，必然被裁掉。
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:path/path.dart' as p;

import 'package:flutter/material.dart';

import '../model/card.dart';
import '../model/settings.dart';
import 'liquid_glass.dart';
import 'monet.dart';
import 'wallpaper.dart';

/// 自定义背景图的平均亮度缓存（WidgetImages 同款模式）：
/// path → 0~1。解码是异步的，算完 revision +1 让卡片重建一次。
/// 只缓存文件路径（一张卡一张图），量级可忽略。
class _CardBg {
  static final _lum = <String, double>{};
  static final revision = ValueNotifier<int>(0);

  /// 同一张图在解码完成前反复调 _baseColor 时用：占位值 0.5（取色完成会 +1）。
  static double? luminance(String path) => _lum[path];

  /// 这个文件在不在。
  ///
  /// existsSync() 是一次**同步**系统调用，而以前它被写在 build 路径上，
  /// 而且一次 build 里会被问到三次（_brightBackdrop 走两次、_edge/_foreground
  /// 各一次）。拖一张卡就是每帧 N 张卡 × 3 次磁盘问询——在机械盘、映射盘或
  /// 杀软挂钩的文件系统上，单次 stat 就足够吃掉一帧。
  ///
  /// 这里把答案缓存 2 秒：面板开着期间这些文件只有"选中背景图"和"清除背景图"
  /// 两个写入口，2 秒足够让任何外部改动（用户自己去删了图）被重新发现，
  /// 而代价从"每个指针事件 N 次"降到"每 2 秒每个路径 1 次"。
  static final _exists = <String, (bool, int)>{};

  static bool exists(File f) {
    final path = f.path;
    final now = DateTime.now().millisecondsSinceEpoch;
    final hit = _exists[path];
    if (hit != null && now - hit.$2 < 2000) return hit.$1;
    final v = f.existsSync();
    _exists[path] = (v, now);
    return v;
  }

  static Future<void> ensure(String path) async {
    if (_lum.containsKey(path)) return;
    _lum[path] = 0.5; // 占位：防同一张图并发重复解码
    try {
      final bytes = await File(path).readAsBytes();
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      final codec = await ui.instantiateImageCodecWithSize(
        buffer,
        getTargetSize: (w, h) =>
            const ui.TargetImageSize(width: 32, height: 32),
      );
      final frame = await codec.getNextFrame();
      codec.dispose();
      final data = await frame.image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      frame.image.dispose();
      var total = 0.0;
      var n = 0;
      if (data != null) {
        final px = data.buffer.asUint8List();
        for (var i = 0; i + 3 < px.length; i += 4) {
          total +=
              (0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2]) / 255;
          n++;
        }
      }
      _lum[path] = n == 0 ? 0.5 : total / n;
    } catch (_) {
      _lum[path] = 0.5;
    }
    revision.value++;
  }
}

class CardView extends StatelessWidget {
  const CardView({
    super.key,
    required this.card,
    required this.settings,
    required this.width,
    required this.height,
    required this.editing,
    required this.child,
    required this.dataDir,
    this.originListenable,
  });

  final WidgetCard card;
  final AppSettings settings;
  final double width;
  final double height;
  final bool editing;
  final Widget child;

  /// 用户数据目录：自定义背景图存放在 `<dataDir>/bg/` 下
  final String dataDir;

  /// 独立磁贴窗口模式下由位置 notifier 实时驱动壁纸切片偏移，拖拽时无需重建 CardView。
  final ValueListenable<Offset>? originListenable;

  /// 面板读取：某张自定义背景图的实测亮度（还没算出来时是 null）。
  /// 配合 [bgRevision] 做状态行刷新。
  static double? bgLuminance(String path) => _CardBg.luminance(path);

  /// 亮度缓存更新通知——面板的状态行监听它，算完自动刷新文字。
  static ValueNotifier<int> get bgRevision => _CardBg.revision;

  /// 本卡的自定义背景图（card.settings['bgImage']，bg/ 下的文件名）。
  /// 没设置就是 null，走原来的云母/毛玻璃/纯色材质。
  File? get _bgImageFile {
    final name = card.settings['bgImage'] as String?;
    if (name == null || name.isEmpty) return null;
    final f = File(p.join(dataDir, 'bg', name));
    return _CardBg.exists(f) ? f : null;
  }

  /// 卡片内容区四周的留白。插件运行时把"卡片外框尺寸"当成 ctx.size 报给
  /// JS 之前，必须先扣掉这一圈，否则插件按尺寸算自己的布局时会拿到一个
  /// 比实际可用空间大一圈的数字，导致内容底部溢出（见 surface.dart 里
  /// 计算 ctx.size 的地方）。
  static const EdgeInsets contentPadding = EdgeInsets.fromLTRB(18, 16, 18, 16);

  /// 卡片底色的最终取值。
  ///
  /// "莫奈取色"开着时不用用户手选的固定色，改用 [Wallpaper.dominantColor]——
  /// 实时从当前壁纸算出来的代表色，壁纸一换卡片底色跟着换，观感上更像
  /// "长在桌面上"而不是一块贴上去的死板色板。取色还没算出来（刚启动那
  /// 一瞬间）就先兜底用回用户设的固定色，不出现"卡片先黑一下"的闪烁。
  /// 取色开关打开时用的颜色。
  ///
  /// 优先用用户在面板上挑中的候选色（paletteIndex），取不到再退回算法给的
  /// primary，都没有就用手选色兜底。
  Color get _autoColor {
    final activeSet = Wallpaper.activeThemeSet(settings.paletteIndex);
    if (activeSet != null) return activeSet.surfaceTint;
    final pal = Wallpaper.palette.value;
    final i = settings.paletteIndex;
    if (i >= 0 && i < pal.length) return pal[i];
    return Wallpaper.dominantColor.value ?? Color(settings.cardColor);
  }

  Color get _baseColor =>
      settings.autoColorFromWallpaper ? _autoColor : Color(settings.cardColor);

  /// 底色是否偏亮。决定文字/描边用深色还是浅色，保证可读性。
  ///
  /// **一律看卡片实际贴在屏幕上的颜色，不看主题设置。** 三种材质各自的算法
  /// 不同，但结论都来自"最终合成结果"：
  ///   - 不透明卡：卡底色自己就是最终颜色，壁纸完全被盖住
  ///   - 云母卡：色板 @ alpha 叠在壁纸上的合成结果
  ///   - 亚克力/毛玻璃卡：染色越浓卡底色越主导，越淡壁纸越主导
  ///
  /// 为什么主题（浅色/深色/跟随系统）不参与：主题描述的是"用户希望界面
  /// 是明是暗"，而这里要回答的是"这张卡片现在到底是明是暗"——后者由壁纸和
  /// 材质决定，跟前者没有因果关系。让主题强制翻转的后果是自相矛盾：
  /// 深壁纸 + 毛玻璃 + 系统浅色，卡片明明是深的，字却按浅底规则画成黑色，
  /// 直接糊在一起看不见（云母那条分支上次已经修过，毛玻璃这条漏了）。
  ///
  /// 主题设置仍然管着设置窗口的明暗，只是不再插手卡片。
  ///
  /// [base] / [bgFile] 由 build 算好后传进来：这条链上会连带跑 HSL 换算，
  /// 而 [_edge] 和 [_foreground] 都会用到它——一次 build 里重复算两遍纯属浪费。
  ({bool bright, double mean}) _backdropInfo(Color base, File? bgFile) {
    if (bgFile != null) {
      final l = _CardBg.luminance(bgFile.path);
      if (l != null) return (bright: l > 0.5, mean: l);
    }
    final bgL = Wallpaper.brightness.value;
    // 统一按全屏壁纸平均亮度与卡片染色程度决定表面明暗，确保全桌面卡片视觉完全一致。
    final tint = settings.glassTint.clamp(0.0, 1.0);
    final cardL = base.computeLuminance();
    final blended = cardL * tint + bgL * (1 - tint);
    return (bright: blended > 0.5, mean: bgL);
  }

  /// 卡片外缘使用 Windows 11 云母双层立体圆角边框（见 [_MicaBorderPainter]）。

  /// 卡片内容的默认前景色。
  ///
  /// 默认是"深色底用白字，浅色底用黑字"这套二选一。"莫奈取色"的前景色
  /// 开关打开时按当前卡片色相（优先取当前选中的底色，未开底色取色则取壁纸主色）
  /// 结合卡片实际表面明暗动态推导柔和且对比度达标的前景色。
  Color _foreground(bool bright, Color base) {
    if (settings.autoForegroundFromWallpaper) {
      final tint =
          settings.autoColorFromWallpaper ? base : Wallpaper.dominantColor.value;
      if (tint != null) {
        return Monet.foregroundFor(tint: tint, bright: bright);
      }
    }
    return bright ? const Color(0xFF16181C) : const Color(0xFFFFFFFF);
  }

  /// 卡片填充色：全桌面所有卡片统一按用户设定的「染色程度」(`settings.glassTint`) 叠加，
  /// 不按局部像素强行补乳白或深灰底，保证所有磁贴通透一致。
  Color _fill(Color base) =>
      base.withValues(alpha: settings.glassTint.clamp(0.0, 1.0));

  /// 卡片重建时需要被听听的信号。
  ///
  /// 合成结果**在所有卡片之间是同一份**，所以建一次就够。以前它在 build 里
  /// 现建，每次重建都要 new 一个 Listenable 再让 AnimatedBuilder 退订重订
  /// 一遍——N 张卡就 N 次。
  static final _appearance = Listenable.merge([
    Wallpaper.brightness,
    Wallpaper.dominantColor,
    Wallpaper.dominantForeground,
    Wallpaper.palette,
    Wallpaper.themeSets,
    _CardBg.revision,
  ]);

  static final Map<String, ({Object key, bool bright, Color fill, Color fg, Color border})>
      _visualCache = {};

  ({bool bright, Color fill, Color fg, Color border}) _resolveVisuals(
      Color base, File? bgFile) {
    final bgPath = bgFile?.path ?? '';
    final bgLum = bgFile != null ? _CardBg.luminance(bgPath) : null;
    final domArgb = Wallpaper.dominantColor.value?.toARGB32();
    final activeSet = (bgFile == null && settings.autoColorFromWallpaper)
        ? Wallpaper.activeThemeSet(settings.paletteIndex)
        : null;
    final key = (
      base.toARGB32(),
      bgPath,
      bgLum,
      settings.glassTint,
      settings.autoColorFromWallpaper,
      settings.autoForegroundFromWallpaper,
      domArgb,
      Wallpaper.brightness.value,
      identityHashCode(Wallpaper.image.value),
      identityHashCode(activeSet),
    );
    final cached = _visualCache[card.id];
    if (cached != null && cached.key == key) {
      return (
        bright: cached.bright,
        fill: cached.fill,
        fg: cached.fg,
        border: cached.border,
      );
    }

    final backdrop = _backdropInfo(base, bgFile);
    final bright = backdrop.bright;
    final fill = _fill(base);
    final fg = (activeSet != null && settings.autoForegroundFromWallpaper)
        ? activeSet.foreground
        : _foreground(bright, base);
    final border = activeSet != null
        ? activeSet.border
        : Monet.borderFor(
            tint: settings.autoColorFromWallpaper
                ? base
                : (Wallpaper.dominantColor.value ?? base),
            bright: bright,
          );

    if (_visualCache.length > 64) {
      _visualCache.clear();
    }
    _visualCache[card.id] = (
      key: key,
      bright: bright,
      fill: fill,
      fg: fg,
      border: border,
    );
    return (bright: bright, fill: fill, fg: fg, border: border);
  }

  @override
  Widget build(BuildContext context) {
    // 壁纸亮度一变，卡片文字/描边颜色要跟着翻转；开了"莫奈取色"时，
    // dominantColor/dominantForeground/palette 也要跟着壁纸实时变。
    //
    // 这里**不再**监听 systemBrightness：卡片明暗只由壁纸和材质决定，
    // 系统深浅色切换不该让卡片重建（见 _brightBackdrop 的说明）。
    return AnimatedBuilder(
      animation: _appearance,
      builder: (context, _) {
        // 底色、明暗、填充、前景、描边各只算一次（并按签名缓存，跳过重复像素采样与 HCT 换算）。
        final bgFile = _bgImageFile;
        if (bgFile != null) _CardBg.ensure(bgFile.path);
        final base = _baseColor;
        final visuals = _resolveVisuals(base, bgFile);
        final bright = visuals.bright;
        final fill = visuals.fill;
        final foreground = visuals.fg;
        final isLiquid = bgFile == null && settings.material == 'liquid';
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final cw = (width * dpr).round().clamp(1, 4096);
        final ch = (height * dpr).round().clamp(1, 4096);
        return SizedBox(
          width: width,
          height: height,
          child: Stack(
            children: [
              // 毛玻璃：把预先模糊好的壁纸按本卡片的屏幕位置反向偏移贴上，
              // 再由外层 ClipRRect 裁成卡片形状 —— 看起来就是"透过卡片看到
              // 被磨砂的壁纸"。壁纸是静态的，所以这里每帧只是一次普通贴图。
              if (bgFile != null)
                // 自定义背景图：cover 裁满卡片，替代云母/毛玻璃整层
                Positioned.fill(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(settings.cardRadius),
                    child: Image.file(
                      bgFile,
                      fit: BoxFit.cover,
                      cacheWidth: width >= height ? cw : null,
                      cacheHeight: height > width ? ch : null,
                      gaplessPlayback: true,
                      filterQuality: FilterQuality.medium,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    ),
                  ),
                )
              else if (isLiquid)
                SizedBox(
                  width: width,
                  height: height,
                  child: ValueListenableBuilder<ui.Image?>(
                    valueListenable: Wallpaper.image,
                    builder: (context, img, _) {
                      if (img == null) return const SizedBox.shrink();
                      return LiquidGlassBackground(
                        image: img,
                        sharpImage: Wallpaper.sharpImage.value,
                        width: width,
                        height: height,
                        radius: settings.cardRadius,
                        cardOrigin: Offset(card.x, card.y),
                        originListenable: originListenable,
                        tintColor: fill,
                        bright: bright,
                        animate: settings.animations,
                        flowAngleDeg: settings.liquidFlowAngle,
                      );
                    },
                  ),
                )
              else if (settings.glassBlur > 0.01 ||
                  (settings.material == 'mica' && settings.glassTint > 0.001))
                // 不带 ClipRRect：圆角裁剪改在 _WallpaperSlice 的 painter 里做。
                // ClipRRect(antiAlias) 会给子内容建一个 layer（saveLayer），
                // 而 canvas.clipRRect 只是设裁剪区、不产生 layer——每张卡省一层，
                // 5 张卡每帧就省 5 个 layer。
                SizedBox(
                  width: width,
                  height: height,
                  child: ValueListenableBuilder<ui.Image?>(
                    valueListenable: Wallpaper.image,
                    builder: (context, img, _) {
                      if (img == null) return const SizedBox.shrink();
                      final originListenable = this.originListenable;
                      if (originListenable == null) {
                        return _WallpaperSlice(
                          image: img,
                          radius: settings.cardRadius,
                          opaqueAt: 1.0,
                          // 卡片在屏幕上的位置，用来算"该取壁纸的哪一块"
                          cardOrigin: Offset(card.x, card.y),
                        );
                      }
                      return ValueListenableBuilder<Offset>(
                        valueListenable: originListenable,
                        builder: (context, origin, _) => _WallpaperSlice(
                          image: img,
                          radius: settings.cardRadius,
                          opaqueAt: 1.0,
                          cardOrigin: origin,
                        ),
                      );
                    },
                  ),
                ),
              // 卡片本体（不再套外层 ClipRRect：壁纸切片与圆角底已各自裁剪，省掉每帧 saveLayer）
              Stack(
                children: [
                  Container(
                    width: width,
                    height: height,
                    decoration: BoxDecoration(
                      // 自定义背景图或液态玻璃着色器已绘制背景色，此处保持透明
                      color: (bgFile != null || isLiquid)
                          ? Colors.transparent
                          : fill,
                      borderRadius:
                          BorderRadius.circular(settings.cardRadius),
                    ),
                    padding: contentPadding,
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: DefaultTextStyle(
                            style: TextStyle(
                              color: foreground,
                              fontSize: 13,
                              // 这里的 DefaultTextStyle 是替换式的（不带 merge），会把
                              // 主题里传下来的 fontFamily 冲掉，必须显式带上全局字体
                              fontFamily: 'TsukushiBMaru',
                              decoration: TextDecoration.none,
                            ),
                            child: RepaintBoundary(child: child),
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Windows 11 云母双层立体边框：1px SurfaceStrokeColorDefault 外描边 + 1px 顶部微亮渐变内高光
                  Positioned.fill(
                    child: IgnorePointer(
                      child: CustomPaint(
                        painter: _MicaBorderPainter(
                          radius: settings.cardRadius,
                          bright: bright,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              // 编辑模式的边框提示。不做抖动动画——那属于"特效"。
              if (editing)
                IgnorePointer(
                  child: Container(
                    width: width,
                    height: height,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(settings.cardRadius),
                      border: Border.all(
                        color: const Color(0x66FFFFFF),
                        width: 2,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Windows 11 云母（Mica）双层立体圆角边框：
/// - 外层 1px 中性半透明描边（对齐 Fluent 2 `SurfaceStrokeColorDefault`）
/// - 内层 1px 顶部微亮渐变高光（对齐 `ControlElevationBorderBrush` 立体倒角）
class _MicaBorderPainter extends CustomPainter {
  const _MicaBorderPainter({
    required this.radius,
    required this.bright,
  });

  final double radius;
  final bool bright;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;

    final outerRect = rect.deflate(0.5);
    final outerR = math.max(0.0, radius - 0.5);
    canvas.drawRRect(
      RRect.fromRectAndRadius(outerRect, Radius.circular(outerR)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color =
            bright ? const Color(0x28000000) : const Color(0x66757575),
    );

    final innerRect = rect.deflate(1.5);
    final innerR = math.max(0.0, radius - 1.5);
    final innerColors = bright
        ? const [
            Color(0xB8FFFFFF),
            Color(0x52FFFFFF),
            Color(0x24FFFFFF),
            Color(0x14FFFFFF),
          ]
        : const [
            Color(0x29FFFFFF),
            Color(0x14FFFFFF),
            Color(0x0AFFFFFF),
            Color(0x06FFFFFF),
          ];
    canvas.drawRRect(
      RRect.fromRectAndRadius(innerRect, Radius.circular(innerR)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: const [0.0, 0.20, 0.85, 1.0],
          colors: innerColors,
        ).createShader(innerRect),
    );
  }

  @override
  bool shouldRepaint(_MicaBorderPainter old) =>
      old.radius != radius || old.bright != bright;
}

/// 毛玻璃底：只取壁纸里属于这张卡片的那一块。
///
/// 早先的画法是"整张壁纸 → Transform 平移 → OverflowBox 撑开 → 外层 ClipRRect 裁"，
/// 每张卡片**每帧都要光栅化一整张全屏壁纸**（2560x1440），5 张卡就是 5 个整屏；
/// 中间那层 Opacity 还会强制 saveLayer 出同样大的图层。磁贴是常驻桌面的东西，
/// 这笔开销按天算。
///
/// 改成用 drawImageRect 的 sourceRect 直接取那一块：光栅化面积降到卡片大小
/// （约 1/25），OverflowBox / Transform / Opacity 三层一并去掉。
///
/// 坐标换算：Wallpaper.image 的尺寸是屏幕逻辑尺寸的 Wallpaper.scale 倍
/// （抓取时就按这个比例缩过，见 wallpaper.dart 的 _captureDesktop），
/// 所以 **图像坐标 = 屏幕逻辑坐标 × Wallpaper.scale**。
class _WallpaperSlice extends StatelessWidget {
  const _WallpaperSlice({
    required this.image,
    required this.radius,
    required this.opaqueAt,
    required this.cardOrigin,
  });

  final ui.Image image;

  /// 卡片圆角：裁剪在 painter 里做，省掉外层 ClipRRect 的 layer
  final double radius;

  /// 透出强度：云母材质压到半透明当色调底子，亚克力保持全透
  final double opaqueAt;

  /// 卡片在屏幕上的逻辑位置
  final Offset cardOrigin;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _WallpaperSlicePainter(
        image: image,
        radius: radius,
        opaqueAt: opaqueAt,
        cardOrigin: cardOrigin,
      ),
    );
  }
}

class _WallpaperSlicePainter extends CustomPainter {
  _WallpaperSlicePainter({
    required this.image,
    required this.radius,
    required this.opaqueAt,
    required this.cardOrigin,
  });

  final ui.Image image;
  final double radius;
  final double opaqueAt;
  final Offset cardOrigin;

  @override
  void paint(Canvas canvas, Size size) {
    // 圆角裁剪在这里做（外层不再套 ClipRRect）
    if (radius > 0) {
      canvas.clipRRect(RRect.fromRectAndRadius(
        Offset.zero & size,
        Radius.circular(radius),
      ));
    }
    final logical = Wallpaper.imageLogicalSize;
    final kx = logical.width > 0 ? image.width / logical.width : Wallpaper.scale;
    final ky =
        logical.height > 0 ? image.height / logical.height : Wallpaper.scale;
    // 卡片可能有一部分在屏幕外（拖到边上时），源矩形先按图像边界裁一下
    final full = Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
    final src = Rect.fromLTWH(
      cardOrigin.dx * kx,
      cardOrigin.dy * ky,
      size.width * kx,
      size.height * ky,
    ).intersect(full);
    if (src.isEmpty) return;

    // 源矩形被裁过时，目标矩形要按同样的比例收，否则壁纸会错位
    final dst = Rect.fromLTWH(
      src.left / kx - cardOrigin.dx,
      src.top / ky - cardOrigin.dy,
      src.width / kx,
      src.height / ky,
    );
    canvas.drawImageRect(
      image,
      src,
      dst,
      Paint()
        ..filterQuality = FilterQuality.medium
        ..color = Color.fromRGBO(0, 0, 0, opaqueAt.clamp(0.0, 1.0)),
    );
  }

  @override
  bool shouldRepaint(_WallpaperSlicePainter old) =>
      old.image != image ||
      old.radius != radius ||
      old.opaqueAt != opaqueAt ||
      old.cardOrigin != cardOrigin;
}

/// 内置组件：歌词（GPU 合成 + 虚拟化窗口 + 细粒度局部刷新版）。
///
/// 数据分两路：
///   「正在放什么」来自 Windows 系统媒体控件（SMTC）；
///   「歌词」由 `LyricsFetcher130` 现搜现取；来源选择、候选匹配与歌词解析
///   走各来源现有实现。本文件负责媒体状态、请求生命周期与高性能渲染。
///
/// 架构设计（保证满特效不掉帧）：
///   1. **单次挂载 + 四路局部通知器**：`mount()` 只调一次 `ctx.renderWidget()`；
///      曲目封面（`_track`）、播放控件（`_controls`）、进度条（`_progress`）、
///      歌词列表（`_lyrics`）各自独立订阅，切句与滚动绝不重建整张卡片；
///   2. **双频驱动**：native SMTC 轮询降到 250ms（与系统采样对齐），本地
///      进度推演与换句检测以 80ms 纯 Dart 定时器驱动（零跨端 IPC 开销）；
///   3. **虚拟化窗口 + GPU `Flow` 弹簧滚动**：任何时刻只实例化可视区上下少量
///      缓冲行（约 12–16 行，无论歌曲多长），每行独立 `RepaintBoundary` 缓存为
///      小号 GPU 纹理（完整保留 `nodeGlow` 霓虹辉光与 `TapFeedback` 按压反馈），
///      `SpringSimulation` 每帧仅通过 `_LyricsFlowDelegate` 做 GPU 矩阵平移。
library;

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../catalog.dart';
import '../images.dart' show WidgetImages;
import '../kit.dart'
    show PluginSlider, TapFeedback, iconDataFor, nodeColor, nodeGlow;
import '../lyrics_bridge.dart' show installLyricsHost;
import '../lyrics_view.dart' show LyricsLanguage, LyricsLine, LyricsView;
import '../morph_icons.dart' show MorphableIcon;
import '../node_anim.dart'
    show NodeAnimatedColor, kNodeAnimCurve, kNodeAnimDuration;
import '../spring_transition.dart' show kDefaultSpring;
import 'lrc.dart';
import 'lyrics_fetch_130.dart';

class _TrackSnap {
  const _TrackSnap({
    required this.available,
    required this.title,
    required this.artist,
    required this.artKey,
    required this.viewKey,
  });

  final bool available;
  final String title;
  final String artist;
  final String artKey;
  final String viewKey;

  @override
  bool operator ==(Object other) =>
      other is _TrackSnap &&
      other.available == available &&
      other.title == title &&
      other.artist == artist &&
      other.artKey == artKey &&
      other.viewKey == viewKey;

  @override
  int get hashCode => Object.hash(available, title, artist, artKey, viewKey);
}

class _ControlsSnap {
  const _ControlsSnap({
    required this.playing,
    required this.canPrev,
    required this.canPlay,
    required this.canPause,
    required this.canNext,
  });

  final bool playing;
  final bool canPrev;
  final bool canPlay;
  final bool canPause;
  final bool canNext;

  @override
  bool operator ==(Object other) =>
      other is _ControlsSnap &&
      other.playing == playing &&
      other.canPrev == canPrev &&
      other.canPlay == canPlay &&
      other.canPause == canPause &&
      other.canNext == canNext;

  @override
  int get hashCode =>
      Object.hash(playing, canPrev, canPlay, canPause, canNext);
}

class _LyricsSnap {
  const _LyricsSnap({
    required this.view,
    required this.lyricState,
    required this.singingIdx,
    required this.browseOffset,
    required this.showTrans,
    required this.showRomaji,
    required this.accent,
    required this.windowRevision,
  });

  final LyricsView? view;
  final String lyricState;
  final int singingIdx;
  final int browseOffset;
  final bool showTrans;
  final bool showRomaji;
  final String accent;
  final int windowRevision;

  @override
  bool operator ==(Object other) =>
      other is _LyricsSnap &&
      identical(other.view, view) &&
      other.lyricState == lyricState &&
      other.singingIdx == singingIdx &&
      other.browseOffset == browseOffset &&
      other.showTrans == showTrans &&
      other.showRomaji == showRomaji &&
      other.accent == accent &&
      other.windowRevision == windowRevision;

  @override
  int get hashCode => Object.hash(
        identityHashCode(view),
        lyricState,
        singingIdx,
        browseOffset,
        showTrans,
        showRomaji,
        accent,
        windowRevision,
      );
}

typedef _WindowMetrics = ({
  int top,
  int singing,
  bool browsing,
  bool singingVisible,
  int bodyRows,
  int preRoll,
  double viewport,
  int renderStart,
  int renderEnd,
});

class LyricsWidget extends BuiltinController {
  LyricsWidget(super.ctx);

  late Map<String, Object?> _settings = Map<String, Object?>.from(ctx.settings);
  late double _w;
  late double _h;

  late String _accent = '#7CC7FF';

  // ---- 界面尺寸：按卡片高度缩放 ----
  static const double _pad = 12;
  static const _textBlock = 70;
  static const double _artGap = 8;
  late double _artSize;
  late double _lyricSize;

  /// 窄卡片模式：宽度不足以横排「封面 + 歌词」时切到上下堆叠，并收紧
  /// 各处的固定尺寸。由 mount() 按 ctx.size.width 判定。
  bool _narrow = false;
  late int _lineContext;

  /// 单行高度（无译文时用）
  late int _lineSingle;

  /// 双语高度（正文 + 译文或罗马音叠两行）
  late int _lineBilingual;

  /// 三行高度（正文 + 罗马音 + 译文）
  late int _lineTrilingual;

  bool get _romajiEnabled => _settings['romaji'] == true;

  bool get _transAllowedForView {
    if (_settings['trans'] == true) return true;
    final lang = _view?.language ?? LyricsLanguage.unknown;
    if (_settings['transEn'] == true && lang == LyricsLanguage.english) {
      return true;
    }
    if (_settings['transJa'] == true && lang == LyricsLanguage.japanese) {
      return true;
    }
    return false;
  }

  /// 这首歌是否存在可见译文或罗马音。
  bool get _songHasTrans =>
      (_transAllowedForView && (_view?.hasTranslation ?? false)) ||
      (_romajiEnabled && (_view?.hasRomaji ?? false));

  /// 当前行是否有译文或罗马音（用于调试断言）。
  bool _hasTrans = false;

  static const _ctrlSide = 26;
  static const _ctrlMain = 34;
  static const _ctrlBox = 42;

  // ---- 运行时状态 ----
  Map<String, Object?>? _media;
  LyricsView? _view;
  String _lyricState = 'idle'; // idle | loading | ok | none
  String _trackKey = '';
  String _lyricKey = '';
  String _viewKey = 'idle';
  int _idleMs = 0;
  static const int _idleGrace = 3000;
  int _idleAtMs = 0;
  Record? _lastBarSig;
  int _lastPos = 0;
  int _windowRevision = 0;
  bool _notifiersDisposed = false;

  // ---- 四路细粒度通知器：各区域独立局部重绘 ----
  final ValueNotifier<_TrackSnap> _track = ValueNotifier(const _TrackSnap(
    available: false,
    title: '',
    artist: '',
    artKey: '',
    viewKey: 'idle',
  ));

  final ValueNotifier<_ControlsSnap> _controls =
      ValueNotifier(const _ControlsSnap(
    playing: false,
    canPrev: false,
    canPlay: false,
    canPause: false,
    canNext: false,
  ));

  final ValueNotifier<({int pos, int dur, bool canSeek})> _progress =
      ValueNotifier((pos: 0, dur: 0, canSeek: false));

  final ValueNotifier<_LyricsSnap> _lyrics = ValueNotifier(const _LyricsSnap(
    view: null,
    lyricState: 'idle',
    singingIdx: -1,
    browseOffset: 0,
    showTrans: false,
    showRomaji: false,
    accent: '#7CC7FF',
    windowRevision: 0,
  ));

  /// 当前歌词行（还没有歌词时是空列表，取用一律安全）。
  List<LyricsLine> get _lines => _view?.lines ?? const <LyricsLine>[];

  /// 当前渲染的歌词列表**窗口顶端**在整首歌里的行号（0 基）。
  int _windowBase = 0;
  int _loadSeq = 0;
  bool _dead = false;

  /// 用户用滚轮手动浏览的偏移量，单位「行」。
  int _browseOffset = 0;
  int _browseAtMs = 0;
  static const int _browseHoldMs = 4000;
  static const double _wheelPerLine = 60;
  double _wheelAccum = 0;

  /// 上一帧的「跟随位置」窗口顶端行号与下界，由 [_computeWindow] 同步计算回填。
  int _browseBase = 0;
  int _browseMax = 0;

  // ------------------------------------------------------------------
  // 交互
  // ------------------------------------------------------------------

  void _prev() => ctx.mediaControl('prev');
  void _toggle() => ctx.mediaControl('toggle');
  void _next() => ctx.mediaControl('next');

  /// 进度条定位。dur 无效时忽略。
  void _seekFraction(num fraction) {
    final media = _media;
    if (media == null || (media['duration'] as num? ?? 0) <= 0) return;
    _lastPos = 0;
    final dur = (media['duration'] as num).toInt();
    ctx.mediaControl('seek', posMs: (fraction * dur).round());
  }

  /// 点某一行歌词：跳到那一句，并**立刻高亮那一行**。
  void _seekTo(int lineIndex) {
    final lines = _lines;
    if (lineIndex < 0 || lineIndex >= lines.length) return;
    final target = lines[lineIndex].start;
    _browseOffset = 0;
    _wheelAccum = 0;
    _seekOptimistic = target;
    _seekOptAtMs = DateTime.now().millisecondsSinceEpoch;
    ctx.mediaControl('seek', posMs: target);
    _paint(true);
  }

  // ------------------------------------------------------------------
  // 取歌词
  // ------------------------------------------------------------------

  /// 载入歌词：**每次都现搜**（不读磁盘缓存）。
  Future<void> _loadLyrics(
      String title, String artist, int durMs, String key) async {
    final seq = ++_loadSeq;
    if (_lines.isEmpty) _lyricState = 'loading';

    bool shouldCancel() => _dead || _loadSeq != seq || _trackKey != key;
    LyricsView? fetched;
    try {
      final fetcher = debugFetcher;
      fetched = fetcher != null
          ? await fetcher(title, artist, durMs, shouldCancel)
          : await LyricsFetcher130(
              ctx,
              _settings,
              shouldCancel: shouldCancel,
            ).fetchView(title, artist, durMs);
    } catch (_) {
      fetched = null;
    }
    if (shouldCancel()) return;

    if (fetched != null && fetched.lines.isNotEmpty) {
      _view = fetched;
      _lyricState = 'ok';
      _lyricKey = key;
    } else if (_isSameSong(_lyricKey, key)) {
      // 同一首歌的标题跳变导致第二次搜索失败：保留当前歌词。
    } else {
      _view = null;
      _lyricState = 'none';
      _lyricKey = '';
      _browseOffset = 0;
    }
    _paint(true);
  }

  /// [a] 和 [b] 是不是同一首歌的两个 key（按整数秒时长判据）。
  static bool _isSameSong(String a, String b) {
    if (a.isEmpty || b.isEmpty) return false;
    final sa = a.split('|');
    final sb = b.split('|');
    if (sa.length < 3 || sb.length < 3) return false;
    final da = int.tryParse(sa[2]);
    final db = int.tryParse(sb[2]);
    if (da == null || db == null || da <= 0 || db <= 0) return false;
    return (da - db).abs() <= 1;
  }

  /// 一次性清掉旧版留在键值存储里的歌词缓存
  Future<void> _purgeLegacyCache() async {
    final lru = ctx.storageGet('lru');
    if (lru is! List || lru.isEmpty) return;
    for (final k in lru) {
      ctx.storageSet('$k', null);
    }
    ctx.storageSet('lru', null);
  }

  // ------------------------------------------------------------------
  // 采样与推进（双频：250ms SMTC IPC + 80ms 本地零 IPC 推演）
  // ------------------------------------------------------------------

  int? _seekOptimistic;
  int _seekOptAtMs = 0;
  static const int _seekOptimisticGiveUpMs = 700;

  /// 取播放位置：乐观值优先，否则用真实采样（含外推与单调保护）。
  int _nowPos() {
    final opt = _seekOptimistic;
    if (opt != null) {
      final waited = DateTime.now().millisecondsSinceEpoch - _seekOptAtMs;
      if (waited > _seekOptimisticGiveUpMs) {
        _seekOptimistic = null;
      } else {
        final media = _media;
        final playing = media != null && media['status'] == 4;
        return playing ? opt + waited : opt;
      }
    }
    final media = _media;
    if (media == null || media['available'] != true) return 0;
    var p = (media['position'] as num?)?.toInt() ?? 0;
    if (media['status'] == 4) {
      p += (media['positionAge'] as num?)?.toInt() ?? 0;
      final localAt = media['__localAt'];
      if (localAt is int) p += DateTime.now().millisecondsSinceEpoch - localAt;
    }
    if (p < 0) p = 0;
    final duration = (media['duration'] as num?)?.toInt() ?? 0;
    if (duration > 0 && p > duration) p = duration;
    if (_lastPos > 0 && p < _lastPos && _lastPos - p < 2000) p = _lastPos;
    _lastPos = p;
    return p;
  }

  /// 低频跨进程采样（250ms，对齐 native SMTC 采样节拍）。
  Future<void> _tick() async {
    if (_dead) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_browseOffset != 0 && _browseExpired()) _paint(true);
    final r = await ctx.mediaState();
    if (_dead) return;
    if (_idleAtMs == 0) _idleAtMs = nowMs;
    if (r['ok'] != true) {
      _idleAtMs = DateTime.now().millisecondsSinceEpoch;
      return;
    }
    final d = (r['data'] as Map?)?.cast<String, Object?>() ?? {};

    if (d['available'] == true && '${d['title'] ?? ''}'.isNotEmpty) {
      d['__localAt'] = DateTime.now().millisecondsSinceEpoch;
      _media = d;
      _idleMs = 0;
      _idleAtMs = d['__localAt'] as int;

      final opt = _seekOptimistic;
      if (opt != null) {
        final real = (d['position'] as num?)?.toInt() ?? 0;
        if ((real - opt).abs() < 1500) {
          _seekOptimistic = null;
          _lastPos = 0;
        }
      }

      final key = '${d['title']}|${d['artist']}'
          '|${(((d['duration'] as num?) ?? 0) / 1000).round()}';
      if (key != _trackKey) {
        _trackKey = key;
        _viewKey = '${d['title']}|${d['artist'] ?? ''}';
        _lastPos = 0;
        _windowBase = 0;
        _browseOffset = 0;
        _seekOptimistic = null;
        _loadLyrics('${d['title']}', '${d['artist'] ?? ''}',
            (d['duration'] as num?)?.toInt() ?? 0, key);
      }
    } else if (_idleMs < _idleGrace) {
      _idleMs += DateTime.now().millisecondsSinceEpoch - _idleAtMs;
    } else if (_media != null) {
      _media = null;
      _lyricState = 'idle';
    }
    _paint(false);
  }

  /// 高频纯本地进度推演（80ms，零 IPC，负责换句与浏览超时回弹）。
  void _localTick() {
    if (_dead) return;
    _paint(false);
  }

  void _paint(bool force) {
    if (_notifiersDisposed) return;
    if (_browseOffset != 0 && _browseExpired()) force = true;
    final pos = _nowPos();
    final idx = _view?.indexAt(pos) ?? -1;
    _syncNotifiers(force: force, pos: pos, idx: idx);
  }

  void _syncNotifiers({bool force = false, int? pos, int? idx}) {
    if (_notifiersDisposed) return;
    final curPos = pos ?? _nowPos();
    final curIdx = idx ?? (_view?.indexAt(curPos) ?? -1);
    _accent = ctx.themeAccent ?? '#7CC7FF';

    // 先同步计算窗口几何与边界，保证同步读取 debugWindowBase / debugBrowseRange 等立刻一致
    _computeWindow(curIdx);

    final media = _media;
    final available = media != null && media['available'] == true;
    final duration = (media?['duration'] as num?)?.toInt() ?? 0;
    final canSeek = available && media['canSeek'] == true && duration > 0;
    final barPx =
        available && duration > 0 ? (curPos / duration * 120).round() : 0;
    final barSig = (curPos ~/ 1000, barPx, duration, canSeek);
    if (force || barSig != _lastBarSig) {
      _lastBarSig = barSig;
      _progress.value = (pos: curPos, dur: duration, canSeek: canSeek);
    }

    _track.value = _TrackSnap(
      available: available,
      title: available ? '${media['title'] ?? '未知曲目'}' : '',
      artist: available ? '${media['artist'] ?? '未知艺术家'}' : '',
      artKey: available ? '${media['artKey'] ?? ''}' : '',
      viewKey: available ? _viewKey : 'idle',
    );

    _controls.value = _ControlsSnap(
      playing: available && media['status'] == 4,
      canPrev: available && media['canPrev'] == true,
      canPlay: available && media['canPlay'] == true,
      canPause: available && media['canPause'] == true,
      canNext: available && media['canNext'] == true,
    );

    if (force) _windowRevision++;
    _lyrics.value = _LyricsSnap(
      view: _view,
      lyricState: _lyricState,
      singingIdx: curIdx,
      browseOffset: _browseOffset,
      showTrans: _transAllowedForView,
      showRomaji: _romajiEnabled,
      accent: _accent,
      windowRevision: _windowRevision,
    );
  }

  // ------------------------------------------------------------------
  // 视图与窗口几何
  // ------------------------------------------------------------------

  TextStyle _monoStyle(Color fg) => TextStyle(
        fontSize: 9.5,
        color: fg.withValues(alpha: 0.4),
        fontFeatures: const [FontFeature.tabularFigures()],
      );

  Widget _idleView(Color fg) {
    return Padding(
      padding: const EdgeInsets.all(_pad),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            MorphableIcon(
              name: 'music',
              size: 26,
              color: fg.withValues(alpha: 0.3),
              animate: false,
              fallback: iconDataFor('music'),
            ),
            const SizedBox(height: 8),
            Text('没有正在播放的音乐',
                style:
                    TextStyle(fontSize: 12, color: fg.withValues(alpha: 0.45))),
            const SizedBox(height: 8),
            Text(
              '支持 SMTC 的播放器都能读到（网易云 / QQ 音乐 / Spotify / 浏览器）',
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style:
                  TextStyle(fontSize: 10, color: fg.withValues(alpha: 0.25)),
            ),
          ],
        ),
      ),
    );
  }

  void _syncLineHeights(int idx) {
    final lines = _lines;
    final showTrans = _transAllowedForView;
    final showRoma = _romajiEnabled;
    final hasTransLine =
        showTrans && idx >= 0 && idx < lines.length && lines[idx].trans.isNotEmpty;
    final hasRomaLine =
        showRoma && idx >= 0 && idx < lines.length && lines[idx].roma.isNotEmpty;
    _hasTrans = hasTransLine || hasRomaLine;
    final bothSong = showTrans &&
        (_view?.hasTranslation ?? false) &&
        showRoma &&
        (_view?.hasRomaji ?? false);
    _lineContext = bothSong
        ? _lineTrilingual
        : (_songHasTrans ? _lineBilingual : _lineSingle);
  }

  int _heightOf(int i, int singing) {
    final lines = _lines;
    if (i < 0 || i >= lines.length || i != singing) return _lineSingle;
    final hasT = _transAllowedForView && lines[i].trans.isNotEmpty;
    final hasR = _romajiEnabled && lines[i].roma.isNotEmpty;
    if (hasT && hasR) return _lineTrilingual;
    if (hasT || hasR) return _lineBilingual;
    return _lineSingle;
  }

  double _rowTop(int i, int singing) {
    var y = 0;
    for (var k = 0; k < i; k++) {
      y += _heightOf(k, singing);
    }
    return y.toDouble();
  }

  double get _avgLineHeight => _lineSingle.toDouble();

  int _visibleLines() {
    final avail = _availHeight();
    var n = (avail / _avgLineHeight).floor();
    if (n < 3) n = 3;
    if (n > 18) n = 18;
    return n;
  }

  double _availHeight() {
    final head = _headerBlockFor(_h);
    final avail = _h - _pad * 2 - head;
    return avail < 0 ? 0 : avail;
  }

  static double _headerBlockFor(double h) {
    if (h >= 340) return 88;
    if (h >= 280) return 80;
    return 72;
  }

  _WindowMetrics _computeWindow(int idx) {
    _syncLineHeights(idx);
    final arr = _lines;
    final lh = _avgLineHeight;
    final viewport = _availHeight();
    const preRoll = 1;
    final bodyRows = (viewport / lh).ceil();
    final singing = idx < 0 ? 0 : idx;
    final lines = (viewport / lh).floor();
    final anchor = ((lines - 1) / 3).floor().clamp(0, 3);
    final base = singing - anchor;
    final maxTop = arr.length - lines;
    var top = base;
    if (maxTop >= 0 && top > maxTop) top = maxTop;
    if (top < 0) top = 0;
    _browseBase = top;
    _browseMax = maxTop < top ? top : maxTop;
    if (_browseOffset != 0) {
      _clampBrowseOffset();
      top = _browseBase + _browseOffset;
      if (top > _browseMax) top = _browseMax;
      if (top < 0) top = 0;
    }
    _windowBase = top;
    final browsing = _browseOffset != 0;
    final singingVisible = singing >= top && singing < top + bodyRows;
    final renderStart = (top - 2).clamp(0, arr.length);
    final renderEnd =
        (top + bodyRows + preRoll + 2).clamp(renderStart, arr.length);
    return (
      top: top,
      singing: singing,
      browsing: browsing,
      singingVisible: singingVisible,
      bodyRows: bodyRows,
      preRoll: preRoll,
      viewport: viewport,
      renderStart: renderStart,
      renderEnd: renderEnd,
    );
  }

  /// 滚轮浏览歌词。返回 true 表示消费掉了这次滚轮。
  bool _onWheel(PointerSignalEvent e) {
    if (_lines.isEmpty) return false;
    final dy = e is PointerScrollEvent ? e.scrollDelta.dy : 0.0;
    if (dy == 0) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _browseAtMs > _browseHoldMs) {
      _browseOffset = 0;
      _wheelAccum = 0;
    }
    _browseAtMs = now;
    _wheelAccum += dy / _wheelPerLine;
    final delta = (_wheelAccum + 1e-9).truncate();
    if (delta == 0) return true;
    _wheelAccum -= delta;
    _browseOffset += delta;
    _clampBrowseOffset();
    _paint(true);
    return true;
  }

  void _clampBrowseOffset() {
    final lo = -_browseBase;
    final hi = _browseMax - _browseBase;
    if (hi <= lo) {
      _browseOffset = 0;
      return;
    }
    if (_browseOffset > hi) _browseOffset = hi;
    if (_browseOffset < lo) _browseOffset = lo;
  }

  bool _browseExpired() {
    if (_browseOffset == 0) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _browseAtMs <= _browseHoldMs) return false;
    _browseOffset = 0;
    return true;
  }

  // ---- 歌词列样式缓存（完整保留 nodeGlow 霓虹辉光，仅在变量变化时重建） ----
  Color? _styleFg;
  double? _styleSize;
  String? _styleAccent;
  List<TextStyle> _rowStyles = const [];
  TextStyle _transStyle = const TextStyle();
  TextStyle _romaStyle = const TextStyle();

  void _ensureRowStyles(Color fg, String accent) {
    if (fg == _styleFg &&
        _lyricSize == _styleSize &&
        accent == _styleAccent) {
      return;
    }
    _styleFg = fg;
    _styleSize = _lyricSize;
    _styleAccent = accent;
    final darkText = fg.computeLuminance() < 0.25;
    final accentColor = nodeColor(accent);
    // 浅底深字时适度收敛辉光透明度，保持文字轮廓清晰且辉光可见
    final glowAccent =
        darkText ? accentColor.withValues(alpha: 0.45) : accentColor;
    final glow9 = nodeGlow(glowAccent, 9);
    final glow6 = nodeGlow(glowAccent, 6);
    TextStyle s(
            double size, FontWeight? weight, double opacity, List<Shadow> g) =>
        TextStyle(
          fontSize: size,
          fontWeight: weight,
          color: fg.withValues(alpha: opacity),
          shadows: g,
        );
    // 下标与 [_buildLyricsViewport] 里的档位选择一一对应，浏览态保持 0.82 统一不透明度。
    _rowStyles = [
      s(_lyricSize, FontWeight.w400, 0.82, const []), // 0 浏览·非当前行
      s(_lyricSize, FontWeight.w400, 0.82, glow9), //     1 浏览·当前行
      s(_lyricSize + 2, FontWeight.w700, 1.0, glow9), //  2 正在唱
      s(_lyricSize, FontWeight.w400, 0.62, const []), // 3 距离 1
      s(_lyricSize, FontWeight.w400, 0.42, const []), // 4 距离 2
      s(_lyricSize, FontWeight.w400, 0.24, const []), // 5 更远
    ];
    _transStyle = s(_lyricSize - 3, null, 0.72, glow6);
    _romaStyle = s(_lyricSize - 3.5, null, 0.62, glow6);
  }

  Widget _buildLyricsArea(_LyricsSnap snap, Color fg) {
    final lines = snap.view?.lines ?? const <LyricsLine>[];
    if (lines.isEmpty) {
      return _lyricPlaceholder(snap.lyricState, fg);
    }
    _ensureRowStyles(fg, snap.accent);
    final win = _computeWindow(snap.singingIdx);
    final targetOffset = _rowTop(win.top, win.singing);
    final rowWidgets = <Widget>[];
    final rowYs = <double>[];
    final rowHeights = <double>[];

    for (var li = win.renderStart; li < win.renderEnd; li++) {
      final line = lines[li];
      final dist = (li - win.singing).abs();
      final isSinging = li == win.singing && (!win.browsing || win.singingVisible);

      int styleIx;
      if (win.browsing) {
        styleIx = isSinging ? 1 : 0;
      } else if (dist == 0) {
        styleIx = 2;
      } else if (dist == 1) {
        styleIx = 3;
      } else if (dist == 2) {
        styleIx = 4;
      } else {
        styleIx = 5;
      }
      final style = _rowStyles[styleIx];
      final text = line.text;
      final body = Text(
        text.isEmpty ? '·' : text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
      final showR = snap.showRomaji && isSinging && line.roma.isNotEmpty;
      final showT = snap.showTrans && isSinging && line.trans.isNotEmpty;
      final Widget cell;
      if (showR || showT) {
        cell = Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            body,
            if (showR) ...[
              const SizedBox(height: 1),
              Text(
                line.roma,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _romaStyle,
              ),
            ],
            if (showT) ...[
              const SizedBox(height: 1),
              Text(
                line.trans,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _transStyle,
              ),
            ],
          ],
        );
      } else {
        cell = Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [body],
        );
      }

      final rowH = _heightOf(li, win.singing).toDouble();
      rowYs.add(_rowTop(li, win.singing));
      rowHeights.add(rowH);

      // 每行独立 KeyedSubtree + RepaintBoundary：
      //   - 窗口滑动时按行号复用 Widget/RenderObject，消除索引错位重建；
      //   - nodeGlow 模糊只栅格化一次放进该行小尺寸 GPU 纹理，Flow 滚动期间零重绘，
      //     同时完整保留 TapFeedback 按压动画与辉光质感。
      rowWidgets.add(KeyedSubtree(
        key: ValueKey(li),
        child: RepaintBoundary(
          child: TapFeedback(
            animate: ctx.animate,
            onTap: () => _seekTo(li),
            child: SizedBox(
              height: rowH,
              width: double.infinity,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: cell,
              ),
            ),
          ),
        ),
      ));
    }

    return SizedBox(
      height: win.viewport,
      width: double.infinity,
      child: Stack(
        children: [
          _LyricsViewport(
            view: snap.view,
            viewportHeight: win.viewport,
            targetOffset: targetOffset,
            animate: ctx.animate,
            browsing: win.browsing,
            rowYs: rowYs,
            rowHeights: rowHeights,
            rows: rowWidgets,
          ),
          if (win.browsing)
            Positioned(
              right: 2,
              top: 0,
              child: IgnorePointer(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: fg.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '浏览中 · 停手自动跟随',
                    style: TextStyle(
                      fontSize: 9,
                      color: fg.withValues(alpha: 0.45),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _lyricPlaceholder(String lyricState, Color fg) {
    final msg = lyricState == 'loading' ? '正在找歌词…' : '没找到这首歌的歌词';
    return SizedBox(
      height: _availHeight(),
      width: double.infinity,
      child: Center(
        child: Text(msg,
            style: TextStyle(fontSize: 12, color: fg.withValues(alpha: 0.35))),
      ),
    );
  }

  /// 根入口：仅在 mount() 时挂载一次。
  /// 保持唯一一个外层 DefaultTextStyle.merge，既承接卡片环境前景色与全局字体，
  /// 又保证滚轮命中落在视口容器之内。
  Widget _rootWidget() {
    return Builder(builder: (context) {
      final fg = DefaultTextStyle.of(context).style.color ?? Colors.white;
      return DefaultTextStyle.merge(
        style: const TextStyle(fontSize: 13, decoration: TextDecoration.none),
        child: ValueListenableBuilder<_TrackSnap>(
          valueListenable: _track,
          builder: (context, track, _) {
            final child =
                !track.available ? _idleView(fg) : _playingLayout(track, fg);
            if (!ctx.animate) return child;
            return AnimatedSwitcher(
              duration: kNodeAnimDuration,
              switchInCurve: kNodeAnimCurve,
              switchOutCurve: const Cubic(0.3, 0.0, 0.8, 0.15),
              transitionBuilder: (child, anim) => FadeTransition(
                opacity: anim,
                child: SlideTransition(
                  position:
                      Tween(begin: const Offset(0, 0.04), end: Offset.zero)
                          .animate(anim),
                  child: child,
                ),
              ),
              child: KeyedSubtree(key: ValueKey(track.viewKey), child: child),
            );
          },
        ),
      );
    });
  }

  Widget _playingLayout(_TrackSnap track, Color fg) {
    final left = RepaintBoundary(
      child: SizedBox(
        width: _artSize,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _cover(track.artKey, fg),
            const SizedBox(height: _artGap),
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  track.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 13,
                      color: fg.withValues(alpha: 0.95),
                      fontWeight: FontWeight.w600),
                ),
                Text(
                  track.artist,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      TextStyle(fontSize: 11, color: fg.withValues(alpha: 0.5)),
                ),
              ],
            ),
          ],
        ),
      ),
    );

    final controls = RepaintBoundary(
      child: ValueListenableBuilder<_ControlsSnap>(
        valueListenable: _controls,
        builder: (context, c, _) => Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _iconBtn('prev', _prev, _ctrlSide, c.canPrev, _ctrlBox, fg),
            const SizedBox(width: 10),
            _iconBtn(
              c.playing ? 'pause' : 'play',
              _toggle,
              _ctrlMain,
              c.playing ? c.canPause : c.canPlay,
              _ctrlBox,
              fg,
            ),
            const SizedBox(width: 10),
            _iconBtn('next', _next, _ctrlSide, c.canNext, _ctrlBox, fg),
          ],
        ),
      ),
    );

    final bar = RepaintBoundary(
      child: ValueListenableBuilder<({int pos, int dur, bool canSeek})>(
        valueListenable: _progress,
        builder: (context, p, _) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PluginSlider(
              value: p.dur > 0 ? (p.pos / p.dur).clamp(0.0, 1.0) : 0,
              height: 3,
              color: fg,
              background: fg.withValues(alpha: 0.2),
              enabled: p.canSeek,
              onChanged: _seekFraction,
            ),
            const SizedBox(height: 2),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(Lrc.fmt(p.pos), style: _monoStyle(fg)),
                Text(Lrc.fmt(p.dur), style: _monoStyle(fg)),
              ],
            ),
          ],
        ),
      ),
    );

    final lyricsSlot = Listener(
      behavior: HitTestBehavior.opaque,
      onPointerSignal: _onWheel,
      child: ValueListenableBuilder<_LyricsSnap>(
        valueListenable: _lyrics,
        builder: (context, snap, _) => _buildLyricsArea(snap, fg),
      ),
    );

    final right = SizedBox(
      height: double.infinity,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          controls,
          const SizedBox(height: 6),
          bar,
          const SizedBox(height: 6),
          Expanded(child: lyricsSlot),
        ],
      ),
    );

    return Padding(
      padding: const EdgeInsets.all(_pad),
      child: _narrow
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: _artSize,
                      height: _artSize,
                      child: _cover(track.artKey, fg),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 13,
                                color: fg.withValues(alpha: 0.95),
                                fontWeight: FontWeight.w600),
                          ),
                          Text(
                            track.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11,
                                color: fg.withValues(alpha: 0.5)),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Expanded(child: right),
              ],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                left,
                const SizedBox(width: 14),
                Expanded(child: right),
              ],
            ),
    );
  }

  /// 封面：监听图片缓存版本号，换歌时占位图 → 封面交叉淡入。
  Widget _cover(String key, Color fg) {
    return ValueListenableBuilder<int>(
      valueListenable: WidgetImages.revision,
      builder: (context, _, _) {
        final img = key.isEmpty ? null : WidgetImages.get(key);
        final Widget raw = img == null
            ? Container(
                width: _artSize,
                height: _artSize,
                color: fg.withValues(alpha: 0.08),
                alignment: Alignment.center,
                child: Icon(Icons.music_note_rounded,
                    size: _artSize * 0.32,
                    color: fg.withValues(alpha: 0.25)),
              )
            : ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: RawImage(
                  image: img,
                  width: _artSize,
                  height: _artSize,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                ),
              );
        if (!ctx.animate) return raw;
        return AnimatedSwitcher(
          duration: kNodeAnimDuration,
          switchInCurve: kNodeAnimCurve,
          switchOutCurve: const Cubic(0.3, 0.0, 0.8, 0.15),
          transitionBuilder: (c, anim) =>
              FadeTransition(opacity: anim, child: c),
          child: KeyedSubtree(key: ValueKey(key), child: raw),
        );
      },
    );
  }

  Widget _iconBtn(String name, VoidCallback onTap, num size, bool enabled,
      num box, Color fg) {
    final icon = NodeAnimatedColor(
      color: enabled ? fg : fg.withValues(alpha: 0.35),
      animate: ctx.animate,
      builder: (context, color) => MorphableIcon(
        name: name,
        size: size.toDouble(),
        color: color,
        animate: ctx.animate,
        fallback: iconDataFor(name),
      ),
    );
    final cell = SizedBox(
      width: box.toDouble(),
      height: box.toDouble(),
      child: Center(child: icon),
    );
    if (!enabled) return cell;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: TapFeedback(animate: ctx.animate, onTap: onTap, child: cell),
    );
  }

  void _disposeNotifiers() {
    if (_notifiersDisposed) return;
    _notifiersDisposed = true;
    _track.dispose();
    _controls.dispose();
    _progress.dispose();
    _lyrics.dispose();
  }

  @override
  void mount() {
    _measure();
    installLyricsHost(ctx);
    ctx.onCleanup(_disposeNotifiers);
    _syncNotifiers(force: true);
    ctx.renderWidget(_rootWidget());
    _purgeLegacyCache();
    _tick();
    // 双频节拍：SMTC 跨进程采样对齐 250ms；本地外推/换句检测按 80ms 纯内存运行
    ctx.interval(_tick, 250);
    ctx.interval(_localTick, 80);
  }

  void _measure() {
    _settings = Map<String, Object?>.from(ctx.settings);
    _w = ctx.size.width;
    _h = ctx.size.height;
    _accent = ctx.themeAccent ?? '#7CC7FF';

    var artSize =
        min(_h - _pad * 2 - _textBlock - _artGap, (_w * 0.24).round());
    if (artSize < 52) artSize = 52;
    _narrow = _w < 300;
    if (_narrow) {
      artSize = min(artSize, 68);
      if (artSize < 44) artSize = 44;
    }
    _artSize = artSize.toDouble();

    final lyricSize = _h >= 380 ? 15.5 : (_h >= 260 ? 14.0 : 13.0);
    _lyricSize = lyricSize;
    final lineMetrics = {
      13.0: (21, 37, 52),
      14.0: (23, 41, 57),
      15.5: (25, 45, 63),
    };
    final metrics = lineMetrics[lyricSize] ?? (21, 37, 52);
    _lineSingle = metrics.$1 + 10;
    _lineBilingual = metrics.$2 + 10;
    _lineTrilingual = metrics.$3 + 10;
    _lineContext = _lineSingle;
  }

  @override
  void unmount() {
    _dead = true;
    super.unmount();
  }

  @override
  void onSettingsChange() {
    unawaited(_handleSettingsChange());
  }

  @override
  void onThemeChange() {
    _accent = ctx.themeAccent ?? '#7CC7FF';
    _paint(true);
  }

  Future<void> _handleSettingsChange() async {
    final next = Map<String, Object?>.from(ctx.settings);
    final changed = _settings['source'] != next['source'] ||
        _settings['trans'] != next['trans'] ||
        _settings['transEn'] != next['transEn'] ||
        _settings['transJa'] != next['transJa'] ||
        _settings['romaji'] != next['romaji'] ||
        _settings['credits'] != next['credits'];
    _settings = next;
    if (!changed) return;

    final media = _media;
    final playing =
        media != null && media['available'] == true && _trackKey.isNotEmpty;
    if (!playing) return;

    final loadFuture = _loadLyrics(
      '${media['title'] ?? ''}',
      '${media['artist'] ?? ''}',
      (media['duration'] as num?)?.toInt() ?? 0,
      _trackKey,
    );
    _paint(true);
    await loadFuture;
  }

  // ------------------------------------------------------------------
  // 测试探针（保持既有调试 API 完整兼容）
  // ------------------------------------------------------------------

  @visibleForTesting
  Future<LyricsView?> Function(
    String title,
    String artist,
    int durMs,
    bool Function() shouldCancel,
  )? debugFetcher;

  @visibleForTesting
  LyricsView? get debugView => _view;

  @visibleForTesting
  int get debugLoadSeq => _loadSeq;

  @visibleForTesting
  void debugSetMedia({
    String title = '测试曲目',
    String artist = '测试歌手',
    int durationMs = 240000,
    int positionMs = 0,
    bool available = true,
    String? trackKey,
  }) {
    _measure();
    _media = {
      'available': available,
      'title': title,
      'artist': artist,
      'duration': durationMs,
      'position': positionMs,
      'status': 4,
      'canPrev': true,
      'canPlay': true,
      'canPause': true,
      'canNext': true,
      'canSeek': true,
      'artKey': '',
    };
    _trackKey = trackKey ?? '$title|$artist|${(durationMs / 1000).round()}';
    _viewKey = '$title|$artist';
  }

  @visibleForTesting
  Future<void> debugOnSettingsChangedForTest() => _handleSettingsChange();

  @visibleForTesting
  int get debugLineContext => _lineContext;

  @visibleForTesting
  int get debugLineSingle => _lineSingle;

  @visibleForTesting
  int get debugLineBilingual => _lineBilingual;

  @visibleForTesting
  bool get debugSongHasTrans => _songHasTrans;

  @visibleForTesting
  int get debugVisibleLines => _visibleLines();

  @visibleForTesting
  double get debugAvailHeight => _availHeight();

  @visibleForTesting
  int get debugAnchor {
    final lh = _lineContext;
    final lines = (_availHeight() / lh).floor();
    return ((lines - 1) / 3).floor().clamp(0, 3);
  }

  @visibleForTesting
  int get debugWindowBase => _windowBase;

  @visibleForTesting
  bool debugLineFullyVisible(int i) {
    if (i < 0 || i >= _lines.length) return false;
    final rel = i - _windowBase;
    final rows = _availHeight() ~/ _lineContext;
    return rel >= 0 && rel < rows;
  }

  @visibleForTesting
  bool get debugHasTrans => _hasTrans;

  @visibleForTesting
  int get debugBrowseOffset => _browseOffset;

  @visibleForTesting
  ValueListenable<Widget?> get debugWidgetChannel => ctx.widget;

  @visibleForTesting
  void debugPublishFull(int idx,
      {String title = '测试曲目', String artist = '测试歌手'}) {
    ctx.renderWidget(debugBuildFull(idx, title: title, artist: artist));
  }

  @visibleForTesting
  List<int> get debugBrowseRange => <int>[-_browseBase, _browseMax - _browseBase];

  @visibleForTesting
  void debugWheel(double dy) {
    _onWheel(PointerScrollEvent(scrollDelta: Offset(0, dy), viewId: 0));
  }

  @visibleForTesting
  double get debugWheelAccum => _wheelAccum;

  @visibleForTesting
  void debugExpireBrowse() {
    _browseAtMs = 0;
    _paint(true);
  }

  @visibleForTesting
  void debugSetLyrics(List<LrcLine> lines) {
    _view = LyricsView.fromSimpleLines([
      for (final l in lines) (start: l.t, text: l.s, trans: l.tr),
    ]);
    _lyricState = 'ok';
  }

  @visibleForTesting
  String get debugLyricState => _lyricState;

  @visibleForTesting
  String get debugLyricKey => _lyricKey;

  @visibleForTesting
  bool debugWouldKeepOnMiss(String newKey) =>
      _lyricKey.isNotEmpty && _isSameSong(_lyricKey, newKey);

  @visibleForTesting
  void debugSetLyricKey(String key) => _lyricKey = key;

  @visibleForTesting
  Widget debugBuildFull(int idx,
      {String title = '测试曲目', String artist = '测试歌手'}) {
    _measure();
    _dead = true;
    _trackKey = '$title|$artist|240';
    _viewKey = '$title|$artist';
    _media = {
      'available': true,
      'title': title,
      'artist': artist,
      'duration': 240000,
      'position': idx * 1000,
      'status': 4,
      'canPrev': true,
      'canPlay': true,
      'canPause': true,
      'canNext': true,
      'canSeek': true,
      'artKey': '',
    };
    _syncNotifiers(force: true, pos: idx * 1000, idx: idx);
    return _rootWidget();
  }
}

/// GPU 合成的弹簧滚动歌词视口：仅承载窗口内少量独立纹理行，由 [Flow] 每帧纯 GPU 平移。
class _LyricsViewport extends StatefulWidget {
  const _LyricsViewport({
    required this.view,
    required this.viewportHeight,
    required this.targetOffset,
    required this.animate,
    required this.browsing,
    required this.rowYs,
    required this.rowHeights,
    required this.rows,
  });

  final LyricsView? view;
  final double viewportHeight;
  final double targetOffset;
  final bool animate;
  final bool browsing;
  final List<double> rowYs;
  final List<double> rowHeights;
  final List<Widget> rows;

  @override
  State<_LyricsViewport> createState() => _LyricsViewportState();
}

class _LyricsViewportState extends State<_LyricsViewport>
    with SingleTickerProviderStateMixin {
  late AnimationController _scrollAc;

  @override
  void initState() {
    super.initState();
    _scrollAc = AnimationController.unbounded(
      vsync: this,
      value: widget.targetOffset,
    );
  }

  @override
  void didUpdateWidget(covariant _LyricsViewport old) {
    super.didUpdateWidget(old);
    if (!widget.animate || widget.browsing) {
      _scrollAc.stop();
      _scrollAc.value = widget.targetOffset;
      return;
    }
    if (!identical(old.view, widget.view) &&
        (old.view == null || widget.targetOffset == 0)) {
      _scrollAc.stop();
      _scrollAc.value = widget.targetOffset;
      return;
    }
    if (widget.targetOffset == old.targetOffset) return;
    final sim = SpringSimulation(
      kDefaultSpring,
      _scrollAc.value,
      widget.targetOffset,
      _scrollAc.velocity,
      tolerance: const Tolerance(distance: 0.5, velocity: 4.0),
    );
    _scrollAc.animateWith(sim);
  }

  @override
  void dispose() {
    _scrollAc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: ClipRect(
        child: Flow(
          delegate: _LyricsFlowDelegate(
            scrollOffset: _scrollAc,
            viewportHeight: widget.viewportHeight,
            rowYs: widget.rowYs,
            rowHeights: widget.rowHeights,
          ),
          children: widget.rows,
        ),
      ),
    );
  }
}

class _LyricsFlowDelegate extends FlowDelegate {
  _LyricsFlowDelegate({
    required this.scrollOffset,
    required this.viewportHeight,
    required this.rowYs,
    required this.rowHeights,
  }) : super(repaint: scrollOffset);

  final Animation<double> scrollOffset;
  final double viewportHeight;
  final List<double> rowYs;
  final List<double> rowHeights;

  @override
  Size getSize(BoxConstraints constraints) => Size(
        constraints.hasBoundedWidth ? constraints.maxWidth : 0,
        constraints.hasBoundedHeight ? constraints.maxHeight : viewportHeight,
      );

  @override
  BoxConstraints getConstraintsForChild(int i, BoxConstraints constraints) {
    final w = constraints.hasBoundedWidth ? constraints.maxWidth : 0.0;
    final h = i < rowHeights.length ? rowHeights[i] : 0.0;
    return BoxConstraints.tightFor(width: w, height: h);
  }

  @override
  void paintChildren(FlowPaintingContext context) {
    final offset = scrollOffset.value;
    final viewH = context.size.height;
    final n = min(context.childCount, min(rowYs.length, rowHeights.length));
    for (var i = 0; i < n; i++) {
      final h = rowHeights[i];
      final y = rowYs[i] - offset;
      if (y + h < -8 || y > viewH + 8) continue;
      context.paintChild(
        i,
        transform: Matrix4.translationValues(0, y, 0),
      );
    }
  }

  @override
  bool shouldRelayout(covariant _LyricsFlowDelegate old) =>
      viewportHeight != old.viewportHeight ||
      !listEquals(rowHeights, old.rowHeights);

  @override
  bool shouldRepaint(covariant _LyricsFlowDelegate old) =>
      viewportHeight != old.viewportHeight ||
      !listEquals(rowYs, old.rowYs) ||
      !listEquals(rowHeights, old.rowHeights);
}

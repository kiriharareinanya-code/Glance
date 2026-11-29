/// 多源歌词搜索编排。自动模式并行搜索网易云、QQ 音乐和酷狗，按评分排序
/// 依次回退最多 5 个候选，无可用歌词时再回退 LRCLIB；显式选择来源时只访问对应来源。
library;

import '../../core/logger.dart';
import '../../lyrics/engine_sources.dart'
    show KugouBridge, QQMusicBridge, hasRealLyrics;
import '../../lyrics/helpers/optimization/info_lines.dart';
import '../../lyrics/helpers/optimization/sync_downgrade.dart';
import '../../lyrics/models/file_info.dart';
import '../../lyrics/models/line_info.dart';
import '../../lyrics/models/lyrics_data.dart';
import '../../lyrics/models/lyrics_types.dart';
import '../../lyrics/models/track_metadata.dart';
import '../../lyrics/searchers/kugou_search_result.dart';
import '../../lyrics/searchers/qqmusic_search_result.dart';
import '../../lyrics/searchers/searchers.dart';
import '../../lyrics/searchers/searchers_helper.dart';
import '../context.dart';
import '../lyrics_view.dart';
import 'lrc.dart';

typedef LyricsCandidateSearcher =
    Future<List<Map<String, Object?>>> Function(String query);

typedef LyricsCandidateFetcher =
    Future<LyricsData?> Function(
      Map<String, Object?> candidate,
      String title,
      String artist,
      int durMs,
    );

class LyricsFetcher130 {
  LyricsFetcher130(
    this.ctx,
    this.settings, {
    this.shouldCancel,
    LyricsCandidateSearcher? searchNetease,
    LyricsCandidateSearcher? searchQQ,
    LyricsCandidateSearcher? searchKugou,
    LyricsCandidateFetcher? fetchCandidate,
  }) : _searchNeteaseOverride = searchNetease,
       _searchQQOverride = searchQQ,
       _searchKugouOverride = searchKugou,
       _fetchCandidateOverride = fetchCandidate;

  static const int _maxCandidateAttempts = 5;

  /// 设置随歌词搜索结果替换；候选搜索与取词可按需注入，取消回调阻止失效请求。
  final LyricsCandidateSearcher? _searchNeteaseOverride;
  final LyricsCandidateSearcher? _searchQQOverride;
  final LyricsCandidateSearcher? _searchKugouOverride;
  final LyricsCandidateFetcher? _fetchCandidateOverride;

  /// Called between network operations to stop stale work after a track change
  /// or widget teardown.
  final bool Function()? shouldCancel;

  bool get _cancelled => shouldCancel?.call() ?? false;

  /// 宿主上下文：提供 httpGetJSON。
  final WidgetContext ctx;

  /// 组件设置（用到 `credits` / `trans` / `transEn` / `transJa` / `romaji` / `source`）。
  final Map<String, Object?> settings;

  bool get _wantTranslation =>
      settings['trans'] == true ||
      settings['transEn'] == true ||
      settings['transJa'] == true;

  bool get _wantRomaji => settings['romaji'] == true;

  /// 取词主入口（返回统一的渲染模型）。返回 null 表示各源都没匹配上。
  Future<LyricsView?> fetchView(String title, String artist, int durMs) =>
      _searchLyrics(title, artist, durMs);

  /// 兼容旧调用方的取词出口。
  Future<List<LrcLine>?> fetch(String title, String artist, int durMs) async {
    final view = await fetchView(title, artist, durMs);
    if (view == null || view.isEmpty) return null;
    return [
      for (final l in view.lines) LrcLine(t: l.start, s: l.text, tr: l.trans),
    ];
  }

  // 网易云是非官方接口，带上顶层白名单 UA/Referer 降低被限流的概率。
  static const Map<String, Object?> _neHeaders = {
    'Referer': 'https://music.163.com/',
    'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)',
  };

  // 歌词开头的「作词 : X」名单。设置里可以关掉。
  static final _creditRe = RegExp(
    r'^\s*(作词|作曲|编曲|制作人|monitor|录音|混音|母带|和声|吉他|贝斯|鼓|键盘|弦乐|统筹|企划|出品|发行|监制|制作|营销|策划|录音室|Producer|Composer|Lyricist|Arranger|Mixing|Mastering)\s*[:：]',
    caseSensitive: false,
  );

  static final _placeholderRe = RegExp(
    r'纯音乐|请欣赏|instrumental|no lyrics|暂无歌词',
    caseSensitive: false,
  );

  /// 统一优化与校验管线：空行守卫 → 逐字降级 → 制作名单过滤 → 纯音乐/占位守卫 → LyricsView。
  LyricsView? _finalizeData(LyricsData? data, {required String sourceName}) {
    if (_cancelled || data == null) return null;
    final rawLines = data.lines;
    if (!hasRealLyrics(rawLines)) return null;

    var lines = List<LineInfo>.of(rawLines!);
    data.lines = lines;

    try {
      SyncDowngrade.downgradeToLineSyncedList(lines);
      data.file?.syncTypes = SyncTypes.lineSynced;
    } catch (e) {
      Log.w('lyrics', '[$sourceName] 逐字降级失败：$e');
    }

    if (settings['credits'] != true) {
      List<bool> infoFlags = const <bool>[];
      try {
        infoFlags = InfoLines.checkInfoLines(data);
      } catch (e) {
        Log.w('lyrics', '[$sourceName] 制作名单检测失败：$e');
      }
      final kept = <LineInfo>[];
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        final isInfo = i < infoFlags.length && infoFlags[i];
        if (isInfo || _creditRe.hasMatch(line.text)) continue;
        kept.add(line);
      }
      final keptNonEmpty = kept.where((l) => l.text.trim().isNotEmpty).length;
      if (keptNonEmpty >= 4) {
        lines = kept;
        data.lines = lines;
      }
    }

    final nonEmpty = lines.where((l) => l.text.trim().isNotEmpty).toList();
    if (nonEmpty.length < 2 ||
        nonEmpty.every((l) => _placeholderRe.hasMatch(l.text))) {
      return null;
    }

    final view = LyricsView.fromData(
      data,
      sourceName: sourceName,
      wantTranslation: _wantTranslation,
      wantRomaji: _wantRomaji,
    );
    return view.isEmpty ? null : view;
  }

  LyricsView? _lrcTextToView(String text, {required String sourceName}) {
    final parsed = Lrc.parse(text);
    if (parsed.isEmpty) return null;
    final data = LyricsData()
      ..file = (FileInfo()
        ..type = LyricsTypes.lrc
        ..syncTypes = SyncTypes.lineSynced)
      ..lines = <LineInfo>[
        for (final l in parsed)
          FullTextLineInfo()
            ..text = l.s
            ..startTime = l.t,
      ];
    return _finalizeData(data, sourceName: sourceName);
  }

  Future<List<Map<String, Object?>>?> _searchNeteaseSongs(
    String query,
    int limit,
  ) async {
    final q = Uri.encodeComponent(query.trim());
    final url = 'https://music.163.com/api/search/get?s=$q&type=1&limit=$limit';
    final r = await ctx.httpGetJSON(url, headers: _neHeaders);
    if (r['ok'] != true) return null;
    final data = r['data'];
    if (data is! Map) return null;
    final result = data['result'];
    if (result is! Map) return null;
    final songs = (result['songs'] as List?)?.cast<Object?>() ?? const [];
    return songs.isNotEmpty
        ? [for (final s in songs) (s as Map).cast<String, Object?>()]
        : null;
  }

  Future<LyricsView?> _lyricsFromNeteaseSong(
    Map<String, Object?> song,
  ) async {
    final lu =
        'https://music.163.com/api/song/lyric'
        '?id=${song['id']}&lv=1&kv=1&tv=-1&rv=-1';
    final r = await ctx.httpGetJSON(lu, headers: _neHeaders);
    if (_cancelled || r['ok'] != true) return null;
    final payload = r['data'];
    if (payload is! Map || payload['lrc'] is! Map) return null;
    final lrcMap = payload['lrc'] as Map;
    final mainLines = Lrc.parse('${lrcMap['lyric'] ?? ''}');
    if (mainLines.isEmpty) return null;

    final wantTrans = _wantTranslation;
    final wantRoma = _wantRomaji;
    final transMap = <int, String>{};
    if (wantTrans && payload['tlyric'] is Map) {
      final tl = payload['tlyric'] as Map;
      for (final t in Lrc.parse('${tl['lyric'] ?? ''}')) {
        transMap[t.t] = t.s;
      }
    }
    final romaMap = <int, String>{};
    if (wantRoma && payload['romalrc'] is Map) {
      final rl = payload['romalrc'] as Map;
      for (final rm in Lrc.parse('${rl['lyric'] ?? ''}')) {
        romaMap[rm.t] = rm.s;
      }
    }

    final lines = <LineInfo>[
      for (final l in mainLines)
        () {
          final item = FullTextLineInfo()
            ..text = l.s
            ..startTime = l.t;
          if (wantTrans) {
            final tr = transMap[l.t];
            if (tr != null && tr.isNotEmpty && tr != l.s) {
              item.chineseTranslation = tr;
            }
          }
          if (wantRoma) {
            final rm = romaMap[l.t];
            if (rm != null && rm.isNotEmpty && rm != l.s) {
              item.pronunciation = rm;
            }
          }
          return item;
        }(),
    ];

    final data = LyricsData()
      ..file = (FileInfo()
        ..type = LyricsTypes.lrc
        ..syncTypes = SyncTypes.lineSynced)
      ..lines = lines;
    return _finalizeData(data, sourceName: 'Netease');
  }

  Future<LyricsView?> _lrclibGetAttempt(
    String vTitle,
    String artist,
    int durMs,
  ) async {
    if (_cancelled) return null;
    var u =
        'https://lrclib.net/api/get'
        '?track_name=${Uri.encodeComponent(vTitle)}'
        '&artist_name=${Uri.encodeComponent(artist)}';
    if (durMs > 0) u += '&duration=${(durMs / 1000).round()}';
    final r = await ctx.httpGetJSON(u);
    if (_cancelled || r['ok'] != true) return null;
    final data = r['data'];
    if (data is! Map) return null;
    final synced = data['syncedLyrics'];
    if (synced == null || '$synced'.isEmpty) return null;
    return _lrcTextToView('$synced', sourceName: 'LRCLIB');
  }

  Future<LyricsView?> _lrclibSearchAttempt(
    String vTitle,
    String artist,
    int durMs,
  ) async {
    if (_cancelled) return null;
    final u =
        'https://lrclib.net/api/search'
        '?track_name=${Uri.encodeComponent(vTitle)}'
        '&artist_name=${Uri.encodeComponent(artist)}';
    final r = await ctx.httpGetJSON(u);
    if (_cancelled || r['ok'] != true) return null;
    final data = r['data'];
    if (data is! List || data.isEmpty) return null;
    final songs = <Map<String, Object?>>[];
    for (var i = 0; i < data.length && i < 20; i++) {
      final it = data[i];
      if (it is! Map || it['syncedLyrics'] == null) continue;
      songs.add({
        'id': i,
        'name': '${it['trackName'] ?? ''}',
        'artists': [
          {'name': '${it['artistName'] ?? ''}'},
        ],
        'duration': it['duration'] ?? 0,
        '_synced': it['syncedLyrics'],
      });
    }
    final ranked = Lrc.rankSongsStrictFirst(songs, vTitle, artist, durMs);
    for (final song in ranked.take(_maxCandidateAttempts)) {
      if (_cancelled) return null;
      final view = _lrcTextToView('${song['_synced']}', sourceName: 'LRCLIB');
      if (view != null && !view.isEmpty) return view;
    }
    return null;
  }

  /// 顺序尝试一串 attempt，单个失败/为空自动滑到下一个
  Future<LyricsView?> _trySeq(
    List<Future<LyricsView?> Function()> attempts,
    int i,
  ) async {
    if (_cancelled || i >= attempts.length) return null;
    LyricsView? r;
    try {
      r = await attempts[i]();
    } catch (_) {
      r = null;
    }
    if (r != null && !r.isEmpty) return r;
    return _trySeq(attempts, i + 1);
  }

  /// Search order is a setting: auto searches all three candidates in parallel,
  /// while an explicit provider never spills into another provider.
  Future<LyricsView?> _searchLyrics(
    String title,
    String artist,
    int durMs,
  ) async {
    final variants = Lrc.titleVariants(title).take(2).toList();
    if (variants.isEmpty || _cancelled) return null;
    final queries = <String>{
      for (final v in variants)
        if (artist.isNotEmpty) '$v $artist'.trim() else v.trim(),
      if (artist.isNotEmpty) artist.trim(),
    };
    final requestedSource = '${settings['source'] ?? 'auto'}';
    final source =
        const {
          'auto',
          'netease',
          'qq',
          'kugou',
          'lrclib',
        }.contains(requestedSource)
        ? requestedSource
        : 'auto';
    final sources = switch (source) {
      'netease' => const ['netease'],
      'qq' => const ['qq'],
      'kugou' => const ['kugou'],
      'lrclib' => const <String>[],
      _ => const ['netease', 'qq', 'kugou'],
    };

    if (source == 'lrclib') {
      return _lrclibFallback(variants, artist, durMs);
    }

    final pool = <Map<String, Object?>>[];
    final batches = await Future.wait([
      for (final provider in sources) _sourceCandidates(provider, queries),
    ]);
    if (_cancelled) return null;
    final seen = <String>{};
    for (final batch in batches) {
      for (final c in batch) {
        final key = '${c['_source'] ?? ''}:${c['_key'] ?? c['id'] ?? ''}';
        if (key == ':' || seen.add(key)) pool.add(c);
      }
    }

    if (pool.isNotEmpty && !_cancelled) {
      final ranked = Lrc.rankSongsStrictFirst(pool, title, artist, durMs);
      for (final candidate in ranked.take(_maxCandidateAttempts)) {
        if (_cancelled) return null;
        try {
          final view = await _lyricsOf(candidate, title, artist, durMs);
          if (view != null && !view.isEmpty) return view;
        } catch (e) {
          Log.w('lyrics', '候选「${candidate['name'] ?? ''}」取词失败：$e');
        }
      }
    }
    if (source != 'auto' || _cancelled) return null;
    return _lrclibFallback(variants, artist, durMs);
  }

  Future<List<Map<String, Object?>>> _sourceCandidates(
    String source,
    Set<String> queries,
  ) async {
    final LyricsCandidateSearcher search = switch (source) {
      'netease' => _searchNeteaseOverride ?? _neteaseCandidates,
      'qq' => _searchQQOverride ?? _qqCandidates,
      'kugou' => _searchKugouOverride ?? _kugouCandidates,
      _ => throw ArgumentError.value(source, 'source'),
    };
    final batches = await Future.wait([
      for (final query in queries)
        if (!_cancelled)
          search(query)
        else
          Future.value(const <Map<String, Object?>>[]),
    ]);
    return [
      for (final batch in batches)
        for (final c in batch)
          if (c.containsKey('_source'))
            c
          else
            <String, Object?>{
              ...c,
              '_source': source,
              '_key': '${c['_key'] ?? c['id'] ?? ''}',
            },
    ];
  }

  Future<LyricsView?> _lrclibFallback(
    List<String> variants,
    String artist,
    int durMs,
  ) async {
    final bare = variants.length > 1 ? variants[1] : variants[0];
    return _trySeq(<Future<LyricsView?> Function()>[
      for (final v in variants) () => _lrclibGetAttempt(v, artist, durMs),
      () => _lrclibSearchAttempt(bare, artist, durMs),
    ], 0);
  }

  /// 按候选所属源取词并走统一优化管线。
  Future<LyricsView?> _lyricsOf(
    Map<String, Object?> candidate,
    String title,
    String artist,
    int durMs,
  ) async {
    final src = '${candidate['_source'] ?? ''}';
    final sourceName = switch (src) {
      'qq' => 'QQ Music',
      'kugou' => 'Kugou',
      'netease' => 'Netease',
      _ => src,
    };
    final fetchOverride = _fetchCandidateOverride;
    if (fetchOverride != null) {
      final data = await fetchOverride(
        candidate,
        title,
        artist,
        durMs,
      );
      return _finalizeData(data, sourceName: sourceName);
    }
    if (src == 'qq' || src == 'kugou') {
      final track = BasicTrackMetadata()
        ..title = title
        ..artist = artist
        ..durationMs = durMs > 0 ? durMs : null;
      final bridge = src == 'qq' ? QQMusicBridge() : KugouBridge();
      final data = await bridge.fetch(candidate['_raw'] as dynamic, track);
      return _finalizeData(data, sourceName: sourceName);
    }
    return _lyricsFromNeteaseSong(candidate);
  }

  /// 网易云候选，转成 `rankSongs` 能吃的统一格式。
  Future<List<Map<String, Object?>>> _neteaseCandidates(String query) async {
    if (query.trim().isEmpty) return const [];
    final songs = await _searchNeteaseSongs(query, 30);
    if (songs == null) return const [];
    return [
      for (final s in songs)
        {
          ...s,
          '_source': 'netease',
          '_key': '${s['id']}',
          '_raw': s,
          '_artistText': [
            for (final a in (s['artists'] as List?) ?? const [])
              '${(a as Map)['name'] ?? ''}',
          ].join('/'),
        },
    ];
  }

  /// QQ 音乐候选，转成同一格式（`id`/`artists`/`duration` 与网易云对齐）。
  Future<List<Map<String, Object?>>> _qqCandidates(String query) async {
    if (query.trim().isEmpty) return const [];
    try {
      final searcher = SearchersHelper.getSearcher(Searchers.qqMusic);
      final track = BasicTrackMetadata()..title = query;
      final results = await searcher.searchForResultsByTrack(track);
      return [
        for (final r in results)
          if (r is QQMusicSearchResult)
            {
              'id': r.id,
              'name': r.title,
              'artists': [
                for (final a in r.artists) {'name': a},
              ],
              'duration': r.durationMs ?? 0,
              '_source': 'qq',
              '_key': r.mid,
              '_raw': r,
              '_artistText': r.artists.join('/'),
            },
      ];
    } catch (e) {
      Log.w('lyrics', '[综合] QQ 搜索失败：$e');
      return const [];
    }
  }

  /// 酷狗候选，转成同一格式。
  Future<List<Map<String, Object?>>> _kugouCandidates(String query) async {
    if (query.trim().isEmpty) return const [];
    try {
      final searcher = SearchersHelper.getSearcher(Searchers.kugou);
      final track = BasicTrackMetadata()..title = query;
      final results = await searcher.searchForResultsByTrack(track);
      return [
        for (final r in results)
          if (r is KugouSearchResult)
            {
              'id': r.hash,
              'name': r.title,
              'artists': [
                for (final a in r.artists) {'name': a},
              ],
              'duration': r.durationMs ?? 0,
              '_source': 'kugou',
              '_key': r.hash,
              '_raw': r,
              '_artistText': r.artists.join('/'),
            },
      ];
    } catch (e) {
      Log.w('lyrics', '[综合] 酷狗搜索失败：$e');
      return const [];
    }
  }
}

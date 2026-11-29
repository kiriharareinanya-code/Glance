import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/core/grid.dart';
import 'package:vectra/lyrics/models/file_info.dart';
import 'package:vectra/lyrics/models/line_info.dart';
import 'package:vectra/lyrics/models/lyrics_data.dart';
import 'package:vectra/lyrics/models/lyrics_types.dart';
import 'package:vectra/lyrics/models/syllable_info.dart';
import 'package:vectra/model/card.dart';
import 'package:vectra/store/store.dart';
import 'package:vectra/widgets/builtin/lrc.dart';
import 'package:vectra/widgets/builtin/lyrics.dart';
import 'package:vectra/widgets/builtin/lyrics_fetch_130.dart';
import 'package:vectra/widgets/context.dart';
import 'package:vectra/widgets/lyrics_view.dart';

class _Context extends WidgetContext {
  _Context({super.settings = const {}})
    : super(
        store: Store('.'),
        card: WidgetCard(
          id: 'lyrics-test',
          pluginId: 'lyrics',
          x: 0,
          y: 0,
          size: '5x3',
          z: 0,
        ),
        pluginId: 'lyrics',
        onRequestSize: (_) {},
        onOpenSettings: () {},
        grid: const GridSize(5, 3),
        size: const Size(500, 300),
      );

  final requests = <Uri>[];
  final requestHeaders = <Map<String, Object?>?>[];
  Future<Map<String, Object?>>? lrclibGetResponse;
  Future<Map<String, Object?>> Function(
    Uri uri,
    Map<String, Object?>? headers,
  )? onHttpGetJson;

  @override
  Future<Map<String, Object?>> httpGetJSON(
    String url, {
    Map<String, Object?>? headers,
  }) async {
    final uri = Uri.parse(url);
    requests.add(uri);
    requestHeaders.add(headers);
    if (onHttpGetJson != null) {
      return onHttpGetJson!(uri, headers);
    }
    if (uri.host == 'lrclib.net' && uri.path == '/api/get') {
      return lrclibGetResponse ??
          Future.value({
            'ok': true,
            'data': {'syncedLyrics': '[00:01.00]hello\n[00:02.00]world'},
          });
    }
    return {'ok': false};
  }
}

Map<String, Object?> _song({
  required String source,
  required String key,
  required String name,
  String artist = 'Artist',
  int duration = 120000,
  Object? id,
}) => {
  if (id != null) 'id': id else 'id': key,
  'name': name,
  'artists': [
    {'name': artist},
  ],
  'duration': duration,
  '_source': source,
  '_key': key,
};

LyricsData _lineData(List<(int, String, String?)> entries, {LyricsTypes type = LyricsTypes.lrc}) {
  return LyricsData()
    ..file = (FileInfo()
      ..type = type
      ..syncTypes = SyncTypes.lineSynced)
    ..lines = <LineInfo>[
      for (final (t, s, tr) in entries)
        () {
          final l = FullTextLineInfo()
            ..startTime = t
            ..text = s;
          if (tr != null && tr.isNotEmpty) l.chineseTranslation = tr;
          return l;
        }(),
    ];
}

void main() {
  for (final source in ['netease', 'qq', 'kugou']) {
    test('$source only queries its provider and never falls back', () async {
      final calls = <String>[];
      LyricsCandidateSearcher search(String provider) => (query) async {
        calls.add(provider);
        return [];
      };
      final ctx = _Context();
      addTearDown(ctx.unmount);
      final lines = await LyricsFetcher130(
        ctx,
        {'source': source},
        searchNetease: search('netease'),
        searchQQ: search('qq'),
        searchKugou: search('kugou'),
      ).fetch('Test Song', 'Artist', 120000);
      expect(lines, isNull);
      expect(calls, isNotEmpty);
      expect(calls.toSet(), {source});
      expect(ctx.requests, isEmpty);
    });
  }

  for (final source in ['auto', 'unknown']) {
    test(
      '$source searches three providers concurrently then uses LRCLIB',
      () async {
        final pending = <Completer<List<Map<String, Object?>>>>[];
        final sources = <String>[];
        LyricsCandidateSearcher search(String provider) => (query) {
          final request = Completer<List<Map<String, Object?>>>();
          pending.add(request);
          sources.add(provider);
          return request.future;
        };
        final ctx = _Context();
        addTearDown(ctx.unmount);
        final fetch = LyricsFetcher130(
          ctx,
          {'source': source},
          searchNetease: search('netease'),
          searchQQ: search('qq'),
          searchKugou: search('kugou'),
        ).fetch('Test Song (Alt)', 'Artist', 120000);
        expect(sources.toSet(), {'netease', 'qq', 'kugou'});
        expect(pending.length, lessThanOrEqualTo(9));
        expect(ctx.requests, isEmpty);
        for (final request in pending) {
          request.complete([]);
        }
        final lines = await fetch;
        expect(lines?.map((line) => line.s).toList(), ['hello', 'world']);
        expect(ctx.requests, hasLength(1));
        expect(ctx.requests.single.host, 'lrclib.net');
      },
    );
  }

  test('LRCLIB skips all candidate providers', () async {
    Future<List<Map<String, Object?>>> unexpected(String query) async =>
        throw StateError('unexpected candidate provider');
    final ctx = _Context();
    addTearDown(ctx.unmount);
    final lines = await LyricsFetcher130(
      ctx,
      const {'source': 'lrclib'},
      searchNetease: unexpected,
      searchQQ: unexpected,
      searchKugou: unexpected,
    ).fetch('Test Song', 'Artist', 120000);
    expect(lines, isNotEmpty);
    expect(ctx.requests, hasLength(1));
    expect(ctx.requests.single.host, 'lrclib.net');
  });

  test('cancellation prevents subsequent LRCLIB attempts', () async {
    final response = Completer<Map<String, Object?>>();
    final ctx = _Context()..lrclibGetResponse = response.future;
    addTearDown(ctx.unmount);
    var cancelled = false;
    final fetch = LyricsFetcher130(
      ctx,
      const {'source': 'lrclib'},
      shouldCancel: () => cancelled,
    ).fetch('Test Song (Alt)', 'Artist', 120000);
    expect(ctx.requests, hasLength(1));
    cancelled = true;
    response.complete({'ok': false});
    expect(await fetch, isNull);
    expect(ctx.requests, hasLength(1));
  });

  test('cancelled candidate search never starts fallback', () async {
    final pending = <Completer<List<Map<String, Object?>>>>[];
    Future<List<Map<String, Object?>>> search(String query) {
      final result = Completer<List<Map<String, Object?>>>();
      pending.add(result);
      return result.future;
    }

    final ctx = _Context();
    addTearDown(ctx.unmount);
    var cancelled = false;
    final fetch = LyricsFetcher130(
      ctx,
      const {'source': 'auto'},
      shouldCancel: () => cancelled,
      searchNetease: search,
      searchQQ: search,
      searchKugou: search,
    ).fetch('Test Song', 'Artist', 120000);
    cancelled = true;
    for (final response in pending) {
      response.complete([]);
    }
    expect(await fetch, isNull);
    expect(ctx.requests, isEmpty);
  });

  test('already cancelled load starts no requests', () async {
    final ctx = _Context();
    addTearDown(ctx.unmount);
    final lines = await LyricsFetcher130(ctx, const {
      'source': 'auto',
    }, shouldCancel: () => true).fetch('Test Song', 'Artist', 120000);
    expect(lines, isNull);
    expect(ctx.requests, isEmpty);
  });

  group('ranked multi-candidate fallback', () {
    test('falls back when top candidate throws, returns bad lines, or 1-line instrumental', () async {
      final cThrow = _song(source: 'netease', key: '1', name: 'Test Song');
      final cBad = _song(source: 'qq', key: '2', name: 'Test Song');
      final cInst = _song(source: 'kugou', key: '3', name: 'Test Song');
      final cGood = _song(source: 'netease', key: '4', name: 'Test Song', duration: 120400);

      final attempts = <String>[];
      final ctx = _Context();
      addTearDown(ctx.unmount);

      final view = await LyricsFetcher130(
        ctx,
        const {'source': 'auto'},
        searchNetease: (_) async => [cThrow, cGood],
        searchQQ: (_) async => [cBad],
        searchKugou: (_) async => [cInst],
        fetchCandidate: (candidate, title, artist, durMs) async {
          final key = '${candidate['_source']}:${candidate['_key']}';
          attempts.add(key);
          if (key == 'netease:1') throw StateError('network glitch');
          if (key == 'qq:2') {
            return _lineData([
              (1000, '作词: 某人', null),
              for (var i = 0; i < 9; i++) (2000 + i * 1000, '', null),
            ]);
          }
          if (key == 'kugou:3') {
            return _lineData([(1000, '纯音乐，请欣赏', null)]);
          }
          return _lineData([
            (1000, '第一句歌词', null),
            (2000, '第二句歌词', null),
          ]);
        },
      ).fetchView('Test Song', 'Artist', 120000);

      expect(attempts, ['netease:1', 'qq:2', 'kugou:3', 'netease:4']);
      expect(view, isNotNull);
      expect(view!.lines.map((l) => l.text).toList(), ['第一句歌词', '第二句歌词']);
      expect(view.sourceName, 'Netease');
      expect(ctx.requests, isEmpty);
    });

    test('caps candidate attempts at 5 then falls back to LRCLIB in auto mode', () async {
      final candidates = [
        for (var i = 1; i <= 6; i++)
          _song(
            source: 'netease',
            key: '$i',
            name: 'Test Song',
            duration: 120000 + i * 50,
          ),
      ];
      final attempts = <String>[];
      final ctx = _Context();
      addTearDown(ctx.unmount);

      final view = await LyricsFetcher130(
        ctx,
        const {'source': 'auto'},
        searchNetease: (_) async => candidates,
        searchQQ: (_) async => const [],
        searchKugou: (_) async => const [],
        fetchCandidate: (candidate, title, artist, durMs) async {
          final key = '${candidate['_key']}';
          attempts.add(key);
          if (key == '6') {
            return _lineData([(1000, '第六个候选', null), (2000, '不应走到这里', null)]);
          }
          return null;
        },
      ).fetchView('Test Song', 'Artist', 120000);

      expect(attempts, ['1', '2', '3', '4', '5']);
      expect(view, isNotNull);
      expect(view!.sourceName, 'LRCLIB');
      expect(view.lines.map((l) => l.text).toList(), ['hello', 'world']);
    });
  });

  group('LyricsView & translation toggle', () {
    test('QQ/Kugou chineseTranslation obeys trans true/false', () async {
      for (final entry in [('qq', 'QQ Music'), ('kugou', 'Kugou')]) {
        final src = entry.$1;
        final expectedName = entry.$2;
        for (final wantTrans in [true, false]) {
          final ctx = _Context();
          addTearDown(ctx.unmount);
          final view = await LyricsFetcher130(
            ctx,
            {'source': src, 'trans': wantTrans},
            searchQQ: (_) async => [_song(source: 'qq', key: 'q1', name: 'Test Song')],
            searchKugou: (_) async => [_song(source: 'kugou', key: 'k1', name: 'Test Song')],
            fetchCandidate: (_, _, _, _) async => _lineData([
              (1000, 'Line one', '第一行'),
              (2000, 'Line two', '第二行'),
            ]),
          ).fetchView('Test Song', 'Artist', 120000);

          expect(view, isNotNull);
          expect(view!.sourceName, expectedName);
          expect(view.hasTranslation, wantTrans);
          expect(
            view.lines.map((l) => l.trans).toList(),
            wantTrans ? ['第一行', '第二行'] : ['', ''],
          );
        }
      }
    });

    test('Netease tlyric builds FullTextLineInfo and obeys trans true/false', () async {
      for (final wantTrans in [true, false]) {
        final ctx = _Context()
          ..onHttpGetJson = (uri, headers) async {
            if (uri.path == '/api/song/lyric') {
              return {
                'ok': true,
                'data': {
                  'lrc': {
                    'lyric': '[00:01.00]Hello\n[00:02.00]Same\n[00:03.00]World',
                  },
                  'tlyric': {
                    'lyric': '[00:01.00]你好\n[00:02.00]Same\n[00:03.00]世界',
                  },
                },
              };
            }
            return {'ok': false};
          };
        addTearDown(ctx.unmount);

        final view = await LyricsFetcher130(
          ctx,
          {'source': 'netease', 'trans': wantTrans},
          searchNetease: (_) async => [
            _song(source: 'netease', key: '100', name: 'Test Song', id: 100),
          ],
        ).fetchView('Test Song', 'Artist', 120000);

        expect(view, isNotNull);
        expect(view!.sourceName, 'Netease');
        expect(view.hasTranslation, wantTrans);
        expect(
          view.lines.map((l) => l.trans).toList(),
          wantTrans ? ['你好', '', '世界'] : ['', '', ''],
        );
      }
    });
  });

  group('credits stripping and fallback', () {
    test('credits:false strips credits when >= 4 non-empty lines remain; credits:true keeps all', () async {
      LyricsData makeSixLines() => _lineData([
        (500, '作词: 张三', null),
        (800, '【作曲】李四', null),
        (1000, '第一句', null),
        (2000, '第二句', null),
        (3000, '第三句', null),
        (4000, '第四句', null),
      ]);

      final ctxOff = _Context();
      addTearDown(ctxOff.unmount);
      final offView = await LyricsFetcher130(
        ctxOff,
        const {'source': 'qq', 'credits': false},
        searchQQ: (_) async => [_song(source: 'qq', key: 'c1', name: 'Test Song')],
        fetchCandidate: (_, _, _, _) async => makeSixLines(),
      ).fetchView('Test Song', 'Artist', 120000);

      expect(offView!.lines.map((l) => l.text).toList(), ['第一句', '第二句', '第三句', '第四句']);

      final ctxOn = _Context();
      addTearDown(ctxOn.unmount);
      final onView = await LyricsFetcher130(
        ctxOn,
        const {'source': 'qq', 'credits': true},
        searchQQ: (_) async => [_song(source: 'qq', key: 'c1', name: 'Test Song')],
        fetchCandidate: (_, _, _, _) async => makeSixLines(),
      ).fetchView('Test Song', 'Artist', 120000);

      expect(onView!.lines.length, 6);
      expect(onView.lines.first.text, '作词: 张三');
    });

    test('credits:false falls back to original lines when fewer than 4 non-empty lines remain', () async {
      final ctx = _Context();
      addTearDown(ctx.unmount);
      final view = await LyricsFetcher130(
        ctx,
        const {'source': 'qq', 'credits': false},
        searchQQ: (_) async => [_song(source: 'qq', key: 'c2', name: 'Test Song')],
        fetchCandidate: (_, _, _, _) async => _lineData([
          (500, '作词: 张三', null),
          (800, '作曲: 李四', null),
          (1000, '第一句', null),
          (2000, '第二句', null),
          (3000, '第三句', null),
        ]),
      ).fetchView('Test Song', 'Artist', 120000);

      expect(view!.lines.length, 5);
      expect(view.lines.first.text, '作词: 张三');
    });
  });

  test('SyncDowngrade converts syllable lines to line-synced text lines with start/end', () async {
    final s1 = FullSyllableLineInfo()
      ..syllables = [
        TextSyllableInfo('你', 1000, 1500),
        TextSyllableInfo('好', 1500, 2200),
      ]
      ..chineseTranslation = 'hello';
    final s2 = FullSyllableLineInfo()
      ..syllables = [
        TextSyllableInfo('世', 2500, 3000),
        TextSyllableInfo('界', 3000, 3800),
      ]
      ..chineseTranslation = 'world';

    final data = LyricsData()
      ..file = (FileInfo()
        ..type = LyricsTypes.krc
        ..syncTypes = SyncTypes.syllableSynced)
      ..lines = <LineInfo>[s1, s2];

    final ctx = _Context();
    addTearDown(ctx.unmount);
    final view = await LyricsFetcher130(
      ctx,
      const {'source': 'kugou', 'trans': true},
      searchKugou: (_) async => [_song(source: 'kugou', key: 'krc1', name: 'Test Song')],
      fetchCandidate: (_, _, _, _) async => data,
    ).fetchView('Test Song', 'Artist', 120000);

    expect(view, isNotNull);
    expect(view!.syncTypes, SyncTypes.lineSynced);
    expect(data.file!.syncTypes, SyncTypes.lineSynced);
    expect(data.lines!.every((l) => l is TextLineInfo), isTrue);
    expect(view.lines[0].text, '你好');
    expect(view.lines[0].start, 1000);
    expect(view.lines[0].end, 2200);
    expect(view.lines[0].trans, 'hello');
    expect(view.lines[1].text, '世界');
    expect(view.lines[1].start, 2500);
    expect(view.lines[1].end, 3800);
  });

  test('Netease requests send flat top-level Referer and User-Agent headers', () async {
    final ctx = _Context()
      ..onHttpGetJson = (uri, headers) async {
        if (uri.path == '/api/search/get') {
          return {
            'ok': true,
            'data': {
              'result': {
                'songs': [
                  {
                    'id': 777,
                    'name': 'Test Song',
                    'artists': [
                      {'name': 'Artist'},
                    ],
                    'duration': 120000,
                  },
                ],
              },
            },
          };
        }
        if (uri.path == '/api/song/lyric') {
          return {
            'ok': true,
            'data': {
              'lrc': {'lyric': '[00:01.00]Line one\n[00:02.00]Line two'},
            },
          };
        }
        return {'ok': false};
      };
    addTearDown(ctx.unmount);

    final view = await LyricsFetcher130(
      ctx,
      const {'source': 'netease'},
    ).fetchView('Test Song', 'Artist', 120000);

    expect(view, isNotNull);
    expect(ctx.requests.any((u) => u.path == '/api/search/get'), isTrue);
    expect(ctx.requests.any((u) => u.path == '/api/song/lyric'), isTrue);
    for (final h in ctx.requestHeaders) {
      expect(h, isNotNull);
      expect(h!.containsKey('headers'), isFalse);
      expect(h['Referer'], 'https://music.163.com/');
      expect(h['User-Agent'], 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)');
    }
  });

  group('Lrc.rankSongs & rankSongsStrictFirst', () {
    test('ranks strict matches before strip-tail matches and deduplicates', () {
      final strictSong = _song(
        source: 'netease',
        key: 's1',
        name: 'Ripples (Chinese Ver.)',
        artist: 'HOYO-MiX',
        duration: 187000,
      );
      final relaxedSong = _song(
        source: 'qq',
        key: 's2',
        name: 'Ripples - 纯音乐',
        artist: 'HOYO-MiX',
        duration: 187000,
      );
      final vetoedSong = _song(
        source: 'netease',
        key: 's3',
        name: 'Totally Different Title',
        artist: 'HOYO-MiX',
        duration: 187000,
      );

      final ranked = Lrc.rankSongsStrictFirst(
        [vetoedSong, relaxedSong, strictSong],
        'Ripples (Chinese Ver.)',
        'HOYO-MiX',
        187000,
      );

      expect(ranked, hasLength(2));
      expect(ranked.first, same(strictSong));
      expect(ranked.last, same(relaxedSong));
    });

    test('strips tail before norm so 天元 - 纯音乐 matches 天元 and 天元 - 游戏版', () {
      final tianyuanInst = {'name': '天元 - 纯音乐', 'artists': [{'name': '歌手'}], 'duration': 200000};
      final tianyuanOther = {'name': '天元 - 游戏版', 'artists': [{'name': '歌手'}], 'duration': 200000};

      final ranked = Lrc.rankSongsStrictFirst(
        [tianyuanInst],
        '天元',
        '歌手',
        200000,
      );
      expect(ranked, hasLength(1));
      expect(ranked.first, same(tianyuanInst));

      final crossRanked = Lrc.rankSongsStrictFirst(
        [tianyuanInst],
        '天元 - 游戏版',
        '歌手',
        200000,
      );
      expect(crossRanked, hasLength(1));
      expect(crossRanked.first, same(tianyuanInst));

      // Also verify object-identity dedup when _source/_key/id are all absent.
      final exactSameObj = tianyuanOther;
      final dedupRanked = Lrc.rankSongsStrictFirst(
        [exactSameObj],
        '天元 - 游戏版',
        '歌手',
        200000,
      );
      expect(dedupRanked, hasLength(1));
    });
  });

  group('LyricsWidget.onSettingsChange & out-of-order cancellation', () {
    test('re-fetches when source, trans, or credits changes; ignores unrelated keys', () async {
      final ctx = _Context(
        settings: {'source': 'auto', 'trans': true, 'credits': false},
      );
      addTearDown(ctx.unmount);

      final widget = LyricsWidget(ctx);
      final calls = <String>[];
      widget.debugFetcher = (title, artist, durMs, shouldCancel) async {
        final src = '${ctx.settings['source']}';
        final tr = ctx.settings['trans'];
        final cr = ctx.settings['credits'];
        calls.add('$src|$tr|$cr');
        return LyricsView.fromSimpleLines(
          [
            (start: 1000, text: 'line-$src', trans: tr == true ? 'tr' : ''),
            (start: 2000, text: 'line2-$cr', trans: ''),
          ],
          sourceName: src,
        );
      };

      // Idle: settings change updates _settings without fetching.
      ctx.settings = {'source': 'qq', 'trans': true, 'credits': false};
      await widget.debugOnSettingsChangedForTest();
      expect(calls, isEmpty);
      expect(widget.debugLoadSeq, 0);

      // Active playback.
      widget.debugSetMedia(title: 'Song', artist: 'Artist', durationMs: 180000);

      // Unrelated key: no re-fetch.
      ctx.settings = {'source': 'qq', 'trans': true, 'credits': false, 'other': 1};
      await widget.debugOnSettingsChangedForTest();
      expect(calls, isEmpty);
      expect(widget.debugLoadSeq, 0);

      // Change source -> re-fetch.
      ctx.settings = {'source': 'netease', 'trans': true, 'credits': false};
      await widget.debugOnSettingsChangedForTest();
      expect(calls, ['netease|true|false']);
      expect(widget.debugView?.sourceName, 'netease');
      expect(widget.debugSongHasTrans, isTrue);

      // Change trans to false -> immediately paints with translation disabled and re-fetches.
      ctx.settings = {'source': 'netease', 'trans': false, 'credits': false};
      await widget.debugOnSettingsChangedForTest();
      expect(calls.last, 'netease|false|false');
      expect(widget.debugSongHasTrans, isFalse);

      // Change credits to true -> re-fetch.
      ctx.settings = {'source': 'netease', 'trans': false, 'credits': true};
      await widget.debugOnSettingsChangedForTest();
      expect(calls.last, 'netease|false|true');
      expect(widget.debugLoadSeq, 3);
    });

    test('concurrent settings changes cancel stale request and discard out-of-order response', () async {
      final ctx = _Context(
        settings: {'source': 'auto', 'trans': true, 'credits': false},
      );
      addTearDown(ctx.unmount);

      final widget = LyricsWidget(ctx);
      widget.debugSetMedia(title: 'Song', artist: 'Artist', durationMs: 180000);

      final c1 = Completer<LyricsView?>();
      final c2 = Completer<LyricsView?>();
      late bool Function() cancel1;
      late bool Function() cancel2;
      var callIdx = 0;

      widget.debugFetcher = (title, artist, durMs, shouldCancel) {
        callIdx++;
        if (callIdx == 1) {
          cancel1 = shouldCancel;
          return c1.future;
        }
        cancel2 = shouldCancel;
        return c2.future;
      };

      ctx.settings = {'source': 'netease', 'trans': true, 'credits': false};
      final f1 = widget.debugOnSettingsChangedForTest();
      expect(cancel1(), isFalse);

      ctx.settings = {'source': 'qq', 'trans': true, 'credits': false};
      final f2 = widget.debugOnSettingsChangedForTest();
      expect(cancel1(), isTrue);
      expect(cancel2(), isFalse);

      // Second request finishes first.
      c2.complete(
        LyricsView.fromSimpleLines(
          const [(start: 1000, text: 'qq-1', trans: ''), (start: 2000, text: 'qq-2', trans: '')],
          sourceName: 'QQ Music',
        ),
      );
      await f2;
      expect(widget.debugView?.sourceName, 'QQ Music');

      // Stale first request finishes later with different data: must be ignored.
      c1.complete(
        LyricsView.fromSimpleLines(
          const [(start: 1000, text: 'ne-1', trans: ''), (start: 2000, text: 'ne-2', trans: '')],
          sourceName: 'Netease',
        ),
      );
      await f1;
      expect(widget.debugView?.sourceName, 'QQ Music');
      expect(widget.debugView?.lines.first.text, 'qq-1');
    });
  });
}

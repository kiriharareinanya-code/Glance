import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:vectra/core/grid.dart';
import 'package:vectra/model/card.dart';
import 'package:vectra/store/store.dart';
import 'package:vectra/widgets/context.dart';

WidgetContext _context() => WidgetContext(
  store: Store('.'),
  card: WidgetCard(
    id: 'timer-test',
    pluginId: 'test',
    x: 0,
    y: 0,
    size: const GridSize(2, 2).toString(),
    z: 0,
  ),
  pluginId: 'test',
  onRequestSize: (_) {},
  onOpenSettings: () {},
  settings: {},
  grid: const GridSize(2, 2),
  size: const Size(200, 200),
);

// Record the real fake-clock timers, so a silent callback alone cannot hide a leak.
T _recordTimers<T>(List<Timer> timers, T Function() body) => runZoned(
  body,
  zoneSpecification: ZoneSpecification(
    createTimer: (self, parent, zone, duration, callback) {
      final timer = parent.createTimer(zone, duration, callback);
      timers.add(timer);
      return timer;
    },
    createPeriodicTimer: (self, parent, zone, duration, callback) {
      final timer = parent.createPeriodicTimer(zone, duration, callback);
      timers.add(timer);
      return timer;
    },
  ),
);

class _HttpClient extends http.BaseClient {
  late Future<http.Response> Function(Uri) respond;
  int requests = 0;

  @override
  Future<http.Response> get(Uri url, {Map<String, String>? headers}) {
    requests++;
    return respond(url);
  }

  @override
  Future<http.Response> post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
  }) => get(url, headers: headers);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      throw UnsupportedError('Tests exercise get/post directly.');
}

void main() {
  late WidgetContext context;
  late List<Timer> timers;

  setUp(() {
    context = _context();
    timers = [];
  });
  tearDown(() {
    context.unmount();
    // Also clean up when an assertion exposes an untracked, uncancelled timer.
    for (final timer in timers) {
      timer.cancel();
    }
  });

  group('widget timers', () {
    testWidgets('timeout fires exactly once and returns distinct IDs', (
      tester,
    ) async {
      var calls = 0;
      final first = _recordTimers(
        timers,
        () => context.timeout(() => calls++, 10),
      );
      await tester.pump(const Duration(milliseconds: 10));
      expect(calls, 1);
      expect(timers.single.isActive, isFalse);
      context.clearTimer(first);
      final second = context.timeout(() => calls++, 10);
      expect(second, isNot(first));
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 2);
    });

    testWidgets('clearTimer cancels a pending timeout', (tester) async {
      var calls = 0;
      final id = _recordTimers(
        timers,
        () => context.timeout(() => calls++, 10),
      );
      context.clearTimer(id);
      expect(timers.single.isActive, isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 0);
    });

    testWidgets('clearTimer stops an interval after its first tick', (
      tester,
    ) async {
      var calls = 0;
      final id = _recordTimers(
        timers,
        () => context.interval(() => calls++, 10),
      );
      await tester.pump(const Duration(milliseconds: 10));
      expect(calls, 1);
      context.clearTimer(id);
      expect(timers.single.isActive, isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 1);
    });

    testWidgets('clearing twice or an unknown ID leaves other timers alone', (
      tester,
    ) async {
      var calls = 0;
      _recordTimers(timers, () {
        final id = context.timeout(() => fail('Cancelled timer fired'), 10);
        context.timeout(() => calls++, 10);
        context.clearTimer(id);
        context.clearTimer(id);
        context.clearTimer('unknown');
      });
      expect(timers.first.isActive, isFalse);
      expect(timers.last.isActive, isTrue);
      await tester.pump(const Duration(milliseconds: 10));
      expect(calls, 1);
    });

    testWidgets('unmount cancels both timer types before notifier disposal', (
      tester,
    ) async {
      _recordTimers(timers, () {
        void callback() {
          fail('Timer accessed an unmounted context');
        }

        context.timeout(callback, 10);
        context.interval(callback, 10);
      });
      context.unmount();
      expect(timers, everyElement(predicate<Timer>((t) => !t.isActive)));
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('unmounted contexts do not create timers', (tester) async {
      context.unmount();
      _recordTimers(timers, () {
        final timeout = context.timeout(() => fail('Late timeout'), 10);
        final interval = context.interval(() => fail('Late interval'), 10);
        expect(timeout, isNot(interval));
        context.clearTimer(timeout);
        context.clearTimer(interval);
      });
      expect(timers, isEmpty);
      context.renderWidget(const SizedBox());
      context.unmount();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('cleanup remains reverse-order and idempotent after errors', (
      tester,
    ) async {
      final calls = <int>[];
      _recordTimers(timers, () {
        context.onCleanup(() => calls.add(1));
        context.onCleanup(() {
          calls.add(2);
          throw StateError('cleanup failure');
        });
        context.onCleanup(() {
          calls.add(3);
          context.unmount();
          context.interval(() => fail('Cleanup interval'), 10);
          context.timeout(() => fail('Cleanup timeout'), 10);
        });
        context.unmount();
        context.unmount();
      });
      expect(calls, [3, 2, 1]);
      expect(timers, isEmpty);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('a ticking callback cannot rearm timers after unmount', (
      tester,
    ) async {
      var calls = 0;
      _recordTimers(timers, () {
        context.interval(() {
          calls++;
          context.unmount();
          context.renderWidget(const SizedBox());
          context.timeout(() => fail('Rearmed timeout'), 10);
          context.interval(() => fail('Rearmed interval'), 10);
        }, 10);
      });
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 1);
      expect(timers, hasLength(1));
      expect(timers.single.isActive, isFalse);
      expect(tester.takeException(), isNull);
    });
  });

  group('HTTP timeout lifecycle', () {
    final client = _HttpClient();

    // The process-wide client is initialized lazily on the first HTTP call.
    Future<Map<String, Object?>> request() => http.runWithClient(
      () => _recordTimers(
        timers,
        () => context.httpGetText('https://example.test/data'),
      ),
      () => client,
    );

    setUp(() {
      client.requests = 0;
      client.respond = (_) async => http.Response('response', 200);
    });

    testWidgets('success cancels the timeout and preserves the response', (
      tester,
    ) async {
      expect(await request(), {'ok': true, 'data': 'response', 'status': 200});
      expect(client.requests, 1);
      expect(timers, hasLength(1));
      expect(timers.single.isActive, isFalse);
    });

    testWidgets('HTTP errors cancel the timeout and preserve error details', (
      tester,
    ) async {
      client.respond = (_) async => http.Response('retry later', 429);
      expect(await request(), {
        'ok': false,
        'error': 'HTTP 429',
        'status': 429,
        'text': 'retry later',
      });
      expect(timers.single.isActive, isFalse);
    });

    testWidgets('asynchronous transport errors cancel the timeout', (
      tester,
    ) async {
      client.respond = (_) async => throw StateError('transport failed');
      expect((await request())['ok'], isFalse);
      expect(timers.single.isActive, isFalse);
      await tester.pump(const Duration(seconds: 16));
      expect(tester.takeException(), isNull);
    });

    testWidgets('synchronous dispatch errors also cancel the timeout', (
      tester,
    ) async {
      client.respond = (_) => throw StateError('dispatch failed');
      expect((await request())['ok'], isFalse);
      expect(timers.single.isActive, isFalse);
      await tester.pump(const Duration(seconds: 16));
      expect(tester.takeException(), isNull);
    });

    testWidgets('the 15-second deadline handles a late transport error', (
      tester,
    ) async {
      final response = Completer<http.Response>();
      client.respond = (_) => response.future;
      var completed = false;
      final pending = request().then((value) {
        completed = true;
        return value;
      });
      await tester.pump(const Duration(seconds: 14));
      expect(completed, isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect((await pending)['ok'], isFalse);
      expect(timers.single.isActive, isFalse);
      response.completeError(StateError('late transport failure'));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'unmount cancels in-flight deadlines and late rearming is inert',
      (tester) async {
        final response = Completer<http.Response>();
        client.respond = (_) => response.future;
        final pending = request().then((value) {
          context.renderWidget(const SizedBox());
          context.interval(() => fail('Late HTTP interval'), 10);
          return value;
        });
        expect(timers.single.isActive, isTrue);
        context.unmount();
        expect(timers.single.isActive, isFalse);
        response.complete(http.Response('late response', 200));
        expect((await pending)['data'], 'late response');
        await tester.pump(const Duration(seconds: 16));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('unmounted HTTP entry points create no request or deadline', (
      tester,
    ) async {
      context.unmount();
      final results = await http.runWithClient(
        () => _recordTimers(
          timers,
          () => Future.wait([
            context.httpGetText('https://example.test/data'),
            context.httpGetJSON('https://example.test/data'),
            context.httpRequest('https://example.test/data', method: 'POST'),
          ]),
        ),
        () => client,
      );
      expect(results, everyElement(containsPair('ok', false)));
      expect(client.requests, 0);
      expect(timers, isEmpty);
    });
  });
}

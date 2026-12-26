import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:feed_video_compat/src/movie_ranges.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const page = 512 * 1024;
  const total = 38 * page + 123;
  late HttpServer server;
  late Uri base;
  late Set<String> origins;
  late Completer<void> stop, blocked, release;
  late List<int> requests;
  late List<String?> validators;
  late HttpClient client;
  late String scenario;
  MovieRanges? active;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.http('127.0.0.1:${server.port}');
    origins = MovieRanges.origins({base});
    client = HttpClient();
    stop = Completer();
    blocked = Completer();
    release = Completer();
    requests = [];
    validators = [];
    active = null;
    scenario = 'normal';
    server.listen((r) async {
      final range = r.headers.value('range')!;
      final parts = range.substring(6).split('-');
      final at = int.parse(parts[0]);
      final last = int.parse(parts[1]).clamp(0, total - 1);
      requests.add(at);
      validators.add(r.headers.value('if-range'));
      final response = r.response;
      try {
        if (scenario == 'pending') {
          if (!blocked.isCompleted) blocked.complete();
          await release.future;
        }
        if (scenario == 'ignored') {
          response.contentLength = total;
          response.add([1]);
          await response.flush();
          await release.future;
          return;
        }
        if (scenario == 'redirect' || scenario == 'denied') {
          response.statusCode = scenario == 'denied' ? 403 : 302;
          response.headers.set('location', '/no');
          await response.close();
          return;
        }
        response.statusCode = 206;
        response.headers.set(
          'etag',
          scenario == 'changed' && at != 0 ? '"v2"' : '"v1"',
        );
        if (scenario == 'no-store') {
          response.headers.set('cache-control', 'private, no-store');
        }
        if (scenario == 'encoded') {
          response.headers.set('content-encoding', 'gzip');
        }
        final first = scenario == 'mismatch' ? at + 1 : at;
        response.headers.set('content-range', 'bytes $first-$last/$total');
        final data = Uint8List(last - at + 1)
          ..fillRange(0, last - at + 1, (at ~/ page) % 256);
        if (at == 0 && scenario != 'manifest') data.setAll(4, 'ftyp'.codeUnits);
        response.add(scenario == 'short' ? data.sublist(0, 50) : data);
        if (scenario == 'excess') response.add([0, 1]);
        await response.close();
      } on IOException {
        // Intentional disconnection when the first response is invalid.
      }
    });
  });
  tearDown(() async {
    if (!stop.isCompleted) stop.complete();
    if (!release.isCompleted) release.complete();
    client.close(force: true);
    active?.close();
    await server.close(force: true);
  });
  Future<MovieRanges> open({int max = total}) async =>
      active = await MovieRanges.open(
        base.resolve('/video.mp4?signature=private'),
        origins,
        max,
        stop.future,
      );
  Future<List<int>> read(String range, {Uri? uri, int status = 206}) async {
    final r = await client.getUrl(uri ?? active!.endpoint);
    r.headers.set('range', range);
    final reply = await r.close();
    expect(reply.statusCode, status);
    return reply.fold<List<int>>([], (b, c) => b..addAll(c));
  }

  Matcher fails(FeedFailure failure) => throwsA(
    isA<FeedPreparationException>().having((e) => e.reason, 'reason', failure),
  );

  test('only configured origins can start an on-demand request', () async {
    final local = LocalVideoCompatibility();
    addTearDown(local.dispose);
    expect(local.usesNetworkWindows(base), isFalse);
    expect(
      await local.openMovieWindows(
        base.resolve('file.mp4'),
        recovery: MovieRecovery.software,
      ),
      isNull,
    );
    for (final invalid in [
      'http://video.test',
      'https://user@video.test',
      'https://video.test/path',
      'https://video.test?x=1',
      'file:///x',
    ]) {
      expect(
        () => LocalVideoCompatibility(rangeOrigins: {Uri.parse(invalid)}),
        throwsArgumentError,
      );
    }
    for (final uri in [
      Uri.parse('https://video.test/movie.mp4'),
      base.resolve('/video.M3U8?key=1'),
      base.resolve('playlist.mpd'),
      base.replace(userInfo: 'user:password'),
      base.replace(fragment: 'frag'),
      base.replace(port: base.port + 1),
    ]) {
      await expectLater(
        MovieRanges.open(uri, origins, total, stop.future),
        fails(FeedFailure.unsupported),
      );
    }
    expect(requests, isEmpty);
  });
  test(
    'a tail probe skips the middle and repeated reads hit the bounded cache',
    () async {
      final movie = await open();
      final args = movie.arguments(probe: true);
      expect(args.join(' '), isNot(contains('private')));
      expect(
        args,
        containsAllInOrder([
          '-protocol_whitelist',
          'http,tcp',
          '-f',
          'mov',
          '-enable_drefs',
          '0',
        ]),
      );
      expect(movie.length, total);
      expect(requests, [0]);
      expect(await read('bytes=4-7'), 'ftyp'.codeUnits);
      expect(
        await read('bytes=${total - 12}-${total + 25}'),
        List.filled(12, 38),
      );
      expect(
        await read('bytes=${total - 12}-${total - 1}'),
        List.filled(12, 38),
      );
      expect(requests, [0, page * 38]);
      expect(validators, [null, '"v1"']);
      expect(movie.received, page + 123);
      expect(await read('bytes=${page - 2}-${page + 2}'), [0, 0, 1, 1, 1]);
      movie.trim();
      await read('bytes=4-7');
      expect(requests, [0, page * 38, page, 0]);
    },
  );
  test('eviction keeps the first page and trailing index available', () async {
    final movie = await open();
    for (final i in [38, for (var k = 1; k <= 31; k++) k]) {
      movie.arguments(probe: true);
      final at = i * page;
      expect(await read('bytes=$at-${at + 1}'), [i, i]);
    }
    final hits = requests.length;
    movie.arguments(probe: true);
    await read('bytes=0-9');
    await read('bytes=${total - 1}-${total - 1}');
    expect(requests.length, hits);
    await read('bytes=$page-${page + 1}');
    expect(requests.length, hits + 1);
  });

  test(
    'a range-enabled controller never calls the complete downloader',
    () async {
      var downloads = 0;
      final adapter = LocalVideoCompatibility(
        rangeOrigins: {base},
        download: (_, _, _, _) async {
          downloads++;
        },
      );
      addTearDown(adapter.dispose);
      expect(
        await adapter.prepare(Uri.parse('https://other.test/v.mp4')),
        isNull,
      );
      expect(downloads, 0);
    },
  );
  test(
    'no arbitrary serving, unbounded reads or oversized local requests',
    () async {
      final movie = await open();
      movie.arguments();
      await read(
        'bytes=0-9',
        uri: movie.endpoint.resolve('/wrong'),
        status: 404,
      );
      await read('bytes=0-', status: 404);
      await read('bytes=123-22', status: 416);
      await read('bytes=0-131072', status: 416);
      await read('bytes=$total-${total + 4}', status: 416);
      expect(requests, [0]);
    },
  );
  test('a new entity cannot be mixed into a running clip', () async {
    final movie = await open();
    movie.arguments(probe: true);
    scenario = 'changed';
    await expectLater(
      read('bytes=$page-${page + 2}'),
      throwsA(isA<IOException>()),
    );
    expect(movie.closed, isTrue);
    expect(movie.failure, FeedFailure.network);
  });
  for (final kind in [
    'ignored',
    'redirect',
    'mismatch',
    'short',
    'excess',
    'no-store',
    'encoded',
    'denied',
    'manifest',
  ]) {
    test('rejects $kind without a full-file retry', () async {
      scenario = kind;
      final reason = kind == 'denied'
          ? FeedFailure.expired
          : kind == 'manifest'
          ? FeedFailure.unsupported
          : FeedFailure.network;
      await expectLater(
        open().timeout(const Duration(seconds: 3)),
        fails(reason),
      );
      expect(requests, [0]);
    });
  }
  test(
    'enforces the window source budget before accepting the first page',
    () async {
      await expectLater(open(max: total - 1), fails(FeedFailure.unsupported));
      expect(requests, [0]);
    },
  );
  test('an in-flight upstream fetch is aborted on cancellation', () async {
    scenario = 'pending';
    final work = expectLater(open(), fails(FeedFailure.network));
    await blocked.future;
    stop.complete();
    await work.timeout(const Duration(seconds: 2));
    expect(requests, [0]);
  });
  test('cancelling a live range stream closes the local reader', () async {
    final movie = await open();
    movie.arguments(probe: true);
    stop.complete();
    await Future<void>.delayed(Duration.zero);
    expect(movie.closed, isTrue);
    await expectLater(read('bytes=0-10'), throwsA(isA<IOException>()));
    expect(requests, [0]);
  });

  test(
    'overlapping reads share a request and a seek skips the middle',
    () async {
      final movie = await open();
      movie.arguments(probe: true);
      final offset = 17 * page;
      final output = await Future.wait([
        read('bytes=$offset-${offset + 4}'),
        read('bytes=${offset + 32}-${offset + 36}'),
      ]);
      expect(output, [List.filled(5, 17), List.filled(5, 17)]);
      expect(requests, [0, offset]);
      expect(movie.received, 2 * page);
    },
  );

  test('clip conversion defaults still protect whole files', () {
    final adapter = LocalVideoCompatibility();
    addTearDown(adapter.dispose);
    expect(adapter.maxSeconds, 45);
    expect(adapter.maxInputBytes, 64 * 1024 * 1024);
    expect(
      () => LocalVideoCompatibility(maxInputBytes: 0),
      throwsArgumentError,
    );
    expect(() => LocalVideoCompatibility(maxSeconds: -1), throwsArgumentError);
  });
}

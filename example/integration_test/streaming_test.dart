import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'support.dart';

/// Real, isolated HTTP transport. No external server, device settings or
/// captured user videos are needed to exercise byte-range playback.
class MediaOrigin {
  MediaOrigin({this.headerDelay = Duration.zero});

  final Duration headerDelay;
  late final HttpServer server;
  final hits = <String, int>{};
  final files = <String, Uint8List>{};
  late Uri base;
  final delayed = Completer<void>();
  bool Function()? allowRetry;

  Future<void> open() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${server.port}/');
    for (final key in [
      'portrait.mp4',
      'square.mp4',
      'segment.ts',
      'cmaf.mpd',
      'cmaf.m3u8',
      'cmaf-init.mp4',
      'cmaf-1.m4s',
      'cmaf-2.m4s',
      'cmaf-3.m4s',
    ]) {
      files[key] = (await rootBundle.load('assets/$key')).buffer.asUint8List();
    }
    files['delayed.mp4'] = files['portrait.mp4']!;
    files['interrupted.mp4'] = files['portrait.mp4']!;
    files['retry.mp4'] = files['square.mp4']!;
    files['stream.m3u8'] = utf8.encode(
      '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:5\n'
      '#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n'
      '#EXTINF:4.0,\nsegment.ts\n#EXT-X-ENDLIST\n',
    );
    server.listen(_respond);
  }

  Future<void> _respond(HttpRequest request) async {
    final key = request.uri.pathSegments.last;
    hits[key] = (hits[key] ?? 0) + 1;
    final response = request.response;
    try {
      if (headerDelay > Duration.zero) {
        await Future<void>.delayed(headerDelay);
      }
      if (key == 'delayed.mp4') await delayed.future;
      final bytes = files[key];
      if (key == 'retry.mp4' && allowRetry?.call() != true) {
        response.statusCode = 503;
        response.contentLength = 0;
      } else if (bytes == null) {
        response.statusCode = key == 'expired.mp4' ? 403 : 404;
        response.contentLength = 0;
      } else {
        response.headers.set('Content-Type', switch (key) {
          String path when path.endsWith('.m3u8') =>
            'application/vnd.apple.mpegurl',
          'cmaf.mpd' => 'application/dash+xml',
          'cmaf-1.m4s' || 'cmaf-2.m4s' || 'cmaf-3.m4s' => 'video/iso.segment',
          'segment.ts' || 'controls-low.ts' => 'video/mp2t',
          _ => 'video/mp4',
        });
        response.headers.set('Accept-Ranges', 'bytes');
        var start = 0;
        var end = bytes.length - 1;
        final range = request.headers.value('range');
        if (range != null && range.startsWith('bytes=')) {
          final parts = range.substring(6).split('-');
          start = int.tryParse(parts.first) ?? 0;
          end = (int.tryParse(parts.last) ?? end).clamp(0, end);
          if (start > end) {
            response.statusCode = 416;
            response.headers.set('Content-Range', 'bytes */${bytes.length}');
            await response.close();
            return;
          }
          response.statusCode = 206;
          response.headers.set(
            'Content-Range',
            'bytes $start-$end/${bytes.length}',
          );
        }
        response.contentLength = end - start + 1;
        if (request.method != 'HEAD') {
          // Restrict every range to the same prefix until the test permits
          // recovery. A new range request cannot bypass the network stall.
          final cut = bytes.length ~/ 2;
          if (key == 'interrupted.mp4' && end >= cut && !delayed.isCompleted) {
            if (start < cut) {
              response.add(Uint8List.sublistView(bytes, start, cut));
              await response.flush();
              start = cut;
            }
            await delayed.future;
          }
          response.add(Uint8List.sublistView(bytes, start, end + 1));
        }
      }
      await response.close();
    } on IOException {
      // A seek, page change or range probe may close a client mid-transfer.
    }
  }

  FeedVideo clip(String name) => FeedVideo(id: name, uri: base.resolve(name));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('range-enabled feeds keep native AVC playback and seeking', (
    tester,
  ) async {
    final origin = MediaOrigin();
    await origin.open();
    addTearDown(() => origin.server.close(force: true));
    final adapter = LocalVideoCompatibility(rangeOrigins: {origin.base});
    final player = FeedPlayerController(
      videos: [origin.clip('portrait.mp4')],
      compatibility: adapter,
      loop: false,
    )..setVolume(.001);
    addTearDown(player.dispose);
    await tester.pumpWidget(surface(player));
    player.select(0);
    await moving(tester, player, 0);
    player.seekTo(const Duration(milliseconds: 2100));
    await waitFor(
      tester,
      player,
      (s) => s.hasFrame && s.position.inMilliseconds >= 2200,
    );
    await waitFor(tester, player, (s) => s.phase == FeedPhase.ended);
    expect(player.value.attempts, 1);
    expect(player.value.usedAlternative, isFalse);
    expect(adapter.networkBytes, 0);
    expect(adapter.softwareWindows, 0);
    logCase('RANGE_NATIVE', describe(player.value));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('DASH and an HLS alternative share the same fragmented MP4', (
    tester,
  ) async {
    final origin = MediaOrigin();
    await origin.open();
    addTearDown(() => origin.server.close(force: true));
    final p = FeedPlayerController(
      videos: [
        FeedVideo(
          id: 'cmaf',
          uri: origin.base.resolve('cmaf.mpd'),
          alternative: origin.base.resolve('cmaf.m3u8'),
        ),
      ],
      muted: true,
      loop: false,
    );
    addTearDown(p.dispose);
    await tester.pumpWidget(surface(p));
    p.select(0);
    await moving(tester, p, 0);
    await waitFor(tester, p, (s) => s.phase == FeedPhase.ended);
    expect(p.value.width, 640);
    expect(p.value.height, 360);
    expect(p.value.renderedFrames, greaterThanOrEqualTo(81));
    expect(p.value.usedAlternative, Platform.isIOS);
    expect(
      origin.hits.keys,
      containsAll(['cmaf-init.mp4', 'cmaf-1.m4s', 'cmaf-2.m4s', 'cmaf-3.m4s']),
    );
    logCase('CMAF', {
      ...describe(p.value),
      'alternative': p.value.usedAlternative,
      'hits': origin.hits,
    });
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'swiping away from an unresponsive origin permits immediate local playback',
    (tester) async {
      final origin = MediaOrigin();
      await origin.open();
      addTearDown(() {
        if (!origin.delayed.isCompleted) origin.delayed.complete();
        return origin.server.close(force: true);
      });
      final p = FeedPlayerController(
        videos: [
          origin.clip('delayed.mp4'),
          FeedVideo.asset('local', 'assets/square.mp4'),
        ],
        muted: true,
      );
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      p.select(0);
      await waitFor(tester, p, (_) => origin.hits.containsKey('delayed.mp4'));
      p.settle(1);
      await moving(tester, p, 1);
      expect(origin.delayed.isCompleted, isFalse);
      origin.delayed.complete();
      await tester.pump(const Duration(milliseconds: 700));
      expect(p.value.id, 'local');
      expect(p.value.width, 400);
      expect(p.value.isPlaying, isTrue);
      logCase('SLOW_SKIP', describe(p.value));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a temporary server failure gets one fresh player attempt', (
    tester,
  ) async {
    final origin = MediaOrigin();
    await origin.open();
    addTearDown(() => origin.server.close(force: true));
    final p = FeedPlayerController(
      videos: [origin.clip('retry.mp4')],
      muted: true,
    );
    addTearDown(p.dispose);
    origin.allowRetry = () => p.value.attempts == 2;
    await tester.pumpWidget(surface(p));
    p.select(0);
    await waitFor(
      tester,
      p,
      (s) => s.isPlaying && s.hasFrame && s.renderedFrames >= 3,
      timeoutMs: 30000,
    );
    expect(p.value.attempts, 2);
    expect(p.value.playerCount, 1);
    logCase('RETRY', {...describe(p.value), 'hits': origin.hits});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'progressive prefetch, reverse, HLS, loop and expired-source recovery',
    (tester) async {
      final origin = MediaOrigin();
      await origin.open();
      addTearDown(() => origin.server.close(force: true));
      var refreshes = 0;
      final p = FeedPlayerController(
        videos: [
          origin.clip('portrait.mp4'),
          origin.clip('square.mp4'),
          origin.clip('stream.m3u8'),
          origin.clip('expired.mp4'),
        ],
        refreshSource: (item) async {
          refreshes++;
          return origin.base.resolve('square.mp4');
        },
        muted: true,
        policy: DecoderPolicy.single,
      );
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      await waitFor(tester, p, (s) => s.preloaded.contains('square.mp4'));
      final count = origin.hits['square.mp4'];
      expect(count, greaterThan(0));
      p.settle(1);
      await moving(tester, p, 1);
      logCase('HTTP', {...describe(p.value), 'hits': origin.hits});
      expect(p.value.cacheHit, isTrue);
      expect(p.value.width, 400);
      p.seekTo(const Duration(milliseconds: 2700));
      await waitFor(tester, p, (s) => s.position.inMilliseconds >= 2650);
      await waitFor(
        tester,
        p,
        (s) => s.position.inMilliseconds < 1400 && s.isPlaying,
      );
      await waitFor(tester, p, (s) => s.preloaded.contains('portrait.mp4'));
      p.settle(0);
      await moving(tester, p, 0);
      expect(p.value.width, 270);
      p.settle(2);
      await moving(tester, p, 2);
      expect(origin.hits['segment.ts'], greaterThan(0));
      logCase('HLS', describe(p.value));
      p.settle(3);
      await moving(tester, p, 3);
      expect(refreshes, 1);
      expect(p.value.width, 400);
      logCase('REFRESH', {...describe(p.value), 'hits': origin.hits});
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

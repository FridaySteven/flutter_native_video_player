import 'dart:io';

import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'pixel_support.dart';
import 'support.dart';

/// Launched by tool/test_range_playback.py. The HTTP portion finishes before
/// the local input is staged. A successful audio clock alone cannot pass.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const endpoint = String.fromEnvironment('RANGE_TEST');
  const name = String.fromEnvironment('MOVIE');
  const exercise = String.fromEnvironment('EXERCISE', defaultValue: 'all');
  testWidgets(
    'bounded local and network recovery in a feed',
    (tester) async {
      final source = Uri.parse(endpoint);
      expect(source.host, '127.0.0.1');
      final adapter = LocalVideoCompatibility(
        rangeOrigins: {Uri.parse(source.origin)},
      );
      final player = FeedPlayerController(
        videos: [
          FeedVideo(id: 'network', uri: source),
          FeedVideo.asset('next', 'assets/portrait.mp4'),
        ],
        compatibility: adapter,
        loop: false,
      )..setVolume(.001);
      addTearDown(player.dispose);
      final key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: RepaintBoundary(
              key: key,
              child: SizedBox(
                width: 180,
                height: 320,
                child: ValueListenableBuilder(
                  valueListenable: player,
                  builder: (_, s, _) => NativeVideoSurface(
                    controller: player,
                    videoId: s.id ?? '',
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      Future<void> play(String id, Uri uri, {bool seek = false}) async {
        player.replaceVideos([
          FeedVideo(id: id, uri: uri),
          FeedVideo.asset('next', 'assets/portrait.mp4'),
        ]);
        final timer = Stopwatch()..start();
        var stalls = 0, tick = 0;
        var started = false, buffering = false;
        int? first;
        void track() {
          final s = player.value;
          if (s.id != id) return;
          if (first == null && s.hasFrame) {
            first = timer.elapsedMilliseconds;
            logCase('RANGE_FIRST', {
              ...describe(s),
              'ms': first,
              'bytes': adapter.networkBytes,
              'windows': adapter.softwareWindows,
              'software': player.isStreamingSoftware,
              'toneMapped': adapter.toneMapped,
            });
          }
          if (s.hasFrame && s.position.inMilliseconds > 100 && s.isPlaying) {
            started = true;
          }
          if (started &&
              !buffering &&
              s.phase == FeedPhase.buffering &&
              !seek) {
            stalls++;
            logCase('RANGE_STALL', {
              ...describe(s),
              'windows': adapter.softwareWindows,
              'bytes': adapter.networkBytes,
            });
          }
          buffering = s.phase == FeedPhase.buffering;
          if (s.position.inSeconds >= tick + 10) {
            tick = s.position.inSeconds;
            logCase('RANGE_PROGRESS', {
              ...describe(s),
              'elapsed': timer.elapsedMilliseconds,
              'bytes': adapter.networkBytes,
              'windows': adapter.softwareWindows,
              'stalls': stalls,
            });
          }
        }

        player.addListener(track);
        player.settle(0);
        await waitFor(
          tester,
          player,
          (s) =>
              s.id == id &&
              s.hasFrame &&
              s.isPlaying &&
              s.renderedFrames > 4 &&
              s.position.inMilliseconds >= 100,
          timeoutMs: 25000,
        );
        final start = player.value;
        expect(start.audioSelected, isTrue);
        expect(start.playerCount, 1);
        expect(adapter.cached(uri), isNull);
        if (Platform.isAndroid) {
          expect(player.isStreamingSoftware, isTrue);
          expect(adapter.softwareWindows, greaterThan(0));
          if (uri.scheme != 'file') {
            expect(adapter.networkBytes, greaterThan(0));
          }
        }
        final image = await capture(key);
        await tester.pump(const Duration(milliseconds: 600));
        final next = await capture(key);
        final pixels = changedPixels(
          image,
          next,
          Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        );
        logCase('RANGE_PICTURE', {'id': id, 'changed': pixels});
        expect(pixels, greaterThan(16));
        final duration = start.duration.inMilliseconds;
        if (seek) {
          final target = (duration * .72).round();
          final before = player.value.renderedFrames;
          player.seekTo(Duration(milliseconds: target));
          await waitFor(
            tester,
            player,
            (s) =>
                s.position.inMilliseconds >= target + 200 &&
                s.hasFrame &&
                s.renderedFrames > before + 3 &&
                s.isPlaying,
            timeoutMs: 15000,
          );
          logCase('RANGE_SEEK', {
            ...describe(player.value),
            'target': target,
            'bytes': adapter.networkBytes,
            'windows': adapter.softwareWindows,
          });
        } else {
          await waitFor(
            tester,
            player,
            (s) => s.phase == FeedPhase.ended,
            timeoutMs: duration + 25000,
          );
          final s = player.value;
          final wall = timer.elapsedMilliseconds - first!;
          logCase('RANGE_END', {
            ...describe(s),
            'elapsed': wall,
            'duration': duration,
            'stalls': stalls,
            'windows': adapter.softwareWindows,
            'bytes': adapter.networkBytes,
            'software': player.isStreamingSoftware,
          });
          expect(s.hasFrame, isTrue);
          expect(s.attempts, start.attempts);
          expect(s.audioSelected, isTrue);
          expect(
            s.position.inMilliseconds,
            greaterThanOrEqualTo(duration - 200),
          );
          expect(stalls, 0);
          expect((wall - duration).abs(), lessThan(duration * .15 + 120));
          if (player.isStreamingSoftware) {
            expect(
              s.renderedFrames,
              greaterThanOrEqualTo(
                (adapter.softwareFps! * duration * .90 / 1000).floor(),
              ),
            );
          }
        }
        player.removeListener(track);
        player.settle(1);
        await moving(tester, player, 1);
        expect(adapter.softwareWindows, 0);
        expect(adapter.networkBytes, 0);
        expect(adapter.cached(uri), isNull);
        logCase('RANGE_RELEASE', {'id': id});
      }

      if (exercise == 'all' || exercise == 'network') {
        await play('network', source);
      }
      if (exercise == 'all' || exercise == 'seek') {
        await play('seek', source.replace(query: 'seek=1'), seek: true);
      }
      if (Platform.isAndroid && (exercise == 'all' || exercise == 'guards')) {
        for (final action in ['cancel', 'ignore']) {
          final uri = source.replace(query: action);
          player.replaceVideos([
            FeedVideo(id: action, uri: uri),
            FeedVideo.asset('next', 'assets/portrait.mp4'),
          ]);
          player.settle(0);
          if (action == 'cancel') {
            await waitFor(
              tester,
              player,
              (_) => player.preparation.value != null,
              timeoutMs: 12000,
            );
            await tester.pump(const Duration(milliseconds: 250));
          } else {
            await waitFor(
              tester,
              player,
              (s) => s.failure != null,
              timeoutMs: 30000,
            );
            expect(player.value.hasFrame, isFalse);
            expect(player.value.failure, FeedFailure.network);
          }
          logCase('RANGE_GUARD', describe(player.value));
          player.settle(1);
          await moving(tester, player, 1);
          await tester.pump(const Duration(milliseconds: 500));
          expect(player.value.id, 'next');
          expect(player.value.hasFrame, isTrue);
          expect(player.preparation.value, isNull);
          expect(adapter.cached(uri), isNull);
          expect(adapter.softwareWindows, 0);
        }
      }
      if (exercise == 'all' || exercise == 'local') {
        final folder = await Directory.systemTemp.createTemp('player-lab-');
        addTearDown(() => folder.delete(recursive: true));
        logCase('STAGE', {
          'name': folder.uri.pathSegments.where((s) => s.isNotEmpty).last,
        });
        final ready = File('${folder.path}/ready');
        final clock = Stopwatch()..start();
        while (!ready.existsSync()) {
          expect(clock.elapsed.inSeconds, lessThan(150));
          await tester.pump(const Duration(milliseconds: 100));
        }
        final file = File('${folder.path}/$name');
        final stat = file.statSync();
        await play('local', file.uri);
        expect(file.statSync().size, stat.size);
        expect(file.statSync().modified, stat.modified);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: endpoint.isEmpty,
    timeout: const Timeout(Duration(minutes: 12)),
  );
}

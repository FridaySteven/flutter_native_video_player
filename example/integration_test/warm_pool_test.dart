import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_native_video_player_example/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'pixel_support.dart';
import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('adaptive admission, warm promotion and reverse-frame reuse', (
    tester,
  ) async {
    const requireWarm = bool.fromEnvironment('REQUIRE_STANDBY');
    final p = FeedPlayerController(videos: demoVideos(3), muted: true);
    addTearDown(p.dispose);
    final textures = <int>{};
    var peak = 0;
    p.addListener(() {
      if (p.value.playerCount > peak) peak = p.value.playerCount;
      final texture = p.value.textureId;
      if (texture != null) textures.add(texture);
    });
    await tester.pumpWidget(surface(p));
    p.select(0);
    await moving(tester, p, 0);
    await waitFor(tester, p, (s) => s.preloaded.contains('clip-1'));
    final timer = Stopwatch()..start();
    while (p.value.preparedId == null && timer.elapsedMilliseconds < 3500) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    logCase('ADMISSION', describe(p.value));
    if (p.value.preparedId == null) {
      expect(peak, lessThanOrEqualTo(2));
      expect(p.value.playerCount, 1);
      expect(
        requireWarm,
        isFalse,
        reason: 'The native hardware or resource checks declined standby',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      return;
    }

    final original = p.value.textureId;
    final prepared = p.preview.value!;
    expect(prepared.id, 'clip-1');
    expect(prepared.width, 640);
    expect(prepared.textureId, isNot(original));
    p.select(1, scrolling: true);
    expect(p.outgoing.value?.textureId, original);
    expect(p.preview.value?.textureId, prepared.textureId);
    expect(p.surface.value, isNull);
    p.settle(1);
    expect(p.outgoing.value, isNull);
    await waitFor(tester, p, (s) => s.hasFrame && s.index == 1);
    expect(p.value.textureId, prepared.textureId);
    expect(p.value.warmHit, isTrue);
    expect(p.preview.value?.id, 'clip-0');
    expect(p.preview.value?.textureId, original);

    // After the reverse window the parked player is repurposed for page 2.
    await waitFor(tester, p, (s) => s.preparedId == 'clip-2');
    expect(p.preview.value?.id, 'clip-2');
    expect(p.preview.value?.textureId, original);
    expect(p.preview.value?.width, 400);
    final times = <int>[];
    for (var i = 0; i < 100; i++) {
      final target = i.isEven ? 2 : 1;
      expect(p.preview.value?.id, 'clip-$target', reason: 'reverse $i');
      p.select(target, scrolling: true);
      p.settle(target);
      await waitFor(tester, p, (s) => s.index == target && s.hasFrame);
      expect(p.value.width, target == 1 ? 640 : 400);
      expect(p.value.warmHit, isTrue, reason: 'reverse $i');
      expect(p.value.playerCount, 2);
      expect(p.value.attempts, 1);
      times.add(p.value.firstFrame!.inMilliseconds);
    }
    times.sort();
    expect(peak, 2);
    expect(textures, hasLength(2));
    logCase('POOL', {
      'commits': times.length,
      'peak': peak,
      'textures': textures.length,
      'p50': times[49],
      'p95': times[94],
      'max': times.last,
    });
    await moving(tester, p, 1);
    final activeTexture = p.value.textureId;
    p.pause();
    await waitFor(
      tester,
      p,
      (s) => s.phase == FeedPhase.paused && s.playerCount == 1,
    );
    expect(p.preview.value, isNull);
    final jpeg = await p.thumbnailAt(const Duration(milliseconds: 250));
    expect(jpeg?.take(2), [255, 216]);
    expect(p.value.playerCount, 1);
    p.play();
    // The last reversal moved from 2 to 1. Once the parked frame is
    // released, prepare the next clip in that direction.
    await waitFor(tester, p, (s) => s.isPlaying && s.preparedId == 'clip-0');
    expect(p.value.textureId, activeTexture);
    expect(p.value.playerCount, 2);
    logCase('WARM_AFTER_PREVIEW', describe(p.value));
    p.setLooping(false);
    p.seekTo(p.value.duration - const Duration(milliseconds: 600));
    await waitFor(
      tester,
      p,
      (s) => s.phase == FeedPhase.ended && s.playerCount == 1,
    );
    expect(p.replay(), isTrue);
    await waitFor(tester, p, (s) => s.isPlaying && s.preparedId == 'clip-0');
    expect(p.value.textureId, activeTexture);
    expect(p.value.playerCount, 2);
    expect(p.value.attempts, 1);
    logCase('WARM_AFTER_REPLAY', describe(p.value));
    p.trimMemory();
    await waitFor(tester, p, (s) => s.playerCount == 1 && s.preparedId == null);
    expect(p.preview.value, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  if (const bool.fromEnvironment('REQUIRE_STANDBY')) {
    testWidgets('resume reuses only the original parked picture', (t) async {
      final p = FeedPlayerController(
        videos: demoVideos(2),
        muted: true,
        resumeOnReturn: true,
      );
      addTearDown(p.dispose);
      await t.pumpWidget(surface(p));
      p.select(0);
      await waitFor(
        t,
        p,
        (s) => s.preparedId == 'clip-1' && s.position.inMilliseconds >= 600,
      );
      final before = p.value;
      p.holdForScroll();
      p.settle(1);
      await waitFor(t, p, (s) => s.hasFrame && s.preparedId == 'clip-0');
      // A host may finish resolving the next source after promotion. This
      // must not evict the reverse picture while it is still in the window.
      p.replaceVideos(demoVideos(3));
      p.holdForScroll();
      p.settle(0);
      await waitFor(t, p, (s) => s.hasFrame && s.index == 0);
      final reused = p.value;
      expect(reused.warmHit, isTrue);
      expect(reused.textureId, before.textureId);
      expect(reused.position, greaterThanOrEqualTo(before.position));
      expect(reused.playerCount, 2);
      expect(reused.attempts, 1);
      p.replaceVideos(demoVideos(2));

      // Drop the parked slot. Its replacement has the right ID, but the
      // opening picture at zero cannot satisfy the saved position.
      p.settle(1);
      await moving(t, p, 1);
      p.pause();
      await waitFor(
        t,
        p,
        (s) => s.playerCount == 1 && s.phase == FeedPhase.paused,
      );
      p.play();
      await waitFor(t, p, (s) => s.preparedId == 'clip-0');
      final replacement = p.preview.value!.textureId;
      p.settle(0);
      await waitFor(t, p, (s) => s.hasFrame && s.index == 0);
      expect(p.value.warmHit, isFalse);
      expect(p.value.textureId, isNot(replacement));
      expect(p.value.position.inMilliseconds, greaterThanOrEqualTo(570));
      expect(p.value.attempts, 1);
      logCase('RESUME_PARKED', {
        'before': before.position.inMilliseconds,
        'retained': reused.position.inMilliseconds,
        'restored': p.value.position.inMilliseconds,
        'firstMs': reused.firstFrame!.inMilliseconds,
      });
      await t.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'the outgoing and prepared textures stay painted during a drag',
      (tester) async {
        final player = FeedPlayerController(
          videos: [
            FeedVideo.asset('red', 'assets/check-red.mp4'),
            FeedVideo.asset('blue', 'assets/check-blue.mp4'),
          ],
          muted: true,
        );
        addTearDown(player.dispose);
        final boundary = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            home: Center(
              child: RepaintBoundary(
                key: boundary,
                child: SizedBox(
                  width: 240,
                  height: 120,
                  child: Row(
                    children: [
                      for (final video in player.videos)
                        Expanded(
                          child: NativeVideoSurface(
                            controller: player,
                            videoId: video.id,
                            placeholder: const ColoredBox(
                              color: Color(0xff00ff00),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        player.select(0);
        await waitFor(
          tester,
          player,
          (s) => s.hasFrame && s.preparedId == 'blue',
        );
        final original = player.value.textureId;
        final next = player.preview.value!.textureId;
        expect(original, isNot(next));
        player.select(1, scrolling: true);
        await tester.pump();
        expect(player.value.phase, FeedPhase.selecting);
        expect(player.outgoing.value?.textureId, original);
        expect(player.preview.value?.textureId, next);
        expect(find.byType(Texture), findsNWidgets(2));
        final image = await capture(boundary);
        List<int> pixel(int x) {
          final offset = 4 * (image.width * (image.height ~/ 2) + x);
          return List.generate(3, (c) => image.rgba.getUint8(offset + c));
        }

        final left = pixel(image.width ~/ 4);
        final right = pixel(3 * image.width ~/ 4);
        expect(left.first, greaterThan(180));
        expect(left.skip(1), everyElement(lessThan(65)));
        expect(right.last, greaterThan(180));
        expect(right.take(2), everyElement(lessThan(65)));
        player.settle(1);
        await moving(tester, player, 1);
        expect(player.outgoing.value, isNull);
        expect(player.value.textureId, next);
        expect(player.value.warmHit, isTrue);
        logCase('DRAG_PIXELS', {
          'red': left,
          'blue': right,
          'players': player.value.playerCount,
        });
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('forward preparation recycles both slots with audio enabled', (
      tester,
    ) async {
      final p = FeedPlayerController(videos: demoVideos(31))..setVolume(0.001);
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      final ids = <int>{};
      final start = Stopwatch()..start();
      final switchTimes = <int>[];
      final prepareTimes = <int>[];
      p.select(0);
      await moving(tester, p, 0);
      ids.add(p.value.textureId!);
      for (int page = 1; page <= 30; page++) {
        await waitFor(
          tester,
          p,
          (s) => s.preparedId == 'clip-$page',
          timeoutMs: 5000,
        );
        prepareTimes.add(start.elapsedMilliseconds);
        final next = p.preview.value!;
        expect(next.id, 'clip-$page');
        expect(next.width, [270, 640, 400][page % 3]);
        start.reset();
        p.settle(page);
        await moving(tester, p, page);
        expect(p.value.warmHit, isTrue);
        expect(p.value.textureId, next.textureId);
        expect(p.value.playerCount, 2);
        expect(p.value.attempts, 1);
        if (page % 3 != 1) {
          await waitFor(tester, p, (s) => s.audioSelected == true);
        }
        ids.add(p.value.textureId!);
        switchTimes.add(p.value.firstFrame!.inMilliseconds);
      }
      prepareTimes.sort();
      switchTimes.sort();
      expect(ids, hasLength(2));
      logCase('READY_FORWARD', {
        'commits': switchTimes.length,
        'textures': ids.length,
        'p50': switchTimes[14],
        'p95': switchTimes[28],
        'max': switchTimes.last,
        'readyMedian': prepareTimes[14],
        'readyP95': prepareTimes[28],
      });
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}

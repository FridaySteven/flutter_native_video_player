import 'dart:io' show ProcessInfo;
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_native_video_player_example/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'consecutive forward and back native frame handoffs',
    (tester) async {
      const count = int.fromEnvironment('COUNT', defaultValue: 1000);
      const waitForPreload = bool.fromEnvironment('WAIT_PRELOAD');
      const audio = bool.fromEnvironment('AUDIO_TRACK');
      expect(count, greaterThan(0));
      final p = FeedPlayerController(videos: demoVideos(31), muted: true);
      if (audio) p.setVolume(0.001);
      addTearDown(p.dispose);
      final samples = <int>[];
      var peak = 0;
      var hits = 0;
      var reopens = 0;
      var maxNearby = 0;
      var warm = 0;
      var audioSelections = 0;
      var delayedAudio = 0;
      final audioLag = Stopwatch();
      final audioLagsMs = <int>[];
      int? awaitingAudio;
      p.addListener(() {
        peak = math.max(peak, p.value.playerCount);
        maxNearby = math.max(maxNearby, p.value.preloaded.length);
        // Measure from the picture notification to the first matching audio
        // track notification. Polling would add up to a pump interval.
        final s = p.value;
        if (s.index == awaitingAudio && s.hasFrame) {
          if (!audioLag.isRunning) audioLag.start();
          if (s.audioSelected == true) {
            audioLag.stop();
            audioLagsMs.add(audioLag.elapsedMilliseconds);
            awaitingAudio = null;
          }
        }
      });
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      for (var step = 1; step <= count; step++) {
        final page = 30 - ((step % 60) - 30).abs();
        if (waitForPreload) {
          await waitFor(tester, p, (s) => s.preloaded.contains('clip-$page'));
        }
        if (audio && page % 3 != 1) {
          awaitingAudio = page;
          audioLag.reset();
        }
        p.settle(page);
        final elapsed = Stopwatch()..start();
        while (!p.value.hasFrame &&
            p.value.failure == null &&
            elapsed.elapsedMilliseconds < 10000) {
          await tester.pump(const Duration(milliseconds: 12));
        }
        final s = p.value;
        expect(s.hasFrame, isTrue, reason: 'commit $step ${describe(s)}');
        expect(s.id, 'clip-$page');
        expect(s.width, [270, 640, 400][page % 3]);
        expect(s.height, [480, 360, 400][page % 3]);
        expect(s.playerCount, inInclusiveRange(1, 2));
        expect(s.preloaded.length, lessThanOrEqualTo(3));
        samples.add(s.firstFrame!.inMilliseconds);
        if (s.cacheHit) hits++;
        if (s.warmHit) warm++;
        // A promoted standby is initially muted. Keep the first-frame
        // timing above, then check the actual track after activation.
        if (audio && s.audioSelected != (page % 3 != 1)) {
          delayedAudio++;
          logCase('AUDIO_PENDING', {'step': step, ...describe(s)});
          await waitFor(
            tester,
            p,
            (v) =>
                v.hasFrame &&
                v.id == s.id &&
                v.audioSelected == (page % 3 != 1),
            timeoutMs: 1000,
          );
          expect(p.value.attempts, s.attempts);
          expect(p.value.textureId, s.textureId);
        }
        expect(awaitingAudio, isNull, reason: 'audio selection at step $step');
        if (p.value.audioSelected == true) audioSelections++;
        if (s.attempts > 1) reopens++;
        if (step % 50 == 0 || step == count) {
          await moving(tester, p, page);
          logCase('ENDURANCE', {
            'step': step,
            'peak': peak,
            'ms': samples.last,
            'retries': reopens,
            'rssBytes': ProcessInfo.currentRss,
          });
        }
      }
      samples.sort();
      audioLagsMs.sort();
      if (audio) expect(audioLagsMs, hasLength(audioSelections));
      logCase(waitForPreload ? 'PRELOAD_SUMMARY' : 'ENDURANCE_SUMMARY', {
        'commits': samples.length,
        'peak': peak,
        'maxNearby': maxNearby,
        'p50': samples[samples.length ~/ 2],
        'p95': samples[(samples.length * 0.95).ceil() - 1],
        'p99': samples[(samples.length * 0.99).ceil() - 1],
        'max': samples.last,
        'preloaded': hits,
        'warm': warm,
        'audioSelections': audioSelections,
        'delayedAudio': delayedAudio,
        if (audioLagsMs.isNotEmpty) ...{
          'audioLagP95': audioLagsMs[(audioLagsMs.length * 0.95).ceil() - 1],
          'audioLagMax': audioLagsMs.last,
        },
        'retries': reopens,
      });
      expect(peak, inInclusiveRange(1, 2));
      expect(maxNearby, lessThanOrEqualTo(3));
      expect(reopens, 0);
      if (waitForPreload) expect(hits, count);
      if (audio) expect(audioSelections, greaterThan(0));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 45)),
  );
}

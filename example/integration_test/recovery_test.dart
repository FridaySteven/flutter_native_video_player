import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'streaming_test.dart' show MediaOrigin;
import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'a silent HTTP connection times out and recovers on one fresh attempt',
    (tester) async {
      final origin = MediaOrigin();
      await origin.open();
      addTearDown(() {
        if (!origin.delayed.isCompleted) origin.delayed.complete();
        return origin.server.close(force: true);
      });
      final p = FeedPlayerController(
        videos: [origin.clip('delayed.mp4')],
        muted: true,
      );
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      final watch = Stopwatch()..start();
      p.select(0);
      await waitFor(tester, p, (s) => s.attempts == 2, timeoutMs: 36000);
      expect(p.value.hasFrame, isFalse);
      final before = watch.elapsedMilliseconds;
      origin.delayed.complete();
      await moving(tester, p, 0);
      expect(p.value.attempts, 2);
      expect(p.value.playerCount, 1);
      expect(p.value.width, 270);
      logCase('TIMEOUT_RECOVERED', {
        ...describe(p.value),
        'retryAfterMs': before,
        'hits': origin.hits,
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  testWidgets(
    'a stalled MP4 resumes at the last visible position after a fresh attempt',
    (tester) async {
      final origin = MediaOrigin();
      await origin.open();
      addTearDown(() {
        if (!origin.delayed.isCompleted) origin.delayed.complete();
        return origin.server.close(force: true);
      });
      final p = FeedPlayerController(
        videos: [origin.clip('interrupted.mp4')],
        loop: false,
      )..setVolume(0.001);
      addTearDown(p.dispose);
      var savedMs = 0;
      var frames = 0;
      int? resumedMs;
      p.addListener(() {
        final state = p.value;
        if (!state.hasFrame) return;
        if (state.attempts == 1 && state.renderedFrames > frames) {
          frames = state.renderedFrames;
          savedMs = state.position.inMilliseconds;
        }
        if (state.attempts == 2) resumedMs ??= state.position.inMilliseconds;
      });
      await tester.pumpWidget(surface(p));
      final watch = Stopwatch()..start();
      p.select(0);
      await moving(tester, p, 0);
      expect(p.value.attempts, 1);
      await waitFor(tester, p, (s) => s.attempts == 2, timeoutMs: 36000);
      final retriedMs = watch.elapsedMilliseconds;
      expect(retriedMs, lessThan(12000), reason: 'missed early rebuffer retry');
      expect(savedMs, inInclusiveRange(600, 3100));
      expect(frames, greaterThan(10));
      expect(p.value.hasFrame, isFalse);
      origin.delayed.complete();
      await moving(tester, p, 0);
      expect(resumedMs, closeTo(savedMs, 350));
      await waitFor(tester, p, (s) => s.phase == FeedPhase.ended);
      expect(p.value.attempts, 2);
      expect(p.value.position.inMilliseconds, greaterThan(3800));
      expect(p.value.audioSelected, isTrue);
      logCase('MIDSTREAM_RECOVERED', {
        ...describe(p.value),
        'savedMs': savedMs,
        'resumedMs': resumedMs,
        'framesBefore': frames,
        'retriedMs': retriedMs,
        'requests': origin.hits['interrupted.mp4'],
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  testWidgets(
    'moving audio cannot mask a stopped picture or poison the next video',
    (tester) async {
      final p = FeedPlayerController(
        videos: [
          FeedVideo.asset('frozen', 'assets/stopped-picture.mp4'),
          FeedVideo.asset('next', 'assets/square.mp4'),
        ],
        loop: false,
        policy: DecoderPolicy.single,
      )..setVolume(0.001);
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      await waitFor(tester, p, (s) => s.position.inMilliseconds > 2600);
      final waiting = p.value;
      expect(waiting.audioSelected, isTrue);
      expect(waiting.renderedFrames, inInclusiveRange(3, 32));
      logCase('STOPPED_PICTURE', describe(waiting));
      await waitFor(tester, p, (s) => s.failure != null, timeoutMs: 30000);
      expect(p.value.attempts, 2);
      expect(
        p.value.failure,
        anyOf(FeedFailure.stalled, FeedFailure.rendering),
      );
      expect(p.value.hasFrame, isFalse);
      expect(p.value.playerCount, 0);
      logCase('STOPPED_LIMIT', describe(p.value));
      p.settle(1);
      await moving(tester, p, 1);
      expect(p.value.width, 400);
      expect(p.value.attempts, 1);
      logCase('AFTER_STOPPED', describe(p.value));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

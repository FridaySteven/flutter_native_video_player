import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_native_video_player_example/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'pixel_support.dart';
import 'support.dart';

class _Trip with WidgetsBindingObserver {
  _Trip(this.player);

  final FeedPlayerController player;
  final returned = Completer<void>();
  final states = <String>[];
  int? savedMs;
  bool released = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    states.add(state.name);
    if (state == AppLifecycleState.paused) {
      savedMs = player.value.position.inMilliseconds;
      released =
          player.surface.value == null &&
          player.preview.value == null &&
          player.value.playerCount == 0;
    }
    logCase('OS_STATE', {
      'state': state.name,
      'players': player.value.playerCount,
      'released': released,
    });
    if (state == AppLifecycleState.resumed &&
        savedMs != null &&
        !returned.isCompleted) {
      returned.complete();
    }
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // This suite needs real home and foreground actions from the virtual target.
  if (!const bool.fromEnvironment('OS_CYCLE')) return;
  testWidgets(
    'native surfaces are restored after OS backgrounding and respect pause',
    (tester) async {
      final videos = demoVideos(4)
        ..[2] = FeedVideo.asset('clip-2', 'assets/check-seek.mp4');
      final p = FeedPlayerController(videos: videos, muted: true);
      addTearDown(p.dispose);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(key: boundary, child: surface(p)),
      );
      for (final paused in [false, true]) {
        final page = paused ? 2 : 0;
        p.settle(page);
        await moving(tester, p, page);
        if (paused) {
          p.pause();
          await waitFor(tester, p, (s) => s.phase == FeedPhase.paused);
          expect((await centerRgb(boundary))[0], greaterThan(180));
          p.seekTo(const Duration(milliseconds: 1300));
          await waitFor(tester, p, (s) => s.position.inMilliseconds >= 1200);
          await tester.pump(const Duration(milliseconds: 350));
          expect((await centerRgb(boundary))[2], greaterThan(180));
        }
        final trip = _Trip(p);
        binding.addObserver(trip);
        try {
          logCase('HOME_READY', {'paused': paused, ...describe(p.value)});
          await trip.returned.future.timeout(
            const Duration(seconds: 80),
            onTimeout: () => fail('Home cycle timed out after ${trip.states}'),
          );
        } finally {
          binding.removeObserver(trip);
        }
        expect(trip.released, isTrue, reason: trip.states.toString());
        List<int>? restoredPixel;
        if (paused) {
          await waitFor(
            tester,
            p,
            (s) => s.hasFrame && s.phase == FeedPhase.paused,
          );
          await tester.pump();
          restoredPixel = await centerRgb(boundary);
          expect(restoredPixel[2], greaterThan(180));
          expect(restoredPixel[0], lessThan(65));
          await tester.pump(const Duration(milliseconds: 400));
          expect(p.value.phase, FeedPhase.paused);
          expect(p.value.position.inMilliseconds, closeTo(1300, 180));
        } else {
          await moving(tester, p, page);
        }
        expect(p.value.id, 'clip-$page');
        expect(p.value.width, paused ? 400 : 270);
        expect(p.value.attempts, 2);
        expect(p.value.droppedFrames, lessThan(10));
        logCase('FOREGROUND', {
          'restoredPixel': ?restoredPixel,
          'pausedByUser': paused,
          'events': trip.states,
          'savedMs': trip.savedMs,
          'released': trip.released,
          ...describe(p.value),
        });
        if (paused) {
          p.play();
          await moving(tester, p, page);
        }
      }
      p.settle(1);
      await moving(tester, p, 1);
      expect(p.value.width, 640);
      logCase('AFTER_FOREGROUND', describe(p.value));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

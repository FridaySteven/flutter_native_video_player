import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'support.dart';

class _BackgroundTrip with WidgetsBindingObserver {
  _BackgroundTrip(this.p);
  final FeedPlayerController p;
  final returned = Completer<void>();
  final states = <AppLifecycleState>[];
  final hidden = Stopwatch();
  final foreground = Stopwatch();
  Duration? pausedAt;
  late FeedPlayback onReturn;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    states.add(state);
    if (state == AppLifecycleState.paused) {
      pausedAt = p.value.position;
      hidden.start();
    }
    if (state == AppLifecycleState.resumed &&
        states.contains(AppLifecycleState.paused) &&
        !returned.isCompleted) {
      hidden.stop();
      onReturn = p.value;
      foreground.start();
      returned.complete();
    }
  }
}

FeedPlayerController newFeed({bool long = false}) {
  final p = FeedPlayerController(
    videos: [
      FeedVideo.asset(
        'movie',
        long ? 'assets/controls-long.mp4' : 'assets/controls.mp4',
      ),
      FeedVideo.asset('next', 'assets/portrait.mp4'),
    ],
    policy: DecoderPolicy.single,
  );
  addTearDown(p.dispose);
  return p;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (!const bool.fromEnvironment('OS_CYCLE')) return;

  testWidgets('enter and exit system picture in picture when available', (
    t,
  ) async {
    final p = newFeed();
    await t.pumpWidget(surface(p));
    p.select(0);
    await moving(t, p, 0);
    final available = await p.isPictureInPictureSupported();
    logCase('PIP_CAPABILITY', {'available': available});
    final started = await p.enterPictureInPicture();
    expect(started, available);
    if (started) {
      expect(p.isInPictureInPicture, isTrue);
      final before = p.value.position;
      await Future<void>.delayed(const Duration(milliseconds: 1600));
      expect(p.value.playerCount, 1);
      logCase('PIP_ACTIVE', describe(p.value));
      expect(await p.exitPictureInPicture(), isTrue);
      await waitFor(
        t,
        p,
        (s) =>
            binding.lifecycleState == AppLifecycleState.resumed &&
            !p.isInPictureInPicture &&
            s.hasFrame &&
            s.isPlaying &&
            s.position > before,
      );
      expect(p.value.attempts, 1);
      logCase('PIP_EXIT', describe(p.value));
    } else {
      expect(p.isInPictureInPicture, isFalse);
      expect(await p.exitPictureInPicture(), isFalse);
      expect(p.value.isPlaying, isTrue);
    }
    p.next();
    await moving(t, p, 1);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'pause, mute and end of clip release system background controls',
    (t) async {
      final p = newFeed();
      await t.pumpWidget(surface(p));
      p.select(0);
      await moving(t, p, 0);
      await waitFor(t, p, (s) => s.audioSelected == true);
      final start = p.setBackgroundAudio(true);
      expect(await p.setBackgroundAudio(false), isTrue);
      expect(await start, isFalse);
      expect(p.backgroundAudioEnabled, isFalse);
      expect(p.value.isPlaying, isTrue);
      for (var i = 0; i < 5; i++) {
        final enabling = p.setBackgroundAudio(true);
        p.pause();
        expect(await enabling, isFalse);
        await waitFor(t, p, (s) => s.phase == FeedPhase.paused);
        expect(p.backgroundAudioEnabled, isFalse);
        p.play();
        await waitFor(t, p, (s) => s.isPlaying && s.audioSelected == true);
      }
      expect(await p.setBackgroundAudio(true), isTrue);
      p.mute();
      expect(p.backgroundAudioEnabled, isFalse);
      await t.pump(const Duration(milliseconds: 300));
      p.unmute();
      await waitFor(t, p, (s) => s.isPlaying && s.audioSelected == true);
      expect(await p.setBackgroundAudio(true), isTrue);
      p.setLooping(false);
      p.seekTo(const Duration(milliseconds: 11200));
      await waitFor(t, p, (s) => s.phase == FeedPhase.ended);
      expect(p.backgroundAudioEnabled, isFalse);
      p.next();
      await moving(t, p, 1);
      logCase('SYSTEM_RELEASE', describe(p.value));
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'opt-in audio keeps time across real Home and stops on swipe',
    (t) async {
      final p = newFeed(long: true);
      await t.pumpWidget(surface(p));
      p.select(0);
      await moving(t, p, 0);
      await waitFor(t, p, (s) => s.audioSelected == true);
      expect(await p.setBackgroundAudio(true), isTrue);
      expect(p.backgroundAudioEnabled, isTrue);
      expect(await p.setBackgroundAudio(false), isTrue);
      expect(p.backgroundAudioEnabled, isFalse);
      expect(await p.setBackgroundAudio(true), isTrue);
      final trip = _BackgroundTrip(p);
      binding.addObserver(trip);
      try {
        logCase('HOME_READY', {'audio': true, ...describe(p.value)});
        await trip.returned.future.timeout(const Duration(seconds: 90));
      } finally {
        binding.removeObserver(trip);
      }
      final paused = trip.pausedAt!;
      // The snapshot at resume can predate suspension. AVPlayer's display
      // link sleeps while audio continues, and Media3 can reset its frame
      // counter when the video renderer is re-enabled. Require a new
      // picture and deduct every millisecond spent waiting in foreground.
      final previous = trip.onReturn;
      await waitFor(
        t,
        p,
        (s) =>
            s.hasFrame &&
            s.isPlaying &&
            s.renderedFrames > 0 &&
            s.renderedFrames != previous.renderedFrames &&
            s.position != previous.position,
      );
      trip.foreground.stop();
      var delta = p.value.position - paused;
      if (delta.isNegative) delta += p.value.duration;
      final elapsed = delta - trip.foreground.elapsed;
      logCase('BACKGROUND_AUDIO', {
        'advancedMs': elapsed.inMilliseconds,
        'hiddenMs': trip.hidden.elapsedMilliseconds,
        'pausedAtMs': paused.inMilliseconds,
        'resumeSnapshotMs': previous.position.inMilliseconds,
        'resumeSnapshotFrames': previous.renderedFrames,
        'sampleDelayMs': trip.foreground.elapsedMilliseconds,
        'events': trip.states.map((state) => state.name).toList(),
        ...describe(p.value),
      });
      expect(elapsed.inMilliseconds, greaterThan(1000));
      expect(
        elapsed.inMilliseconds,
        greaterThan(trip.hidden.elapsedMilliseconds * 0.75),
      );
      expect(p.value.attempts, 1);
      expect(p.backgroundAudioEnabled, isTrue);
      expect(p.value.playerCount, 1);
      final restored = p.value.renderedFrames;
      await waitFor(t, p, (s) => s.hasFrame && s.renderedFrames > restored);
      p.next();
      await moving(t, p, 1);
      expect(p.backgroundAudioEnabled, isFalse);
      expect(p.isInPictureInPicture, isFalse);
      p.mute();
      expect(await p.setBackgroundAudio(true), isFalse);
      p.stop();
      expect(p.value.playerCount, 0);
      await t.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

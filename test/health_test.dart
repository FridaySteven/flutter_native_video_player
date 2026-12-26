import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_native_video_player/src/health.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const playing = FeedPlayback(
    phase: FeedPhase.playing,
    textureId: 9,
    width: 100,
    height: 100,
  );
  const loading = FeedPlayback(phase: FeedPhase.buffering);
  test('a stalled native local open can recover before metadata arrives', () {
    const pending = FeedPlayback(phase: FeedPhase.preparing, playerCount: 1);
    final health = PlaybackHealth()..reset(0);
    health.sample(pending, 0);
    expect(health.check(pending, 3999, retryLocalOpening: true), isNull);
    expect(
      health.check(pending, 4000, retryLocalOpening: true),
      FeedFailure.stalled,
    );
    expect(health.check(pending, 4000), isNull);
    expect(health.check(pending, 4000, retryRemote: true), isNull);
    expect(health.check(loading, 4000, retryLocalOpening: true), isNull);
    const opened = FeedPlayback(
      phase: FeedPhase.preparing,
      playerCount: 1,
      duration: Duration(seconds: 3),
    );
    health.reset(0);
    health.sample(pending, 0);
    health.sample(opened, 3500);
    health.sample(opened, 6000);
    expect(health.check(opened, 7499, retryLocalOpening: true), isNull);
    expect(
      health.check(opened, 7500, retryLocalOpening: true),
      FeedFailure.stalled,
    );
  });

  test('a prepared local opening gets one shorter no-progress deadline', () {
    const opening = FeedPlayback(
      phase: FeedPhase.preparing,
      duration: Duration(seconds: 3),
      audioSelected: false,
    );
    final health = PlaybackHealth()..reset(0);
    health.sample(opening, 0);
    expect(health.check(opening, 3999, retryLocalOpening: true), isNull);
    expect(
      health.check(opening, 4000, retryLocalOpening: true),
      FeedFailure.stalled,
    );
    expect(health.check(opening, 4000, retryRemote: true), isNull);
    expect(health.check(opening, 4000), isNull);
    expect(health.check(loading, 4000, retryLocalOpening: true), isNull);
    health.sample(
      const FeedPlayback(
        phase: FeedPhase.preparing,
        duration: Duration(seconds: 3),
        audioSelected: true,
        buffered: Duration(seconds: 1),
      ),
      3000,
    );
    expect(health.check(opening, 6999, retryLocalOpening: true), isNull);
    expect(
      health.check(opening, 7000, retryLocalOpening: true),
      FeedFailure.stalled,
    );
  });
  test('paused and ended feeds can suspend the native heartbeat', () {
    final health = PlaybackHealth()..reset(0);
    for (final phase in [FeedPhase.paused, FeedPhase.ended]) {
      expect(health.check(FeedPlayback(phase: phase), 120000), isNull);
    }
  });
  test('120 fps captured at 60 fps does not force a needless conversion', () {
    final health = PlaybackHealth()..reset(0);
    for (var i = 1; i <= 4; i++) {
      health.sample(
        FeedPlayback(
          phase: FeedPhase.playing,
          textureId: 1,
          width: 720,
          height: 1280,
          renderedFrames: 60 * i,
          droppedFrames: 60 * i,
        ),
        1000 * i,
      );
    }
    expect(health.underPressure, isFalse);
  });
  test('a new rebuffer or seek receives its own time budget', () {
    final health = PlaybackHealth()..reset(0);
    health.sample(playing, 14000);
    health.sample(loading, 20000);
    expect(health.check(loading, 20100), isNull);
    health.sample(playing, 25500);
    expect(health.check(playing, 25600), isNull);
  });
  test('only a stationary remote rebuffer gets an early retry', () {
    final health = PlaybackHealth()..reset(0);
    FeedPlayback waiting({
      int frames = 30,
      int time = 1000,
      int buffered = 1000,
    }) => FeedPlayback(
      phase: FeedPhase.buffering,
      textureId: 1,
      width: 320,
      height: 320,
      renderedFrames: frames,
      position: Duration(milliseconds: time),
      buffered: Duration(milliseconds: buffered),
    );
    health.sample(playing, 1000);
    health.sample(waiting(), 2000);
    expect(health.check(waiting(), 5999, retryRemote: true), isNull);
    expect(
      health.check(waiting(), 6000, retryRemote: true),
      FeedFailure.stalled,
    );
    expect(health.check(waiting(), 6000), isNull);
    for (final progressing in [
      waiting(buffered: 1200),
      waiting(time: 1100),
      waiting(frames: 31),
    ]) {
      health.reset(0);
      health.sample(waiting(), 1000);
      health.sample(progressing, 4500);
      expect(health.check(progressing, 5500, retryRemote: true), isNull);
    }
    health.reset(0);
    health.sample(loading, 0);
    expect(health.check(loading, 6000, retryRemote: true), isNull);
  });
  test('preload recovery needs consecutive windows of advancing pictures', () {
    final health = PlaybackHealth()..reset(0);
    FeedPlayback sample(int frames, int drops, {int texture = 7}) =>
        FeedPlayback(
          phase: FeedPhase.playing,
          textureId: texture,
          width: 270,
          height: 480,
          renderedFrames: frames,
          droppedFrames: drops,
        );
    health.sample(sample(10, 10), 750);
    expect(health.underPressure, isTrue);
    health.sample(sample(30, 10), 1500);
    expect(health.steady, isFalse);
    health.sample(sample(30, 10), 2250);
    health.sample(sample(45, 11), 3000);
    expect(health.steady, isFalse);
    health.sample(sample(65, 12), 3750);
    expect(health.steady, isTrue);
    health.sample(loading, 3800);
    expect(health.steady, isFalse);
    health.sample(sample(85, 13), 4550);
    health.sample(sample(105, 17), 5300);
    expect(health.steady, isFalse);
    health.reset(5400);
    expect(health.steady, isFalse);
    // A new output can inherit cumulative frame counters. It must establish
    // its own two good intervals before the controller restores a preload.
    health.sample(sample(20, 0), 6150);
    health.sample(sample(40, 0, texture: 8), 6900);
    expect(health.steady, isFalse);
    health.sample(sample(60, 0, texture: 8), 7650);
    expect(health.steady, isFalse);
    health.sample(sample(80, 0, texture: 8), 8400);
    expect(health.steady, isTrue);
  });

  test('sustained drops differ from one hiccup or a decoder reset', () {
    final health = PlaybackHealth()..reset(0);
    FeedPlayback sample(int frames, int drops) => FeedPlayback(
      phase: FeedPhase.playing,
      textureId: 1,
      width: 270,
      height: 480,
      renderedFrames: frames,
      droppedFrames: drops,
    );
    health.sample(sample(10, 10), 750);
    expect(health.underPressure, isTrue);
    expect(health.overloaded, isFalse);
    health.sample(sample(30, 10), 1500);
    expect(health.underPressure, isFalse);
    health.sample(sample(40, 20), 2250);
    health.sample(sample(52, 28), 3000);
    expect(health.overloaded, isTrue);
    health.sample(sample(0, 0), 3250);
    expect(health.underPressure, isFalse);
  });
  test('audio clock progress cannot disguise a frozen texture', () {
    final health = PlaybackHealth()..reset(0);
    for (var i = 1; i <= 7; i++) {
      health.sample(
        FeedPlayback(
          phase: FeedPhase.playing,
          renderedFrames: 1,
          position: Duration(seconds: i),
        ),
        i * 1000,
      );
    }
    expect(health.check(playing, 7000), FeedFailure.rendering);
  });
  test('moving decoder counters cannot hide a missing output texture', () {
    final health = PlaybackHealth()..reset(0);
    for (var i = 1; i <= 6; i++) {
      final frame = FeedPlayback(
        phase: i.isEven ? FeedPhase.buffering : FeedPhase.playing,
        renderedFrames: i * 22,
        position: Duration(milliseconds: i.isEven ? 0 : 900),
      );
      health.sample(frame, i * 1000);
      expect(
        health.check(frame, i * 1000),
        i < 5 ? isNull : FeedFailure.rendering,
      );
    }
  });
  test('detects stopped clocks and native event silence', () {
    final health = PlaybackHealth()..reset(500);
    expect(health.check(playing, 5499), isNull);
    expect(health.check(playing, 5500), FeedFailure.stalled);
    expect(health.check(loading, 12501), FeedFailure.stalled);
  });
  test(
    'buffer advances postpone a network timeout with a hard startup limit',
    () {
      final health = PlaybackHealth()..reset(0);
      for (var i = 1; i <= 30; i++) {
        health.sample(
          FeedPlayback(
            phase: FeedPhase.buffering,
            buffered: Duration(seconds: i),
          ),
          i * 1000,
        );
        if (i < 30) expect(health.check(loading, i * 1000), isNull);
      }
      expect(health.check(loading, 30000), FeedFailure.stalled);
    },
  );
}

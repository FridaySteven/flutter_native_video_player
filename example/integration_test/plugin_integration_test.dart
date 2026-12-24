import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_native_video_player_example/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('real paging, forward, reverse, pause, seek and resume', (
    tester,
  ) async {
    final p = FeedPlayerController(videos: demoVideos(), muted: true);
    addTearDown(p.dispose);
    await tester.pumpWidget(MaterialApp(home: ExampleFeed(controller: p)));
    await moving(tester, p, 0);
    logCase('INITIAL', describe(p.value));
    await waitFor(tester, p, (s) => s.preloaded.contains('clip-1'));
    await tester.pump(const Duration(milliseconds: 900));
    logCase('PRELOADED', describe(p.value));
    final prepared = p.value.preparedId == 'clip-1';
    expect(p.value.playerCount, inInclusiveRange(1, 2));
    expect(p.value.preloaded.length, lessThanOrEqualTo(3));
    final feed = find.byKey(const Key('feed'));
    final height = tester.getSize(feed).height;
    await tester.drag(feed, Offset(0, -height * 0.82));
    await moving(tester, p, 1);
    logCase('FORWARD', describe(p.value));
    if (prepared) expect(p.value.warmHit, isTrue);
    expect(p.value.width, 640);
    expect(p.value.height, 360);
    await waitFor(tester, p, (s) => s.preloaded.contains('clip-0'));
    await tester.drag(feed, Offset(0, height * 0.82));
    await moving(tester, p, 0);
    logCase('BACK', describe(p.value));
    expect(p.value.width, 270);
    expect(p.value.height, 480);
    if (defaultTargetPlatform == TargetPlatform.android) {
      expect(p.value.audioSelected, isFalse);
    }
    p.setVolume(0.001);
    await waitFor(tester, p, (s) => s.audioSelected == true && s.isPlaying);
    logCase('UNMUTED', describe(p.value));
    p.setVolume(0);
    if (defaultTargetPlatform == TargetPlatform.android) {
      await waitFor(tester, p, (s) => s.audioSelected == false && s.isPlaying);
    }
    p.pause();
    await waitFor(tester, p, (s) => s.phase == FeedPhase.paused);
    p.seekTo(const Duration(milliseconds: 1300));
    await waitFor(tester, p, (s) => s.position.inMilliseconds >= 1150);
    p.setSpeed(1.5);
    p.play();
    await moving(tester, p, 0);
    p.trimMemory();
    await waitFor(tester, p, (s) => s.playerCount == 1 && s.preloaded.isEmpty);
    p.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(p.value.hasFrame, isFalse);
    p.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await moving(tester, p, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('bad media cannot poison the next clip or a new feed', (
    tester,
  ) async {
    final p = FeedPlayerController(
      videos: [
        FeedVideo.asset('invalid', 'assets/bad.mp4'),
        ...demoVideos(3),
        FeedVideo(
          id: 'fallback',
          uri: Uri.parse('asset:///assets/bad.mp4'),
          alternative: Uri.parse('asset:///assets/portrait.mp4'),
        ),
      ],
      muted: true,
    );
    addTearDown(p.dispose);
    await tester.pumpWidget(surface(p));
    p.select(0);
    await waitFor(tester, p, (s) => s.failure != null, timeoutMs: 17000);
    logCase('BAD', describe(p.value));
    expect(p.value.playerCount, 0);
    p.settle(1);
    await moving(tester, p, 1);
    p.settle(4);
    await moving(tester, p, 4);
    expect(p.value.usedAlternative, isTrue);
    final other = FeedPlayerController(videos: demoVideos(), muted: true);
    addTearDown(other.dispose);
    other.select(2);
    await tester.pumpWidget(surface(other));
    await moving(tester, other, 2);
    expect(p.value.phase, FeedPhase.idle);
    p.stop();
    expect(other.value.isPlaying, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'audio-only media cannot expose a stale frame or block the feed',
    (tester) async {
      final p = FeedPlayerController(
        videos: [
          FeedVideo.asset('before', 'assets/portrait.mp4'),
          FeedVideo.asset('audio', 'assets/audio.m4a'),
          FeedVideo.asset('after', 'assets/square.mp4'),
        ],
        muted: true,
      );
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      var exposed = false;
      p.addListener(() {
        if (p.value.id == 'audio' && p.value.hasFrame) exposed = true;
      });
      p.settle(1);
      await waitFor(tester, p, (s) => s.failure != null);
      expect(exposed, isFalse);
      expect(p.value.playerCount, 0);
      logCase('AUDIO_ONLY', describe(p.value));
      p.settle(2);
      await moving(tester, p, 2);
      expect(p.value.width, 400);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'rapid selections, coalescing and reverse under a one-player budget',
    (tester) async {
      final p = FeedPlayerController(
        videos: demoVideos(70),
        muted: true,
        policy: DecoderPolicy.single,
      );
      addTearDown(p.dispose);
      var peak = 0;
      final wrong = <String>[];
      var target = 0;
      p.addListener(() {
        if (p.value.playerCount > peak) peak = p.value.playerCount;
        if (p.value.hasFrame && p.value.id != 'clip-$target') {
          wrong.add(p.value.id!);
        }
      });
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      final previousTexture = p.value.textureId;
      target = 1;
      p.select(1, scrolling: true);
      expect(p.preview.value?.id, 'clip-0');
      expect(p.preview.value?.textureId, previousTexture);
      target = 0;
      p.select(0, scrolling: true);
      p.settle(0);
      await moving(tester, p, 0);
      expect(p.value.textureId, previousTexture);
      expect(p.preview.value, isNull);
      expect(p.value.warmHit, isTrue);
      logCase('REVERSE_HOLD', describe(p.value));
      final times = <int>[];
      for (int i = 0; i < 20; i++) {
        for (int j = 1; j <= 50; j++) {
          target = i.isEven ? j : 50 - j;
          p.select(target, scrolling: true);
          if (j % 5 == 0) await tester.pump(const Duration(milliseconds: 10));
        }
        p.settle(target);
        await moving(tester, p, target);
        times.add(p.value.firstFrame!.inMilliseconds);
        expect(p.value.width, target == 0 ? 270 : 400);
      }
      expect(wrong, isEmpty);
      expect(peak, 1);
      times.sort();
      logCase('FLING', {
        'selections': 1000,
        'commits': times.length,
        'peak': peak,
        'p50': times[9],
        'p95': times[18],
        'max': times.last,
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_native_video_player_example/main.dart' show ExampleFeed;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'pixel_support.dart';
import 'streaming_test.dart' show MediaOrigin;
import 'support.dart';

const controls = 'assets/controls.mp4';
const clip = 'asset:///assets/controls.mp4';
const second = Duration(seconds: 1);

Future<void> seek(WidgetTester t, FeedPlayerController p, int ms) async {
  p.pause();
  p.seekTo(Duration(milliseconds: ms));
  await waitFor(
    t,
    p,
    (s) =>
        s.phase == FeedPhase.paused &&
        (s.position.inMilliseconds - ms).abs() <= 15,
  );
  await t.pump(const Duration(milliseconds: 200));
}

Future<void> checkPreview(FeedPlayerController p, int ms, int channel) async {
  final jpeg = await p.thumbnailAt(Duration(milliseconds: ms), maxSize: 128);
  expect(jpeg, isNotNull);
  expect(jpeg!.take(2), [255, 216]);
  final codec = await ui.instantiateImageCodec(jpeg);
  final image = (await codec.getNextFrame()).image;
  try {
    expect(image.width, lessThanOrEqualTo(128));
    expect(image.height, lessThanOrEqualTo(128));
    final pixels = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final offset = 4 * ((image.height ~/ 2) * image.width + image.width ~/ 2);
    expect(pixels!.getUint8(offset + channel), greaterThan(180));
  } finally {
    image.dispose();
    codec.dispose();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('timeline, speed, mute, looping, navigation and swipe back', (
    t,
  ) async {
    final p = FeedPlayerController(
      videos: [
        FeedVideo.asset('movie', controls),
        FeedVideo.asset('short', 'assets/portrait.mp4'),
      ],
      resumeOnReturn: true,
      policy: DecoderPolicy.single,
    );
    addTearDown(p.dispose);
    await t.pumpWidget(surface(p));
    p.select(0);
    await moving(t, p, 0);
    expect(p.previous(), isFalse);
    p.togglePlayPause();
    await waitFor(t, p, (s) => s.phase == FeedPhase.paused && s.isSeekable);
    p.setVolume(0.11);
    p.mute();
    expect(p.volume, 0);
    p.unmute();
    expect(p.volume, 0.11);
    await waitFor(t, p, (s) => s.audioSelected == true);
    await seek(t, p, 800);
    p.seekForward(second);
    p.seekForward(second);
    p.seekBackward(const Duration(milliseconds: 300));
    await waitFor(t, p, (s) => (s.position.inMilliseconds - 2500).abs() < 35);
    p.setSpeed(1.25);
    p.togglePlayPause();
    await waitFor(t, p, (s) => s.isPlaying);
    p.fastForward();
    expect(p.speed, 2);
    await t.pump(const Duration(milliseconds: 550));
    p.endFastForward();
    expect(p.speed, 1.25);
    await waitFor(t, p, (s) => s.position.inMilliseconds >= 3050);
    await seek(t, p, 2300);
    final held = p.value.textureId;
    p.select(1, scrolling: true);
    p.select(0, scrolling: true, autoplay: false);
    p.settle(0);
    await waitFor(t, p, (s) => s.hasFrame && s.phase == FeedPhase.paused);
    expect(p.value.warmHit, isTrue);
    expect(p.value.textureId, held);
    expect(p.value.position.inMilliseconds, inInclusiveRange(2280, 2320));
    expect(p.value.attempts, 1);
    logCase('RESUME_HELD', describe(p.value));
    expect(p.next(), isTrue);
    await moving(t, p, 1);
    expect(p.next(), isFalse);
    expect(p.previous(), isTrue);
    await waitFor(t, p, (s) => s.id == 'movie' && s.hasFrame);
    expect(p.value.warmHit, isFalse);
    expect(p.value.position.inMilliseconds, inInclusiveRange(2200, 3100));
    expect(p.value.playerCount, 1);
    final current = p.value.textureId;
    p.pause();
    await waitFor(t, p, (s) => s.phase == FeedPhase.paused);
    expect(p.replay(), isTrue);
    await waitFor(t, p, (s) => s.isPlaying && s.position < second);
    expect(p.value.textureId, current);
    expect(p.value.attempts, 1);
    p.setLooping(false);
    await seek(t, p, 11500);
    p.play();
    await waitFor(t, p, (s) => s.phase == FeedPhase.ended);
    p.setLooping(true);
    p.togglePlayPause();
    await moving(t, p, 0);
    await seek(t, p, 11500);
    p.play();
    await waitFor(t, p, (s) => s.isPlaying && s.position < second);
    logCase('TRANSPORT', describe(p.value));
    p.stop();
    expect(p.replay(), isFalse);
    expect(p.value.phase, FeedPhase.idle);
    expect(p.surface.value, isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('pause, seek and stop while rapid starts are still pending', (
    t,
  ) async {
    final p = FeedPlayerController(
      videos: [
        FeedVideo.asset('portrait', 'assets/portrait.mp4'),
        FeedVideo.asset('red', 'assets/check-red.mp4'),
        FeedVideo.asset('movie', controls),
      ],
      muted: true,
      policy: DecoderPolicy.single,
    );
    addTearDown(p.dispose);
    final key = GlobalKey();
    await t.pumpWidget(RepaintBoundary(key: key, child: surface(p)));
    // Send every command before the first pump. Pending replacements must
    // respect transport commands and the most recent playback owner.
    p.select(0);
    p.settle(1);
    p.settle(2);
    p.pause();
    p.seekTo(const Duration(milliseconds: 1300));
    await waitFor(
      t,
      p,
      (s) =>
          s.id == 'movie' &&
          s.hasFrame &&
          s.phase == FeedPhase.paused &&
          (s.position.inMilliseconds - 1300).abs() <= 15,
    );
    await t.pump(const Duration(milliseconds: 200));
    expect((await centerRgb(key))[2], greaterThan(180));
    expect(p.value.phase, FeedPhase.paused);
    expect(p.value.attempts, 1);
    expect(p.value.playerCount, 1);
    p.play();
    await waitFor(t, p, (s) => s.isPlaying && s.position.inMilliseconds > 1500);
    p.settle(0);
    p.settle(1);
    p.stop();
    await t.pump(const Duration(milliseconds: 250));
    expect(p.value.phase, FeedPhase.idle);
    expect(p.value.playerCount, 0);
    expect(p.surface.value, isNull);
    p.select(2, autoplay: false);
    await waitFor(t, p, (s) => s.phase == FeedPhase.paused && s.hasFrame);
    await t.pump(const Duration(milliseconds: 200));
    expect(p.value.id, 'movie');
    expect(p.value.position, Duration.zero);
    expect((await centerRgb(key))[0], greaterThan(180));
    logCase('PENDING_TRANSPORT', describe(p.value));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('actual stepped pictures, JPEG preview and silent reverse', (
    t,
  ) async {
    final p = FeedPlayerController(
      videos: [
        FeedVideo.asset('steps', controls),
        FeedVideo.asset('blue', 'assets/check-blue.mp4'),
      ],
      policy: DecoderPolicy.single,
    );
    addTearDown(p.dispose);
    final key = GlobalKey();
    await t.pumpWidget(RepaintBoundary(key: key, child: surface(p)));
    p.select(0);
    await moving(t, p, 0);
    await seek(t, p, 900);
    final before = await centerRgb(key);
    expect(before[0], greaterThan(180));
    await checkPreview(p, 300, 0);
    await checkPreview(p, 1600, 2);
    expect(p.value.position.inMilliseconds, closeTo(900, 15));
    expect(await p.stepForward(), isTrue);
    await waitFor(t, p, (s) => (s.position.inMilliseconds - 1000).abs() < 15);
    await t.pump(const Duration(milliseconds: 180));
    final after = await centerRgb(key);
    expect(after[2], greaterThan(180));
    expect(await p.stepBackward(), isTrue);
    await waitFor(t, p, (s) => (s.position.inMilliseconds - 900).abs() < 15);
    await t.pump(const Duration(milliseconds: 180));
    expect((await centerRgb(key))[0], greaterThan(180));
    logCase('FRAME_STEP', {
      'before': before,
      'after': after,
      ...describe(p.value),
    });
    await seek(t, p, 2000);
    expect(await p.playReverse(), isTrue);
    await waitFor(
      t,
      p,
      (s) => s.isReversing && s.position.inMilliseconds < 1700,
    );
    expect(p.value.playerCount, 1);
    await waitFor(
      t,
      p,
      (s) => s.position.inMilliseconds < 850 && s.isReversing,
    );
    await t.pump(const Duration(milliseconds: 160));
    expect((await centerRgb(key))[0], greaterThan(180));
    await waitFor(
      t,
      p,
      (s) => s.position.inMilliseconds < 15 && s.phase == FeedPhase.paused,
    );
    logCase('REVERSE', describe(p.value));
    p.play();
    await moving(t, p, 0);
    final late = p.thumbnailAt(second);
    p.next();
    expect(await late, isNull);
    await moving(t, p, 1);
    expect(p.value.isReversing, isFalse);
    expect((await centerRgb(key))[2], greaterThan(180));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('audio and caption tracks, stale selection and named quality', (
    t,
  ) async {
    final p = FeedPlayerController(
      videos: [
        FeedVideo(
          id: 'audio',
          uri: Uri.parse(clip),
          qualities: {
            'Square': Uri.parse('asset:///assets/check-seek.mp4'),
            'Broken': Uri.parse('asset:///assets/bad.mp4'),
          },
        ),
        FeedVideo.asset('next', 'assets/portrait.mp4'),
      ],
    );
    addTearDown(p.dispose);
    await t.pumpWidget(surface(p));
    p.select(0);
    await moving(t, p, 0);
    final options = await p.getTracks();
    logCase('TRACKS', {
      'audio': options.audio.map((o) => o.language).toList(),
      'text': options.subtitles.map((o) => o.language).toList(),
      'video': options.qualities.map((o) => o.label).toList(),
    });
    expect(options.audio, hasLength(2));
    expect(options.subtitles, hasLength(2));
    // A feed may start muted. Picking a language must remain silent and
    // preserve the choice for both the settings menu and the next unmute.
    p.mute();
    if (defaultTargetPlatform == TargetPlatform.android) {
      await waitFor(t, p, (s) => s.audioSelected == false);
    }
    expect(await p.selectAudioTrack(options.audio.last), isTrue);
    await t.pump(const Duration(milliseconds: 320));
    expect(p.muted, isTrue);
    if (defaultTargetPlatform == TargetPlatform.android) {
      expect(p.value.audioSelected, isFalse);
    }
    final muted = (await p.getTracks()).audio.singleWhere((a) => a.selected);
    expect(muted.language, 'es');
    p.unmute();
    await waitFor(t, p, (s) => s.audioSelected == true);
    final audible = (await p.getTracks()).audio.singleWhere((a) => a.selected);
    expect(audible.language, 'es');
    await seek(t, p, 800);
    expect(await p.selectSubtitleTrack(options.subtitles.last), isTrue);
    p.caption.addListener(() => logCase('CUE', {'value': p.caption.value}));
    await waitFor(t, p, (_) => p.caption.value == 'Segundo', timeoutMs: 4500);
    p.seekTo(const Duration(milliseconds: 500));
    await waitFor(
      t,
      p,
      (_) => p.caption.value.contains('Segundo'),
      timeoutMs: 4500,
    );
    expect(await p.selectSubtitleTrack(options.subtitles.first), isTrue);
    p.seekTo(second);
    await waitFor(
      t,
      p,
      (_) => p.caption.value.contains('First'),
      timeoutMs: 4500,
    );
    await seek(t, p, 4500);
    expect(p.caption.value, isEmpty);
    await seek(t, p, 5500);
    await waitFor(t, p, (_) => p.caption.value == 'First 2', timeoutMs: 4500);
    expect(await p.selectSubtitleTrack(null), isTrue);
    expect(await p.selectAudioTrack(null), isTrue);
    await seek(t, p, 1500);
    expect(p.caption.value, isEmpty);
    expect(await p.setQuality(options.qualities.first), isTrue);
    await waitFor(
      t,
      p,
      (s) => s.hasFrame && s.width == 400 && s.phase == FeedPhase.paused,
    );
    expect(p.value.position.inMilliseconds, closeTo(1500, 70));
    expect((await p.getTracks()).qualities.first.selected, isTrue);
    expect(await p.setQuality(null), isTrue);
    await waitFor(t, p, (s) => s.hasFrame && s.width == 320);
    expect(await p.setQuality((await p.getTracks()).qualities.last), isTrue);
    await waitFor(
      t,
      p,
      (s) => s.hasFrame && s.width == 320 && s.phase == FeedPhase.paused,
    );
    expect(p.value.position.inMilliseconds, closeTo(1500, 80));
    p.next();
    await moving(t, p, 1);
    expect(await p.selectAudioTrack(options.audio.last), isFalse);
    expect(await p.selectSubtitleTrack(options.subtitles.last), isFalse);
    expect(await p.setQuality(options.qualities.first), isFalse);
    expect(p.caption.value, isEmpty);
    logCase('AFTER_TRACKS', describe(p.value));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('rapid preview, reverse, swipe and pressure share one player', (
    t,
  ) async {
    final p = FeedPlayerController(
      videos: [
        FeedVideo.asset('steps', controls),
        FeedVideo.asset('blue', 'assets/check-blue.mp4'),
        FeedVideo.asset('next', 'assets/portrait.mp4'),
      ],
      policy: DecoderPolicy.single,
    );
    addTearDown(p.dispose);
    var peak = 0;
    p.addListener(() {
      if (p.value.playerCount > peak) peak = p.value.playerCount;
    });
    final key = GlobalKey();
    await t.pumpWidget(RepaintBoundary(key: key, child: surface(p)));
    p.select(0);
    p.seekTo(const Duration(milliseconds: 650));
    p.seekTo(const Duration(milliseconds: 2100));
    await waitFor(t, p, (s) => s.hasFrame && s.position.inMilliseconds > 2100);
    await seek(t, p, 3100);
    final burst = await Future.wait(
      List.generate(
        20,
        (i) => p.thumbnailAt(Duration(milliseconds: i * 140), maxSize: 96),
      ),
    );
    expect(burst.take(19), everyElement(isNull));
    expect(burst.last, isNotNull);
    expect(await p.playReverse(2), isTrue);
    await waitFor(
      t,
      p,
      (s) => s.isReversing && s.position.inMilliseconds < 2900,
    );
    for (var i = 0; i < 80; i++) {
      p.select((i + 1) % 3, scrolling: true);
    }
    p.settle(1);
    await moving(t, p, 1);
    expect(p.value.isReversing, isFalse);
    expect((await centerRgb(key))[2], greaterThan(180));
    p.previous();
    await moving(t, p, 0);
    final pending = p.thumbnailAt(second);
    p.trimMemory();
    expect(await pending, isNull);
    expect(await p.thumbnailAt(second), isNull);
    p.settle(2);
    await moving(t, p, 2);
    expect(peak, 1);
    expect(p.value.attempts, 1);
    logCase('CONTROL_PRESSURE', {'peak': peak, ...describe(p.value)});
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Flutter gestures preview the frame and commit one seek', (
    t,
  ) async {
    final p = FeedPlayerController(
      videos: [
        FeedVideo.asset('steps', controls),
        FeedVideo.asset('blue', 'assets/check-blue.mp4'),
      ],
      policy: DecoderPolicy.single,
    );
    addTearDown(p.dispose);
    await t.pumpWidget(MaterialApp(home: ExampleFeed(controller: p)));
    await moving(t, p, 0);
    final slider = find.byKey(const Key('seek'));
    final drag = await t.startGesture(t.getCenter(slider));
    await drag.moveBy(const Offset(35, 0));
    await waitFor(
      t,
      p,
      (s) =>
          s.phase == FeedPhase.paused &&
          find.byType(Image).evaluate().isNotEmpty,
    );
    expect(p.value.position.inSeconds, lessThan(4));
    await drag.up();
    await waitFor(t, p, (s) => s.isPlaying && s.position.inSeconds >= 6);
    expect(find.byType(Image), findsNothing);
    await t.tap(find.byTooltip('Next'));
    await moving(t, p, 1);
    await t.tap(find.byTooltip('Previous'));
    await moving(t, p, 0);
    expect(t.widget<PageView>(find.byType(PageView)).controller!.page, 0);
    logCase('FLUTTER_CONTROLS', describe(p.value));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('HLS variants and progressive HTTP thumbnails', (t) async {
    final origin = MediaOrigin();
    await origin.open();
    addTearDown(() => origin.server.close(force: true));
    origin.files['controls.mp4'] = (await rootBundle.load(
      controls,
    )).buffer.asUint8List();
    origin.files['controls-low.ts'] = (await rootBundle.load(
      'assets/controls-low.ts',
    )).buffer.asUint8List();
    origin.files['low.m3u8'] = utf8.encode(
      utf8
          .decode(origin.files['stream.m3u8']!)
          .replaceAll('segment.ts', 'controls-low.ts'),
    );
    origin.files['master.m3u8'] = utf8.encode(
      '#EXTM3U\n#EXT-X-VERSION:3\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=450000,RESOLUTION=144x256\nlow.m3u8\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=1600000,RESOLUTION=270x480\nstream.m3u8\n',
    );
    final p = FeedPlayerController(
      videos: [origin.clip('master.m3u8'), origin.clip('controls.mp4')],
    );
    addTearDown(p.dispose);
    await t.pumpWidget(surface(p));
    p.select(0);
    await moving(t, p, 0);
    final variants = (await p.getTracks()).qualities;
    logCase('VARIANTS', {'size': variants.map((q) => q.label).toList()});
    expect(variants.map((v) => v.height), unorderedEquals([256, 480]));
    final low = variants.firstWhere((q) => q.height == 256);
    expect(await p.setQuality(low), isTrue);
    await t.pump(const Duration(milliseconds: 300));
    expect(
      (await p.getTracks()).qualities.singleWhere((q) => q.selected).height,
      256,
    );
    if (!low.isLimit) {
      await waitFor(t, p, (s) => s.height == 256 && s.isPlaying);
      logCase('HLS_LOW', {...origin.hits, ...describe(p.value)});
      expect(
        await p.setQuality(variants.firstWhere((v) => v.height == 480)),
        isTrue,
      );
      await waitFor(t, p, (s) => s.height == 480 && s.isPlaying);
    }
    expect(await p.setQuality(null), isTrue);
    await t.pump(const Duration(milliseconds: 300));
    expect((await p.getTracks()).qualities.any((q) => q.selected), isFalse);
    p.next();
    await moving(t, p, 1);
    await seek(t, p, 400);
    await checkPreview(p, 1800, 2);
    final requests = origin.hits['controls.mp4'];
    await checkPreview(p, 200, 0);
    await checkPreview(p, 3200, 2);
    if (defaultTargetPlatform == TargetPlatform.android) {
      expect(origin.hits['controls.mp4'], requests);
    }
    logCase('HTTP_CONTROLS', {
      'before': requests,
      'after': origin.hits['controls.mp4'],
      ...describe(p.value),
    });
    await t.pumpWidget(const SizedBox.shrink());
  });
}

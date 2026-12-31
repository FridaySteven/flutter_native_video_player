import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('flutter_native_video_player');
final messenger =
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
final calls = <MethodCall>[];
MethodCall last(String method) => calls.lastWhere((c) => c.method == method);
int get token => last('activate').arguments['token'] as int;
Future<Object?> Function(MethodCall)? answer;

Future<void> event(String kind, Map<String, Object> data) =>
    messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        MethodCall('event', {'token': token, 'kind': kind, ...data}),
      ),
      (_) {},
    );

Future<void> frame({
  int position = 1300,
  String phase = 'playing',
  int? serial,
  int frames = 7,
  int dropped = 0,
}) => event('state', {
  'phase': phase,
  'position': position,
  'duration': 5000,
  'width': 320,
  'height': 180,
  'players': 1,
  'texture': 8,
  'seekable': true,
  'audioSelected': true,
  'frames': frames,
  'dropped': dropped,
  'seekSerial': ?serial,
});

List<FeedVideo> videos([int count = 3]) => List.generate(
  count,
  (i) => FeedVideo(
    id: 'item-$i',
    uri: Uri.file('/base/$i.mp4'),
    qualities: {'smaller': Uri.file('/small/$i.mp4')},
  ),
);

FeedPlayerController feed({
  bool resume = false,
  bool muted = false,
  int count = 3,
}) {
  final p = FeedPlayerController(
    videos: videos(count),
    resumeOnReturn: resume,
    muted: muted,
  );
  addTearDown(p.dispose);
  p.select(0);
  return p;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    answer = null;
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (c) async {
      calls.add(c);
      if (answer != null) return answer!(c);
      return switch (c.method) {
        'tracks' => [
          {'type': 'subtitle', 'key': 'sub-1', 'label': 'English'},
          {
            'type': 'video',
            'key': 'low',
            'label': 'Low',
            'width': 200,
            'height': 100,
            'limit': true,
          },
          {
            'type': 'audio',
            'key': 'audio-1',
            'label': 'Spanish',
            'language': 'es',
            'selected': true,
          },
        ],
        'track' ||
        'backgroundAudio' ||
        'enterPip' ||
        'exitPip' ||
        'reverse' ||
        'step' => true,
        _ => null,
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  testWidgets(
    'native diagnostics are opt-in, scoped and survive a failed attempt',
    (t) async {
      final normal = feed();
      expect(last('activate').arguments.containsKey('diagnostics'), isFalse);
      await event('state', {'phase': 'playing', 'diagnostics': 'ignored'});
      expect(normal.playbackDiagnostics, isEmpty);
      normal.stop();
      final p = FeedPlayerController(
        videos: videos(),
        collectDiagnostics: true,
      );
      addTearDown(p.dispose);
      p.select(0);
      final old = token;
      expect(last('activate').arguments['diagnostics'], isTrue);
      await event('state', {
        'phase': 'playing',
        'diagnostics': 'index=rebuilt',
      });
      await frame();
      expect(p.playbackDiagnostics, 'index=rebuilt');
      await event('error', {
        'failure': 'decoder',
        'diagnostics': 'Media3Error=4001',
      });
      await t.pump(const Duration(milliseconds: 140));
      expect(token, isNot(old));
      expect(p.playbackDiagnostics, contains('Media3Error=4001'));
      await event('state', {'phase': 'paused', 'diagnostics': 'current'});
      expect(p.playbackDiagnostics, contains('current'));
      p.select(1);
      p.settle(1);
      await event('state', {
        'token': old,
        'phase': 'paused',
        'diagnostics': 'stale',
      });
      expect(p.playbackDiagnostics, isEmpty);
      await event('state', {'phase': 'paused', 'diagnostics': 'x' * 1700});
      expect(p.playbackDiagnostics, isEmpty);
      p.stop();
    },
  );

  test('quality lists are immutable and every source has URI validation', () {
    final named = {'small': Uri.file('/small')};
    final v = FeedVideo(id: 'a', uri: Uri.file('/a'), qualities: named);
    named.clear();
    expect(v.qualities, hasLength(1));
    expect(v.qualities.clear, throwsUnsupportedError);
    for (final map in [
      {'': Uri.file('/small')},
      {'duplicate': Uri.file('/a')},
      {'bad': Uri.parse('data:,malformed')},
      {'private': Uri.parse('https://a:b@site/path')},
    ]) {
      expect(
        () => FeedVideo(id: 'a', uri: Uri.file('/a'), qualities: map),
        throwsArgumentError,
      );
    }
  });

  testWidgets('open muted and paused at an exact position in one request', (
    t,
  ) async {
    final p = FeedPlayerController(videos: videos(), muted: true, loop: false);
    addTearDown(p.dispose);
    const at = Duration(hours: 1, minutes: 2, seconds: 3, milliseconds: 500);
    p.select(0, initialPosition: at, autoplay: false);
    p.settle(0);
    expect(calls.map((c) => c.method), ['activate']);
    final request = last('activate').arguments as Map;
    expect(request['position'], at.inMilliseconds);
    expect(request['play'], isFalse);
    expect(request['loop'], isFalse);
    expect(request['volume'], 0);
    expect(request.containsKey('resumeToken'), isFalse);
    expect(
      () => p.select(1, initialPosition: const Duration(microseconds: -1)),
      throwsArgumentError,
    );
    expect(p.value.id, 'item-0');
    p.stop();
  });

  testWidgets('only the final held selection can carry its initial position', (
    t,
  ) async {
    final p = feed();
    const at = Duration(milliseconds: 3300);
    await frame();
    p.select(1, scrolling: true, initialPosition: at);
    p.select(2, scrolling: true);
    p.settle(2);
    expect(last('activate').arguments['position'], 0);
    expect(calls.where((c) => c.method == 'activate'), hasLength(2));
    p.select(1, scrolling: true, initialPosition: at);
    p.select(1);
    expect(last('activate').arguments['position'], 3300);
    p.select(2, scrolling: true, initialPosition: at);
    p.replaceVideos(videos()..[2] = FeedVideo.asset('item-2', 'other.mp4'));
    expect(last('activate').arguments['position'], 0);
    p.select(0, scrolling: true, initialPosition: at);
    p.stop();
    p.select(0);
    p.settle(0);
    expect(last('activate').arguments['position'], 0);
    p.stop();
  });

  testWidgets('explicit start overrides a parked picture and resume token', (
    t,
  ) async {
    final p = feed(resume: true);
    await frame(position: 1800);
    p.next();
    await event('state', {
      'phase': 'playing',
      'position': 1140,
      'width': 320,
      'height': 180,
      'texture': 12,
      'prepared': 'item-0',
      'preview': {'texture': 8, 'width': 320, 'height': 180},
    });
    expect(p.preview.value?.id, 'item-0');
    p.select(0, scrolling: true, initialPosition: const Duration(seconds: 3));
    expect(p.preview.value?.id, isNot('item-0'));
    p.settle(0);
    expect(p.surface.value, isNull);
    final request = last('activate').arguments as Map;
    expect(request['position'], 3000);
    expect(request.containsKey('resumeToken'), isFalse);
    expect(request['play'], isTrue);
    expect(calls.where((c) => c.method == 'seek'), isEmpty);
    await frame(position: 3180);
    p.select(1, initialPosition: Duration.zero);
    p.settle(1);
    expect(last('activate').arguments['position'], 0);
    expect(last('activate').arguments['fresh'], isTrue);
    p.stop();
  });

  testWidgets('native clock samples once without changing playback', (t) async {
    final p = feed();
    expect(await p.readPosition(), isNull);
    expect(calls.where((c) => c.method == 'position'), isEmpty);
    await frame();
    answer = (c) async => c.method == 'position' ? 1534 : null;
    expect(await p.readPosition(), const Duration(milliseconds: 1534));
    expect(last('position').arguments['token'], token);
    expect(p.value.position.inMilliseconds, 1300);
    expect(p.playWhenReady, isTrue);
    expect(calls.where((c) => c.method == 'pause'), isEmpty);
    answer = (c) async => -1;
    expect(await p.readPosition(), isNull);
    p.stop();
  });

  testWidgets('ignore late clock samples across seeks and selections', (
    t,
  ) async {
    final p = feed();
    await frame();
    var reply = Completer<int>();
    answer = (c) async => c.method == 'position' ? reply.future : null;
    final beforeSeek = p.readPosition();
    p.seekTo(const Duration(seconds: 2));
    expect(await p.readPosition(), isNull);
    await frame(
      position: 2000,
      serial: last('seek').arguments['serial'] as int,
    );
    reply.complete(1350);
    expect(await beforeSeek, isNull);
    reply = Completer<int>();
    final beforeSwitch = p.readPosition();
    p.select(1);
    await frame(position: 0);
    reply.complete(2030);
    expect(await beforeSwitch, isNull);
    p.stop();
  });

  testWidgets(
    'rapid jumps accumulate, clamp and ignore stale seek acknowledgements',
    (t) async {
      final p = feed();
      await frame();
      p.seekForward(const Duration(milliseconds: 800));
      final first = last('seek').arguments['serial'] as int;
      p.seekBackward(const Duration(milliseconds: 400));
      await frame(position: 2100, serial: first);
      p.seekForward(const Duration(seconds: 1));
      expect(last('seek').arguments['position'], 2700);
      p.seekForward();
      expect(last('seek').arguments['position'], 5000);
      p.seekBackward();
      expect(last('seek').arguments['position'], 0);
      await frame(
        position: 500,
        serial: last('seek').arguments['serial'] as int,
      );
      p.seekForward(const Duration(seconds: 1));
      expect(last('seek').arguments['position'], 1500);
      expect(
        () => p.seekBackward(const Duration(milliseconds: -1)),
        throwsArgumentError,
      );
      p.stop();
    },
  );

  testWidgets('a hold can slow down and speed up without changing the preset', (
    tester,
  ) async {
    final p = feed();
    await frame();
    p.setSpeed(1.25);
    p.pause();
    p.fastForward();
    expect(p.playWhenReady, isTrue);
    expect(p.speed, 2);
    for (final rate in [.1, .25, 2.0, 3.0, 4.0, .25]) {
      p.fastForward(rate);
      expect(p.isFastForwarding, isTrue);
      expect(p.speed, rate);
      expect(last('speed').arguments['speed'], rate);
    }
    for (final invalid in [0.0, .09, 4.1, double.infinity, double.nan]) {
      expect(() => p.fastForward(invalid), throwsRangeError);
      expect(() => p.setSpeed(invalid), throwsRangeError);
    }
    expect(p.speed, .25);
    p.endFastForward();
    expect(p.isFastForwarding, isFalse);
    expect(p.speed, 1.25);
    expect(last('speed').arguments['speed'], 1.25);
    p.fastForward(.25);
    p.pause();
    expect(p.isFastForwarding, isFalse);
    expect(p.speed, 1.25);
    for (final rate in [.1, 4.0]) {
      p.setSpeed(rate);
      expect(last('speed').arguments['speed'], rate);
    }
    p.stop();
  });

  testWidgets('mute restores sound and a speed hold never follows a swipe', (
    t,
  ) async {
    final p = feed(muted: true);
    await frame();
    p.unmute();
    expect(p.volume, 1);
    p.setVolume(0.24);
    p.mute();
    p.mute();
    p.toggleMute();
    expect(p.volume, 0.24);
    p.setLooping(false);
    expect(last('loop').arguments['loop'], isFalse);
    p.setSpeed(1.5);
    p.fastForward();
    expect(p.speed, 2);
    p.endFastForward();
    expect(p.speed, 1.5);
    p.fastForward(3);
    p.select(1, scrolling: true);
    expect(p.isFastForwarding, isFalse);
    p.settle(1);
    final data = last('activate').arguments;
    expect([data['speed'], data['loop'], data['volume']], [1.5, false, 0.24]);
    expect(() => p.fastForward(double.nan), throwsRangeError);
    await expectLater(p.playReverse(4), throwsRangeError);
    await expectLater(
      p.thumbnailAt(Duration.zero, maxSize: 4096),
      throwsRangeError,
    );
    p.stop();
  });

  testWidgets(
    'play intent changes immediately during opens, drags and replays',
    (t) async {
      final p = feed();
      expect(p.playWhenReady, isTrue);
      expect(p.value.isPlaying, isFalse);
      p.pause();
      expect(p.playWhenReady, isFalse);
      p.select(1, scrolling: true);
      expect(p.playWhenReady, isTrue);
      p.togglePlayPause();
      expect(p.playWhenReady, isFalse);
      p.settle(1);
      expect(last('activate').arguments['play'], isFalse);
      p.play();
      expect(p.playWhenReady, isTrue);
      await frame(phase: 'ended');
      expect(p.playWhenReady, isFalse);
      p.togglePlayPause();
      p.togglePlayPause();
      expect(calls.map((e) => e.method).toList().sublist(calls.length - 2), [
        'play',
        'pause',
      ]);
      p.play();
      p.stop();
      expect(p.playWhenReady, isFalse);
    },
  );

  testWidgets('ownership, transport gestures and interrupted playback', (
    t,
  ) async {
    final p = feed();
    await frame();
    p.togglePlayPause();
    p.togglePlayPause();
    expect(calls.map((e) => e.method).toList().sublist(1), ['pause', 'play']);
    p.fastForward();
    await event('interrupted', {});
    expect(p.speed, 1);
    expect(calls.last.method, 'pause');
    expect(await p.stepBackward(), isTrue);
    expect(last('step').arguments['direction'], -1);
    expect(await p.stepForward(), isTrue);
    expect(last('step').arguments['direction'], 1);
    expect(await p.playReverse(0.5), isTrue);
    expect(last('reverse').arguments['speed'], 0.5);
    final other = feed();
    expect(p.next(), isFalse);
    expect(await p.stepForward(), isFalse);
    expect(p.previous(), isFalse);
    expect(await p.playReverse(), isFalse);
    expect(await p.thumbnailAt(Duration.zero), isNull);
    other.stop();
  });

  testWidgets('resume follows stable identities and has a fixed upper bound', (
    t,
  ) async {
    final p = feed(resume: true, count: 36);
    expect(p.previous(), isFalse);
    await frame(position: 923);
    final firstToken = token;
    p.next();
    await frame(position: 321);
    p.previous();
    expect(last('activate').arguments['position'], 923);
    expect(last('activate').arguments['resumeToken'], firstToken);
    await frame(position: 1200);
    p.next();
    final changed = videos(36)..[0] = FeedVideo.asset('item-0', 'new.mp4');
    p.replaceVideos(changed);
    p.previous();
    expect(last('activate').arguments['position'], 0);
    expect(last('activate').arguments.containsKey('resumeToken'), isFalse);
    for (var i = 0; i < 35; i++) {
      await frame();
      expect(p.next(), isTrue);
    }
    expect(p.next(), isFalse);
    p.settle(0);
    expect(last('activate').arguments['position'], 0);
    p.stop();
  });

  testWidgets('a pending seek outranks the picture parked before the seek', (
    t,
  ) async {
    final p = feed(resume: true);
    await frame(position: 920);
    p.seekTo(const Duration(milliseconds: 2400));
    p.select(1, scrolling: true);
    p.settle(0);
    final activation = last('activate').arguments as Map;
    expect(activation['position'], 2400);
    expect(activation.containsKey('resumeToken'), isFalse);
    p.stop();
  });

  testWidgets('stale captions and track handles never reach a new selection', (
    t,
  ) async {
    final p = feed();
    await frame();
    final old = token;
    final list = await p.getTracks();
    expect(list.audio.single.language, 'es');
    expect(list.qualities.last.isLimit, isTrue);
    expect(list.audio.single.selected, isTrue);
    expect(await p.selectSubtitleTrack(list.audio.first), isFalse);
    expect(await p.selectSubtitleTrack(list.subtitles.first), isTrue);
    await event('caption', {'text': 'First'});
    expect(p.caption.value, 'First');
    expect(await p.selectSubtitleTrack(null), isTrue);
    expect(p.caption.value, isEmpty);
    expect(last('track').arguments['key'], isNull);
    expect(await p.setQuality(list.qualities.last), isTrue);
    expect(last('track').arguments['key'], 'low');
    p.next();
    await frame();
    await event('caption', {'token': old, 'text': 'wrong'});
    expect(p.caption.value, isEmpty);
    expect(await p.selectAudioTrack(list.audio.first), isFalse);
    expect(await p.setQuality(list.qualities.first), isFalse);
    expect((await p.getTracks()).qualities.first.isRendition, isTrue);
    p.stop();
  });

  testWidgets(
    'a rejected adaptive selection returns to automatic quality once',
    (t) async {
      final p = feed();
      await frame();
      final variant = (await p.getTracks()).qualities.last;
      expect(await p.setQuality(variant), isTrue);
      await event('error', {'failure': 'unsupported'});
      expect(last('activate').arguments['item']['uri'], 'file:///base/0.mp4');
      expect(last('activate').arguments['position'], 1300);
      await frame();
      expect(await p.setQuality(variant), isFalse);
      await event('error', {'failure': 'unsupported'});
      expect(p.value.phase, FeedPhase.failed);
      expect(calls.where((c) => c.method == 'activate'), hasLength(2));
      p.stop();
    },
  );

  testWidgets(
    'rendition selection preserves pause and recovers to original once',
    (t) async {
      final p = feed();
      await frame();
      p.pause();
      final track = (await p.getTracks()).qualities.first;
      expect(await p.setQuality(track), isTrue);
      final chosen = last('activate').arguments;
      expect(chosen['item'], {'id': 'item-0', 'uri': 'file:///small/0.mp4'});
      expect(chosen['play'], isFalse);
      expect(chosen['position'], 1300);
      await event('error', {'failure': 'unsupported'});
      expect(last('activate').arguments['item']['uri'], 'file:///base/0.mp4');
      await event('error', {'failure': 'unsupported'});
      expect(p.value.phase, FeedPhase.failed);
      expect(calls.where((c) => c.method == 'activate'), hasLength(3));
      p.stop();
    },
  );

  for (final reason in ['memoryPressure', 'decoderLost']) {
    testWidgets('a named quality respects $reason and skips the failed URL', (
      t,
    ) async {
      final lighter = Uri.file('/small.mp4');
      final p = FeedPlayerController(
        videos: [
          FeedVideo(
            id: 'large',
            uri: Uri.file('/large.mp4'),
            alternative: lighter,
            qualities: {'small': lighter},
          ),
          FeedVideo.asset('next', 'next.mp4'),
        ],
      );
      addTearDown(p.dispose);
      p.select(0);
      await frame();
      expect(await p.setQuality((await p.getTracks()).qualities.first), isTrue);
      await event('error', {'failure': reason});
      await t.pump(const Duration(seconds: 1));
      expect(p.value.failure?.name, reason);
      expect(calls.where((c) => c.method == 'activate'), hasLength(2));
      expect(p.next(), isTrue);
      await frame();
      expect(p.value.id, 'next');
      expect(p.value.isPlaying, isTrue);
      p.stop();
    });
  }

  testWidgets('a different lighter file can replace a refused manual quality', (
    t,
  ) async {
    final p = FeedPlayerController(
      videos: [
        FeedVideo(
          id: 'movie',
          uri: Uri.file('/original.mp4'),
          alternative: Uri.file('/light.mp4'),
          qualities: {'4K': Uri.file('/4k.mp4')},
        ),
      ],
    );
    addTearDown(p.dispose);
    p.select(0);
    await frame();
    p.pause();
    expect(await p.setQuality((await p.getTracks()).qualities.first), isTrue);
    await event('error', {'failure': 'memoryPressure'});
    final replacement = last('activate').arguments;
    expect(replacement['item']['uri'], 'file:///light.mp4');
    expect(replacement['position'], 1300);
    expect(replacement['play'], isFalse);
    await frame(phase: 'paused');
    expect(p.value.usedAlternative, isTrue);
    expect((await p.getTracks()).qualities.first.selected, isFalse);
    p.stop();
  });

  test(
    'sustained frame drops release a manual quality after shedding preloads',
    () async {
      final p = feed();
      await frame();
      final chosen = (await p.getTracks()).qualities.first;
      expect(await p.setQuality(chosen), isTrue);
      await frame();
      // PlaybackHealth uses the controller's monotonic clock. Each interval
      // must span one 700 ms window to exercise the actual pressure path.
      const window = Duration(milliseconds: 750);
      await Future<void>.delayed(window);
      await frame(position: 2050, frames: 14, dropped: 9);
      expect(last('trim').arguments['token'], token);
      expect(last('activate').arguments['item']['uri'], 'file:///small/0.mp4');
      await Future<void>.delayed(window);
      await frame(position: 2800, frames: 21, dropped: 18);
      expect(last('activate').arguments['item']['uri'], 'file:///base/0.mp4');
      expect(last('activate').arguments['position'], 2800);
      expect(last('activate').arguments['single'], isTrue);
      expect(calls.where((c) => c.method == 'activate'), hasLength(3));
      p.stop();
    },
  );

  testWidgets('only latest preview for current clip can return data', (
    t,
  ) async {
    final p = feed();
    await frame();
    final pending = <Completer<Uint8List>>[];
    answer = (c) async {
      if (c.method != 'thumbnail') return null;
      final request = Completer<Uint8List>();
      pending.add(request);
      return request.future;
    };
    final superseded = List.generate(
      20,
      (i) => p.thumbnailAt(Duration(milliseconds: i)),
    );
    final a = p.thumbnailAt(Duration.zero);
    await t.pump();
    expect(await Future.wait(superseded), everyElement(isNull));
    expect(pending, hasLength(1));
    final b = p.thumbnailAt(const Duration(milliseconds: 80));
    await t.pump();
    pending[1].complete(Uint8List.fromList([8]));
    expect(await b, [8]);
    pending[0].complete(Uint8List.fromList([4]));
    expect(await a, isNull);
    final c = p.thumbnailAt(Duration.zero);
    await t.pump();
    p.trimMemory();
    pending.last.complete(Uint8List(1));
    expect(await c, isNull);
    final d = p.thumbnailAt(Duration.zero);
    await t.pump();
    p.next();
    pending.last.complete(Uint8List(1));
    expect(await d, isNull);
    p.stop();
  });

  testWidgets(
    'unsupported controls and timed out queries leave the clip usable',
    (t) async {
      final p = feed();
      await frame();
      final unresolved = Completer<Object?>();
      answer = (c) async {
        if (c.method == 'thumbnail') return unresolved.future;
        if (c.method == 'pipSupported' ||
            c.method == 'enterPip' ||
            c.method == 'track') {
          throw PlatformException(code: 'unavailable');
        }
        return null;
      };
      expect(await p.isPictureInPictureSupported(), isFalse);
      expect(await p.enterPictureInPicture(), isFalse);
      expect(await p.selectSubtitleTrack(null), isFalse);
      final preview = p.thumbnailAt(Duration.zero);
      await t.pump();
      await t.pump(const Duration(seconds: 7));
      expect(await preview, isNull);
      unresolved.complete(null);
      expect(p.value.phase, FeedPhase.playing);
      expect(calls.where((c) => c.method == 'release'), isEmpty);
      p.stop();
    },
  );

  testWidgets(
    'PiP foreground handoff keeps the player, dismissal releases it',
    (t) async {
      final p = feed();
      await frame();
      expect(await p.enterPictureInPicture(), isTrue);
      p.didChangeAppLifecycleState(AppLifecycleState.inactive);
      await event('pip', {'active': false});
      await t.pump(const Duration(milliseconds: 200));
      p.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(p.value.hasFrame, isTrue);
      expect(calls.where((c) => c.method == 'activate'), hasLength(1));
      expect(await p.enterPictureInPicture(), isTrue);
      p.didChangeAppLifecycleState(AppLifecycleState.paused);
      await event('pip', {'active': false});
      await t.pump(const Duration(seconds: 1));
      expect(p.value.playerCount, 0);
      expect(calls.last.method, 'release');
      p.stop();
    },
  );

  testWidgets('background audio is opt-in and cannot leak across swipes', (
    t,
  ) async {
    final p = feed(muted: true);
    await frame();
    expect(await p.setBackgroundAudio(true), isFalse);
    p.unmute();
    expect(await p.setBackgroundAudio(true), isTrue);
    p.didChangeAppLifecycleState(AppLifecycleState.paused);
    await t.pump(const Duration(seconds: 20));
    expect(p.value.hasFrame, isTrue);
    expect(calls.last.method, 'visibility');
    expect(calls.last.arguments['visible'], isFalse);
    p.didChangeAppLifecycleState(AppLifecycleState.resumed);
    p.next();
    expect(p.backgroundAudioEnabled, isFalse);
    await frame();
    p.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(calls.last.method, 'release');
    p.stop();
  });

  testWidgets('swipe cancels in-flight system control requests', (t) async {
    final p = feed();
    await frame();
    final reply = Completer<bool>();
    answer = (c) async => c.method == 'enterPip' ? reply.future : null;
    final pending = p.enterPictureInPicture();
    p.next();
    reply.complete(true);
    expect(await pending, isFalse);
    expect(p.isInPictureInPicture, isFalse);
    p.stop();
  });

  testWidgets('hidden selections release audio and defer the new player', (
    t,
  ) async {
    for (final scrolling in [false, true]) {
      final p = feed();
      await frame();
      expect(await p.setBackgroundAudio(true), isTrue);
      p.didChangeAppLifecycleState(AppLifecycleState.paused);
      p.select(1, scrolling: scrolling);
      await t.pump(const Duration(seconds: 1));
      expect(calls.last.method, 'release');
      expect(p.backgroundAudioEnabled, isFalse);
      expect(p.value.playerCount, 0);
      p.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(last('activate').arguments['item']['id'], 'item-1');
      p.stop();
    }
  });

  testWidgets('pause, mute and end release the system playback session', (
    t,
  ) async {
    final p = feed();
    await frame();
    expect(await p.setBackgroundAudio(true), isTrue);
    p.pause();
    expect(p.backgroundAudioEnabled, isFalse);
    expect(last('backgroundAudio').arguments['enabled'], isFalse);
    expect(await p.setBackgroundAudio(true), isFalse);
    p.play();
    await frame();
    expect(await p.setBackgroundAudio(true), isTrue);
    p.mute();
    expect(p.backgroundAudioEnabled, isFalse);
    expect(last('backgroundAudio').arguments['enabled'], isFalse);
    p.unmute();
    expect(await p.setBackgroundAudio(true), isTrue);
    p.didChangeAppLifecycleState(AppLifecycleState.paused);
    await frame(phase: 'ended', position: 5000);
    expect(calls.last.method, 'release');
    expect(p.backgroundAudioEnabled, isFalse);
    expect(p.value.playerCount, 0);
    p.stop();
  });

  testWidgets('an explicit disable cancels a pending background audio start', (
    t,
  ) async {
    final p = feed();
    await frame();
    final started = Completer<bool>();
    answer = (c) async => c.method != 'backgroundAudio'
        ? null
        : c.arguments['enabled'] == true
        ? started.future
        : true;
    final pending = p.setBackgroundAudio(true);
    expect(await p.setBackgroundAudio(false), isTrue);
    started.complete(true);
    expect(await pending, isFalse);
    expect(last('backgroundAudio').arguments['enabled'], isFalse);
    expect(p.backgroundAudioEnabled, isFalse);
    expect(p.value.isPlaying, isTrue);
    p.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(p.value.playerCount, 0);
    p.stop();
  });

  testWidgets('a late service start cannot undo a pause', (t) async {
    final p = feed();
    await frame();
    final started = Completer<bool>();
    answer = (c) async =>
        c.method == 'backgroundAudio' && c.arguments['enabled'] == true
        ? started.future
        : null;
    final pending = p.setBackgroundAudio(true);
    p.pause();
    started.complete(true);
    expect(await pending, isFalse);
    expect(last('backgroundAudio').arguments['enabled'], isFalse);
    expect(p.backgroundAudioEnabled, isFalse);
    p.stop();
  });

  testWidgets('intentional audio-only playback can stop without a texture', (
    t,
  ) async {
    for (final ended in [false, true]) {
      final p = feed();
      await frame();
      expect(await p.setBackgroundAudio(true), isTrue);
      p.didChangeAppLifecycleState(AppLifecycleState.paused);
      await event('state', {
        'phase': ended ? 'ended' : 'playing',
        'duration': 5000,
        'position': ended ? 5000 : 3400,
        'players': 1,
        'audioSelected': true,
      });
      expect(p.value.hasFrame, isFalse);
      if (!ended) expect(await p.setBackgroundAudio(false), isTrue);
      expect(p.backgroundAudioEnabled, isFalse);
      expect(p.value.failure, isNull);
      expect(p.value.playerCount, 0);
      p.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(last('activate').arguments['position'], ended ? 0 : 3400);
      expect(last('activate').arguments['play'], !ended);
      p.stop();
    }
  });
}

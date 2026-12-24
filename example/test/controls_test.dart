import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_native_video_player_example/main.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('flutter_native_video_player');
final calls = <MethodCall>[];
final messenger =
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
MethodCall last(String method) =>
    calls.lastWhere((call) => call.method == method);

Future<void> event(String kind, Map<String, Object> data) =>
    messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        MethodCall('event', {
          'token': last('activate').arguments['token'],
          'kind': kind,
          ...data,
        }),
      ),
      (_) {},
    );

Future<void> progress(int position, {String phase = 'playing'}) =>
    event('state', {
      'phase': phase,
      'texture': 12,
      'width': 320,
      'height': 180,
      'players': 1,
      'duration': 10000,
      'position': position,
      'seekable': true,
      'audioSelected': true,
    });

Future<FeedPlayerController> display(WidgetTester t) async {
  final p = FeedPlayerController(videos: demoVideos(3));
  addTearDown(p.dispose);
  await t.pumpWidget(MaterialApp(home: ExampleFeed(controller: p)));
  await progress(5000);
  await t.pumpAndSettle();
  return p;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'tracks' => [
          {'type': 'audio', 'label': 'English', 'key': 'a'},
          {'type': 'subtitle', 'label': 'Español', 'key': 's'},
          {'type': 'video', 'label': '360p', 'key': 'v'},
        ],
        'track' ||
        'pipSupported' ||
        'backgroundAudio' ||
        'enterPip' ||
        'step' => true,
        _ => null,
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  testWidgets('progress changes the timeline and reuses unchanged buttons', (
    t,
  ) async {
    final p = await display(t);
    final buttons = find.byType(IconButton);
    final before = t.widgetList<IconButton>(buttons).toList();
    expect(before, hasLength(5));
    for (final ms in [5200, 5400, 5600]) {
      await progress(ms);
      await t.pump();
      expect(t.widget<Slider>(find.byKey(const Key('seek'))).value, ms);
      expect(t.widgetList<IconButton>(buttons), orderedEquals(before));
    }
    p.pause();
    await progress(5600, phase: 'paused');
    await t.pump();
    expect(find.byTooltip('Play'), findsOneWidget);
    expect(t.widgetList<IconButton>(buttons).first, same(before.first));
    await t.pumpWidget(const SizedBox.shrink());
    p.dispose();
  });

  testWidgets('the button matches the next action during a rebuffer', (
    t,
  ) async {
    final p = await display(t);
    await progress(1100, phase: 'buffering');
    await t.pump();
    expect(p.value.isPlaying, isFalse);
    await t.tap(find.byTooltip('Pause'));
    await t.pump();
    expect(calls.last.method, 'pause');
    expect(p.playWhenReady, isFalse);
    await t.tap(find.byTooltip('Play'));
    await t.pump();
    expect(calls.last.method, 'play');
    expect(p.playWhenReady, isTrue);
    expect(find.byTooltip('Pause'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    p.dispose();
  });

  testWidgets(
    'tap, double tap and a cancelled 2x hold respect the previous speed',
    (t) async {
      final p = await display(t);
      p.setSpeed(1.5);
      final long = await t.startGesture(const Offset(220, 190));
      await t.pump(const Duration(milliseconds: 600));
      expect(p.speed, 2);
      await long.cancel();
      await t.pumpAndSettle();
      expect(p.speed, 1.5);
      for (final x in [50.0, 720.0]) {
        await t.tapAt(Offset(x, 180));
        await t.pump(const Duration(milliseconds: 80));
        await t.tapAt(Offset(x, 180));
        await t.pumpAndSettle();
        expect(last('seek').arguments['position'], x < 100 ? 3000 : 5000);
      }
      await t.tapAt(const Offset(180, 180));
      await t.pump(const Duration(milliseconds: 380));
      expect(last('pause').method, 'pause');
      await t.pumpWidget(const SizedBox.shrink());
      p.dispose();
    },
  );

  testWidgets('the slider survives a swipe and ignores the previous drag', (
    t,
  ) async {
    final p = await display(t);
    final slider = find.byKey(const Key('seek'));
    final element = t.element(slider);
    final drag = await t.startGesture(t.getCenter(slider));
    await drag.moveBy(const Offset(60, 0));
    await t.pump(const Duration(milliseconds: 20));
    expect(last('pause').method, 'pause');
    expect(p.next(), isTrue);
    await t.pump();
    expect(slider, findsNothing);
    await progress(1400, phase: 'paused');
    await t.pump();
    expect(t.element(slider), same(element));
    await drag.moveBy(const Offset(40, 0));
    await drag.up();
    await t.pumpAndSettle();
    expect(t.widget<Slider>(slider).value, 1400);
    expect(p.value.index, 1);
    expect(calls.where((c) => c.method == 'seek'), isEmpty);
    expect(calls.where((c) => c.method == 'play'), isEmpty);
    expect(calls.where((c) => c.method == 'thumbnail'), isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
    p.dispose();
  });

  testWidgets('a stale slider cannot pause a selection before the next build', (
    t,
  ) async {
    final p = await display(t);
    final slider = t.widget<Slider>(find.byKey(const Key('seek')));
    expect(p.next(), isTrue);
    slider.onChangeStart!(800);
    slider.onChanged!(1000);
    slider.onChangeEnd!(1200);
    await t.pump(const Duration(milliseconds: 150));
    expect(calls.where((c) => c.method == 'pause'), isEmpty);
    expect(calls.where((c) => c.method == 'seek'), isEmpty);
    expect(calls.where((c) => c.method == 'thumbnail'), isEmpty);
    expect(p.value.index, 1);
    await t.pumpWidget(const SizedBox.shrink());
    p.dispose();
  });

  testWidgets('the slider previews while paused and resumes only at commit', (
    t,
  ) async {
    final p = await display(t);
    final slider = find.byKey(const Key('seek'));
    final drag = await t.startGesture(t.getCenter(slider));
    await drag.moveBy(const Offset(42, 0));
    await drag.moveBy(const Offset(25, 0));
    for (var i = 0; i < 8; i++) {
      await drag.moveBy(const Offset(4, 0));
      await t.pump(const Duration(milliseconds: 30));
    }
    expect(calls.where((c) => c.method == 'thumbnail'), hasLength(2));
    expect(
      calls.map((c) => c.method),
      containsAllInOrder(['pause', 'thumbnail']),
    );
    expect(calls.where((c) => c.method == 'seek'), isEmpty);
    await drag.up();
    await t.pumpAndSettle();
    expect(
      calls.map((c) => c.method),
      containsAllInOrder(['thumbnail', 'seek', 'play']),
    );
    expect(last('seek').arguments['position'], greaterThan(5000));
    expect(p.value.index, 0);
    await t.pumpWidget(const SizedBox.shrink());
    p.dispose();
  });

  testWidgets(
    'controls move the Flutter pager and render captions only for the active clip',
    (t) async {
      final p = await display(t);
      p.setVolume(0.35);
      await t.tap(find.byTooltip('Mute'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Unmute'));
      await t.pumpAndSettle();
      expect(p.volume, 0.35);
      await event('caption', {'text': 'First'});
      await t.pump();
      expect(find.text('First'), findsOneWidget);
      await t.tap(find.byTooltip('Next'));
      await t.pumpAndSettle();
      expect(p.value.index, 1);
      expect(find.text('First'), findsNothing);
      expect(t.widget<PageView>(find.byType(PageView)).controller!.page, 1);
      await t.tap(find.byTooltip('Previous'));
      await t.pumpAndSettle();
      expect(p.value.index, 0);
      expect(calls.where((c) => c.method == 'activate'), hasLength(3));
      await t.pumpWidget(const SizedBox.shrink());
      p.dispose();
    },
  );

  testWidgets('replay reuses the clip and stop releases it until Play', (
    t,
  ) async {
    final p = await display(t);
    p.pause();
    await t.tap(find.byTooltip('Playback settings'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Replay'));
    await t.pumpAndSettle();
    expect(last('seek').arguments['position'], 0);
    expect(calls.last.method, 'play');
    expect(calls.where((c) => c.method == 'activate'), hasLength(1));
    await t.tap(find.byTooltip('Playback settings'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Stop'));
    await t.pumpAndSettle();
    expect(p.value.phase, FeedPhase.idle);
    expect(calls.last.method, 'release');
    await t.tap(find.byTooltip('Play'));
    await t.pumpAndSettle();
    expect(last('activate').arguments['item']['id'], 'clip-0');
    expect(calls.where((c) => c.method == 'activate'), hasLength(2));
    await t.pumpWidget(const SizedBox.shrink());
    p.dispose();
  });

  testWidgets(
    'small Flutter layouts expose track selection and playback settings',
    (t) async {
      await t.binding.setSurfaceSize(const Size(320, 560));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final p = await display(t);
      await t.tap(find.byTooltip('Playback settings'));
      await t.pumpAndSettle();
      await t.tap(find.text('1.5×'));
      await t.pumpAndSettle();
      expect(p.speed, 1.5);
      await t.ensureVisible(find.text('Loop'));
      await t.tap(find.text('Loop'));
      await t.pumpAndSettle();
      expect(p.loop, isFalse);
      await t.ensureVisible(find.text('Subtitles'));
      await t.tap(find.text('Subtitles'));
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('Español'));
      await t.tap(find.text('Español'));
      await t.pumpAndSettle();
      expect(last('track').arguments['key'], 's');
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      p.dispose();
    },
  );
}

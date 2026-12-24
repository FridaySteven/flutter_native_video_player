import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'pixel_support.dart';
import 'support.dart';

// The synthetic testsrc2 pattern has six bands. Check their channel order
// in the actual Flutter image without requiring identical colour conversion.
// A few samples can be covered by the moving foreground shapes.
int bandMatches(Capture image, Rect rect, bool rotated) {
  var matches = 0;
  for (var band = 0; band < 6; band++) {
    // Red, green, yellow, blue, magenta and cyan in RGB bit order.
    final mask = band + 1;
    final across = (band + 0.5) / 6;
    for (var sample = 1; sample <= 9; sample++) {
      final along = sample / 10;
      final x = (rect.left + rect.width * (rotated ? along : across)).floor();
      final y = (rect.top + rect.height * (rotated ? 1 - across : along))
          .floor();
      final offset = 4 * (y * image.width + x);
      var brightestOff = 0;
      var dimmestOn = 255;
      for (var c = 0; c < 3; c++) {
        final value = image.rgba.getUint8(offset + c);
        if ((mask & (1 << c)) != 0) {
          dimmestOn = math.min(dimmestOn, value);
        } else {
          brightestOff = math.max(brightestOff, value);
        }
      }
      if (dimmestOn - brightestOff >= 16 &&
          image.rgba.getUint8(offset + 3) >= 240) {
        matches++;
      }
    }
  }
  return matches;
}

int changedPixels(Capture first, Capture second, Rect rect) {
  var count = 0;
  for (var y = rect.top.ceil(); y < rect.bottom.floor(); y++) {
    for (var x = rect.left.ceil(); x < rect.right.floor(); x++) {
      final offset = 4 * (y * first.width + x);
      for (var c = 0; c < 3; c++) {
        final delta =
            first.rgba.getUint8(offset + c) - second.rgba.getUint8(offset + c);
        if (delta.abs() > 32) {
          count++;
          break;
        }
      }
    }
  }
  return count;
}

// Keep readbacks out of the timing tests so they cannot inflate decoder or
// frame delivery costs. The screen is sampled once per selected timestamp.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const selection = String.fromEnvironment('OUTPUT_CLIPS');
  final names = selection.split(',');
  testWidgets(
    'every generated format paints a moving, oriented Flutter texture',
    (tester) async {
      final manifest =
          (jsonDecode(await rootBundle.loadString('assets/bench-matrix.json'))
                  as List)
              .cast<Map>();
      final fixtures = manifest
          .where((fixture) => names.contains(fixture['file']))
          .toList();
      expect(fixtures.map((f) => f['file']), names);
      final adapter = LocalVideoCompatibility(maxInputPixels: 8192 * 4320);
      final controller = FeedPlayerController(
        videos: [
          for (final name in names) FeedVideo.asset(name, 'assets/$name'),
          FeedVideo.asset('recovery', 'assets/portrait.mp4'),
        ],
        loop: false,
        compatibility: adapter,
      )..setVolume(0.001);
      addTearDown(controller.dispose);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: RepaintBoundary(
              key: boundary,
              child: SizedBox.square(
                dimension: 240,
                child: ValueListenableBuilder(
                  valueListenable: controller,
                  builder: (_, state, _) => NativeVideoSurface(
                    controller: controller,
                    videoId: state.id ?? '',
                    fit: BoxFit.contain,
                    placeholder: const ColoredBox(color: Color(0xff00ff00)),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final problems = <String>[];
      for (var i = 0; i < fixtures.length; i++) {
        final fixture = fixtures[i];
        final name = names[i];
        controller.settle(i);
        Future<Capture> sample(int ms) async {
          await waitFor(
            tester,
            controller,
            (s) =>
                s.index == i && s.hasFrame && s.position.inMilliseconds >= ms,
            timeoutMs: 55000,
          );
          await tester.pump();
          return capture(boundary);
        }

        final first = await sample(400);
        final initial = controller.value;
        final start = initial.position.inMilliseconds;
        final second = await sample(start + 600);
        final state = controller.value;
        expect(state.id, name);
        expect(state.attempts, initial.attempts);
        expect(state.textureId, initial.textureId);
        expect(state.usedAlternative, initial.usedAlternative);
        expect((state.width, state.height), (initial.width, initial.height));
        expect(state.playerCount, inInclusiveRange(1, 2));
        final copy = adapter.cached(controller.videos[i].uri);
        if (state.usedAlternative) expect(copy, isNotNull);
        final bounds = Size(first.width.toDouble(), first.height.toDouble());
        final source = Size(
          (fixture['width'] as int).toDouble(),
          (fixture['height'] as int).toDouble(),
        );
        final size = applyBoxFit(BoxFit.contain, source, bounds).destination;
        final rect = Alignment.center.inscribe(size, Offset.zero & bounds);
        final rotated = name == 'bench-rotated.mp4';
        final before = bandMatches(first, rect, rotated);
        final after = bandMatches(second, rect, rotated);
        final changed = changedPixels(first, second, rect);
        logCase('OUTPUT', {
          'id': name,
          'sha256': fixture['sha256'],
          'fromMs': start,
          'toMs': state.position.inMilliseconds,
          'before': before,
          'after': after,
          'changed': changed,
          'pixels': (rect.width * rect.height).round(),
          'rotation': state.rotation,
          'alternative': state.usedAlternative,
          'route': !state.usedAlternative
              ? 'original'
              : adapter.isRemuxed(copy!)
              ? 'remuxed'
              : 'encoded',
          'width': state.width,
          'height': state.height,
        });
        if (math.min(before, after) < 36 || changed < 16) {
          problems.add(
            '$name bands $before / $after of 54, $changed changed pixels',
          );
        }
      }
      controller.settle(names.length);
      await moving(tester, controller, names.length);
      logCase('RECOVERY', describe(controller.value));
      expect(problems, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  final large = Platform.isIOS ? 'bench-avc-4320.mp4' : 'bench-avc-2160.mp4';
  if (names.contains(large)) {
    testWidgets(
      'pausing, seeking and replacing a large first picture cancel delayed starts',
      (tester) async {
        final player = FeedPlayerController(
          videos: [
            FeedVideo.asset(large, 'assets/$large'),
            FeedVideo.asset('blue', 'assets/check-blue.mp4'),
          ],
          muted: true,
          loop: false,
        );
        addTearDown(player.dispose);
        final boundary = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(key: boundary, child: surface(player)),
        );
        if (Platform.isIOS) {
          // Leave while the high-resolution start is still pending. Wait
          // beyond the preroll deadline on a paused replacement, so a late
          // callback starting either clip cannot escape observation.
          player.settle(0);
          await tester.pump(const Duration(milliseconds: 100));
          final pending = !player.value.hasFrame;
          player.select(1, autoplay: false);
          player.settle(1);
          await waitFor(
            tester,
            player,
            (s) => s.id == 'blue' && s.hasFrame && s.phase == FeedPhase.paused,
          );
          await tester.pump(const Duration(milliseconds: 1100));
          expect(player.value.phase, FeedPhase.paused);
          expect(player.value.id, 'blue');
          expect(player.value.position.inMilliseconds, lessThan(100));
          final rgb = await centerRgb(boundary);
          expect(rgb[2], greaterThan(180));
          expect(rgb.take(2), everyElement(lessThan(65)));
          logCase('CANCEL_START', {
            'id': large,
            'pending': pending,
            'replacementMs': player.value.position.inMilliseconds,
            'rgb': rgb,
          });
          player.stop();
        }
        player.settle(0);
        await waitFor(tester, player, (s) => s.hasFrame);
        player.pause();
        await waitFor(tester, player, (s) => s.phase == FeedPhase.paused);
        final pausedAt = player.value.position.inMilliseconds;
        await tester.pump(const Duration(milliseconds: 600));
        expect(player.value.phase, FeedPhase.paused);
        expect(player.value.position.inMilliseconds, closeTo(pausedAt, 50));
        player.seekTo(const Duration(milliseconds: 1000));
        await waitFor(
          tester,
          player,
          (s) =>
              s.hasFrame &&
              s.phase == FeedPhase.paused &&
              (s.position.inMilliseconds - 1000).abs() < 100,
        );
        player.play();
        await waitFor(
          tester,
          player,
          (s) => s.isPlaying && s.position.inMilliseconds > 1200,
        );
        player.settle(1);
        await moving(tester, player, 1);
        player.settle(0);
        await waitFor(tester, player, (s) => s.index == 0 && s.hasFrame);
        player.select(1, autoplay: false);
        player.settle(1);
        await waitFor(
          tester,
          player,
          (s) => s.id == 'blue' && s.hasFrame && s.phase == FeedPhase.paused,
        );
        await tester.pump(const Duration(milliseconds: 600));
        expect(player.value.phase, FeedPhase.paused);
        expect(player.value.id, 'blue');
        expect(player.value.position.inMilliseconds, lessThan(100));
        final rgb = await centerRgb(boundary);
        expect(rgb[2], greaterThan(180));
        expect(rgb.take(2), everyElement(lessThan(65)));
        logCase('LARGE_CONTROLS', {
          'id': large,
          'pausedAt': pausedAt,
          'replacementMs': player.value.position.inMilliseconds,
          'rgb': rgb,
        });
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}

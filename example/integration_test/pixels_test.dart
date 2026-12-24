import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'pixel_support.dart';
import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'real textures change between same-size clips and deliberate black video plays',
    (tester) async {
      const colors = ['red', 'blue', 'black'];
      final p = FeedPlayerController(
        videos: [
          for (final name in colors)
            FeedVideo.asset(name, 'assets/check-$name.mp4'),
        ],
        muted: true,
      );
      addTearDown(p.dispose);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: RepaintBoundary(
              key: boundary,
              child: SizedBox.square(
                dimension: 200,
                child: ValueListenableBuilder(
                  valueListenable: p,
                  builder: (_, s, _) => NativeVideoSurface(
                    controller: p,
                    videoId: s.id ?? '',
                    placeholder: const ColoredBox(color: Color(0xff00ff00)),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final samples = <String, List<int>>{};
      final textures = <int>{};
      var warm = 0;
      Future<void> check(int page) async {
        p.settle(page);
        await waitFor(tester, p, (s) => s.index == page && s.hasFrame);
        await tester.pump();
        expect(p.value.width, 320);
        expect(p.value.height, 320);
        expect(p.value.attempts, 1);
        textures.add(p.value.textureId!);
        if (p.value.warmHit) warm++;
        final rgb = await centerRgb(boundary);
        final name = colors[page];
        samples[name] = rgb;
        for (int channel = 0; channel < 3; channel++) {
          final bright =
              (page == 0 && channel == 0) || (page == 1 && channel == 2);
          expect(
            rgb[channel],
            bright ? greaterThan(180) : lessThan(65),
            reason: '$name expected, found $rgb, ${describe(p.value)}',
          );
        }
      }

      await check(0);
      await moving(tester, p, 0);
      await tester.pump(const Duration(milliseconds: 750));
      for (var i = 0; i < 24; i++) {
        await check(i.isEven ? 1 : 0);
      }
      // A stale first frame can have the right dimensions and even the same
      // texture ID. Interrupt another same-size start and read actual pixels.
      for (var i = 0; i < 32; i++) {
        p.settle(2);
        await tester.pump(Duration(milliseconds: 4 + (i % 4) * 8));
        await check(i.isEven ? 1 : 0);
      }
      await check(2);
      await waitFor(
        tester,
        p,
        (s) => s.isPlaying && s.position.inMilliseconds >= 5800,
      );
      final black = p.value;
      expect(black.attempts, 1);
      expect(black.renderedFrames, greaterThan(120));
      expect(await centerRgb(boundary), everyElement(lessThan(65)));
      await check(0);
      await moving(tester, p, 0);
      expect(textures.length, lessThanOrEqualTo(2));
      logCase('PIXELS', {
        'reversals': 24,
        'interrupted': 32,
        'textures': textures.length,
        'warm': warm,
        'samples': samples,
        'blackFrames': black.renderedFrames,
        'blackMs': black.position.inMilliseconds,
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

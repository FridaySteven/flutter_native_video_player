import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'streaming_test.dart' show MediaOrigin;
import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'a compressed preload avoids waiting for delayed HTTP headers on swipe',
    (tester) async {
      const latency = Duration(milliseconds: 300);
      final origin = MediaOrigin(headerDelay: latency);
      await origin.open();
      addTearDown(() => origin.server.close(force: true));
      final anchor = FeedVideo.asset('anchor', 'assets/portrait.mp4');
      final p = FeedPlayerController(
        videos: [anchor],
        policy: DecoderPolicy.single,
      )..setVolume(0.001);
      addTearDown(p.dispose);
      var peak = 0;
      p.addListener(() {
        if (p.value.playerCount > peak) peak = p.value.playerCount;
      });
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      final lead = <int>[];
      final cold = <int>[];
      final ready = <int>[];
      var warmRequests = 0;
      var coldRequests = 0;
      for (int pair = 0; pair < 20; pair++) {
        // Alternate trial order and use a new full URL on every selection.
        // The two targets contain identical bytes and start from the same
        // active player, audio policy and local anchor.
        for (final preload in [pair.isEven, pair.isOdd]) {
          final name = 'sample-$pair-$preload.mp4';
          origin.files[name] = origin.files['square.mp4']!;
          final before = Stopwatch()..start();
          p.replaceVideos([
            anchor,
            if (!preload)
              for (int i = 0; i < 3; i++)
                FeedVideo.asset('gap-$i', 'assets/portrait.mp4'),
            origin.clip(name),
          ]);
          if (preload) {
            await waitFor(tester, p, (s) => s.preloaded.contains(name));
            lead.add(before.elapsedMilliseconds);
          }
          final starts = origin.hits[name] ?? 0;
          expect(starts > 0, preload, reason: name);
          final index = p.videos.length - 1;
          p.settle(index);
          await moving(tester, p, index);
          final s = p.value;
          expect(s.cacheHit, preload, reason: name);
          expect(s.warmHit, isFalse);
          expect(s.width, 400);
          expect(s.audioSelected, isTrue);
          expect(s.attempts, 1);
          final requests = origin.hits[name]! - starts;
          if (preload) {
            warmRequests += requests;
          } else {
            coldRequests += requests;
          }
          (preload ? ready : cold).add(s.firstFrame!.inMilliseconds);
          p.settle(0);
          await moving(tester, p, 0);
        }
      }
      lead.sort();
      cold.sort();
      ready.sort();
      logCase('LATENCY', {
        'delayMs': latency.inMilliseconds,
        'pairs': ready.length,
        'peak': peak,
        'preparationP50': lead[9],
        'preparationP95': lead[18],
        'readyP50': ready[9],
        'readyP95': ready[18],
        'coldP50': cold[9],
        'coldP95': cold[18],
        'requestsAfterReady': warmRequests,
        'coldRequests': coldRequests,
      });
      expect(peak, 1);
      expect(coldRequests, greaterThanOrEqualTo(20));
      expect(ready[9], lessThan(cold[9]));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 6)),
  );
}

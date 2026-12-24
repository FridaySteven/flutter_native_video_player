import 'dart:convert';
import 'dart:io' show ProcessInfo;
import 'dart:math' as math;
import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'support.dart';

/// Run tool/generate_fixtures.py --matrix before this explicit benchmark.
/// A safely rejected file is reported separately. It is never a playback pass.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'format and resolution matrix, followed by known-good playback',
    (tester) async {
      const filter = String.fromEnvironment('CLIP_FILTER');
      const compatibility = bool.fromEnvironment('COMPAT');
      const prepare = bool.fromEnvironment('PREPARE');
      const largeBudget = bool.fromEnvironment('LARGE_BUDGET');
      const adaptive = bool.fromEnvironment('ADAPTIVE_FEED');
      expect(adaptive && (!compatibility || prepare), isFalse);
      expect(
        !prepare || compatibility,
        isTrue,
        reason: 'PREPARE needs COMPAT=true',
      );
      // Only the explicit high-resolution laboratory run raises the adapter's
      // default 4K ceiling. This is never enabled by the production player.
      final adapter = compatibility
          ? LocalVideoCompatibility(
              maxInputPixels: prepare || largeBudget
                  ? 8192 * 4320
                  : 4096 * 2304,
            )
          : null;
      final manifest =
          jsonDecode(await rootBundle.loadString('assets/bench-matrix.json'))
              as List;
      final cases = manifest
          .cast<Map>()
          .where((c) => (c['file'] as String).contains(RegExp(filter)))
          .toList();
      expect(cases, isNotEmpty);
      final player = FeedPlayerController(
        videos: [
          for (final c in cases)
            FeedVideo.asset(c['file'] as String, 'assets/${c['file']}'),
          FeedVideo.asset('recovery', 'assets/portrait.mp4'),
        ],
        loop: false,
        muted: true,
        policy: adaptive ? DecoderPolicy.adaptive : DecoderPolicy.single,
        compatibility: adapter,
      )..setVolume(0.001);
      addTearDown(player.dispose);
      await tester.pumpWidget(surface(player));
      final problems = <String>[];
      var maxSlots = 0;
      player.addListener(() {
        maxSlots = math.max(maxSlots, player.value.playerCount);
      });
      for (var index = 0; index < cases.length; index++) {
        final c = cases[index];
        final preparation = Stopwatch()..start();
        if (prepare) {
          player.stop();
          expect(
            await adapter!.transcode(player.videos[index].uri),
            isNotNull,
            reason: c['file'] as String,
          );
        }
        preparation.stop();
        final watch = Stopwatch()..start();
        maxSlots = 0;
        player.settle(index);
        var initial = -1;
        var starved = 0;
        var buffering = false;
        var started = false;
        while (watch.elapsedMilliseconds < (compatibility ? 55000 : 29000)) {
          await tester.pump(const Duration(milliseconds: 25));
          final s = player.value;
          if (s.hasFrame && initial < 0) initial = watch.elapsedMilliseconds;
          if (s.phase == FeedPhase.ended || s.failure != null) break;
          if (s.isPlaying && s.hasFrame && s.position.inMilliseconds > 0) {
            started = true;
          }
          if (started && s.phase == FeedPhase.buffering && !buffering) {
            starved++;
          }
          buffering = s.phase == FeedPhase.buffering;
        }
        final s = player.value;
        final duration = (c['seconds'] as num).toDouble();
        final runMs = watch.elapsedMilliseconds - initial;
        final file = adapter?.cached(player.videos[index].uri);
        final remuxed = file != null && adapter!.isRemuxed(file);
        final encoded = s.usedAlternative && !remuxed;
        final fps = encoded ? 30 : c['fps'] as int;
        final target = math.min(60, fps) * duration;
        // The constant-rate filter can fill one partial frame at the end
        // of a container. The 2.433 s AVI fixture produces 73 such frames.
        final maximum = (fps * duration).ceil() + (encoded ? 1 : 0);
        final dimensionsOk = encoded
            ? math.max(s.width, s.height) <= 854
            : s.width == c['width'] && s.height == c['height'];
        final ended = s.phase == FeedPhase.ended;
        final played = ended && initial >= 0 && s.renderedFrames >= 3;
        final expectedAspect = (c['width'] as int) / (c['height'] as int);
        final aspectOk = (s.aspectRatio / expectedAspect - 1).abs() < 0.02;
        // A video-only pass can hide a missing audio decode path. The quiet
        // synthetic tone exercises track selection without requiring a speaker.
        final audioOk = s.audioSelected == (c['audio'] != null);
        final smooth =
            played &&
            aspectOk &&
            dimensionsOk &&
            audioOk &&
            s.renderedFrames >= target * 0.90 &&
            s.renderedFrames <= maximum &&
            starved == 0 &&
            (runMs - duration * 1000).abs() <= duration * 150 + 120 &&
            (s.usedAlternative || s.attempts == 1);
        final result = smooth
            ? 'smooth'
            : played
            ? 'degraded'
            : s.failure != null
            ? 'rejected'
            : 'timeout';
        logCase('MATRIX', {
          ...describe(s),
          'sha256': c['sha256'],
          'outcome': result,
          'durationMs': initial >= 0 ? runMs : null,
          'elapsedMs': watch.elapsedMilliseconds,
          'stalls': starved,
          'aspectOk': played ? aspectOk : null,
          'dimensionsOk': played ? dimensionsOk : null,
          'audioOk': played ? audioOk : null,
          'expectedFps': c['fps'],
          'converted': s.usedAlternative,
          'remuxed': remuxed,
          'preparationMs': prepare ? preparation.elapsedMilliseconds : 0,
          'peak': maxSlots,
          if (adaptive) 'rssBytes': ProcessInfo.currentRss,
        });
        if (s.id != c['file'] ||
            maxSlots > (adaptive ? 2 : 1) ||
            (!played && s.failure == null)) {
          problems.add('${s.id} $result');
        }
        if (compatibility && !smooth) {
          problems.add('${s.id} was $result with compatibility enabled');
        }
        if (prepare && !s.usedAlternative) {
          problems.add('${s.id} never used the prepared file');
        }
        if (remuxed && (s.width != c['width'] || s.height != c['height'])) {
          problems.add('${s.id} changed geometry while repackaging');
        }
        // These common originals must really play on both reference targets.
        if ([
              'bench-avc-360.mp4',
              'bench-avc-720.mp4',
              'bench-avc-portrait.mp4',
              'bench-rotated.mp4',
            ].contains(s.id) &&
            !smooth) {
          problems.add('${s.id} did not meet the smoothness threshold');
        }
        if (played && !aspectOk) {
          problems.add(
            '${s.id} incorrect display aspect ${s.width}x${s.height}',
          );
        }
      }
      player.settle(cases.length);
      await moving(tester, player, cases.length);
      logCase('RECOVERY', describe(player.value));
      expect(problems, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 55)),
  );
}

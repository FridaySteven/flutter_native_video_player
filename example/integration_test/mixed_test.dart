import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_native_video_player_example/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'support.dart';

Future<List<Map>> _cases() async {
  const names = String.fromEnvironment('MIXED_CLIPS');
  expect(names, isNotEmpty, reason: 'Use tool/test_playback.py --suite mixed');
  final all =
      jsonDecode(await rootBundle.loadString('assets/bench-matrix.json'))
          as List;
  final byFile = {for (final c in all.cast<Map>()) c['file']: c};
  return [for (final name in names.split(',')) byFile[name]!];
}

FeedVideo _video(Map c) =>
    FeedVideo.asset(c['file'] as String, 'assets/${c['file']}');

int _percentile(List<int> samples, double fraction) {
  final sorted = samples.toList()..sort();
  return sorted[(sorted.length * fraction).ceil() - 1];
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const waves = int.fromEnvironment('MIXED_WAVES', defaultValue: 12);
  testWidgets(
    'drag both ways through 4K, rotated, unsupported and broken clips',
    (tester) async {
      final cases = await _cases();
      cases.insert(4, {'file': 'bad.mp4'});
      final p = FeedPlayerController(
        videos: cases.map(_video).toList(),
        compatibility: LocalVideoCompatibility(),
      )..setVolume(0.001);
      addTearDown(p.dispose);
      var peak = 0;
      var failures = 0;
      var copies = 0;
      final originals = <int>[];
      final fallback = <int>[];
      final build = <int>[];
      final raster = <int>[];
      void timings(List<ui.FrameTiming> batch) {
        for (final frame in batch) {
          build.add(frame.buildDuration.inMicroseconds);
          raster.add(frame.rasterDuration.inMicroseconds);
        }
      }

      p.addListener(() {
        peak = math.max(peak, p.value.playerCount);
      });
      await tester.pumpWidget(MaterialApp(home: ExampleFeed(controller: p)));
      await moving(tester, p, 0);
      final feed = find.byKey(const Key('feed'));
      final height = tester.getSize(feed).height;
      binding.addTimingsCallback(timings);
      addTearDown(() => binding.removeTimingsCallback(timings));
      final last = cases.length - 1;
      for (int step = 1; step <= 2 * last; step++) {
        final page = last - (step - last).abs();
        final c = cases[page];
        await tester.drag(
          feed,
          Offset(0, height * (step <= last ? -0.82 : 0.82)),
        );
        await waitFor(tester, p, (s) => s.index == page);
        if (c['file'] == 'bad.mp4') {
          await waitFor(tester, p, (s) => s.failure != null);
          expect(p.value.playerCount, 0);
          expect(p.surface.value, isNull);
          expect(p.preview.value, isNull);
          expect(await p.stepForward(), isFalse);
          expect(await p.playReverse(), isFalse);
          expect(await p.thumbnailAt(Duration.zero), isNull);
          expect((await p.getTracks()).qualities, isEmpty);
          failures++;
        } else {
          await moving(tester, p, page);
          final s = p.value;
          expect(s.id, c['file']);
          expect(p.surface.value?.id, c['file']);
          final expected = (c['width'] as int) / (c['height'] as int);
          expect(s.aspectRatio / expected, closeTo(1, 0.02));
          if (s.width * s.height > 1920 * 1088) {
            expect(await p.thumbnailAt(Duration.zero), isNull);
            expect(p.value.hasFrame, isTrue);
          }
          if (c['audio'] != null) {
            await waitFor(tester, p, (v) => v.audioSelected == true);
          }
          if (s.usedAlternative) copies++;
          (s.usedAlternative ? fallback : originals).add(
            s.firstFrame!.inMilliseconds,
          );
        }
        logCase('MIXED_STEP', {'step': step, ...describe(p.value)});
      }
      expect(failures, 2);
      expect(originals, isNotEmpty);
      expect(peak, inInclusiveRange(1, 2));
      expect(p.value.index, 0);
      expect(p.value.usedAlternative, isFalse);
      expect(p.value.width, 640);
      logCase('MIXED', {
        'drags': 2 * last,
        'failedAsExpected': failures,
        'peak': peak,
        'originals': originals.length,
        'copies': copies,
        'originalP95': _percentile(originals, 0.95),
        if (fallback.isNotEmpty) 'copyMax': fallback.reduce(math.max),
        'flutterFrames': build.length,
        if (build.isNotEmpty) 'buildP95us': _percentile(build, 0.95),
        if (raster.isNotEmpty) 'rasterP95us': _percentile(raster, 0.95),
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'HEVC controls use the original and release it on a fast page change',
    (tester) async {
      final cases = await _cases();
      final hevc = cases.singleWhere((c) => c['file'] == 'bench-hevc-1080.mp4');
      final p = FeedPlayerController(
        videos: [_video(hevc), _video(cases.first)],
        policy: DecoderPolicy.single,
        muted: true,
      );
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      expect(p.value.usedAlternative, isFalse);
      expect(p.value.width, 1920);
      p.pause();
      p.seekTo(const Duration(seconds: 1));
      await waitFor(
        tester,
        p,
        (s) =>
            s.phase == FeedPhase.paused &&
            (s.position.inMilliseconds - 1000).abs() <= 10,
      );
      await tester.pump(const Duration(milliseconds: 180));
      final preview = await p.thumbnailAt(const Duration(milliseconds: 400));
      expect(preview?.take(2), [255, 216]);
      expect(await p.stepForward(), isTrue);
      await waitFor(
        tester,
        p,
        (s) => (s.position.inMilliseconds - 1033).abs() <= 10,
      );
      await tester.pump(const Duration(milliseconds: 180));
      expect(await p.playReverse(), isTrue);
      await waitFor(
        tester,
        p,
        (s) => s.isReversing && s.position.inMilliseconds < 900,
      );
      logCase('HEVC_CONTROLS', describe(p.value));
      p.next();
      await moving(tester, p, 1);
      expect(p.value.isReversing, isFalse);
      expect(p.value.playerCount, 1);
      expect(p.value.attempts, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'supersede mixed-format decoder starts before they can finish',
    (tester) async {
      final cases = await _cases();
      final p = FeedPlayerController(
        videos: cases.map(_video).toList(),
        compatibility: LocalVideoCompatibility(),
        muted: true,
      );
      addTearDown(p.dispose);
      var target = 0;
      var peak = 0;
      var starts = 0;
      final wrong = <String>[];
      p.addListener(() {
        final s = p.value;
        peak = math.max(peak, s.playerCount);
        if (!s.hasFrame) return;
        final clip = cases[target];
        final aspect = (clip['width'] as int) / (clip['height'] as int);
        if (s.id != clip['file'] ||
            (s.aspectRatio / aspect - 1).abs() > 0.02 ||
            !s.usedAlternative &&
                (s.width != clip['width'] || s.height != clip['height'])) {
          if (wrong.length < 5) {
            logCase('FRAME_MISMATCH', {
              'target': target,
              'starts': starts,
              ...describe(s),
            });
          }
          wrong.add('$target ${describe(s)}');
        }
      });
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      final times = <int>[];
      for (int wave = 0; wave < waves; wave++) {
        for (int i = 1; i < cases.length; i++) {
          target = wave.isEven ? i : cases.length - 1 - i;
          p.settle(target);
          starts++;
          // Force real in-flight work, bypassing gesture coalescing.
          if (i < cases.length - 1) {
            await tester.pump(Duration(milliseconds: 12 + wave % 4 * 12));
          }
        }
        await moving(tester, p, target);
        expect(p.value.attempts, 1);
        expect(p.value.id, cases[target]['file']);
        expect(p.value.width, wave.isEven ? 1080 : 640);
        times.add(p.value.firstFrame!.inMilliseconds);
        if (waves > 12 && times.length % 20 == 0) {
          logCase('BURST_PROGRESS', {
            'starts': starts,
            'landings': times.length,
            'wrong': wrong.length,
          });
        }
      }
      expect(peak, inInclusiveRange(1, 2));
      expect(wrong, isEmpty);
      logCase('SUPERSEDED', {
        'starts': starts,
        'landings': times.length,
        'p50': _percentile(times, 0.50),
        'p95': _percentile(times, 0.95),
        'max': times.reduce(math.max),
        'peak': peak,
        'wrong': wrong.length,
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  // Burst coalescing can skip most intermediate codecs. Require a real
  // transition on every Next and Previous as a separate regression check.
  testWidgets(
    'next and previous alternate original AVC and HEVC with audio',
    (tester) async {
      final cases = await _cases();
      final pair = [
        for (final file in ['bench-avc-360.mp4', 'bench-hevc-1080.mp4'])
          cases.singleWhere((c) => c['file'] == file),
      ];
      final p = FeedPlayerController(
        videos: pair.map(_video).toList(),
        policy: DecoderPolicy.single,
      )..setVolume(0.001);
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      var peak = 0;
      p.addListener(() => peak = math.max(peak, p.value.playerCount));
      p.select(0);
      await moving(tester, p, 0);
      final times = <int>[];
      final textures = <int>{};
      final decoders = <String>{};
      for (var i = 1; i <= waves; i++) {
        final index = i % 2;
        final clip = pair[index];
        expect(index == 1 ? p.next() : p.previous(), isTrue);
        await moving(tester, p, index);
        final s = p.value;
        expect(s.id, clip['file']);
        expect(p.surface.value?.id, s.id);
        expect(s.width, clip['width']);
        expect(s.height, clip['height']);
        expect(s.usedAlternative, isFalse);
        expect(s.attempts, 1, reason: 'switch $i ${describe(s)}');
        expect(s.audioSelected, isTrue);
        expect(s.playerCount, 1);
        textures.add(s.textureId!);
        if (s.decoder != null) decoders.add(s.decoder!);
        times.add(s.firstFrame!.inMilliseconds);
        if (i % 40 == 0) logCase('CODEC_PROGRESS', {'switches': i});
      }
      expect(peak, 1);
      logCase('CODEC_SWITCHES', {
        'switches': times.length,
        'p50': _percentile(times, 0.50),
        'p95': _percentile(times, 0.95),
        'max': times.reduce(math.max),
        'peak': peak,
        'textures': textures.length,
        'decoders': decoders.toList(),
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

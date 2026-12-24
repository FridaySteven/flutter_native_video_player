import 'dart:async';
import 'dart:io';

import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('movie recovery, cancellation and cache ownership', (
    tester,
  ) async {
    final dir = await Directory.systemTemp.createTemp('movie-policy-');
    addTearDown(() => dir.delete(recursive: true));
    final original = File('${dir.path}/movie.ogv');
    final bytes = await rootBundle.load('assets/legacy.ogv');
    await original.writeAsBytes(
      bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
    );
    final source = original.uri;
    final cache = MovieReplayCache();
    addTearDown(cache.dispose);
    final movie = LocalVideoCompatibility.movie(
      replayCache: cache,
      allowSoftwareVideo: false,
    );
    addTearDown(movie.dispose);
    expect(await movie.transcode(source), isNull);
    movie.allowSoftwareVideo = true;
    final cancelled = await movie.prepareMovie(
      source,
      recovery: MovieRecovery.software,
      onProgress: (step) {
        if (step.stage == FeedPreparationStage.convertingVideo) movie.cancel();
      },
    );
    expect(cancelled, isNull);
    expect(movie.cached(source), isNull);
    final output = await movie.transcode(source);
    expect(output, isNotNull);
    expect(movie.isRemuxed(output!), isFalse);
    final player = FeedPlayerController(
      mode: FeedPlaybackMode.movie,
      compatibility: movie,
      videos: [FeedVideo(id: 'movie', uri: source)],
    )..setVolume(0.001);
    addTearDown(player.dispose);
    await tester.pumpWidget(surface(player));
    player.settle(0);
    await moving(tester, player, 0);
    expect(player.value.usedAlternative, isTrue);
    expect(player.value.playerCount, 1);
    expect(player.value.width, lessThanOrEqualTo(854));
    logCase('MOVIE_SOFTWARE', describe(player.value));
    movie.keepForReplay(source);
    await tester.pumpWidget(const SizedBox.shrink());
    player.dispose();
    final next = LocalVideoCompatibility.movie(replayCache: cache);
    addTearDown(next.dispose);
    expect(next.cached(source), output);
    cache.clear();
    expect(await File.fromUri(output).exists(), isTrue);
    // A new file at the same path must never see the old movie's pictures.
    await original.writeAsBytes([0, 1, 2]);
    expect(next.cached(source), isNull);
    expect(await original.readAsBytes(), [0, 1, 2]);
  });

  testWidgets(
    'MP4 repackaging preserves AVC and can be replaced by a smaller encode',
    (tester) async {
      final source = FeedVideo.asset('ts', 'assets/segment.ts');
      final adapter = LocalVideoCompatibility();
      final p = FeedPlayerController(
        videos: [source, FeedVideo.asset('next', 'assets/square.mp4')],
        compatibility: adapter,
        loop: false,
      )..setVolume(0.001);
      addTearDown(p.dispose);
      final remux = await adapter.prepare(source.uri);
      expect(remux, isNotNull);
      expect(adapter.isRemuxed(remux!), isTrue);
      expect(adapter.cached(source.uri), remux);
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      await waitFor(tester, p, (s) => s.phase == FeedPhase.ended);
      expect(p.value.usedAlternative, isTrue);
      expect(p.value.attempts, 1);
      expect(p.value.renderedFrames, greaterThanOrEqualTo(108));
      expect(p.value.audioSelected, isTrue);
      expect(p.value.width, 270);
      expect(p.value.height, 480);
      logCase('REMUX', describe(p.value));
      p.settle(1);
      await moving(tester, p, 1);
      await waitFor(tester, p, (s) => s.preloaded.contains(source.id));
      p.select(0, scrolling: true);
      p.settle(0);
      await moving(tester, p, 0);
      expect(p.value.cacheHit, isTrue);
      expect(p.value.usedAlternative, isTrue);
      expect(p.value.attempts, 1);
      expect(p.value.width, 270);
      expect(p.value.height, 480);
      logCase('REMUX_REUSE', describe(p.value));
      p.stop();
      final encoded = await adapter.transcode(source.uri);
      expect(encoded, isNotNull);
      expect(encoded, isNot(remux));
      expect(adapter.isRemuxed(encoded!), isFalse);
      expect(adapter.cached(source.uri), encoded);
      p.settle(0);
      await moving(tester, p, 0);
      expect(p.value.attempts, 1);
      expect(p.value.usedAlternative, isTrue);
      await waitFor(tester, p, (_) => !File.fromUri(remux).existsSync());
      logCase('REMUX_REPLACED', describe(p.value));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'native failure, local copy, reuse, eviction and original safety',
    (tester) async {
      final folder = await Directory.systemTemp.createTemp('feed-test-');
      addTearDown(() => folder.delete(recursive: true));
      final input = File('${folder.path}/a video.ogv');
      final bytes = (await rootBundle.load(
        'assets/legacy.ogv',
      )).buffer.asUint8List();
      await input.writeAsBytes(bytes);
      final compat = LocalVideoCompatibility();
      final p = FeedPlayerController(
        videos: [
          FeedVideo(id: 'legacy', uri: input.uri),
          FeedVideo.asset('normal', 'assets/portrait.mp4'),
        ],
        compatibility: compat,
        muted: true,
      );
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      expect(p.value.usedAlternative, isTrue);
      final copy = File.fromUri(compat.cached(input.uri)!);
      expect(copy.path, isNot(input.path));
      expect(await copy.length(), greaterThan(0));
      logCase('COPY', describe(p.value));
      p.settle(1);
      await moving(tester, p, 1);
      await waitFor(tester, p, (s) => s.preloaded.contains('legacy'));
      expect(compat.peek(input.uri), copy.uri);
      p.settle(0);
      await moving(tester, p, 0);
      logCase('COPY_REUSE', describe(p.value));
      expect(p.value.attempts, 1);
      expect(p.value.usedAlternative, isTrue);
      expect(p.value.cacheHit, isTrue);
      p.settle(1);
      await moving(tester, p, 1);
      p.trimMemory();
      await waitFor(tester, p, (s) => !copy.existsSync());
      expect(compat.peek(input.uri), isNull);
      expect(await input.readAsBytes(), orderedEquals(bytes));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'budgets and cancellation stop work without promoting partial output',
    (tester) async {
      final uri = Uri.parse('asset:///assets/portrait.mp4');
      final tooSmall = LocalVideoCompatibility(maxInputPixels: 320 * 240);
      logCase('GUARD', {'stage': 'metadata'});
      // A probe that treated the encode cap as a decoder option used to
      // abort the Android process on oversized metadata. Exercise repeated
      // rejections in the same process, then require a working conversion.
      const oversized = [
        'portrait.mp4',
        'square.mp4',
        'segment.ts',
        'landscape.mp4',
      ];
      for (var i = 0; i < 12; i++) {
        final input = FeedVideo.asset(
          'guard',
          'assets/${oversized[i % oversized.length]}',
        );
        expect(await tooSmall.prepare(input.uri), isNull);
        expect(tooSmall.cached(input.uri), isNull);
      }
      logCase('GUARD', {'stage': 'malformed'});
      expect(
        await tooSmall.prepare(Uri.parse('asset:///assets/bad.mp4')),
        isNull,
      );
      tooSmall.dispose();
      final valid = LocalVideoCompatibility();
      try {
        expect(await valid.transcode(uri), isNotNull);
        logCase('BUDGET_RECOVERY', {'rejected': 12, 'encoded': true});
      } finally {
        valid.dispose();
      }

      final downloadStarted = Completer<void>();
      final cancelled = Completer<void>();
      final job = LocalVideoCompatibility(
        download: (source, out, cancellation, limit) async {
          await out.writeAsString('partial');
          downloadStarted.complete();
          await cancellation;
          cancelled.complete();
        },
      );
      final url = Uri.parse('https://test.invalid/clip.mp4');
      logCase('GUARD', {'stage': 'partial'});
      final partial = job.prepare(url);
      await downloadStarted.future;
      job.cancel();
      await cancelled.future;
      expect(await partial, isNull);
      expect(job.cached(url), isNull);

      final conversion = job.prepare(uri);
      logCase('GUARD', {'stage': 'conversion'});
      await tester.pump(const Duration(milliseconds: 40));
      job.cancel();
      expect(await conversion, isNull);
      expect(job.cached(uri), isNull);
      job.dispose();
    },
  );
}

import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show Endian;

import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'local feed recovery respects the short-clip budget and a new page',
    (tester) async {
      final dir = await Directory.systemTemp.createTemp('feed-file-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/a video.ogv');
      final original = Uint8List.sublistView(
        await rootBundle.load('assets/legacy.ogv'),
      );
      await file.writeAsBytes(original);
      final small = LocalVideoCompatibility(maxSeconds: 1);
      addTearDown(small.dispose);
      expect(
        await small.openMovieWindows(
          file.uri,
          recovery: MovieRecovery.software,
        ),
        isNull,
      );
      final adapter = LocalVideoCompatibility();
      final player = FeedPlayerController(
        videos: [
          FeedVideo(id: 'local', uri: file.uri),
          FeedVideo.asset('next', 'assets/portrait.mp4'),
        ],
        compatibility: adapter,
      )..setVolume(.001);
      addTearDown(player.dispose);
      await tester.pumpWidget(surface(player));
      player.settle(0);
      await moving(tester, player, 0);
      expect(player.isStreamingSoftware, isTrue);
      expect(player.value.playerCount, 1);
      expect(adapter.cached(file.uri), isNull);
      player.settle(1);
      await moving(tester, player, 1);
      expect(player.isStreamingMovie, isFalse);
      expect(adapter.softwareWindows, 0);
      // A host may still explicitly prepare a reusable file for later.
      final output = await adapter.prepare(file.uri);
      expect(output, isNotNull);
      expect(output, isNot(file.uri));
      adapter.trim();
      await waitFor(tester, player, (_) => !File.fromUri(output!).existsSync());
      expect(await file.readAsBytes(), original);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('window reads, cancellation and audio-only recovery', (
    tester,
  ) async {
    final dir = await Directory.systemTemp.createTemp('windowed-movie-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/movie.ogv');
    final source = await rootBundle.load('assets/legacy.ogv');
    final bytes = Uint8List.sublistView(source);
    await file.writeAsBytes(bytes);
    final adapter = LocalVideoCompatibility.movie(allowSoftwareVideo: false);
    addTearDown(adapter.dispose);
    Future<FeedMovieStream?> open() =>
        adapter.openMovieWindows(file.uri, recovery: MovieRecovery.software);
    expect(await open(), isNull);
    if (Platform.isAndroid || Platform.isIOS) {
      final sound = (await adapter.openMovieWindows(
        file.uri,
        recovery: MovieRecovery.audio,
      ))!;
      final header = (await sound.read(0, 44))!;
      expect(String.fromCharCodes(header.take(4)), 'RIFF');
      final pcm = ByteData.sublistView((await sound.read(44, 48000))!);
      var peak = 0;
      for (var i = 0; i < pcm.lengthInBytes; i += 2) {
        final level = pcm.getInt16(i, Endian.little).abs();
        if (level > peak) peak = level;
      }
      expect(peak, greaterThan(20));
      sound.close();
      expect(await sound.read(0, 44), isNull);
    }
    adapter.allowSoftwareVideo = true;
    final movie = (await open())!;
    expect(adapter.softwareWindows, 1);
    expect(await movie.read(-1, 4), isNull);
    expect(await movie.read(0, 262145), isNull);
    final start = (await movie.read(0, 4096))!;
    expect(String.fromCharCodes(start.sublist(4, 8)), 'ftyp');
    expect(await movie.read(movie.length - 256, 256), hasLength(256));
    expect(adapter.softwareWindows, 2);
    expect(await movie.read(0, 4096), start);
    final pending = movie.read(movie.length ~/ 2, 512);
    movie.close();
    expect(await pending, isNull);
    expect(await movie.read(0, 256), isNull);
    expect(adapter.cached(file.uri), isNull);
    final lateOpen = open();
    adapter.cancel();
    expect(await lateOpen, isNull);
    expect(await file.readAsBytes(), bytes);
    logCase('MOVIE_WINDOWS', {'readAhead': 1, 'tail': true, 'cancelled': true});
  });

  testWidgets(
    'audio windows retain the reference tone across a boundary and a seek',
    (tester) async {
      final dir = await Directory.systemTemp.createTemp('windowed-sound-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/clock.mp4');
      // This bundled clip has one second of video and 18 seconds of 240 Hz
      // audio. The replacement must follow the sound even beyond the picture.
      await file.writeAsBytes(
        Uint8List.sublistView(
          await rootBundle.load('assets/stopped-picture.mp4'),
        ),
      );
      final adapter = LocalVideoCompatibility.movie(allowSoftwareVideo: false);
      addTearDown(adapter.dispose);
      final stream = (await adapter.openMovieWindows(
        file.uri,
        recovery: MovieRecovery.audio,
      ))!;
      expect(adapter.hasWindowedAudio, isTrue);
      expect(adapter.softwareWindows, 1);
      final cycles = <int>[];
      for (final startMs in [450, 15600, 2900]) {
        final pcm = ByteData.sublistView(
          (await stream.read(44 + startMs * 192, 200 * 192))!,
        );
        var negative = false;
        var count = 0;
        for (var at = 0; at < pcm.lengthInBytes; at += 4) {
          final level = pcm.getInt16(at, Endian.little);
          if (level < -10) negative = true;
          if (negative && level > 10) {
            count++;
            negative = false;
          }
        }
        // 240 Hz for 200 ms, allowing rounding and encoder priming.
        cycles.add(count);
        expect(count, inInclusiveRange(46, 50), reason: 'at ${startMs}ms');
      }
      expect(adapter.softwareWindows, 3);
      expect(adapter.cached(file.uri), isNull);
      logCase('MOVIE_TONE', {
        'cycles': cycles,
        'windows': adapter.softwareWindows,
      });
      stream.close();
      expect(adapter.hasWindowedAudio, isFalse);
    },
  );

  testWidgets(
    'a replacement stream releases the rejected remux only after opening',
    (tester) async {
      final dir = await Directory.systemTemp.createTemp('window-remux-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/clip.ts');
      final original = Uint8List.sublistView(
        await rootBundle.load('assets/segment.ts'),
      );
      await file.writeAsBytes(original);
      final adapter = LocalVideoCompatibility.movie();
      addTearDown(adapter.dispose);
      final copy = (await adapter.prepare(file.uri))!;
      expect(adapter.isRemuxed(copy), isTrue);
      expect(
        await adapter.openMovieWindows(
          file.uri,
          recovery: MovieRecovery.repackage,
        ),
        isNull,
      );
      expect(adapter.cached(file.uri), copy);
      final stream = (await adapter.openMovieWindows(
        file.uri,
        recovery: MovieRecovery.software,
      ))!;
      expect(await stream.read(0, 8), hasLength(8));
      expect(adapter.cached(file.uri), isNull);
      for (var i = 0; i < 30 && File.fromUri(copy).existsSync(); i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(File.fromUri(copy).existsSync(), isFalse);
      expect(await file.readAsBytes(), orderedEquals(original));
      stream.close();
    },
  );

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
    'native asset failure, local copy, reuse, eviction and original safety',
    (tester) async {
      // A file URI now streams on demand. Bundled assets still exercise
      // the automatic completed-copy path and its cache handoff.
      const asset = 'assets/legacy.ogv';
      final input = FeedVideo.asset('legacy', asset);
      final bytes = Uint8List.sublistView(await rootBundle.load(asset));
      final compat = LocalVideoCompatibility();
      final p = FeedPlayerController(
        videos: [input, FeedVideo.asset('normal', 'assets/portrait.mp4')],
        compatibility: compat,
        muted: true,
      );
      addTearDown(p.dispose);
      await tester.pumpWidget(surface(p));
      p.select(0);
      await moving(tester, p, 0);
      expect(p.value.usedAlternative, isTrue);
      final copy = File.fromUri(compat.cached(input.uri)!);
      expect(p.isStreamingMovie, isFalse);
      expect(copy.uri, isNot(input.uri));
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
      expect(
        Uint8List.sublistView(await rootBundle.load(asset)),
        orderedEquals(bytes),
      );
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

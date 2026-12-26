import 'dart:io';

import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:feed_video_compat/src/movie_plan.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> fixture({
  int level = 0,
  String audio = 'ac3',
  String codec = 'hevc',
  String duration = '734.167',
}) => {
  'format': {'format_name': 'matroska,webm', 'duration': duration},
  'streams': [
    {
      'index': 0,
      'codec_type': 'video',
      'codec_name': codec,
      'width': 1720,
      'height': 720,
      'pix_fmt': 'yuv420p',
      'level': level,
    },
    if (audio.isNotEmpty)
      {'index': 1, 'codec_type': 'audio', 'codec_name': audio, 'channels': 6},
    for (int i = 2; i < 22; i++)
      {'index': i, 'codec_type': 'subtitle', 'codec_name': 'subrip'},
  ],
};

MoviePlan? plan(
  Map<String, dynamic> data, {
  bool apple = false,
  bool audioOnly = false,
}) => MoviePlan.inspect(
  data,
  inputBytes: 96222521,
  maxSeconds: 21600,
  maxPixels: 4096 * 2304,
  apple: apple,
  audioOnly: audioOnly,
);

List<String> args(MoviePlan plan, {bool copy = true}) => plan.arguments(
  ['-i', '/Movies/input name.mkv'],
  plan.filename(copy),
  copy: copy,
  maxPixels: 4096 * 2304,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('large and long movies can start without a complete remux', () {
    MoviePlan source(int bytes, int seconds) {
      final metadata = fixture(
        codec: 'h264',
        audio: 'aac',
        duration: '$seconds',
      );
      metadata['format']['format_name'] = 'mpegts';
      metadata['streams'] = (metadata['streams'] as List).take(2).toList();
      return MoviePlan.inspect(
        metadata,
        inputBytes: bytes,
        maxSeconds: 600,
        maxPixels: 4096 * 2304,
        apple: true,
        audioOnly: false,
      )!;
    }

    expect(source(64 * 1024 * 1024, 45).preferRemux, isTrue);
    expect(source(64 * 1024 * 1024 + 1, 30).preferRemux, isFalse);
    final long = source(8000000, 60);
    expect(long.preferRemux, isFalse);
    expect(long.canRemux, isTrue);
    final command = long.windowArguments(
      ['-i', '/movie'],
      '/scratch',
      startMs: 10000,
      durationMs: 2000,
      maxPixels: 4096 * 2304,
      byteLimit: 1572864,
    );
    expect(
      command,
      containsAllInOrder([
        '-copyts',
        '-start_at_zero',
        '-ss',
        '7.000',
        '-i',
        '/movie',
      ]),
    );
    expect(
      command[command.indexOf('-vf') + 1],
      startsWith('trim=start=10.000,setpts=PTS-10.000/TB,'),
    );
    expect(
      command[command.indexOf('-af') + 1],
      startsWith('atrim=start=10.000,asetpts=PTS-10.000/TB,'),
    );
  });

  test(
    'audio windows never map video or rely on the name of the source file',
    () {
      final sound = plan(fixture(), audioOnly: true)!;
      final args = sound.windowArguments(
        ['-i', '/file with spaces.mp4'],
        '/scratch',
        maxPixels: 4096 * 2304,
        startMs: 180000,
        durationMs: 3000,
        byteLimit: 1572864,
      );
      expect(
        args,
        containsAllInOrder([
          '-ss',
          '180.000',
          '-i',
          '/file with spaces.mp4',
          '-map',
          '0:a:0',
          '-vn',
          '-t',
          '3.000',
          '-c:a',
          'pcm_s16le',
          '-f',
          's16le',
          '-fs',
          '1572864',
        ]),
      );
      expect(args, isNot(contains('-c:v')));
      expect(sound.toneMap, isFalse);
    },
  );

  test(
    'HDR software windows require explicit BT.2020 colour and map to SDR',
    () {
      for (final transfer in ['smpte2084', 'arib-std-b67']) {
        final source = fixture(level: 153);
        final video = source['streams'][0] as Map<String, Object>;
        video['color_transfer'] = transfer;
        expect(plan(source)!.toneMap, isFalse);
        video.addAll({
          'color_space': 'bt2020nc',
          'color_primaries': 'bt2020',
          'pix_fmt': 'yuv420p10le',
          'avg_frame_rate': '60000/1001',
        });
        final movie = plan(source)!;
        expect(movie.canEncode, isFalse);
        expect(movie.toneMap, isTrue);
        expect(movie.windowFps, 30);
        expect(movie.windowThreads, 3);
        expect(plan(source, audioOnly: true)!.windowThreads, 1);
        expect(movie.preferRemux, isFalse);
        final command = movie.windowArguments(
          ['-i', '/film'],
          '/scratch',
          maxPixels: 4096 * 2304,
          startMs: 0,
          durationMs: 2000,
          byteLimit: 1572864,
        );
        final filters = command[command.indexOf('-vf') + 1];
        expect(movie.shortClipFilter, filters);
        expect(filters, contains('zscale=transfer=linear'));
        expect(filters, contains('tonemap=tonemap=hable'));
        expect(filters, contains('transfer=bt709:matrix=bt709:range=limited'));
        expect(command.join(' '), contains('write_colr'));
      }
    },
  );

  test(
    'local and range preparation report resource limits before probing',
    () async {
      final adapter = LocalVideoCompatibility.movie();
      addTearDown(adapter.dispose);
      final origin = Uri.parse('https://video.test');
      final ranges = LocalVideoCompatibility(rangeOrigins: {origin});
      addTearDown(ranges.dispose);
      const channel = MethodChannel('flutter_native_video_player');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      for (final reason in [
        FeedFailure.storage,
        FeedFailure.memoryPressure,
        FeedFailure.thermal,
      ]) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'resources');
          return {
            'constrained': reason != FeedFailure.storage,
            'hot': reason == FeedFailure.thermal,
            'freeBytes': reason == FeedFailure.storage
                ? 10
                : 1024 * 1024 * 1024,
          };
        });
        final rejected = throwsA(
          isA<FeedPreparationException>().having(
            (e) => e.reason,
            'reason',
            reason,
          ),
        );
        await expectLater(
          adapter.prepareMovie(
            File('pubspec.yaml').absolute.uri,
            recovery: MovieRecovery.repackage,
            onProgress: (_) => fail('No encoding without resources'),
          ),
          rejected,
        );
        await expectLater(
          ranges.openMovieWindows(
            origin.resolve('/video.mp4'),
            recovery: MovieRecovery.software,
          ),
          rejected,
        );
        expect(ranges.networkBytes, 0);
        expect(ranges.softwareWindows, 0);
      }
    },
  );

  test('invalid handoff limits are rejected', () {
    expect(() => MovieReplayCache(maxBytes: 0), throwsArgumentError);
    expect(
      () => MovieReplayCache(lifetime: Duration.zero),
      throwsArgumentError,
    );
  });
  for (final apple in [false, true]) {
    test(
      '${apple ? "Apple" : "Android"} copies a long HEVC stream and repairs audio and level',
      () {
        final p = plan(fixture(), apple: apple)!;
        final cmd = args(p);
        expect(p.stage(true), FeedPreparationStage.convertingAudio);
        expect(p.subtitles, hasLength(20));
        expect(
          cmd,
          containsAllInOrder([
            '-c:v',
            'copy',
            '-bsf:v',
            'hevc_mp4toannexb,hevc_metadata=level=auto',
            '-c:a:0',
            'aac',
            '-ac:a:0',
            '2',
            '-c:s:19',
            apple ? 'mov_text' : 'copy',
          ]),
        );
        expect(cmd.last, apple ? 'remuxed.mp4' : 'remuxed.mkv');
        expect(cmd.contains('hvc1'), apple);
        expect(cmd, isNot(contains('-t')));
        expect(cmd, isNot(contains('-vf')));
        expect(cmd, isNot(contains('-sn')));
        expect(p.outputLimit(true), greaterThan(96222521));
        expect(p.memoryLimit(false), greaterThan(p.memoryLimit(true)));
        expect(p.validOutput(fixture(level: 120, audio: 'aac'), true), isTrue);
        expect(
          p.validOutput(
            fixture(level: 120, audio: 'aac', duration: '120'),
            true,
          ),
          isFalse,
        );
        expect(p.validOutput(fixture(audio: 'aac'), true), isFalse);
        expect(p.validOutput(fixture(level: 120), true), isFalse);
        final lost = fixture(level: 120, audio: 'aac');
        (lost['streams'] as List).removeLast();
        expect(p.validOutput(lost, true), isFalse);
      },
    );
  }

  test('a cover image cannot replace the moving picture', () {
    final source = fixture();
    final streams = source['streams'] as List;
    // Keep map types dynamic when adding a nested FFprobe disposition.
    final cover = <String, dynamic>{
      'codec_type': 'video',
      'codec_name': 'mjpeg',
      'index': 30,
      'width': 14000,
      'height': 14000,
      'disposition': {'attached_pic': 1},
    };
    source['streams'] = [cover, ...streams];
    final movie = plan(source)!;
    expect(movie.codec, 'hevc');
    expect(args(movie), containsAllInOrder(['-map', '0:0']));
    expect(movie.shortClipFilter, startsWith('fps=30,scale='));
    source['streams'] = [cover];
    expect(plan(source), isNull);
  });

  test('only high frame rates are reduced before scaling software copies', () {
    for (final rate in [
      '60000/1001',
      '120/1',
      '30000/1001',
      '24/1',
      '0/0',
      'N/A',
    ]) {
      final source = fixture();
      source['streams'][0]['avg_frame_rate'] = rate;
      final movie = plan(source)!;
      final cmd = args(movie, copy: false);
      final filter = cmd[cmd.indexOf('-vf') + 1];
      final fast = rate == '60000/1001' || rate == '120/1';
      expect(
        filter,
        startsWith(fast ? 'fps=30,scale=' : 'scale='),
        reason: rate,
      );
      expect(cmd, containsAllInOrder(['-fpsmax', '30']));
      expect(args(movie), isNot(contains('-vf')));
    }
  });

  test('truncated and oversized software outputs are never promoted', () {
    final movie = plan(fixture(duration: '2.4', codec: 'theora'))!;
    final out = fixture(duration: '2.4', codec: 'mpeg4', audio: 'aac');
    expect(movie.validOutput(out, false), isFalse);
    out['streams'][0]['width'] = 854;
    out['streams'][0]['height'] = 358;
    expect(movie.validOutput(out, false), isTrue);
    out['format']['duration'] = '1.2';
    expect(movie.validOutput(out, false), isFalse);
  });

  test('valid HEVC and AAC remain unchanged during simple remux', () {
    final p = plan(fixture(level: 120, audio: 'aac'))!;
    final cmd = args(p);
    expect(cmd, containsAllInOrder(['-c:v', 'copy', '-c:a:0', 'copy']));
    expect(cmd, isNot(contains('-bsf:v')));
    expect(p.stage(true), FeedPreparationStage.repackaging);
  });

  test('audio repair cannot silently choose software video', () {
    final p = plan(fixture(level: 120, audio: 'aac'), audioOnly: true)!;
    expect(p.canEncode, isFalse);
    expect(args(p), containsAllInOrder(['-c:v', 'copy', '-c:a:0', 'aac']));
    expect(plan(fixture(audio: ''), audioOnly: true), isNull);
    final silent = plan(fixture(audio: ''))!;
    expect(args(silent), isNot(contains('0:a:0')));
  });

  test('only finite movies within the decoder budget are admitted', () {
    for (final invalid in ['-1', '-0', 'NaN', 'N/A', 'Infinity', '30000']) {
      expect(plan(fixture(duration: invalid)), isNull);
    }
    final oversized = fixture();
    oversized['streams'][0]['width'] = 16384;
    expect(plan(oversized), isNull);
    final hdr = fixture();
    hdr['streams'][0]['color_transfer'] = 'smpte2084';
    expect(plan(hdr)!.canEncode, isFalse);
    final legacy = plan(fixture(codec: 'theora'))!;
    expect(legacy.canRemux, isFalse);
    expect(legacy.canEncode, isTrue);
    expect(
      args(legacy, copy: false),
      containsAllInOrder(['-fpsmax', '30', '-c:v', 'mpeg4', '-threads:v', '1']),
    );
  });

  test(
    'feed budget stays small and movie jobs reject remote and oversized inputs',
    () async {
      expect(
        () => LocalVideoCompatibility(maxSeconds: 300),
        throwsArgumentError,
      );
      expect(
        () => LocalVideoCompatibility.movie(maxSeconds: 86400),
        throwsArgumentError,
      );
      final adapter = LocalVideoCompatibility.movie(maxInputBytes: 1);
      addTearDown(adapter.dispose);
      expect(
        await adapter.prepare(Uri.parse('https://example.org/movie.mkv')),
        isNull,
      );
      expect(
        await adapter.prepare(Uri.parse('file://elsewhere/movie.mkv')),
        isNull,
      );
      expect(await adapter.prepare(File('pubspec.yaml').absolute.uri), isNull);
    },
  );
}

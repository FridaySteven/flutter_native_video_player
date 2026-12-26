import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('flutter_native_video_player');
final messenger =
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
final events = <MethodCall>[];
List<MethodCall> get activations =>
    events.where((e) => e.method == 'activate').toList();
int get token => activations.last.arguments['token'] as int;

Future<void> send(Map<String, Object> message) async {
  await messenger.handlePlatformMessage(
    channel.name,
    channel.codec.encodeMethodCall(
      MethodCall('event', {'token': token, ...message}),
    ),
    (_) {},
  );
}

Future<void> failWith(String reason) =>
    send({'kind': 'error', 'failure': reason});
Future<void> frame({int? revision, int texture = 7}) => send({
  'kind': 'state',
  'phase': 'playing',
  'token': revision ?? token,
  'texture': texture,
  'width': 270,
  'height': 480,
  'frames': 3,
  'position': 180,
  'players': 1,
  'buffered': 2000,
});

List<FeedVideo> clips([int n = 12]) =>
    List.generate(n, (i) => FeedVideo.asset('id-$i', 'assets/$i.mp4'));

FeedPlayerController make({
  List<FeedVideo>? videos,
  Future<Uri?> Function(FeedVideo)? refresh,
  FeedCompatibility? compatibility,
}) {
  final p = FeedPlayerController(
    videos: videos ?? clips(),
    refreshSource: refresh,
    compatibility: compatibility,
  );
  addTearDown(p.dispose);
  return p;
}

class DeferredCopy implements FeedCompatibility {
  final output = Completer<Uri?>();
  Uri? source;
  int cancellations = 0;
  bool disposed = false;

  @override
  Uri? cached(Uri source) => null;
  @override
  Future<Uri?> prepare(Uri source) {
    this.source = source;
    return output.future;
  }

  @override
  void cancel() {
    if (source != null) cancellations++;
  }

  @override
  void trim({Uri? keep}) {}
  @override
  void dispose() => disposed = true;
}

class TwoStepCopy extends DeferredCopy
    implements FeedRemuxCompatibility, FeedPreloadCompatibility {
  final repacked = Uri.file('/cache/remuxed.mp4');
  final smaller = Uri.file('/cache/smaller.mp4');
  int encodes = 0;
  bool broken = false;
  final copies = <Uri, Uri>{};
  final lookups = <Uri>[];

  @override
  Uri? peek(Uri source) => copies[source];

  @override
  Uri? cached(Uri source) {
    lookups.add(source);
    return copies[source];
  }

  @override
  bool isRemuxed(Uri output) => output == repacked;

  @override
  Future<Uri?> transcode(Uri source) async {
    encodes++;
    return broken ? repacked : smaller;
  }
}

class MovieCopy extends TwoStepCopy implements FeedMovieCompatibility {
  @override
  bool allowSoftwareVideo = true;

  final requests = <MovieRecovery>[];
  late void Function(FeedPreparation) report;

  @override
  Future<Uri?> prepareMovie(
    Uri source, {
    required MovieRecovery recovery,
    required void Function(FeedPreparation) onProgress,
  }) {
    this.source = source;
    requests.add(recovery);
    report = onProgress;
    if (recovery == MovieRecovery.software) return Future.value(smaller);
    return output.future;
  }
}

class LiveMovie implements FeedMovieStream {
  @override
  int get length => 1000000;
  bool closed = false;
  int calls = 0;
  final pending = Completer<Uint8List?>();
  @override
  Future<Uint8List?> read(int offset, int count) {
    calls++;
    return pending.future;
  }

  @override
  void close() => closed = true;
}

class StreamingAdapter extends MovieCopy implements FeedStreamingCompatibility {
  final opening = Completer<FeedMovieStream?>();
  int opens = 0;
  final indexes = <Uri>[];
  @override
  void indexMovie(Uri source) => indexes.add(source);
  @override
  Future<FeedMovieStream?> openMovie(Uri source) {
    opens++;
    return opening.future;
  }
}

class WindowAdapter extends StreamingAdapter
    implements FeedWindowedCompatibility {
  @override
  bool hasWindowedAudio = false;
  final repairs = <bool>[];
  final windows = <MovieRecovery>[];
  bool preferRemux = false;
  final labels = Completer<FeedMovieStream?>();
  final live = Completer<FeedMovieStream?>();

  @override
  Future<FeedMovieStream?> repairMovieLabels(
    Uri source, {
    required bool missingAudio,
  }) {
    repairs.add(missingAudio);
    return labels.future;
  }

  @override
  Future<FeedMovieStream?> openMovieWindows(
    Uri source, {
    required MovieRecovery recovery,
  }) {
    windows.add(recovery);
    if (recovery == MovieRecovery.repackage && preferRemux) {
      return Future.value();
    }
    return live.future;
  }
}

class RangeAdapter extends WindowAdapter implements FeedRangeCompatibility {
  @override
  bool usesNetworkWindows(Uri source) => source.host == 'video.test';
}

Future<Object?> movieRead(int selection, int count, {int offset = 0}) async {
  Object? result;
  await messenger.handlePlatformMessage(
    channel.name,
    channel.codec.encodeMethodCall(
      MethodCall('movieRead', {
        'token': selection,
        'offset': offset,
        'count': count,
      }),
    ),
    (data) {
      result = channel.codec.decodeEnvelope(data!);
    },
  );
  return result;
}

FeedPlayerController moviePlayer(MovieCopy adapter) {
  final player = FeedPlayerController(
    videos: List.generate(
      6,
      (i) => FeedVideo(id: 'film-$i', uri: Uri.file('/movie-$i.mkv')),
    ),
    mode: FeedPlaybackMode.movie,
    compatibility: adapter,
  );
  addTearDown(player.dispose);
  player.settle(1);
  return player;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    events.clear();
    messenger.setMockMethodCallHandler(channel, (c) async {
      events.add(c);
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  group('network software playback', () {
    final remote = FeedVideo(
      id: 'web',
      uri: Uri.parse('https://video.test/header.mp4'),
    );
    final next = FeedVideo.asset('next', 'assets/next.mp4');

    testWidgets(
      'opens only after rejection, in one slot, without preparing a copy',
      (tester) async {
        final adapter = RangeAdapter();
        final stream = LiveMovie();
        final p = make(videos: [remote, next], compatibility: adapter)
          ..select(0);
        final original = token;
        expect(adapter.windows, isEmpty);
        expect(activations.single.arguments['item']['range'], isTrue);
        expect(
          activations.single.arguments['item']['uri'],
          remote.uri.toString(),
        );
        await failWith('unsupported');
        expect(p.preparation.value?.stage, FeedPreparationStage.inspecting);
        expect(adapter.windows, [MovieRecovery.software]);
        expect(adapter.opens, 0);
        expect(adapter.repairs, isEmpty);
        adapter.live.complete(stream);
        await tester.pump();
        expect(token, isNot(original));
        expect(activations.last.arguments['single'], isTrue);
        expect(
          activations.last.arguments['item']['uri'],
          startsWith('feedmovie://local/'),
        );
        expect(p.isStreamingSoftware, isTrue);
        expect(await movieRead(original, 4), isNull);
        final read = movieRead(token, 4);
        await tester.pump();
        expect(stream.calls, 1);
        p.settle(1);
        expect(stream.closed, isTrue);
        expect(activations.last.arguments['neighbors'], isEmpty);
        expect(activations.last.arguments['item']['range'], isNull);
        stream.pending.complete(Uint8List(4));
        expect(await read, isNull);
        expect(p.value.id, 'next');
        expect(adapter.source, isNull);
        p.stop();
      },
    );

    testWidgets('failed ranges never fall through to a whole-file download', (
      tester,
    ) async {
      final adapter = RangeAdapter()..live.complete(null);
      final p = make(videos: [remote], compatibility: adapter)..select(0);
      await failWith('unsupported');
      await tester.pump();
      expect(p.value.failure, FeedFailure.unsupported);
      expect(adapter.source, isNull);
      expect(activations, hasLength(1));
    });

    testWidgets('an active stream failure cannot start a complete encode', (
      tester,
    ) async {
      final stream = LiveMovie();
      final adapter = RangeAdapter()..live.complete(stream);
      final p = make(videos: [remote], compatibility: adapter)..select(0);
      await failWith('unsupported');
      await tester.pump();
      await frame();
      await failWith('decoder');
      await tester.pump();
      expect(stream.closed, isTrue);
      expect(p.value.failure, FeedFailure.decoder);
      expect(adapter.encodes, 0);
      expect(adapter.source, isNull);
      expect(activations, hasLength(2));
    });

    testWidgets('swiping away revokes a pending range open', (tester) async {
      final adapter = RangeAdapter();
      final stream = LiveMovie();
      final p = make(videos: [remote, next], compatibility: adapter)..select(0);
      await failWith('unsupported');
      p.settle(1);
      adapter.live.complete(stream);
      await tester.pump();
      expect(stream.closed, isTrue);
      expect(p.value.id, 'next');
      expect(p.preparation.value, isNull);
      expect(activations, hasLength(2));
      p.stop();
    });

    testWidgets('an expired range request can refresh the source once', (
      tester,
    ) async {
      final stream = LiveMovie();
      final adapter = RangeAdapter()..live.complete(stream);
      final fresh = Uri.parse('https://video.test/header.mp4?revision=2');
      var refreshes = 0;
      final p = make(
        videos: [remote],
        compatibility: adapter,
        refresh: (_) async {
          refreshes++;
          return fresh;
        },
      )..select(0);
      await failWith('unsupported');
      await tester.pump();
      await frame();
      final read = movieRead(token, 4);
      await tester.pump();
      stream.pending.completeError(
        const FeedPreparationException(FeedFailure.expired),
      );
      expect(await read, isNull);
      await tester.pump();
      expect(stream.closed, isTrue);
      expect(refreshes, 1);
      expect(activations.last.arguments['item']['uri'], fresh.toString());
      await failWith('expired');
      await tester.pump();
      expect(refreshes, 1);
      expect(p.value.failure, FeedFailure.expired);
      p.stop();
    });

    testWidgets(
      'an expired range open refreshes the original after a failed alternate',
      (tester) async {
        final adapter = RangeAdapter();
        final alternate = Uri.parse('https://video.test/smaller.mp4');
        final fresh = remote.uri.replace(query: 'revision=2');
        final player = make(
          videos: [
            FeedVideo(id: remote.id, uri: remote.uri, alternative: alternate),
          ],
          compatibility: adapter,
          refresh: (_) async => fresh,
        )..select(0);
        await failWith('unsupported');
        expect(activations.last.arguments['item']['uri'], alternate.toString());
        await failWith('unsupported');
        await tester.pump();
        expect(adapter.windows, [MovieRecovery.software]);
        adapter.live.completeError(
          const FeedPreparationException(FeedFailure.expired),
        );
        await tester.pump();
        expect(activations.last.arguments['item']['uri'], fresh.toString());
        await frame();
        expect(player.value.usedAlternative, isFalse);
        expect(player.preparation.value, isNull);
        await failWith('expired');
        await tester.pump();
        expect(player.value.failure, FeedFailure.expired);
        expect(activations, hasLength(3));
        player.stop();
      },
    );

    testWidgets(
      'a supplied rendition still wins and software can be disabled',
      (tester) async {
        final adapter = RangeAdapter()..allowSoftwareVideo = false;
        final alternate = Uri.parse('https://video.test/smaller.mp4');
        final p = make(
          videos: [
            FeedVideo(id: remote.id, uri: remote.uri, alternative: alternate),
          ],
          compatibility: adapter,
        )..select(0);
        await failWith('unsupported');
        expect(activations.last.arguments['item']['uri'], alternate.toString());
        await failWith('unsupported');
        await tester.pump();
        expect(p.value.failure, FeedFailure.unsupported);
        expect(adapter.windows, isEmpty);
        expect(adapter.source, isNull);
      },
    );
  });

  testWidgets(
    'a stalled local opening can switch to software once after a fresh retry',
    (tester) async {
      final adapter = WindowAdapter();
      final player = moviePlayer(adapter);
      final stream = LiveMovie();
      adapter.live.complete(stream);
      await failWith('stalled');
      await tester.pump(const Duration(milliseconds: 120));
      expect(activations, hasLength(2));
      expect(activations.last.arguments['fresh'], isTrue);
      await failWith('stalled');
      await tester.pump();
      expect(adapter.windows, [MovieRecovery.software]);
      expect(adapter.repairs, isEmpty);
      expect(adapter.opens, 0);
      expect(player.isStreamingSoftware, isTrue);
      player.stop();
      expect(stream.closed, isTrue);
    },
  );

  testWidgets(
    'a rejected remux gets one software stream and is never resumed',
    (tester) async {
      for (final background in [false, true]) {
        final adapter = WindowAdapter()..preferRemux = true;
        adapter.labels.complete(null);
        adapter.opening.complete(null);
        adapter.output.complete(adapter.repacked);
        final live = LiveMovie();
        adapter.live.complete(live);
        final player = moviePlayer(adapter);
        await failWith('unsupported');
        await tester.pump();
        expect(
          activations.last.arguments['item']['uri'],
          adapter.repacked.toString(),
        );
        await failWith('unsupported');
        await tester.pump();
        expect(player.isStreamingSoftware, isTrue);
        expect(adapter.windows, [
          MovieRecovery.repackage,
          MovieRecovery.software,
        ]);
        expect(adapter.requests, [MovieRecovery.repackage]);
        if (background) {
          await frame();
          player.didChangeAppLifecycleState(AppLifecycleState.hidden);
          player.didChangeAppLifecycleState(AppLifecycleState.resumed);
          await tester.pump();
          expect(
            activations.last.arguments['item']['uri'],
            'file:///movie-1.mkv',
          );
        } else {
          await failWith('decoder');
          await tester.pump();
          expect(
            activations.last.arguments['item']['uri'],
            adapter.smaller.toString(),
          );
          expect(adapter.requests, [
            MovieRecovery.repackage,
            MovieRecovery.software,
          ]);
          expect(adapter.windows, hasLength(2));
        }
        expect(live.closed, isTrue);
        player.stop();
      }
    },
  );

  testWidgets(
    'a rejected index can use one software stream before a complete file',
    (tester) async {
      final adapter = WindowAdapter();
      final index = LiveMovie();
      final converted = LiveMovie();
      adapter.labels.complete(null);
      adapter.opening.complete(index);
      adapter.live.complete(converted);
      final player = moviePlayer(adapter);
      await failWith('unsupported');
      await tester.pump();
      expect(player.isStreamingMovie, isTrue);
      expect(player.isStreamingSoftware, isFalse);
      await failWith('decoder');
      await tester.pump();
      expect(index.closed, isTrue);
      expect(player.isStreamingSoftware, isTrue);
      expect(adapter.windows, [MovieRecovery.software]);
      expect(adapter.requests, isEmpty);
      await failWith('decoder');
      adapter.output.complete(null);
      await tester.pump();
      expect(converted.closed, isTrue);
      expect(adapter.opens, 1);
      expect(adapter.windows, [MovieRecovery.software]);
      expect(adapter.requests, [MovieRecovery.repackage]);
      expect(player.value.phase, FeedPhase.failed);
    },
  );

  testWidgets(
    'a playing local 4K movie sheds neighbours without a full conversion',
    (tester) async {
      final adapter = WindowAdapter();
      final player = moviePlayer(adapter);
      final original = token;
      await frame();
      for (var i = 1; i <= 3; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 730)),
        );
        await send({
          'kind': 'state',
          'phase': 'playing',
          'texture': 7,
          'width': 3840,
          'height': 2160,
          'frames': i * 20,
          'dropped': i * 10,
          'position': i * 730,
          'players': 1,
        });
      }
      expect(token, original);
      expect(player.value.isPlaying, isTrue);
      expect(events.where((e) => e.method == 'trim'), hasLength(1));
      expect(events.where((e) => e.method == 'release'), isEmpty);
      expect(adapter.requests, isEmpty);
      expect(adapter.windows, isEmpty);
      player.stop();
    },
  );

  testWidgets('a muted or trimmed audio inspection cannot reopen the picture', (
    tester,
  ) async {
    for (final trim in [true, false]) {
      final adapter = WindowAdapter();
      final player = moviePlayer(adapter);
      final original = token;
      await send({
        'kind': 'state',
        'phase': 'playing',
        'texture': 7,
        'width': 400,
        'height': 300,
        'frames': 8,
        'audioSelected': false,
      });
      expect(adapter.repairs, [true]);
      if (trim) {
        player.trimMemory();
      } else {
        player.mute();
        player.unmute();
      }
      final stale = LiveMovie();
      adapter.labels.complete(stale);
      await tester.pump();
      expect(stale.closed, isTrue);
      expect(token, original);
      expect(player.value.hasFrame, isTrue);
      expect(adapter.requests, isEmpty);
      player.stop();
    }
  });
  testWidgets(
    'audio repair is ignored when the native output changes on the same selection',
    (tester) async {
      final adapter = WindowAdapter();
      final player = moviePlayer(adapter);
      const missing = {
        'kind': 'state',
        'phase': 'playing',
        'texture': 7,
        'width': 400,
        'height': 300,
        'frames': 8,
        'audioSelected': false,
      };
      await send(missing);
      await send({...missing, 'texture': 9});
      final old = LiveMovie();
      adapter.labels.complete(old);
      await tester.pump();
      expect(old.closed, isTrue);
      expect(activations, hasLength(1));
      expect(player.value.textureId, 9);
      player.stop();
    },
  );

  testWidgets('a missing soundtrack label cannot replace a later selection', (
    tester,
  ) async {
    final adapter = WindowAdapter();
    final player = moviePlayer(adapter);
    const state = {
      'kind': 'state',
      'phase': 'playing',
      'texture': 8,
      'width': 400,
      'height': 300,
      'audioSelected': false,
    };
    await send(state);
    await send(state);
    expect(adapter.repairs, [true]);
    expect(player.value.hasFrame, isTrue);
    player.settle(2);
    final stale = LiveMovie();
    adapter.labels.complete(stale);
    await tester.pump();
    expect(stale.closed, isTrue);
    expect(player.value.index, 2);
    expect(adapter.windows, isEmpty);
    expect(adapter.requests, isEmpty);
    player.stop();
  });

  testWidgets(
    'embedded replacement sound uses the MP4 and a failed repair cannot loop',
    (tester) async {
      final adapter = WindowAdapter()..hasWindowedAudio = true;
      final player = moviePlayer(adapter);
      final movie = LiveMovie();
      adapter.labels.complete(movie);
      const state = {
        'kind': 'state',
        'phase': 'playing',
        'texture': 8,
        'width': 400,
        'height': 300,
        'position': 620,
        'audioSelected': false,
      };
      await send(state);
      await tester.pump();
      expect(player.isStreamingAudio, isTrue);
      expect(player.isStreamingSoftware, isFalse);
      final args = activations.last.arguments as Map;
      expect(args['item']['uri'], startsWith('feedmovie://'));
      expect(args.containsKey('audioBytes'), isFalse);
      expect(args['position'], 620);
      await failWith('unsupported');
      adapter.output.complete(null);
      await tester.pump();
      expect(movie.closed, isTrue);
      expect(adapter.requests, [MovieRecovery.audio]);
      await send(state);
      await send({...state, 'audioUnsupported': true});
      expect(player.isStreamingAudio, isFalse);
      expect(player.value.hasFrame, isTrue);
      expect(adapter.repairs, [true]);
      expect(activations, hasLength(3));
      player.stop();
    },
  );
  testWidgets(
    'muted movies can start before audio recovery and keep the video URI',
    (tester) async {
      final adapter = WindowAdapter()..allowSoftwareVideo = false;
      final player = moviePlayer(adapter)..mute();
      adapter.labels.complete(null);
      const state = {
        'kind': 'state',
        'phase': 'playing',
        'texture': 8,
        'width': 3840,
        'height': 2160,
        'audioSelected': false,
        'audioUnsupported': true,
        'frames': 24,
        'position': 800,
      };
      await send(state);
      expect(player.value.hasFrame, isTrue);
      expect(adapter.repairs, isEmpty);
      player.unmute();
      await send(state);
      final audio = LiveMovie();
      adapter.live.complete(audio);
      await tester.pump();
      expect(adapter.windows, [MovieRecovery.audio]);
      expect(player.isStreamingAudio, isTrue);
      expect(player.isStreamingSoftware, isFalse);
      expect(activations.last.arguments['item']['uri'], 'file:///movie-1.mkv');
      expect(activations.last.arguments['audioBytes'], audio.length);
      expect(activations.last.arguments['position'], 800);
      final read = movieRead(token, 8);
      player.stop();
      audio.pending.complete(Uint8List(8));
      await tester.pump();
      expect(await read, isNull);
      expect(audio.closed, isTrue);
      expect(adapter.requests, isEmpty);
    },
  );

  testWidgets(
    'windowed software is gated and revoked before another movie can play',
    (tester) async {
      final adapter = WindowAdapter();
      final player = moviePlayer(adapter);
      adapter.labels.complete(null);
      adapter.opening.complete(null);
      final stream = LiveMovie();
      adapter.live.complete(stream);
      await failWith('unsupported');
      await tester.pump();
      expect(player.isStreamingSoftware, isTrue);
      expect(player.isStreamingAudio, isFalse);
      expect(adapter.windows, [MovieRecovery.repackage]);
      expect(
        activations.last.arguments['item']['uri'],
        'feedmovie://local/$token/1000000.mp4',
      );
      expect(activations.last.arguments.containsKey('audioBytes'), isFalse);
      adapter.allowSoftwareVideo = false;
      player.settle(2);
      expect(stream.closed, isTrue);
      await failWith('unsupported');
      await tester.pump();
      expect(adapter.windows, hasLength(1));
      expect(adapter.requests, [MovieRecovery.repackage]);
      expect(player.isStreamingSoftware, isFalse);
      adapter.output.complete(null);
      await tester.pump();
    },
  );

  testWidgets(
    'crop belongs to each active and held frame, and rejects invalid rectangles',
    (tester) async {
      final p = make()..select(0);
      final ready = {
        'kind': 'state',
        'phase': 'playing',
        'texture': 7,
        'width': 400,
        'height': 400,
        'players': 2,
        'frames': 3,
        'crop': [0, 0, .95, .9],
        'prepared': 'id-1',
        'preview': {
          'texture': 8,
          'width': 640,
          'height': 360,
          'crop': [.1, .2, 1, 1],
        },
      };
      await send(ready);
      expect(
        p.sourceRectFor(p.surface.value!),
        const Rect.fromLTRB(0, 0, .95, .9),
      );
      p.select(1, scrolling: true);
      expect(
        p.sourceRectFor(p.outgoing.value!),
        const Rect.fromLTRB(0, 0, .95, .9),
      );
      expect(
        p.sourceRectFor(p.preview.value!),
        const Rect.fromLTRB(.1, .2, 1, 1),
      );
      p.settle(1);
      for (final bad in [
        [0, 0, 0, 1],
        [-1, 0, 1, 1],
        [0, 0, double.nan, 1],
        [0, 0, 1],
      ]) {
        await send({...ready, 'crop': bad});
        expect(p.sourceRectFor(p.surface.value!), isNull);
      }
      p.stop();
    },
  );

  testWidgets('local streams use bounded reads and revoke stale replies', (
    tester,
  ) async {
    final adapter = StreamingAdapter()..allowSoftwareVideo = false;
    final player = moviePlayer(adapter);
    final original = token;
    expect(adapter.opens, 0);
    expect(adapter.indexes, [Uri.file("/movie-1.mkv")]);
    await failWith('unsupported');
    final live = LiveMovie();
    adapter.opening.complete(live);
    await tester.pump();
    expect(player.isStreamingMovie, isTrue);
    expect(
      activations.last.arguments['item']['uri'],
      'feedmovie://local/$token/1000000.mp4',
    );
    expect(activations.last.arguments['single'], isTrue);
    expect(activations.last.arguments['fresh'], isTrue);
    expect(adapter.requests, isEmpty);
    await frame();
    player.trimMemory();
    expect(live.closed, isFalse);
    expect(await movieRead(original, 20), isNull);
    expect(await movieRead(token, 262145), isNull);
    expect(await movieRead(token, 0), isNull);
    expect(await movieRead(token, 16, offset: 0x7fffffffffffffff), isNull);
    expect(live.calls, 0);
    final pending = movieRead(token, 8);
    await tester.pump();
    expect(live.calls, 1);
    player.settle(2);
    expect(live.closed, isTrue);
    live.pending.complete(Uint8List(8));
    expect(await pending, isNull);
    expect(player.isStreamingMovie, isFalse);
    player.stop();
  });

  testWidgets('a listener can stop while an index is being claimed', (
    tester,
  ) async {
    final adapter = StreamingAdapter();
    final player = moviePlayer(adapter);
    await failWith('unsupported');
    expect(player.preparation.value?.stage, FeedPreparationStage.inspecting);
    player.preparation.addListener(() {
      if (player.preparation.value == null) player.stop();
    });
    final live = LiveMovie();
    adapter.opening.complete(live);
    await tester.pump();
    expect(live.closed, isTrue);
    expect(player.isStreamingMovie, isFalse);
    expect(player.value.phase, FeedPhase.idle);
    expect(activations, hasLength(1));
  });

  testWidgets('a late stream cannot replace a new selection', (tester) async {
    final adapter = StreamingAdapter();
    final player = moviePlayer(adapter);
    await failWith('unsupported');
    player.settle(2);
    final live = LiveMovie();
    adapter.opening.complete(live);
    await tester.pump();
    expect(live.closed, isTrue);
    expect(player.value.id, 'film-2');
    expect(adapter.requests, isEmpty);
    player.stop();
  });

  testWidgets(
    'unsupported stream audio falls back once without software video',
    (tester) async {
      final adapter = StreamingAdapter()..allowSoftwareVideo = false;
      final live = LiveMovie();
      adapter.opening.complete(live);
      final player = moviePlayer(adapter);
      await failWith('unsupported');
      await tester.pump();
      final bytes = Uint8List.fromList([12, 56]);
      live.pending.complete(bytes);
      expect(await movieRead(token, 2), bytes);
      await send({
        'kind': 'state',
        'phase': 'playing',
        'audioSelected': false,
        'audioUnsupported': true,
      });
      await tester.pump();
      expect(live.closed, isTrue);
      expect(adapter.opens, 1);
      expect(adapter.requests, [MovieRecovery.repackage]);
      adapter.output.complete(adapter.repacked);
      await tester.pump();
      expect(player.isStreamingMovie, isFalse);
      expect(
        activations.last.arguments['item']['uri'],
        adapter.repacked.toString(),
      );
      player.stop();
    },
  );

  testWidgets(
    'a hidden stream is closed and resume starts at the saved clock',
    (tester) async {
      final adapter = StreamingAdapter();
      final player = moviePlayer(adapter);
      final live = LiveMovie();
      adapter.opening.complete(live);
      await failWith('unsupported');
      await tester.pump();
      await frame();
      player.didChangeAppLifecycleState(AppLifecycleState.hidden);
      expect(live.closed, isTrue);
      player.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(activations.last.arguments['item']['uri'], 'file:///movie-1.mkv');
      expect(activations.last.arguments['position'], 180);
      player.stop();
    },
  );

  testWidgets(
    'movie recovery retains the video first, then tries software once',
    (tester) async {
      final adapter = MovieCopy();
      final player = moviePlayer(adapter);
      await tester.pump();
      expect(activations.single.arguments['single'], isTrue);
      expect(activations.single.arguments['neighbors'], hasLength(1));
      await failWith('corrupt');
      expect(events.last.method, 'release');
      expect(adapter.requests, [MovieRecovery.repackage]);
      adapter.report((
        stage: FeedPreparationStage.convertingAudio,
        fraction: .25,
      ));
      await tester.pump(const Duration(seconds: 40));
      expect(player.preparation.value?.fraction, .25);
      adapter.output.complete(adapter.repacked);
      await tester.pump();
      expect(player.preparation.value, isNull);
      expect(
        activations.last.arguments['item']['uri'],
        adapter.repacked.toString(),
      );
      await failWith('unsupported');
      await tester.pump();
      expect(adapter.requests, [
        MovieRecovery.repackage,
        MovieRecovery.software,
      ]);
      expect(
        activations.last.arguments['item']['uri'],
        adapter.smaller.toString(),
      );
      await failWith('unsupported');
      expect(player.value.phase, FeedPhase.failed);
      expect(adapter.requests, hasLength(2));
    },
  );

  testWidgets(
    'a system hint can obscure movie work but only resume starts a decoder',
    (tester) async {
      final adapter = MovieCopy();
      final player = moviePlayer(adapter);
      await tester.pump();
      await failWith('unsupported');
      player.didChangeAppLifecycleState(AppLifecycleState.inactive);
      expect(adapter.cancellations, 0);
      expect(player.preparation.value, isNotNull);
      adapter.output.complete(adapter.repacked);
      await tester.pump();
      expect(activations, hasLength(1));
      expect(player.value.phase, FeedPhase.paused);
      player.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(
        activations.last.arguments['item']['uri'],
        adapter.repacked.toString(),
      );
      player.stop();
    },
  );

  testWidgets('memory pressure wins over a late movie preparation result', (
    tester,
  ) async {
    final adapter = MovieCopy();
    final player = moviePlayer(adapter);
    await tester.pump();
    await failWith('unsupported');
    player.didHaveMemoryPressure();
    expect(adapter.cancellations, greaterThan(0));
    adapter.output.complete(adapter.repacked);
    await tester.pump();
    expect(player.preparation.value, isNull);
    expect(player.value.failure, FeedFailure.memoryPressure);
    expect(activations, hasLength(1));
    player.settle(2);
    await tester.pump();
    expect(activations, hasLength(2));
    expect(activations.last.arguments['item']['id'], 'film-2');
    player.stop();
  });

  testWidgets('memory pressure during backgrounding defers work until resume', (
    tester,
  ) async {
    final adapter = MovieCopy();
    final player = moviePlayer(adapter);
    await tester.pump();
    await failWith('unsupported');
    player.didChangeAppLifecycleState(AppLifecycleState.inactive);
    player.didHaveMemoryPressure();
    expect(adapter.cancellations, greaterThan(0));
    expect(player.value.phase, FeedPhase.paused);
    expect(player.preparation.value, isNull);
    player.didChangeAppLifecycleState(AppLifecycleState.hidden);
    adapter.output.complete(adapter.repacked);
    await tester.pump();
    expect(activations, hasLength(1));
    player.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(activations, hasLength(2));
    expect(activations.last.arguments['item']['uri'], 'file:///movie-1.mkv');
    player.stop();
  });

  testWidgets('limited storage is reported independently of a codec error', (
    tester,
  ) async {
    final adapter = MovieCopy();
    final player = moviePlayer(adapter);
    await tester.pump();
    await failWith('unsupported');
    adapter.output.completeError(
      const FeedPreparationException(FeedFailure.storage),
    );
    await tester.pump();
    expect(player.preparation.value, isNull);
    expect(player.value.failure, FeedFailure.storage);
    expect(activations, hasLength(1));
  });

  testWidgets('hiding after a transient interruption revokes movie work', (
    tester,
  ) async {
    final adapter = MovieCopy();
    final player = moviePlayer(adapter);
    await tester.pump();
    await failWith('unsupported');
    player.didChangeAppLifecycleState(AppLifecycleState.inactive);
    player.didChangeAppLifecycleState(AppLifecycleState.hidden);
    expect(adapter.cancellations, greaterThan(0));
    expect(player.preparation.value, isNull);
    adapter.output.complete(adapter.repacked);
    await tester.pump();
    expect(activations, hasLength(1));
    player.stop();
  });

  testWidgets(
    'audio recovery skips silent movies and falls back to video once',
    (tester) async {
      final adapter = MovieCopy();
      final player = moviePlayer(adapter);
      await tester.pump();
      const state = {
        'kind': 'state',
        'phase': 'preparing',
        'audioSelected': false,
      };
      await send(state);
      expect(adapter.requests, isEmpty);
      await send({...state, 'audioUnsupported': true});
      expect(adapter.requests, [MovieRecovery.audio]);
      adapter.output.complete(null);
      await tester.pump();
      await send({...state, 'audioUnsupported': true});
      expect(player.value.audioUnsupported, isTrue);
      expect(activations, hasLength(2));
      expect(adapter.requests, hasLength(1));
      player.stop();
    },
  );

  testWidgets(
    'stale movie progress and files cannot claim the next selection',
    (tester) async {
      final adapter = MovieCopy();
      final player = moviePlayer(adapter);
      await tester.pump();
      await failWith('unsupported');
      expect(player.preparation.value?.stage, FeedPreparationStage.inspecting);
      player.settle(3);
      adapter.report((
        stage: FeedPreparationStage.convertingVideo,
        fraction: .8,
      ));
      adapter.output.complete(adapter.repacked);
      await tester.pump();
      expect(adapter.cancellations, greaterThan(0));
      expect(player.preparation.value, isNull);
      expect(player.value.index, 3);
      expect(activations, hasLength(2));
      player.stop();
    },
  );

  testWidgets('disabling software video keeps a slow working movie alive', (
    tester,
  ) async {
    final adapter = MovieCopy()..allowSoftwareVideo = false;
    final player = moviePlayer(adapter);
    await tester.pump();
    await frame();
    final originalToken = token;
    // The controller uses a monotonic Stopwatch, independent of the fake
    // widget clock. Advance two real pressure windows, then opt back in.
    for (var i = 1; i <= 3; i++) {
      if (i == 3) adapter.allowSoftwareVideo = true;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 730)),
      );
      await send({
        'kind': 'state',
        'phase': 'playing',
        'texture': 7,
        'width': 270,
        'height': 480,
        'frames': i * 12,
        'dropped': i * 10,
        'position': i * 730,
        'players': 1,
      });
      await tester.pump();
      if (i < 3) {
        expect(token, originalToken);
        expect(player.value.isPlaying, isTrue);
        expect(adapter.requests, isEmpty);
        expect(events.where((event) => event.method == 'release'), isEmpty);
      }
    }
    expect(adapter.requests, [MovieRecovery.software]);
    expect(activations, hasLength(2));
    player.stop();
  });

  testWidgets('disabled software video still repackages once on rejection', (
    tester,
  ) async {
    final adapter = MovieCopy()..allowSoftwareVideo = false;
    final player = moviePlayer(adapter);
    await tester.pump();
    await failWith('unsupported');
    adapter.output.complete(adapter.repacked);
    await tester.pump();
    expect(adapter.requests, [MovieRecovery.repackage]);
    await failWith('unsupported');
    await tester.pump();
    expect(player.value.failure, FeedFailure.unsupported);
    expect(adapter.requests, [MovieRecovery.repackage]);
  });

  testWidgets('movie service loss avoids retrying the crashed decoder', (
    tester,
  ) async {
    final adapter = MovieCopy();
    moviePlayer(adapter);
    await tester.pump();
    await failWith('decoderLost');
    await tester.pump();
    expect(adapter.requests, [MovieRecovery.software]);
    expect(
      activations.last.arguments['item']['uri'],
      adapter.smaller.toString(),
    );
    await failWith('memoryPressure');
    expect(adapter.requests, hasLength(1));
  });

  testWidgets('a recovered feed restores just one compressed preload once', (
    tester,
  ) async {
    final p = make(videos: clips(4))..select(1);
    await frame();
    Future<void> sample(int frames, int drops) async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 730)),
      );
      await send({
        'kind': 'state',
        'phase': 'playing',
        'texture': 7,
        'width': 270,
        'height': 480,
        'frames': frames,
        'dropped': drops,
        'players': 1,
        'position': frames * 34,
      });
    }

    await sample(10, 10);
    expect(events.last.method, 'trim');
    p.replaceVideos(clips(5));
    expect(events.last.arguments['neighbors'], isEmpty);
    await sample(30, 10);
    expect(events.last.arguments['neighbors'], isEmpty);
    await sample(50, 10);
    expect(events.last.method, 'window');
    expect(events.last.arguments['single'], isTrue);
    expect(events.last.arguments['neighbors'], [clips()[2].toMessage()]);
    await sample(60, 20);
    expect(events.last.method, 'trim');
    await sample(80, 20);
    await sample(100, 20);
    expect(events.last.method, 'trim');
    expect(activations, hasLength(1));
    p.settle(2);
    expect(activations.last.arguments['single'], isFalse);
    expect(activations.last.arguments['neighbors'], hasLength(3));
    p.stop();
  });

  testWidgets('OS memory warnings block a pending preload recovery', (
    tester,
  ) async {
    final p = make()..select(0);
    await frame();
    for (var i = 1; i <= 3; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 730)),
      );
      await send({
        'kind': 'state',
        'phase': 'playing',
        'texture': 7,
        'width': 270,
        'height': 480,
        'frames': i * 20,
        'dropped': 10,
        'players': 1,
      });
      if (i == 1) p.didHaveMemoryPressure();
    }
    expect(events.map((event) => event.method), ['activate', 'trim', 'trim']);
    expect(p.preview.value, isNull);
    p.stop();
  });

  testWidgets('preload uses local copies without validating every neighbor', (
    tester,
  ) async {
    final videos = clips(4);
    final adapter = TwoStepCopy();
    adapter.copies[videos[0].uri] = adapter.smaller;
    adapter.copies[videos[2].uri] = adapter.repacked;
    final player = make(videos: videos, compatibility: adapter);
    player.settle(1);
    await tester.pump();
    expect(adapter.lookups, [videos[1].uri]);
    expect(activations.single.arguments['neighbors'], [
      videos[2].toMessage(adapter.repacked),
      videos[0].toMessage(adapter.smaller),
      videos[3].toMessage(),
    ]);
    player.settle(2);
    await tester.pump();
    expect(
      activations.last.arguments['item'],
      videos[2].toMessage(adapter.repacked),
    );
    expect(activations.last.arguments['single'], isFalse);
    player.settle(0);
    await tester.pump();
    expect(
      activations.last.arguments['item'],
      videos[0].toMessage(adapter.smaller),
    );
    expect(activations.last.arguments['single'], isTrue);
    expect(adapter.source, isNull);
    player.stop();
  });

  testWidgets('stale or remote preload hints cannot replace a selection', (
    tester,
  ) async {
    final videos = clips(3);
    final adapter = TwoStepCopy();
    adapter.copies[videos[1].uri] = adapter.smaller;
    adapter.copies[videos[2].uri] = Uri.parse(
      'https://example.invalid/other.mp4',
    );
    final player = make(videos: videos, compatibility: adapter);
    player.settle(0);
    await tester.pump();
    expect(activations.single.arguments['neighbors'], [
      videos[1].toMessage(adapter.smaller),
      videos[2].toMessage(),
    ]);
    adapter.copies.remove(videos[1].uri);
    player.settle(1);
    await tester.pump();
    expect(activations.last.arguments['item'], videos[1].toMessage());
    expect(player.value.usedAlternative, isFalse);
    player.settle(2);
    await tester.pump();
    expect(activations.last.arguments['item'], videos[2].toMessage());
    expect(player.value.usedAlternative, isFalse);
    player.stop();
  });

  testWidgets('a rejected remux gets one different encode before failure', (
    tester,
  ) async {
    final adapter = TwoStepCopy();
    final p = make(compatibility: adapter)..select(0);
    await failWith('unsupported');
    adapter.output.complete(adapter.repacked);
    await tester.pump();
    expect(
      activations.last.arguments['item']['uri'],
      adapter.repacked.toString(),
    );
    await failWith('unsupported');
    await tester.pump();
    expect(
      activations.last.arguments['item']['uri'],
      adapter.smaller.toString(),
    );
    await failWith('unsupported');
    await tester.pump();
    expect(p.value.failure, FeedFailure.unsupported);
    expect(adapter.encodes, 1);
    expect(activations, hasLength(3));
    p.stop();
  });

  testWidgets('a lost codec never gets the same stream in another container', (
    tester,
  ) async {
    final adapter = TwoStepCopy();
    final p = make(compatibility: adapter)..select(0);
    await failWith('decoderLost');
    await tester.pump();
    expect(
      activations.last.arguments['item']['uri'],
      adapter.smaller.toString(),
    );
    expect(adapter.source, isNull);
    expect(adapter.encodes, 1);
    expect(activations, hasLength(2));
    await frame();
    expect(p.value.usedAlternative, isTrue);
    p.stop();
  });

  testWidgets('a converter returning the same remux cannot loop', (
    tester,
  ) async {
    final adapter = TwoStepCopy()..broken = true;
    final p = make(compatibility: adapter)..select(0);
    await failWith('unsupported');
    adapter.output.complete(adapter.repacked);
    await tester.pump();
    await failWith('rendering');
    await tester.pump();
    expect(p.value.failure, FeedFailure.rendering);
    expect(adapter.encodes, 1);
    expect(activations, hasLength(2));
    p.stop();
  });

  testWidgets(
    'memory pressure skips retries and conversion, then a new selection can play',
    (tester) async {
      final adapter = TwoStepCopy();
      final p = make(compatibility: adapter)..select(0);
      await failWith('memoryPressure');
      await tester.pump(const Duration(seconds: 2));
      expect(p.value.failure, FeedFailure.memoryPressure);
      expect(p.value.playerCount, 0);
      expect(adapter.source, isNull);
      expect(adapter.encodes, 0);
      expect(activations, hasLength(1));
      p.settle(1);
      await frame();
      expect(p.value.id, 'id-1');
      expect(p.value.isPlaying, isTrue);
      p.stop();
    },
  );

  testWidgets(
    'a supplied lighter file remains available under memory pressure',
    (tester) async {
      final adapter = TwoStepCopy();
      final p = make(
        compatibility: adapter,
        videos: [
          FeedVideo(
            id: 'large',
            uri: Uri.file('/clips/8k.mp4'),
            alternative: Uri.file('/clips/720.mp4'),
          ),
        ],
      )..select(0);
      await failWith('memoryPressure');
      await tester.pump();
      expect(
        activations.last.arguments['item']['uri'],
        'file:///clips/720.mp4',
      );
      await frame();
      expect(p.value.usedAlternative, isTrue);
      expect(p.value.hasFrame, isTrue);
      expect(adapter.encodes, 0);
      p.stop();
    },
  );

  test('validates identities, protocols and controls', () {
    expect(
      () => FeedVideo(id: 'a', uri: Uri.parse('data:,file')),
      throwsArgumentError,
    );
    expect(() => FeedVideo(id: '', uri: Uri.file('/a')), throwsArgumentError);
    expect(() => make(videos: [...clips(), ...clips()]), throwsArgumentError);
    final p = make();
    expect(() => p.setVolume(double.nan), throwsRangeError);
    expect(() => p.setSpeed(0), throwsRangeError);
    expect(() => p.select(-1), throwsRangeError);
    expect(() => p.select(12), throwsRangeError);
  });

  testWidgets(
    'explicit scroll hold keeps both pictures until the final selection',
    (tester) async {
      final videos = clips(4);
      final p = FeedPlayerController(
        videos: videos.take(3).toList(),
        resumeOnReturn: true,
      );
      addTearDown(p.dispose);
      p.select(1);
      final first = token;
      await send({
        'kind': 'state',
        'phase': 'playing',
        'texture': 7,
        'width': 360,
        'height': 640,
        'frames': 6,
        'position': 1250,
        'players': 2,
        'prepared': 'id-2',
        'preview': {'texture': 8, 'width': 640, 'height': 360},
      });
      p.holdForScroll();
      p.holdForScroll();
      p.replaceVideos(videos.skip(1).toList());
      await tester.pump(const Duration(seconds: 2));
      expect(events.map((e) => e.method), ['activate', 'hold']);
      expect(p.playWhenReady, isFalse);
      expect(p.surface.value, isNull);
      expect(p.outgoing.value?.textureId, 7);
      expect(p.preview.value?.textureId, 8);
      await frame(revision: first, texture: 91);
      expect(p.surface.value, isNull);
      p.settle(1);
      expect(activations, hasLength(2));
      expect(activations.last.arguments['item']['id'], 'id-2');
      expect(activations.last.arguments['play'], isTrue);
      expect(p.preview.value?.textureId, 8);
      await frame(texture: 8);
      p.holdForScroll();
      p.settle(0);
      expect(activations.last.arguments['position'], 1250);
      expect(activations.last.arguments['resumeToken'], first);
      p.stop();
    },
  );

  testWidgets(
    'rolling the window preserves a promoted picture and swipe direction',
    (tester) async {
      final videos = clips(4);
      final p = make(videos: videos.take(2).toList())..select(0);
      await send({
        'kind': 'state',
        'phase': 'playing',
        'texture': 7,
        'width': 360,
        'height': 640,
        'prepared': 'id-1',
        'preview': {'texture': 8, 'width': 640, 'height': 360},
      });
      p.holdForScroll();
      p.select(1);
      p.replaceVideos(videos.take(3).toList());
      expect(p.value.phase, FeedPhase.preparing);
      expect(p.preview.value?.textureId, 8);
      await frame(texture: 8);
      p.holdForScroll();
      p.replaceVideos(videos.skip(1).toList());
      p.select(1);
      expect(activations, hasLength(3));
      expect(activations.last.arguments['favorNext'], isTrue);
      expect(activations.last.arguments['neighbors'].first['id'], 'id-3');
      p.stop();
    },
  );

  testWidgets('held pictures never follow an ID to a replacement source', (
    tester,
  ) async {
    final p = make(videos: clips(2))..select(0);
    await send({
      'kind': 'state',
      'phase': 'playing',
      'texture': 7,
      'width': 360,
      'height': 640,
      'prepared': 'id-1',
      'preview': {'texture': 8, 'width': 640, 'height': 360},
    });
    p.holdForScroll();
    p.replaceVideos([clips().first, FeedVideo.asset('id-1', 'new.mp4')]);
    expect(p.preview.value, isNull);
    expect(p.outgoing.value?.id, 'id-0');
    p.replaceVideos([FeedVideo.asset('id-0', 'changed.mp4')]);
    expect(p.outgoing.value, isNull);
    expect(activations, hasLength(1));
    p.select(0, autoplay: false);
    p.settle(0);
    expect(activations.last.arguments['item']['uri'], 'asset:/changed.mp4');
    expect(activations.last.arguments['play'], isFalse);
    p.stop();
  });

  testWidgets('a hold cancels pending playback recovery and releases on hide', (
    tester,
  ) async {
    final p = make()..select(0);
    await failWith('network');
    p.holdForScroll();
    await tester.pump(const Duration(seconds: 1));
    expect(activations, hasLength(1));
    p.didChangeAppLifecycleState(AppLifecycleState.paused);
    p.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 1));
    expect(activations, hasLength(1));
    expect(p.playWhenReady, isFalse);
    expect(p.preview.value, isNull);
    p.settle(1);
    expect(activations.last.arguments['item']['id'], 'id-1');
    p.stop();
  });

  testWidgets('1,000 intermediate targets use one hold and no new decoders', (
    tester,
  ) async {
    final p = make(videos: clips(1001))..select(0);
    final old = token;
    await frame();
    expect(p.value.hasFrame, isTrue);
    for (var i = 1; i <= 1000; i++) {
      p.select(i, scrolling: true);
    }
    expect(events.map((e) => e.method), ['activate', 'hold']);
    expect(p.surface.value, isNull);
    await frame(revision: old);
    expect(p.value.hasFrame, isFalse);
    p.settle(1000);
    await tester.pump(const Duration(milliseconds: 200));
    expect(activations, hasLength(2));
    expect(activations.last.arguments['item']['id'], 'id-1000');
    expect(activations.last.arguments['neighbors'], hasLength(1));
    await send({'kind': 'error', 'token': old, 'failure': 'decoder'});
    await frame();
    expect(p.value.id, 'id-1000');
    expect(p.value.isPlaying, isTrue);
    p.stop();
  });

  testWidgets('reversal gives the previous clip preload priority', (
    tester,
  ) async {
    final p = make()..select(4);
    p.select(3, scrolling: true);
    await tester.pump(const Duration(milliseconds: 82));
    final near = activations.last.arguments['neighbors'] as List;
    expect(near.map((e) => e['id']), ['id-2', 'id-4', 'id-1']);
    p.stop();
  });

  testWidgets('only consecutive adjacent commits shorten the reverse window', (
    tester,
  ) async {
    final p = make()..select(0);
    p.settle(1);
    expect(activations.last.arguments['favorNext'], isFalse);
    p.settle(2);
    expect(activations.last.arguments['favorNext'], isTrue);
    p.settle(1);
    expect(activations.last.arguments['favorNext'], isFalse);
    p.settle(0);
    expect(activations.last.arguments['favorNext'], isTrue);
    for (int i = 1; i <= 9; i++) {
      p.select(i, scrolling: true);
    }
    p.settle(9);
    expect(activations.last.arguments['favorNext'], isFalse);
    p.stop();
  });

  testWidgets(
    'a prepared neighbor only paints its own page and is evicted on pressure',
    (tester) async {
      final p = make()..select(0);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Row(
            children: [
              for (var id in ['id-0', 'id-1', 'id-2'])
                Expanded(
                  child: NativeVideoSurface(
                    controller: p,
                    videoId: id,
                    placeholder: Text(id),
                  ),
                ),
            ],
          ),
        ),
      );
      final originalToken = token;
      final ready = {
        'kind': 'state',
        'phase': 'playing',
        'texture': 7,
        'width': 400,
        'height': 400,
        'players': 2,
        'prepared': 'id-1',
        'frames': 3,
        'preview': {'texture': 8, 'width': 640, 'height': 360},
      };
      await send(ready);
      await tester.pump();
      expect(
        tester
            .widgetList<Texture>(find.byType(Texture))
            .map((t) => t.textureId),
        [7, 8],
      );
      expect(find.text('id-2'), findsOneWidget);
      p.select(1, scrolling: true);
      await tester.pump(const Duration(milliseconds: 48));
      expect(p.surface.value, isNull);
      expect(p.outgoing.value?.id, 'id-0');
      expect(p.preview.value?.id, 'id-1');
      expect(
        tester
            .widgetList<Texture>(find.byType(Texture))
            .map((t) => t.textureId),
        [7, 8],
      );
      expect(find.text('id-2'), findsOneWidget);
      await send({...ready, 'token': originalToken, 'texture': 14});
      await tester.pump();
      expect(p.outgoing.value?.textureId, 7);
      p.trimMemory();
      await tester.pump();
      expect(find.byType(Texture), findsNothing);
      expect(p.outgoing.value, isNull);
      p.settle(1);
      await send({...ready, 'token': originalToken});
      expect(p.preview.value, isNull);
      await frame(texture: 9);
      await tester.pump();
      expect(tester.widget<Texture>(find.byType(Texture)).textureId, 9);
      p.stop();
    },
  );

  testWidgets(
    'only the correct page exposes a first frame, even after A to B to A',
    (tester) async {
      final p = make()..select(0);
      final first = token;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Row(
            children: [
              for (var i = 0; i < 2; i++)
                Expanded(
                  child: NativeVideoSurface(
                    controller: p,
                    videoId: 'id-$i',
                    placeholder: Text('poster-$i'),
                  ),
                ),
            ],
          ),
        ),
      );
      expect(find.byType(Texture), findsNothing);
      await frame();
      await tester.pump();
      expect(find.byType(Texture), findsOneWidget);
      expect(find.text('poster-1'), findsOneWidget);
      p.settle(1);
      p.settle(0);
      await frame(revision: first);
      await tester.pump();
      expect(find.byType(Texture), findsNothing);
      await frame(texture: 99);
      await tester.pump();
      expect(tester.widget<Texture>(find.byType(Texture)).textureId, 99);
      p.stop();
    },
  );

  testWidgets(
    'decoder fault retries once with a fresh single player then stops',
    (tester) async {
      final p = make()..select(1);
      await frame();
      await failWith('decoder');
      await failWith('decoder');
      expect(p.value.phase, FeedPhase.buffering);
      await tester.pump(const Duration(milliseconds: 110));
      expect(activations, hasLength(2));
      final retry = activations.last.arguments as Map;
      expect(retry['single'], isTrue);
      expect(retry['fresh'], isTrue);
      expect(retry['position'], 180);
      await failWith('decoder');
      await tester.pump(const Duration(seconds: 20));
      expect(activations, hasLength(2));
      expect(p.value.failure, FeedFailure.decoder);
      expect(p.value.hasFrame, isFalse);
      p.settle(2);
      await frame();
      expect(p.value.attempts, 1);
      p.stop();
    },
  );

  testWidgets(
    'a dead codec service never receives an automatic identical retry',
    (tester) async {
      final p = make()..select(0);
      await failWith('decoderLost');
      await tester.pump(const Duration(seconds: 2));
      expect(activations, hasLength(1));
      expect(p.value.failure, FeedFailure.decoderLost);
      p.settle(1);
      await frame();
      expect(p.value.id, 'id-1');
      p.stop();
    },
  );

  testWidgets('unsupported original gets one distinct alternative', (
    tester,
  ) async {
    final p = make(
      videos: [
        FeedVideo(
          id: 'v',
          uri: Uri.file('/4k.mov'),
          alternative: Uri.file('/compatible.mp4'),
        ),
      ],
    )..select(0);
    await failWith('unsupported');
    expect(activations.last.arguments['item']['uri'], 'file:///compatible.mp4');
    await failWith('unsupported');
    expect(p.value.failure, FeedFailure.unsupported);
    expect(activations, hasLength(2));
    p.stop();
  });

  testWidgets(
    'source expiry refreshes once, stale refresh cannot take ownership',
    (tester) async {
      final delayed = Completer<Uri?>();
      final p = make(refresh: (_) => delayed.future)..select(0);
      await failWith('expired');
      p.settle(1);
      delayed.complete(Uri.parse('https://test.invalid/new.mp4'));
      await tester.pump();
      expect(activations, hasLength(2));
      expect(p.value.index, 1);
      await failWith('expired');
      await tester.pump();
      expect(
        activations.last.arguments['item']['uri'],
        'https://test.invalid/new.mp4',
      );
      await failWith('expired');
      expect(p.value.failure, FeedFailure.expired);
      p.stop();
    },
  );

  testWidgets(
    'offline retries are bounded and a reconnect retries the same clip once',
    (tester) async {
      final p = make()..select(0);
      await failWith('network');
      await tester.pump(const Duration(milliseconds: 750));
      await failWith('network');
      expect(p.value.failure, FeedFailure.network);
      await send({'kind': 'online'});
      expect(p.value.phase, FeedPhase.preparing);
      await failWith('network');
      await send({'kind': 'online'});
      expect(activations, hasLength(3));
      p.stop();
    },
  );

  testWidgets('lifecycle restores position without overriding a manual pause', (
    tester,
  ) async {
    final p = make()..select(0);
    await frame();
    p.pause();
    p.didChangeAppLifecycleState(AppLifecycleState.hidden);
    expect(events.last.method, 'release');
    p.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(activations.last.arguments['position'], 180);
    expect(activations.last.arguments['play'], isFalse);
    p.stop();
  });

  testWidgets('another feed and dispose invalidate pending retries', (
    tester,
  ) async {
    final p = make()..select(0);
    await failWith('network');
    final next = FeedPlayerController(videos: clips())..select(1);
    expect(p.value.phase, FeedPhase.idle);
    p.pause();
    p.trimMemory();
    await tester.pump(const Duration(seconds: 2));
    expect(events.last.method, 'activate');
    expect(activations, hasLength(2));
    next.select(3, scrolling: true);
    next.dispose();
    await tester.pump(const Duration(seconds: 1));
    expect(events.last.method, 'release');
    expect(activations, hasLength(2));
  });

  testWidgets(
    'appending pages updates the window without restarting active playback',
    (tester) async {
      final p = make(videos: clips(2))..select(1);
      p.replaceVideos(clips(10));
      expect(events.last.method, 'window');
      expect(activations, hasLength(1));
      await frame();
      p.replaceVideos(clips(10).reversed.toList());
      expect(p.value.index, 8);
      expect(p.value.id, 'id-1');
      expect(p.surface.value?.textureId, 7);
      expect(activations, hasLength(1));
      p.replaceVideos([]);
      expect(p.value.phase, FeedPhase.idle);
    },
  );

  testWidgets('late prepared copy cannot take over after a swipe', (
    tester,
  ) async {
    final adapter = DeferredCopy();
    final p = make(compatibility: adapter)..select(0);
    await failWith('unsupported');
    expect(events.last.method, 'release');
    expect(adapter.source, p.videos.first.uri);
    p.select(1, scrolling: true);
    expect(adapter.cancellations, 1);
    adapter.output.complete(Uri.file('/cache/late.mp4'));
    await tester.pump();
    expect(activations, hasLength(1));
    p.settle(1);
    await frame();
    expect(p.value.usedAlternative, isFalse);
    expect(p.value.id, 'id-1');
    expect(activations, hasLength(2));
    p.dispose();
    expect(adapter.disposed, isTrue);
  });

  testWidgets(
    'pressure cancels conversion and no network fallback is accepted',
    (tester) async {
      final adapter = DeferredCopy();
      final p = make(compatibility: adapter)..select(0);
      await failWith('unsupported');
      p.didHaveMemoryPressure();
      expect(adapter.cancellations, 1);
      adapter.output.complete(Uri.parse('https://test.invalid/unexpected.mp4'));
      await tester.pump();
      expect(p.value.failure, FeedFailure.unsupported);
      expect(activations, hasLength(1));
      p.stop();
    },
  );

  testWidgets(
    'ending without a frame gets one fresh decode and a terminal reason',
    (tester) async {
      final p = make()..select(0);
      await send({'kind': 'state', 'phase': 'playing', 'position': 2300});
      await send({'kind': 'state', 'phase': 'ended'});
      await tester.pump(const Duration(milliseconds: 110));
      expect(activations.last.arguments['fresh'], isTrue);
      expect(activations.last.arguments['position'], 0);
      await send({'kind': 'state', 'phase': 'ended'});
      expect(activations, hasLength(2));
      expect(p.value.failure, FeedFailure.rendering);
      expect(p.surface.value, isNull);
      p.stop();
    },
  );

  testWidgets(
    'an unseen timeline never skips the opening of a local recovery copy',
    (tester) async {
      final adapter = DeferredCopy();
      final p = make(compatibility: adapter)..select(0);
      await send({'kind': 'state', 'phase': 'playing', 'position': 2320});
      await send({'kind': 'state', 'phase': 'ended', 'position': 2400});
      expect(adapter.source, p.videos.first.uri);
      adapter.output.complete(Uri.file('/cache/visible.mp4'));
      await tester.pump();
      expect(activations, hasLength(2));
      expect(activations.last.arguments['position'], 0);
      expect(
        activations.last.arguments['item']['uri'],
        'file:///cache/visible.mp4',
      );
      await frame();
      expect(p.value.hasFrame, isTrue);
      expect(p.value.usedAlternative, isTrue);
      p.stop();
    },
  );

  testWidgets(
    'only advancing video or a requested seek changes the recovery point',
    (tester) async {
      final p = make()..select(0);
      await frame();
      await send({
        'kind': 'state',
        'phase': 'playing',
        'position': 5840,
        'texture': 7,
        'width': 270,
        'height': 480,
        'frames': 3,
      });
      await failWith('rendering');
      await tester.pump(const Duration(milliseconds: 120));
      expect(activations.last.arguments['position'], 180);
      p.settle(1);
      p.seekTo(const Duration(milliseconds: 730));
      await send({'kind': 'state', 'phase': 'playing', 'position': 1200});
      await failWith('rendering');
      await tester.pump(const Duration(milliseconds: 120));
      expect(activations.last.arguments['position'], 730);
      p.stop();
    },
  );

  testWidgets(
    'hidden and restored while coalescing uses only the latest request',
    (tester) async {
      final p = make()..select(0);
      await frame();
      p.select(2, scrolling: true);
      p.didChangeAppLifecycleState(AppLifecycleState.inactive);
      await tester.pump(const Duration(milliseconds: 110));
      expect(activations, hasLength(1));
      expect(events.last.method, 'release');
      p.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(activations.last.arguments['item']['id'], 'id-2');
      expect(activations.last.arguments['position'], 0);
      expect(activations, hasLength(2));
      p.stop();
    },
  );
}

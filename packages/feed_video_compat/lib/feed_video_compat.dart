/// Optional recovery for local files, Flutter assets and progressive video URLs.
///
/// Give each [FeedPlayerController] its own [LocalVideoCompatibility] adapter.
/// Media3 and AVPlayer play the resulting virtual stream or temporary file.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:ffmpeg_kit_flutter_new_full/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_full/ffmpeg_kit_config.dart';
import 'package:ffmpeg_kit_flutter_new_full/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new_full/ffprobe_session.dart';
import 'package:ffmpeg_kit_flutter_new_full/return_code.dart';
import 'package:ffmpeg_kit_flutter_new_full/statistics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show WidgetsBinding, WidgetsBindingObserver;
import 'package:flutter_native_video_player/flutter_native_video_player.dart';

import 'src/matroska.dart';
import 'src/movie_files.dart';
import 'src/movie_fragments.dart';
import 'src/movie_plan.dart';
import 'src/movie_ranges.dart';

part 'src/movie_job.dart';
part 'src/movie_stream.dart';
part 'src/movie_replay_cache.dart';
part 'src/movie_windows.dart';

/// A callback that downloads a complete short clip for local preparation.
///
/// Write [source] only to [destination], enforce [byteLimit] during transfer
/// and abort when [cancelled] completes. The adapter handles conversion.
typedef DownloadClip =
    Future<void> Function(
      Uri source,
      File destination,
      Future<void> cancelled,
      int byteLimit,
    );

/// Creates a complete-file downloader for public videos at [allowedOrigins].
///
/// Supply HTTPS origins without credentials, paths, queries or fragments.
/// The downloader rejects redirects and requires a `200` response. For
/// private media, provide a [DownloadClip] with the host app's transport.
DownloadClip httpsClipDownloader({required Set<Uri> allowedOrigins}) {
  if (allowedOrigins.isEmpty ||
      allowedOrigins.any(
        (uri) =>
            uri.scheme != 'https' ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty ||
            !['', '/'].contains(uri.path) ||
            uri.hasQuery ||
            uri.hasFragment,
      )) {
    throw ArgumentError('Provide HTTPS origins without a path or credentials');
  }
  final origins = allowedOrigins.map((uri) => uri.origin).toSet();
  return (source, destination, cancelled, limit) async {
    if (source.scheme != 'https' ||
        source.host.isEmpty ||
        source.userInfo.isNotEmpty ||
        !origins.contains(source.origin) ||
        limit <= 0 ||
        RegExp(r'\.(m3u8|mpd)$', caseSensitive: false).hasMatch(source.path)) {
      throw ArgumentError('Expected an approved progressive HTTPS video');
    }
    final client = HttpClient()
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 6);
    var aborted = false;
    unawaited(
      cancelled.then((_) {
        aborted = true;
        client.close(force: true);
      }),
    );
    try {
      final request = await client.getUrl(source);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      final cache = response.headers[HttpHeaders.cacheControlHeader]
          ?.join(',')
          .toLowerCase();
      final encoding = response.headers.value(
        HttpHeaders.contentEncodingHeader,
      );
      if (response.statusCode != HttpStatus.ok ||
          response.contentLength > limit ||
          cache?.contains('no-store') == true ||
          (encoding != null && encoding != 'identity')) {
        throw const HttpException('Unexpected video response');
      }
      final sink = await destination.open(mode: FileMode.writeOnly);
      try {
        var received = 0;
        await for (final bytes in response.timeout(
          const Duration(seconds: 8),
        )) {
          received += bytes.length;
          if (aborted || received > limit) {
            throw const HttpException('Download stopped');
          }
          await sink.writeFrom(bytes);
        }
        if (aborted ||
            received == 0 ||
            (response.contentLength >= 0 &&
                received != response.contentLength)) {
          throw const HttpException('Incomplete video');
        }
      } finally {
        await sink.close();
      }
    } finally {
      client.close(force: true);
    }
  };
}

/// Recovers rejected video through virtual streams or temporary copies.
///
/// Use [LocalVideoCompatibility.new] for feeds or [LocalVideoCompatibility.movie]
/// for local movie libraries. Each adapter belongs to one controller.
class LocalVideoCompatibility
    implements FeedRangeCompatibility, FeedPreloadCompatibility {
  /// Creates a feed adapter with optional network recovery.
  ///
  /// Supply trusted HTTPS origins in [rangeOrigins] for on-demand recovery
  /// of progressive MP4 or MOV clips. A nonempty set disables [download] for
  /// every origin. Failed range requests never trigger a complete download.
  ///
  /// Completed copies, label repairs and Matroska indexing default to 64 MiB
  /// and 45 seconds. On-demand conversion defaults to 512 MiB and 600 seconds.
  /// Explicit [maxInputBytes] and [maxSeconds] apply to both budgets. An
  /// explicit [maxSeconds] must be between 1 and 120.
  LocalVideoCompatibility({
    this.download,
    Set<Uri> rangeOrigins = const {},
    this.maxInputPixels = 4096 * 2304,
    int? maxInputBytes,
    int? maxSeconds,
  }) : _movie = false,
       _rangeOrigins = MovieRanges.origins(rangeOrigins),
       maxInputBytes = maxInputBytes ?? MoviePlan.shortClipBytes,
       maxSeconds = maxSeconds ?? MoviePlan.shortClipSeconds,
       _windowBytes = maxInputBytes ?? 512 * 1024 * 1024,
       _windowSeconds = maxSeconds ?? 600,
       replayCache = null,
       allowSoftwareVideo = true {
    if (maxInputPixels <= 0 ||
        maxInputPixels > 8192 * 4320 ||
        this.maxInputBytes <= 0 ||
        this.maxSeconds <= 0 ||
        this.maxSeconds > 120) {
      throw ArgumentError('Invalid video preparation budget');
    }
  }

  /// Creates an adapter for local files in [FeedPlaybackMode.movie].
  ///
  /// Preparation defaults to 16 GiB and six hours. At most one completed copy
  /// is retained. Supply [replayCache] to hand a played copy to another route.
  LocalVideoCompatibility.movie({
    this.maxInputPixels = 4096 * 2304,
    this.maxInputBytes = 16 * 1024 * 1024 * 1024,
    this.maxSeconds = 6 * 60 * 60,
    this.allowSoftwareVideo = true,
    this.replayCache,
  }) : _movie = true,
       _rangeOrigins = const {},
       _windowBytes = maxInputBytes,
       _windowSeconds = maxSeconds,
       download = null {
    if (maxInputPixels <= 0 ||
        maxInputPixels > 8192 * 4320 ||
        maxInputBytes <= 0 ||
        maxInputBytes > 64 * 1024 * 1024 * 1024 ||
        maxSeconds <= 0 ||
        maxSeconds > 12 * 60 * 60) {
      throw ArgumentError('Invalid movie preparation budget');
    }
  }

  final bool _movie;
  final MovieReplayCache? replayCache;
  File? _played;

  /// Call only after the native player actually displayed this copy. The
  /// adapter retains exclusive ownership until the controller is disposed.
  void keepForReplay(Uri source) {
    if (!_closed && replayCache != null) _played = _files[source];
  }

  /// Whether subsequent recovery attempts can re-encode the video.
  ///
  /// Container changes and audio repair remain available when disabled.
  @override
  bool allowSoftwareVideo;

  /// The complete-file downloader used only when no range origins are set.
  final DownloadClip? download;

  /// The input picture area limit in pixels before scaling.
  final int maxInputPixels;

  /// The input size limit for completed copies, label repair and indexing.
  final int maxInputBytes;

  /// The duration limit for completed copies, label repair and indexing.
  final int maxSeconds;
  final int _windowBytes;
  final int _windowSeconds;
  final Set<String> _rangeOrigins;

  @override
  bool usesNetworkWindows(Uri source) =>
      _rangeOrigins.isNotEmpty && MovieRanges.allowed(source, _rangeOrigins);

  /// Original compressed bytes fetched by the current compatibility stream.
  ///
  /// Excludes native playback requests and in-memory cache hits. Returns
  /// zero when no network compatibility stream is active.
  int get networkBytes => _software?.ranges?.received ?? 0;
  final _files = <Uri, File>{};
  final _sources = <Uri, (int, DateTime)>{};
  Future<void> _tail = Future.value();
  _Job? _job;
  bool _closed = false;

  LocalMovieStream? _opening;
  LocalMovieStream? _active;
  _WindowedMovie? _software;
  int _revision = 0;

  /// The number of generated sections, including those regenerated after seeks.
  int get softwareWindows => _software?.windows ?? 0;
  @override
  bool get hasWindowedAudio => _software?.plan.audioOnly == true;

  /// The output frame rate of the active software video stream, if any.
  int? get softwareFps =>
      _software?.plan.audioOnly == false ? _software?.plan.windowFps : null;

  /// Whether the active software stream converts identified PQ or HLG to SDR.
  bool get toneMapped => _software?.plan.toneMap ?? false;

  /// The active indexed Matroska stream, if any.
  LocalMovieStream? get activeMovie =>
      _active?.closed == false ? _active : null;

  Uri? _indexed;
  Future<LocalMovieStream?>? _index;

  @override
  void indexMovie(Uri source) {
    // Media3 initialization and Matroska track admission can be expensive
    // on a cold open. Never allocate the sound decoder speculatively.
    if (!Platform.isAndroid ||
        !_movie ||
        _closed ||
        !source.path.toLowerCase().endsWith('.mkv')) {
      return;
    }
    cancel();
    _indexed = source;
    _index = _inspect(source);
  }

  @override
  Future<FeedMovieStream?> openMovie(Uri source) async {
    if (_indexed != source) cancel();
    final stream = await (_index ?? _inspect(source));
    if (stream == null || stream.closed || _closed) return null;
    _opening = null;
    _index = null;
    _indexed = null;
    _active?.close();
    if (stream._soundBytes > 0) {
      // Only a rejected original reaches this point. A speculative index
      // never claims the audio decoder or allocates a scratch file.
      final wav = await _openWindows(source, MovieRecovery.audio);
      if (_closed ||
          stream.closed ||
          wav == null ||
          (wav.length - 44 - stream._soundBytes).abs() > 500 * 192) {
        stream.close();
        wav?.close();
        return null;
      }
      stream._sound = wav;
    }
    return _active = stream;
  }

  @override
  Future<FeedMovieStream?> openMovieWindows(
    Uri source, {
    required MovieRecovery recovery,
  }) => _openWindows(source, recovery);

  @override
  Future<FeedMovieStream?> repairMovieLabels(
    Uri source, {
    required bool missingAudio,
  }) async {
    if (_closed || !_localFile(source)) {
      return null;
    }
    final revision = _revision;
    final result = await MovieLabels.inspect(
      File.fromUri(source),
      maxInputBytes,
      maxSeconds: maxSeconds,
      maxPixels: maxInputPixels,
      missingAudio: missingAudio,
      preferHvc1: Platform.isIOS,
      openSound: missingAudio && Platform.isIOS
          ? () async {
              if (_closed || revision != _revision) return null;
              return _openWindows(source, MovieRecovery.audio);
            }
          : null,
    );
    if (_closed) {
      result?.close();
      return null;
    }
    return result;
  }

  Future<LocalMovieStream?> _inspect(Uri source) async {
    if (_closed || !_localFile(source)) {
      return null;
    }
    final stream = _opening = LocalMovieStream._();
    var ready = false;
    try {
      final file = File.fromUri(source);
      final stat = await file.stat();
      if (stream.closed ||
          stat.type != FileSystemEntityType.file ||
          stat.size <= 0 ||
          stat.size > maxInputBytes ||
          stat.size > MatroskaMovie.maxSourceBytes) {
        return null;
      }
      // After rejection, trust the EBML signature even under a wrong suffix.
      // Do not spawn a worker for other containers.
      final header = await file.open();
      try {
        final bytes = await header.read(4);
        if (stream.closed ||
            bytes.length != 4 ||
            ByteData.sublistView(bytes).getUint32(0) != 0x1a45dfa3) {
          return null;
        }
      } finally {
        await header.close();
      }
      final budget = await FeedResourceBudget.current().timeout(
        const Duration(seconds: 5),
      );
      if (stream.closed ||
          budget.hot ||
          budget.constrained ||
          (budget.availableMemory ?? 0x7fffffff) < 64 * 1024 * 1024) {
        return null;
      }
      if (!await stream._open(file, stat, maxInputPixels, maxSeconds) ||
          stream.closed) {
        return null;
      }
      ready = true;
      return stream;
    } on Exception {
      return null;
    } finally {
      if (!ready) {
        if (identical(_opening, stream)) _opening = null;
        stream.close();
      }
    }
  }

  @override
  Uri? peek(Uri source) => _files[source]?.uri;

  @override
  Uri? cached(Uri source) {
    if (_closed) return null;
    if (!_files.containsKey(source) && replayCache != null) {
      final entry = replayCache!._take(source);
      if (entry != null) {
        _files[source] = entry.output;
        _sources[source] = entry.signature;
      }
    }
    final hit = _files[source];
    if (hit == null) return null;
    if (!hit.existsSync() ||
        (_movie &&
            (_signature(File.fromUri(source).statSync()) != _sources[source] ||
                !allowSoftwareVideo && !isRemuxed(hit.uri)))) {
      _evict(source);
      return null;
    }
    _files.remove(source);
    _files[source] = hit;
    return hit.uri;
  }

  @override
  bool isRemuxed(Uri output) =>
      (output.path.endsWith('/remuxed.mp4') ||
          output.path.endsWith('/remuxed.mkv')) &&
      _files.values.any((file) => file.uri == output);

  @override
  Future<Uri?> prepare(Uri source) => _enqueue(source, allowRemux: true);

  @override
  Future<Uri?> transcode(Uri source) => _enqueue(source, allowRemux: false);

  @override
  Future<Uri?> prepareMovie(
    Uri source, {
    required MovieRecovery recovery,
    required void Function(FeedPreparation) onProgress,
  }) {
    if (!_movie && recovery == MovieRecovery.audio) return Future.value();
    return _enqueue(
      source,
      allowRemux: recovery != MovieRecovery.software,
      audioOnly: recovery == MovieRecovery.audio,
      onProgress: onProgress,
    );
  }

  Future<Uri?> _enqueue(
    Uri source, {
    required bool allowRemux,
    bool audioOnly = false,
    void Function(FeedPreparation)? onProgress,
  }) async {
    if (_closed) return null;
    if (_movie && !_localFile(source)) {
      return null;
    }
    final existing = cached(source);
    if (existing != null && (allowRemux || !isRemuxed(existing))) {
      return existing;
    }
    cancel();
    final job = _Job();
    _job = job;
    final work = _tail.then(
      (_) => _movie
          ? _runMovie(job, source, allowRemux, audioOnly, onProgress)
          : _run(job, source, allowRemux),
    );
    _tail = work.then((_) {}, onError: (Object _) {});
    try {
      final result = await work;
      final limit = job.limit;
      if (result == null && limit != null && onProgress != null) {
        throw FeedPreparationException(limit);
      }
      return result;
    } finally {
      if (identical(_job, job)) _job = null;
    }
  }

  Future<Uri?> _run(_Job job, Uri source, bool allowRemux) async {
    if (job.cancelled || _closed) return null;
    final folder = await Directory.systemTemp.createTemp('feed-clip-');
    var keep = false;
    final timeout = Timer(const Duration(seconds: 30), job.cancel);
    try {
      if (job.cancelled) return null;
      final input = File('${folder.path}/source');
      final File file;
      if (source.scheme == 'file') {
        file = File.fromUri(source);
      } else if (source.scheme == 'asset') {
        final bytes = await rootBundle.load(source.pathSegments.join('/'));
        if (job.cancelled || bytes.lengthInBytes > maxInputBytes) return null;
        file = await input.writeAsBytes(
          bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
        );
      } else if (_rangeOrigins.isEmpty &&
          download != null &&
          source.scheme == 'https') {
        await download!(source, input, job.signal.future, maxInputBytes);
        file = input;
      } else {
        return null;
      }
      final inputBytes = await file.length();
      if (job.cancelled || inputBytes > maxInputBytes) return null;
      final inputArgs = _inputArgs(file);
      // Never pass a restrictive -max_pixels to FFprobe. When the input
      // exceeds it, FFmpegKit 8 on Android can abort inside native cleanup.
      // Check dimensions here before opening a bounded conversion job.
      final metadata = await job.probe(inputArgs);
      if (job.cancelled || metadata == null) return null;
      final plan = MoviePlan.inspect(
        metadata,
        inputBytes: inputBytes,
        maxSeconds: maxSeconds,
        maxPixels: maxInputPixels,
        apple: Platform.isIOS,
        audioOnly: false,
      );
      if (plan == null) return null;
      final video = plan.video;
      final base = [
        '-nostdin',
        '-v',
        'error',
        '-xerror',
        '-filter_threads',
        '1',
        '-max_pixels',
        '$maxInputPixels',
        ...inputArgs,
        '-map',
        '0:${video['index']}',
        '-map',
        '0:a:0?',
        '-map_metadata',
        '-1',
        '-sn',
        '-dn',
      ];
      final finish = ['-t', '$maxSeconds', '-movflags', '+faststart'];
      const aac = ['-c:a', 'aac', '-ac', '2', '-b:a', '96k'];
      final container = plan.container;
      final codec = video['codec_name'];
      final canCopy =
          allowRemux &&
          const {'matroska,webm', 'mpegts', 'flv', 'avi'}.contains(container) &&
          const {'h264', 'hevc'}.contains(codec) &&
          video['pix_fmt'] == 'yuv420p';
      var out = File('${folder.path}/remuxed.mp4');
      var completed = false;
      if (canCopy) {
        final audio = plan.audio.firstOrNull;
        completed = await job.encode([
          ...base,
          '-c:v',
          'copy',
          ...hevcRepair(video),
          if (codec == 'hevc') ...['-tag:v', 'hvc1'],
          if (audio == null || audio['codec_name'] == 'aac') ...[
            '-c:a',
            'copy',
          ] else
            ...aac,
          ...finish,
          out.path,
        ]);
        if (job.cancelled) return null;
        completed = completed && await out.exists() && await out.length() > 0;
        if (!completed && await out.exists()) await out.delete();
      }
      if (!completed) {
        if (!allowSoftwareVideo || !plan.canEncode && !plan.toneMap) {
          return null;
        }
        out = File('${folder.path}/playable.mp4');
        completed = await job.encode([
          ...base,
          '-vf',
          plan.shortClipFilter,
          '-pix_fmt',
          'yuv420p',
          '-c:v',
          'mpeg4',
          '-threads',
          '1',
          '-b:v',
          '1200k',
          '-maxrate',
          '1800k',
          '-bufsize',
          '2400k',
          '-g',
          '30',
          ...aac,
          ...finish,
          out.path,
        ]);
      }
      if (!completed || job.cancelled || await out.length() == 0) return null;
      if (file.path == input.path) await input.delete();
      if (job.cancelled || _closed) return null;
      _evict(source);
      while (_files.length >= 3) {
        _evict(_files.keys.first);
      }
      _files[source] = out;
      keep = true;
      return out.uri;
    } on Exception {
      return null;
    } finally {
      timeout.cancel();
      if (!keep) await _remove(folder);
    }
  }

  @override
  void cancel() {
    _revision++;
    _indexed = null;
    _index = null;
    _opening?.close();
    _opening = null;
    _job?.cancel();
    _job = null;
  }

  // folder is always created by createTemp above. Never derive a deletion
  // target from the source URI or the application-supplied download.
  static Future<void> _remove(Directory folder) async {
    try {
      await folder.delete(recursive: true);
    } on FileSystemException {
      // OS temporary storage can be reclaimed independently.
    }
  }

  void _evict(Uri key) {
    _sources.remove(key);
    final file = _files.remove(key);
    if (file == _played) _played = null;
    if (file != null) {
      unawaited(
        _movie ? MovieFiles.shared.release(file.parent) : _remove(file.parent),
      );
    }
  }

  @override
  void trim({Uri? keep}) {
    _software?.trim();
    replayCache?.clear();
    _played = null;
    for (final key in _files.keys.toList()) {
      if (key != keep) _evict(key);
    }
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    cancel();
    _active?.close();
    _software?.close();
    for (final source in _files.keys.toList()) {
      final output = _files[source]!;
      final signature = _sources[source];
      if (_played == output &&
          signature != null &&
          replayCache?._offer(source, signature, output) == true) {
        _files.remove(source);
        _sources.remove(source);
      } else {
        _evict(source);
      }
    }
    _played = null;
  }
}

// A plugin may retain statistics callback entries in its session history.
// Detach the controller and its source as soon as this one command ends.
class _Progress {
  _Progress(this.update);
  void Function(int)? update;
  void receive(Statistics stats) => update?.call(stats.getTime());
}

class _Job {
  final signal = Completer<void>();
  FeedFailure? limit;
  bool get cancelled => signal.isCompleted;
  int? _sessionId;
  _Progress? _progress;

  void cancel() {
    if (cancelled) return;
    _progress?.update = null;
    signal.complete();
    _abort();
  }

  void _abort() {
    final id = _sessionId;
    // Passing null would cancel unrelated encodes in the host app.
    if (id != null) {
      unawaited(FFmpegKit.cancel(id).catchError((Object _) {}));
    }
  }

  Future<Map<String, dynamic>?> probe(List<String> input) async {
    if (cancelled) return null;
    final session = await FFprobeSession.create([
      // FFmpegKit combines diagnostics and JSON in getOutput(). A usable
      // stream may report a bad DV timecode or a stale RealMedia index.
      // Require a successful exit and valid metadata, without mixing logs in.
      '-v',
      'quiet',
      '-show_entries',
      'stream=index,codec_type,codec_name,pix_fmt,width,height,level,color_transfer,color_primaries,color_space,channels,avg_frame_rate:stream_disposition=attached_pic:format=duration,format_name',
      '-of',
      'json',
      ...input,
    ]);
    if (cancelled) return null;
    _sessionId = session.getSessionId();
    // Both mobile plugins dispatch these commands to background workers.
    // Wait on their method result. The first event-channel completion can
    // race the initial subscription on a cold Android launch.
    try {
      await FFmpegKitConfig.ffprobeExecute(
        session,
      ).timeout(const Duration(seconds: 20), onTimeout: cancel);
      if (cancelled || !ReturnCode.isSuccess(await session.getReturnCode())) {
        return null;
      }
      return jsonDecode(await session.getOutput() ?? '{}')
          as Map<String, dynamic>;
    } finally {
      _sessionId = null;
    }
  }

  Future<bool> encode(List<String> args, {void Function(int)? time}) async {
    if (cancelled) return false;
    final progress = _progress = time == null ? null : _Progress(time);
    try {
      final session = await FFmpegSession.create(
        args,
        null,
        null,
        progress?.receive,
      );
      if (cancelled) return false;
      _sessionId = session.getSessionId();
      await FFmpegKitConfig.ffmpegExecute(session);
      return !cancelled && ReturnCode.isSuccess(await session.getReturnCode());
    } finally {
      progress?.update = null;
      _progress = null;
      _sessionId = null;
    }
  }
}

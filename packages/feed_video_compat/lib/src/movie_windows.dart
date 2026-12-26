part of '../feed_video_compat.dart';

extension _SoftwareWindows on LocalVideoCompatibility {
  Future<FeedMovieStream?> _openWindows(
    Uri source,
    MovieRecovery recovery,
  ) async {
    final audio = recovery == MovieRecovery.audio;
    if ((!audio && !allowSoftwareVideo) || _closed || !_localFile(source)) {
      return null;
    }
    cancel();
    final job = _job = _Job();
    final work = _tail.then((_) => _startWindows(source, recovery, job));
    _tail = work.then((_) {}, onError: (Object _) {});
    try {
      final stream = await work;
      if (job.cancelled || _closed || !audio && !allowSoftwareVideo) {
        stream?.close();
        return null;
      }
      if (stream != null) {
        final copy = _files[source];
        if (recovery == MovieRecovery.software &&
            copy != null &&
            isRemuxed(copy.uri)) {
          _evict(source);
        }
        _software?.close();
        _software = stream;
        stream.onClose = (cleanup) {
          if (!identical(_software, stream)) return;
          _software = null;
          // Closing revokes reads immediately. A later job must still wait
          // for the canceled native session to release its output file.
          _tail = Future.wait([_tail, cleanup]).then((_) {});
        };
      }
      return stream;
    } finally {
      if (identical(_job, job)) _job = null;
    }
  }

  Future<_WindowedMovie?> _startWindows(
    Uri source,
    MovieRecovery recovery,
    _Job job,
  ) async {
    final timer = Timer(const Duration(seconds: 12), job.cancel);
    Directory? folder;
    var ready = false;
    try {
      final file = File.fromUri(source);
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size <= 0 ||
          stat.size > maxInputBytes ||
          job.cancelled ||
          !await job.hasRoom(0)) {
        return null;
      }
      final metadata = await job.probe(_inputArgs(file));
      if (job.cancelled || metadata == null) return null;
      final plan = MoviePlan.inspect(
        metadata,
        inputBytes: stat.size,
        maxSeconds: maxSeconds,
        maxPixels: maxInputPixels,
        apple: Platform.isIOS,
        audioOnly: recovery == MovieRecovery.audio,
      );
      if (plan == null || plan.audio.length > 1) return null;
      if (!plan.audioOnly &&
          (!plan.canEncode && !plan.toneMap ||
              recovery != MovieRecovery.software && plan.preferRemux ||
              plan.subtitles.isNotEmpty ||
              plan.seconds < 1.5)) {
        return null;
      }
      if (!await job.hasRoom(MovieLayout.limit, memory: plan.windowMemory)) {
        return null;
      }
      folder = await MovieFiles.shared.create();
      final movie = _WindowedMovie(
        file,
        _signature(stat),
        maxInputPixels,
        plan,
        job,
        folder,
      );
      await movie._window(0);
      if (job.cancelled || _closed) return null;
      ready = true;
      return movie;
    } on Exception {
      return null;
    } finally {
      timer.cancel();
      if (folder != null && !ready) await MovieFiles.shared.release(folder);
    }
  }
}

/// Serialize conversions and keep a small working set. A seek jumps
/// directly to the source timestamp. The serial queue also protects the one
/// private scratch file from deletion during asynchronous FFmpeg cancellation.
class _WindowedMovie implements FeedMovieStream {
  _WindowedMovie(
    this.file,
    this.signature,
    this.maxPixels,
    this.plan,
    this.job,
    this.folder,
  ) : layout = plan.audioOnly
          ? MovieSound((plan.seconds * 1000).round())
          : MovieFragments(
              (plan.seconds * 1000).round(),
              fps: plan.windowFps,
              audio: plan.audio.isNotEmpty,
            );

  final File file;
  final (int, DateTime) signature;
  final int maxPixels;
  final MoviePlan plan;
  final _Job job;
  final Directory folder;
  final MovieLayout layout;
  final _cache = <int, MovieWindow>{};
  Future<void> _tail = Future.value();
  void Function(Future<void>)? onClose;
  int _pending = 0;
  bool _closed = false;
  int windows = 0;

  @override
  int get length => layout.length;

  void trim() {
    while (_cache.length > 1) {
      _cache.remove(_cache.keys.first);
    }
  }

  // AVPlayer requests later audio while video in the current window is
  // still being consumed. A cache hit must not queue behind that conversion.
  Future<MovieWindow> _fetch(int index) {
    if (_closed || job.cancelled) return Future.error(const FormatException());
    final cached = _cache.remove(index);
    if (cached != null) return Future.value(_cache[index] = cached);
    final work = _tail.then((_) => _window(index));
    _tail = work.then((_) {}, onError: (Object _) {});
    return work;
  }

  Future<MovieWindow> _window(int index) async {
    if (_closed || job.cancelled) throw const FormatException();
    final cached = _cache.remove(index);
    if (cached != null) return _cache[index] = cached;
    if (!await job.hasRoom(MovieLayout.limit, memory: plan.windowMemory)) {
      throw const FormatException();
    }
    final scratch = File('${folder.path}/playable.mp4');
    final timeout = Timer(const Duration(seconds: 4), job.cancel);
    try {
      final input = _inputArgs(file, threads: plan.windowThreads);
      final ok = await job.encode(
        plan.windowArguments(
          input,
          scratch.path,
          maxPixels: maxPixels,
          startMs: index * layout.stepMs,
          durationMs: layout.duration(index),
          byteLimit: MovieLayout.limit,
          last:
              layout is MovieFragments &&
              index == (layout as MovieFragments).count - 1,
        ),
      );
      if (!ok ||
          job.cancelled ||
          await scratch.length() >= MovieLayout.limit ||
          _signature(await file.stat()) != signature) {
        throw const FormatException();
      }
      final bytes = layout.fragment(index, await scratch.readAsBytes());
      if (_closed || job.cancelled) throw const FormatException();
      // AVPlayer may fetch sound several seconds ahead of the picture.
      // Six compressed windows cost at most 9 MiB, independent of duration.
      if (_cache.length >= 6) _cache.remove(_cache.keys.first);
      windows++;
      return _cache[index] = bytes;
    } finally {
      timeout.cancel();
      if (await scratch.exists()) await scratch.delete();
    }
  }

  @override
  Future<Uint8List?> read(int offset, int count) async {
    if (_closed ||
        _pending >= 12 ||
        offset < 0 ||
        count < 1 ||
        count > 262144 ||
        offset > length - count) {
      return null;
    }
    _pending++;
    try {
      if (_signature(await file.stat()) != signature || _closed) return null;
      final result = await layout.read(offset, count, _fetch);
      return _closed ? null : result;
    } on Exception {
      close();
      return null;
    } finally {
      _pending--;
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    job.cancel();
    _cache.clear();
    final cleanup = _tail.then((_) => MovieFiles.shared.release(folder));
    onClose?.call(cleanup);
    onClose = null;
  }
}

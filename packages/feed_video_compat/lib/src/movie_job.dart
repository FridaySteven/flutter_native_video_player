part of '../feed_video_compat.dart';

bool _localFile(Uri source) =>
    source.scheme == 'file' &&
    source.host.isEmpty &&
    source.path.startsWith('/') &&
    !source.hasQuery &&
    !source.hasFragment;

List<String> _inputArgs(File file, {int threads = 1}) => [
  '-protocol_whitelist',
  'file',
  '-format_whitelist',
  'mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,mpeg,ogg,avi,flv,asf,rm,dv,mxf',
  '-threads',
  '$threads',
  '-i',
  file.path,
];

(int, DateTime) _signature(FileStat stat) => (stat.size, stat.modified);

extension _MovieBudget on _Job {
  static const _reserveBytes = 192 * 1024 * 1024;
  Future<bool> hasRoom(int estimate, {int memory = 0}) async {
    try {
      final resources = await FeedResourceBudget.current().timeout(
        const Duration(seconds: 5),
      );
      if (cancelled) return false;
      if (resources.hot) {
        limit = FeedFailure.thermal;
      } else if (resources.constrained ||
          (resources.availableMemory ?? memory) < memory) {
        limit = FeedFailure.memoryPressure;
      } else if (resources.freeBytes <= estimate + _reserveBytes) {
        limit = FeedFailure.storage;
      }
      return limit == null;
    } on Exception {
      return false;
    }
  }
}

extension _MovieJob on LocalVideoCompatibility {
  Future<Uri?> _runMovie(
    _Job job,
    Uri source,
    bool allowRemux,
    bool audioOnly,
    void Function(FeedPreparation)? progress,
  ) async {
    if (job.cancelled || _closed) return null;
    final timeout = Timer(const Duration(hours: 2), job.cancel);
    Directory? folder;
    Timer? monitor;
    var committed = false;
    var checking = false;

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
      final input = _inputArgs(file);
      final metadata = await job.probe(input);
      if (job.cancelled || metadata == null) return null;
      final plan = MoviePlan.inspect(
        metadata,
        inputBytes: stat.size,
        maxSeconds: maxSeconds,
        maxPixels: maxInputPixels,
        apple: Platform.isIOS,
        audioOnly: audioOnly,
      );
      if (plan == null) return null;
      // The previous clip is no longer active. Retain a rejected stream
      // copy only until a replacement is validated, for overload recovery.
      trim(keep: source);
      folder = await MovieFiles.shared.create();
      monitor = Timer.periodic(const Duration(seconds: 3), (_) async {
        if (checking || job.cancelled) return;
        checking = true;
        if (!await job.hasRoom(0)) job.cancel();
        checking = false;
      });
      for (final copy in [
        if (allowRemux && plan.canRemux) true,
        if (allowSoftwareVideo && plan.canEncode) false,
      ]) {
        if (job.cancelled ||
            _closed ||
            !await job.hasRoom(
              plan.outputLimit(copy),
              memory: plan.memoryLimit(copy),
            )) {
          return null;
        }
        if (job.cancelled || !copy && !allowSoftwareVideo) return null;
        final out = File('${folder.path}/${plan.filename(copy)}');
        final stage = plan.stage(copy);
        var last = 0.0;
        progress?.call((stage: stage, fraction: null));
        final ok = await job.encode(
          plan.arguments(
            input,
            out.path,
            copy: copy,
            maxPixels: maxInputPixels,
          ),
          time: (ms) {
            final fraction = (ms / (plan.seconds * 1000)).clamp(0.0, .999);
            if (fraction > last) {
              last = fraction;
              progress?.call((stage: stage, fraction: fraction));
            }
          },
        );
        if (job.cancelled || _closed) return null;
        final size = ok && await out.exists() ? await out.length() : 0;
        final check = size > 0 && size < plan.outputLimit(copy)
            ? await job.probe(_inputArgs(out))
            : null;
        if (job.cancelled || _closed) return null;
        if (check == null || !plan.validOutput(check, copy)) {
          if (await out.exists()) await out.delete();
          continue;
        }
        if (_signature(await file.stat()) != _signature(stat) ||
            job.cancelled ||
            _closed) {
          return null;
        }
        _evict(source);
        _files[source] = out;
        _sources[source] = _signature(stat);
        committed = true;
        return out.uri;
      }
      return null;
    } on Exception {
      return null;
    } finally {
      monitor?.cancel();
      timeout.cancel();
      if (!committed && folder != null) {
        await MovieFiles.shared.release(folder);
      }
    }
  }
}

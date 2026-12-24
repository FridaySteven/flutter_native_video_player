part of '../feed_video_compat.dart';

typedef _PlayedMovie = ({
  Uri source,
  (int, DateTime) signature,
  File output,
  int length,
  DateTime expires,
});

/// Optional app-scoped handoff between movie controllers. Holds a single
/// private temporary file, never a live player, decoder, or source permission.
/// Only outputs marked with [LocalVideoCompatibility.keepForReplay] qualify.
final class MovieReplayCache with WidgetsBindingObserver {
  MovieReplayCache({
    this.maxBytes = 256 * 1024 * 1024,
    this.lifetime = const Duration(minutes: 5),
  }) {
    if (maxBytes <= 0 || lifetime <= Duration.zero) {
      throw ArgumentError('Expected a positive movie cache size and lifetime');
    }
  }

  final int maxBytes;
  final Duration lifetime;
  _PlayedMovie? _idle;
  Timer? _timer;
  bool _closed = false;

  /// Call once at app launch. Handles partial output and idle copies that
  /// outlived the previous process. Active movies keep their leases.
  static Future<void> reclaimAbandonedCopies() async {
    if (Platform.isAndroid || Platform.isIOS) {
      await MovieFiles.shared.reclaim();
    }
  }

  bool _offer(Uri source, (int, DateTime) signature, File output) {
    if (_closed) return false;
    final size = output.statSync().size;
    if (size <= 0 || size > maxBytes) return false;
    clear();
    _idle = (
      source: source,
      signature: signature,
      output: output,
      length: size,
      expires: DateTime.now().add(lifetime),
    );
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer(lifetime, clear);
    return true;
  }

  _PlayedMovie? _take(Uri source) {
    final entry = _idle;
    if (entry == null || entry.source != source) return null;
    if (!DateTime.now().isBefore(entry.expires) ||
        entry.output.statSync().size != entry.length) {
      clear();
      return null;
    }
    _detach();
    return entry;
  }

  void _detach() {
    _timer?.cancel();
    _timer = null;
    if (_idle != null) WidgetsBinding.instance.removeObserver(this);
    _idle = null;
  }

  /// Does not affect a copy that an active controller has already claimed.
  void clear() {
    final entry = _idle;
    if (entry == null) return;
    _detach();
    unawaited(MovieFiles.shared.release(entry.output.parent));
  }

  @override
  void didHaveMemoryPressure() => clear();

  void dispose() {
    _closed = true;
    clear();
  }
}

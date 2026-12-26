import 'package:flutter/foundation.dart';

/// A feed entry identified independently of its media URL.
///
/// A completed compatibility copy can be reused on selection. Otherwise,
/// playback starts with [uri] and can fall back to [alternative].
@immutable
class FeedVideo {
  /// Creates an entry with a nonempty [id] and an absolute [uri].
  ///
  /// Sources can use HTTP or HTTPS without embedded credentials, or an
  /// absolute local `file:` or `asset:` path. Each named quality must have
  /// a nonblank name and a URI distinct from [uri] and the other qualities.
  FeedVideo({
    required this.id,
    required this.uri,
    this.alternative,
    Map<String, Uri> qualities = const {},
  }) : qualities = Map.unmodifiable(qualities) {
    if (id.isEmpty) throw ArgumentError.value(id, 'id');
    if (qualities.keys.any((name) => name.trim().isEmpty) ||
        {uri, ...qualities.values}.length != qualities.length + 1) {
      throw ArgumentError('Quality names must be nonempty and URLs distinct');
    }
    for (final source in [uri, ?alternative, ...qualities.values]) {
      if (!switch (source.scheme) {
        'https' || 'http' => source.host.isNotEmpty && source.userInfo.isEmpty,
        'file' || 'asset' =>
          source.host.isEmpty &&
              source.path.startsWith('/') &&
              source.path.length > 1 &&
              !source.pathSegments.contains('..'),
        _ => false,
      }) {
        throw ArgumentError(
          'Expected an absolute HTTPS, HTTP, file or asset URI',
        );
      }
    }
  }

  factory FeedVideo.asset(String id, String key) => FeedVideo(
    id: id,
    uri: Uri(scheme: 'asset', path: '/$key'),
  );

  final String id;
  final Uri uri;

  /// An optional fallback source on the same timeline, such as a smaller MP4.
  final Uri? alternative;

  /// Named renditions of the same timeline available for manual selection.
  ///
  /// Only the chosen URL crosses the platform channel.
  final Map<String, Uri> qualities;

  Map<String, Object> toMessage([Uri? source]) => {
    'id': id,
    'uri': (source ?? uri).toString(),
  };
}

/// A single player still preloads compressed bytes and metadata.
enum DecoderPolicy { single, adaptive }

enum FeedPhase {
  idle,
  selecting,
  preparing,
  buffering,
  playing,
  paused,
  ended,
  failed,
}

enum FeedFailure {
  unsupported,
  corrupt,
  decoder,

  /// A codec service terminated. Do not immediately open it on the same file.
  decoderLost,

  /// Insufficient current memory for a large picture. Only an existing
  /// alternative is eligible. Do not open another decoder or transcode it.
  memoryPressure,
  storage,
  thermal,
  rendering,
  overloaded,
  network,
  expired,
  stalled,
  platform,
}

/// Native counters are scoped to the current playback attempt. A prepared
/// player may have decoded one frame before a swipe.
@immutable
class FeedPlayback {
  const FeedPlayback({
    this.index = -1,
    this.id,
    this.phase = FeedPhase.idle,
    this.failure,
    this.textureId,
    this.width = 0,
    this.height = 0,
    this.rotation = 0,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.buffered = Duration.zero,
    this.firstFrame,
    this.renderedFrames = 0,
    this.droppedFrames = 0,
    this.playerCount = 0,
    this.preparedId,
    this.preloaded = const [],
    this.decoder,
    this.audioSelected,
    this.audioUnsupported = false,
    this.attempts = 0,
    this.usedAlternative = false,
    this.warmHit = false,
    this.cacheHit = false,
    this.isReversing = false,
    this.isSeekable = false,
  });

  final int index;
  final String? id;
  final FeedPhase phase;
  final FeedFailure? failure;
  final int? textureId;
  final int width;
  final int height;
  final int rotation;
  final Duration position;
  final Duration duration;
  final Duration buffered;

  /// Time from committing this selection until a native frame is available.
  /// This excludes time spent dragging and does not measure physical scanout.
  final Duration? firstFrame;

  /// Android renderer output buffers or iOS pictures supplied to Flutter.
  final int renderedFrames;

  /// Android renderer drops or iOS gaps inferred from presentation timestamps.
  /// Variable cadence and a source faster than the display can produce iOS
  /// gaps even when the output stays smooth.
  final int droppedFrames;
  final int playerCount;
  final String? preparedId;
  final List<String> preloaded;
  final String? decoder;

  /// Whether the engine reports a selected audio track. A selected track
  /// may still be muted. Some stream types have no track information.
  final bool? audioSelected;

  /// Whether audio tracks exist but none can be decoded.
  final bool audioUnsupported;
  final int attempts;

  /// Whether this attempt uses a fallback URI, completed copy or virtual stream.
  ///
  /// A container repair may preserve the original compressed picture. This
  /// flag alone cannot identify a video conversion or confirm a visible frame.
  final bool usedAlternative;
  final bool warmHit;
  final bool cacheHit;
  final bool isReversing;
  final bool isSeekable;

  bool get hasFrame => textureId != null && width > 0 && height > 0;
  bool get isPlaying => phase == FeedPhase.playing;
  double get aspectRatio => height == 0 ? 1 : width / height;

  /// Preserve native state when pagination moves this clip to another index.
  FeedPlayback atIndex(int index) => FeedPlayback(
    index: index,
    id: id,
    phase: phase,
    failure: failure,
    textureId: textureId,
    width: width,
    height: height,
    rotation: rotation,
    position: position,
    duration: duration,
    buffered: buffered,
    firstFrame: firstFrame,
    renderedFrames: renderedFrames,
    droppedFrames: droppedFrames,
    playerCount: playerCount,
    preparedId: preparedId,
    preloaded: preloaded,
    decoder: decoder,
    audioSelected: audioSelected,
    audioUnsupported: audioUnsupported,
    attempts: attempts,
    usedAlternative: usedAlternative,
    warmHit: warmHit,
    cacheHit: cacheHit,
    isReversing: isReversing,
    isSeekable: isSeekable,
  );
}

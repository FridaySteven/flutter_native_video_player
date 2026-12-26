import 'package:flutter/services.dart';

import 'models.dart';

/// The player pool and preload policy for a selection.
///
/// [FeedPlaybackMode.feed] allows adaptive standby and up to three preload
/// entries. [FeedPlaybackMode.movie] uses one player and at most one neighbor.
enum FeedPlaybackMode { feed, movie }

enum FeedPreparationStage {
  inspecting,
  repackaging,
  convertingAudio,
  convertingVideo,
}

/// A snapshot of recovery progress for the current selection.
///
/// The fraction is `null` during inspection and before the first conversion
/// timestamp. A virtual stream can open directly after inspection.
typedef FeedPreparation = ({FeedPreparationStage stage, double? fraction});

enum MovieRecovery { repackage, audio, software }

/// A resource limit can be more actionable than the initial codec rejection.
final class FeedPreparationException implements Exception {
  const FeedPreparationException(this.reason);
  final FeedFailure reason;
}

/// Optional movie capability. Implementations keep the original untouched.
/// [MovieRecovery.audio] must never re-encode the picture, and
/// [MovieRecovery.software] must never retry a rejected stream copy.
abstract interface class FeedMovieCompatibility
    implements FeedRemuxCompatibility {
  /// Read before releasing a playable movie for a lower-cost video copy.
  /// Disabling this still permits audio repair and container changes.
  bool get allowSoftwareVideo;

  Future<Uri?> prepareMovie(
    Uri source, {
    required MovieRecovery recovery,
    required void Function(FeedPreparation) onProgress,
  });
}

/// A finite, random-access MP4 or Android audio replacement.
///
/// The controller closes the stream on selection change, background release
/// or loss of playback ownership. An implementation can read from a local
/// file or fetch bounded ranges of an approved network source.
abstract interface class FeedMovieStream {
  int get length;

  /// Returns exactly [count] bytes at [offset], or `null` on failure.
  ///
  /// Requests are limited to 256 KiB. Throw [FeedPreparationException] to
  /// report a specific failure such as [FeedFailure.expired].
  Future<Uint8List?> read(int offset, int count);

  /// Revokes pending reads and releases resources, even on repeated calls.
  void close();
}

/// Optional recovery before preparing a complete copy for local movies.
/// A null result keeps normal recovery.
abstract interface class FeedStreamingCompatibility
    implements FeedMovieCompatibility {
  /// Optionally index metadata in parallel with native admission. Must not
  /// decode or create a copy. [cancel] releases any unclaimed index.
  void indexMovie(Uri source);

  /// Claim an index only once native playback has actually failed.
  Future<FeedMovieStream?> openMovie(Uri source);
}

/// On-demand recovery for one selection using short sections of media.
///
/// A software video stream is an MP4. Android can also merge a PCM WAV
/// stream with the original local video. [FeedRangeCompatibility] extends
/// this interface to progressive network sources.
abstract interface class FeedWindowedCompatibility
    implements FeedStreamingCompatibility {
  /// Whether the stream pairs compressed video with audio made in sections.
  bool get hasWindowedAudio;

  /// Inspect container labels without decoding. For silent playback, return
  /// a result only for a known mislabeled or omitted soundtrack. An omitted
  /// track may need an on-demand audio conversion after identification.
  Future<FeedMovieStream?> repairMovieLabels(
    Uri source, {
    required bool missingAudio,
  });

  /// For [MovieRecovery.audio] return only WAV audio. For repackage, prefer
  /// a stream copy over reducing the video when one is available.
  Future<FeedMovieStream?> openMovieWindows(
    Uri source, {
    required MovieRecovery recovery,
  });
}

/// Opt-in recovery of progressive network video using bounded reads.
///
/// An unsuccessful range stream must never trigger a whole-file download.
abstract interface class FeedRangeCompatibility
    implements FeedWindowedCompatibility {
  /// Checks whether [source] is eligible for range recovery without doing I/O.
  ///
  /// The controller also calls this when building the native preload window.
  /// Implementations must validate the origin before starting any requests.
  bool usesNetworkWindows(Uri source);
}

/// Native headroom for work in the app's temporary directory. This query
/// never creates a player or changes the current playback owner.
/// Use free space only to admit or stop writes. Keep the result on-device.
class FeedResourceBudget {
  const FeedResourceBudget({
    required this.freeBytes,
    required this.constrained,
    this.availableMemory,
    this.hot = false,
  });

  final int freeBytes;
  final bool constrained;
  final int? availableMemory;
  final bool hot;

  static Future<FeedResourceBudget> current() async {
    const channel = MethodChannel('flutter_native_video_player');
    final values = await channel.invokeMapMethod<String, Object?>(
      'resources',
      const {'token': 0},
    );
    return FeedResourceBudget(
      freeBytes: values?['freeBytes'] as int? ?? 0,
      constrained: values?['constrained'] != false,
      availableMemory: values?['availableMemory'] as int?,
      hot: values?['hot'] == true,
    );
  }
}

/// Optional local preparation of a playable copy. One instance belongs to one
/// feed controller. The plugin itself has no transcoder dependency.
abstract interface class FeedCompatibility {
  /// A previously completed copy, if still available.
  Uri? cached(Uri source);

  /// Return a new local file, or null when the source exceeds the safety budget.
  /// Called only after releasing failed native resources.
  Future<Uri?> prepare(Uri source);

  /// Immediately revoke in-flight work. Only cancel jobs owned by this adapter.
  void cancel();

  /// Drop only files created by this adapter, retaining the current source.
  void trim({Uri? keep});

  void dispose();
}

/// Optional in-memory lookup for neighboring pages. A hint must never start
/// work, touch disk or change eviction order. [FeedCompatibility.cached] will
/// check availability again when the user actually selects the clip.
abstract interface class FeedPreloadCompatibility implements FeedCompatibility {
  Uri? peek(Uri source);
}

/// Optional second step for adapters that can move an existing video stream
/// into a different container without re-encoding the video.
abstract interface class FeedRemuxCompatibility implements FeedCompatibility {
  /// True only for adapter outputs that retain the original video codec.
  bool isRemuxed(Uri output);

  /// Force a different video encoding if repackaging failed or the decoder
  /// itself was the problem. Never return the rejected remuxed file here.
  Future<Uri?> transcode(Uri source);
}

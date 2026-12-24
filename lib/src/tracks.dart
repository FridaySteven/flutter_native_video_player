part of 'controller.dart';

enum FeedTrackType { audio, subtitle, video }

/// A choice for one playback attempt. Request a fresh list after changing
/// clips, replacing a URL or returning from a released native session.
@immutable
class FeedTrack {
  const FeedTrack._({
    required this._selection,
    required this._key,
    required this.type,
    required this.label,
    required this.selected,
    this.language,
    this.width,
    this.height,
    this.bitrate,
    this.isLimit = false,
    this._source,
  });

  final int _selection;
  final String _key;
  final Uri? _source;
  final FeedTrackType type;
  final String label;
  final String? language;
  final int? width;
  final int? height;
  final int? bitrate;

  /// A selected audio language is remembered while muted. Check
  /// [FeedPlayback.audioSelected] for the active native audio track.
  /// For adaptive video, this indicates an explicit choice. Otherwise
  /// the native player selects quality automatically.
  final bool selected;

  /// AVPlayer can prefer an HLS resolution and bitrate ceiling. It may
  /// still play a different variant if conditions or the manifest require it.
  final bool isLimit;
  bool get isRendition => _source != null;
}

/// A snapshot of playable choices. Only text subtitle cues are exposed.
@immutable
class FeedTracks {
  const FeedTracks._({
    this.audio = const [],
    this.subtitles = const [],
    this.qualities = const [],
  });

  final List<FeedTrack> audio;
  final List<FeedTrack> subtitles;
  final List<FeedTrack> qualities;

  static FeedTracks _parse(
    int selection,
    List<dynamic> data,
    FeedVideo video,
    Uri? chosen,
  ) {
    final audio = <FeedTrack>[];
    final subtitles = <FeedTrack>[];
    final qualities = <FeedTrack>[
      for (final entry in video.qualities.entries)
        FeedTrack._(
          selection: selection,
          key: entry.key,
          type: FeedTrackType.video,
          label: entry.key,
          selected: entry.value == chosen,
          source: entry.value,
        ),
    ];
    for (final row in data.whereType<Map>()) {
      final type = switch (row['type']) {
        'video' => FeedTrackType.video,
        'audio' => FeedTrackType.audio,
        'subtitle' => FeedTrackType.subtitle,
        _ => null,
      };
      if (type == null || row['key'] is! String || row['label'] is! String) {
        continue;
      }
      final target = switch (type) {
        FeedTrackType.video => qualities,
        FeedTrackType.audio => audio,
        FeedTrackType.subtitle => subtitles,
      };
      if (type == FeedTrackType.video && chosen != null) continue;
      target.add(
        FeedTrack._(
          selection: selection,
          key: row['key'] as String,
          type: type,
          label: row['label'] as String,
          selected: row['selected'] == true,
          language: row['language'] as String?,
          width: row['width'] as int?,
          height: row['height'] as int?,
          bitrate: row['bitrate'] as int?,
          isLimit: row['limit'] == true,
        ),
      );
    }
    return FeedTracks._(
      audio: List.unmodifiable(audio),
      subtitles: List.unmodifiable(subtitles),
      qualities: List.unmodifiable(qualities),
    );
  }
}

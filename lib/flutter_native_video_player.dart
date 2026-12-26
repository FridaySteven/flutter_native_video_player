/// Native Android and iOS playback for Flutter feeds and local movies.
///
/// Use one [FeedPlayerController] per feed and a [NativeVideoSurface] for
/// each visible [FeedVideo]. The app owns scrolling, posters and controls.
/// [FeedPlaybackMode.movie] limits playback to one player. The optional
/// `feed_video_compat` package adds file and progressive network recovery.
library;

export 'src/compatibility.dart';
export 'src/controller.dart'
    show
        FeedPlayerController,
        FeedSurface,
        FeedTrack,
        FeedTracks,
        FeedTrackType;
export 'src/models.dart';
export 'src/video_surface.dart';

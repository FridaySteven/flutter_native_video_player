# Optional local compatibility adapter

Use this package for short clips and local movies that the native engine rejects. The core player does not depend on it. The adapter uses the FFmpeg libraries bundled with `ffmpeg_kit_flutter_new_full` 2.5.2. Both streamed movies and completed compatibility files use the same native player controller.

```yaml
dependencies:
  flutter_native_video_player:
    path: ../flutter_native_video_player
  feed_video_compat:
    path: ../flutter_native_video_player/packages/feed_video_compat
```

```dart
import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';

FeedPlayerController createFeed(List<FeedVideo> items, Uri mediaOrigin) {
  return FeedPlayerController(
    videos: items,
    compatibility: LocalVideoCompatibility(
      download: httpsClipDownloader(allowedOrigins: {mediaOrigin}),
    ),
  );
}
```

Give each controller its own adapter. The controller cancels previous work on a new selection, on backgrounding and on memory pressure. It disposes the adapter on teardown. In-flight FFmpegKit cancellation uses the job's own session ID.

## Local movie playback

```dart
final adapter = LocalVideoCompatibility.movie(allowSoftwareVideo: true);
final player = FeedPlayerController(
  videos: movies,
  mode: FeedPlaybackMode.movie,
  compatibility: adapter,
);
```

Use a file URI for each readable movie. Keep discovery, permissions and controls in the app. Observe `player.preparation` for inspection, repackaging, audio conversion and software video conversion. Its fraction is nullable. Back, Stop, a new selection, or backgrounding cancels the active job.

### On-demand Matroska playback

The [1720 × 720 HEVC Matroska sample](https://www.libde265.org/hevc-bitstreams/tos-1720x720-cfg01.mkv) uses an invalid HEVC level, AC-3 surround sound and 20 SubRip tracks. After native rejection the adapter can expose a virtual MP4. It repairs the decoder configuration, retains the compressed pictures and presentation order, and packages timed text. Media3 and AVFoundation seek within that view. The worker decodes AC-3 frames to 48 kHz stereo PCM on request, including the preceding frame for overlap after a seek. This also works with `allowSoftwareVideo: false`.

* The worker scans block headers and builds an in-memory index. It can read most of a small file during that scan. Startup cost depends on the input and storage speed. No movie is written and no audio or video is converted during indexing. Android overlaps indexing with native admission.
* This route accepts local `.mkv` files up to 512 MiB with one legacy level-zero HEVC Main stream, 4-byte NAL lengths, 8-bit 4:2:0, up to 1920 × 1080, an integer frame rate up to 30 fps and at most 60,000 pictures. It expects one continuous 48 kHz 5.1 AC-3 track and up to 32 UTF-8 subtitle tracks. Other layouts retain the existing fallback.
* The controller revokes the stream on replacement, Stop, teardown or background release. A new selection reopens the original at the requested time. No bytes enter the replay or network cache. `adapter.activeMovie` exposes byte and audio packet counts. A native read failure can still select the existing copy path.
* Audio uses the pinned libavcodec 62, libavutil 60 and libswresample 6 ABIs in a worker isolate. Recheck the packet and frame layouts and run the movie regressions before changing that dependency.

### Temporary file recovery

* By default, the movie adapter accepts at most 16 GiB, six hours and 4,096 × 2,304 pixels by area. These bounds apply to preparation. Native playback can still handle larger sources. Work is serialized and limited to two hours. The adapter checks free space before starting and while working, reserves 192 MiB and rejects truncated outputs.
* When possible, keep the video bitstream in Matroska on Android or MP4 on iOS. For HEVC with an unknown or zero level, normalize length-prefixed units and regenerate the level in the parameter sets. Require a positive level, matching dimensions, duration and track counts after writing.
* Keep up to eight audio tracks and 64 supported subtitle tracks. Copy AAC or convert incompatible audio to stereo AAC. An explicit audio repair can also convert unplayable AAC. Copy compatible Matroska subtitles and convert supported text subtitles to timed text on iOS. Bitmap subtitles have limited platform support.
* Software fallback decodes locally to make a temporary MPEG-4 Part 2 copy, capped at 854 pixels on the long edge and 30 fps. Lower frame rates keep their cadence. Playback still runs through the platform player. This costs time, storage, battery and picture detail. Set `allowSoftwareVideo` to false to permit only stream copy and audio repair. HDR marked as PQ or HLG is excluded from the reduced-resolution path.

For repeated opens in an app, optionally pass one shared `MovieReplayCache` to each movie adapter. Call `adapter.keepForReplay(source)` only after confirming a playable frame and before disposing that route's controller. The idle cache holds one temporary copy for up to five minutes and 256 MiB by default. The next controller checks source size, modification time and copy length before taking ownership. Call `clear()` to release an idle copy or `dispose()` at app teardown. An active controller retains ownership of its own file.

Call `MovieReplayCache.reclaimAbandonedCopies()` once at app startup on Android and iOS. It can run asynchronously while the library opens. Each job holds a file lock in the adapter's private temporary directory through preparation, playback and replay handoff. On a later launch the adapter can reclaim abandoned outputs even if an earlier process was killed before the expiry timer ran. It skips current processes, locked files, unrecognized contents and links.

## Short feed input and output

- Without `download`, inputs are readable local files or Flutter assets. Nothing on the network is fetched by the adapter. Use files in preference to large bundled assets since a Flutter asset must first be loaded into memory.
- The optional downloader accepts a set of HTTPS origins such as `Uri.parse('https://media.example.org')`. It streams a single progressive file, rejects redirects and non-200 responses, honors `no-store` and checks the byte limit as data arrives. It does not forward credentials. For authenticated downloads supply a `DownloadClip` callback. Write only to the assigned destination, stop when the cancellation future completes and enforce the byte limit.
- The default input limits are 64 MiB, 45 seconds and 4,096 × 2,304 pixels by area. A 30-second job timer cancels long preparations. Unknown duration or dimensions are rejected. At most one job runs at a time per adapter. Only the explicit 8K laboratory tests raise the pixel limit.
- On an unsupported container, the adapter first tries [FFmpeg stream copy](https://ffmpeg.org/ffmpeg.html#Streamcopy) for 8-bit YUV 4:2:0 H.264 or HEVC video from Matroska, MPEG-TS, FLV and AVI. This preserves the compressed video. It copies AAC audio or encodes the first other audio track as AAC. The result is a temporary MP4.
- If repackaging fails, the adapter can re-encode to MPEG-4 Part 2 video and optional stereo AAC in MP4. This path targets 30 fps and at most 854 pixels on the long edge, with square pixels. It can change color, lose HDR and reduce detail. Decoder failure, lost codec service and sustained overload bypass stream copy. A rejected remux gets at most one smaller encode, and the controller never cycles back to the remux.
- At most three completed copies are kept per adapter, keyed by source URI. Eviction and disposal delete only adapter-created temporary directories. The input is never overwritten. A failed or canceled encode is never promoted. OS eviction can remove cached files.
- On a swipe back, the native preload window can prepare the completed MP4 directly. The controller reads the hint using `peek` without disk access or changing eviction order, then checks the file on selection. An existing H.264 stream copy can qualify for a warm decoder. Newly encoded copies use a single player.
- For a known difficult clip, `await adapter.prepare(source)` makes a copy available to the next selection. Use `adapter.isRemuxed(output)` to check whether it preserved the video and `await adapter.transcode(source)` to force a smaller encode. Stop playing a cached copy before replacing it. A cache hit avoids the initial conversion delay. `adapter.trim()` removes unused copies. Never use the adapter to prepare DRM or adaptive manifests.

## Build considerations

The iOS player bundle declares [Apple's disk space reason E174.1](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons). The adapter uses the result locally to stop temporary writes when free space is low. The host can display `FeedFailure.storage` and offer a retry.

This is an optional native binary dependency. Check binary size, platform compatibility and distribution terms before shipping. The pinned Android dependency currently emits a Kotlin Gradle Plugin migration warning. The core plugin builds without this dependency. The sample includes it as a development dependency to exercise fallback.

From this directory run `fvm flutter pub get`, `fvm flutter analyze --no-pub` and `fvm flutter test --no-pub`. The [integration tests](../../example/integration_test/compatibility_test.dart) exercise conversion, reuse, cancellation and original-file preservation on both virtual targets.

On a POSIX host, run `fvm dart tool/check_movie_lease.dart` to verify that another process cannot reclaim a live movie and that cleanup succeeds once the owner exits without disposing the player.

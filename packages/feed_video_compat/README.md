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

### On-demand local playback

The controller tries the original first and only starts conversion after a rejection. All routes below are seekable. A new selection, Stop, teardown or background release revokes pending reads. The adapter does not put a virtual movie in the replay cache or start a local network server.

**Incorrect MP4 labels.** For an ordinary, unencrypted MP4 the adapter can use the contained AVC, HEVC, AAC, AC-3, E-AC-3 or Opus configuration to correct a conflicting sample entry in memory. A wrong suffix can also be corrected by presenting an MP4 with a verified header to the player. The check reads at most 32 top-level box headers and a movie header of at most 2 MiB. If a player opens a picture but sees no sound, a matching audio label can be repaired without interrupting genuinely silent video.

**Android soundtracks.** When a local video works but its one audio track is unsupported, Media3 can [merge the original picture and captions](https://developer.android.com/reference/androidx/media3/exoplayer/source/MergingMediaSource) with a seekable PCM WAV. The adapter decodes three seconds of stereo audio at 48 kHz per request. Muted movies defer this work until unmuted. This route also works with software video disabled.

**Omitted iOS audio.** If AVFoundation advertises no audio, the native player can check the local sample table before presenting the first frame. When it omits an MP3 or DTS soundtrack, a matching [MP4 audio object type](https://mp4ra.org/registered-types/object-types) can identify it. If the existing sample table has room, a virtual MP4 replaces that table and supplies PCM in three-second sections. All original picture and subtitle offsets stay in place. A genuinely silent movie does not trigger audio decoding.

**Matroska.** The adapter can index one AVC or HEVC track and expose an MP4 retaining the original compressed pictures. Both the source and the virtual MP4 must fit in 32-bit offsets (under 4 GiB). The indexer accepts up to 60,000 pictures, 4096 × 2160 in either orientation, and 60 fps. It supports common fractional rates, irregular frame times, up to 500 ms of audio before the first picture, and a narrow repair for legacy 8-bit HEVC with a zero level. A compatible AAC-LC track is copied directly, including [laced packets](https://www.rfc-editor.org/rfc/rfc9559.html#section-10.3). AC-3 or E-AC-3 with supported 44.1 or 48 kHz mono, stereo or 5.1 layouts becomes stereo PCM at the source rate. Up to 32 SubRip tracks can become timed text. Bitmap VobSub tracks are omitted from this view.

After rejection the adapter checks the file signature regardless of the suffix. It can keep irregular frame times and use three-second audio sections for Opus, DTS, FLAC, Vorbis, MPEG audio, TrueHD or discontinuous AC-3. This requires one audio track that FFmpeg can decode and a matching duration. The audio conversion starts only when the controller claims the stream.

The [1720 × 720 HEVC Matroska sample](https://www.libde265.org/hevc-bitstreams/tos-1720x720-cfg01.mkv) uses an invalid HEVC level, AC-3 surround sound and 20 SubRip tracks. After native rejection the adapter can expose a virtual MP4. It repairs the decoder configuration, retains the compressed pictures and presentation order, and packages timed text. Media3 and AVFoundation seek within that view. The worker decodes AC-3 frames to 48 kHz stereo PCM on request, including the preceding frame for overlap after a seek. This also works with `allowSoftwareVideo: false`.

* The worker scans block headers and builds an in-memory index. It can read most of a small file. For files over 512 MiB it reads headers in short pages and skips packet bodies. The read budget is 512 MiB and the opening timeout is five seconds. Startup cost depends on the input and storage speed. No movie is written and no audio or video is converted during indexing. Android overlaps indexing with native admission.
* `adapter.activeMovie` exposes `indexedBytes`, `bytesServed` and audio packets decoded by the index worker. A rejected indexed picture can try a software stream once if allowed. The completed-file path remains available.
* Audio uses the pinned libavcodec 62, libavutil 60 and libswresample 6 ABIs in a worker isolate. Recheck the packet and frame layouts and run the movie regressions before changing that dependency.

**Software video.** When the platform lacks a decoder, the adapter can convert one or two seconds at a time. The first section supplies a seek index. Seeking requests the section at the target timestamp directly. Playback uses MPEG-4 Part 2, up to 854 pixels on the long edge and 30 fps, with optional stereo PCM. This costs CPU and reduces quality. Only a single scratch section is written at a time and at most six sections are kept in memory. No entire converted movie is needed to start. Multiple audio tracks, subtitles and very short sources can still require temporary file recovery.

After native playback and indexing fail, known compatible video in a short file can be repackaged without losing picture detail. Files above 45 seconds or 64 MiB try on-demand video before a whole-file job when eligible. Transport streams use a bounded lead-in and [preserve the timestamp origin](https://ffmpeg.org/ffmpeg.html#Advanced-options) before trimming audio and video to the requested interval. To retain compressed pictures at the cost of a possible wait, set `allowSoftwareVideo` to false.

The software route supports additional local RealMedia, DV and MXF input. For identified 10-bit 4:2:0 BT.2020 non-constant luminance PQ or HLG input it can [tone-map linear light to BT.709 SDR](https://ffmpeg.org/ffmpeg-filters.html#tonemap). Check `adapter.toneMapped` while `controller.isStreamingSoftware` is true. The result does not preserve HDR. Unknown or contradictory HDR metadata does not authorize this conversion. The ordinary completed-file encoder still excludes PQ and HLG.

Use `controller.isStreamingMovie` to identify any virtual source, `controller.isStreamingAudio` for a windowed replacement soundtrack and `controller.isStreamingSoftware` for reduced-quality video. The [verification notes](../../docs/local-movies.md) include the actual tested formats and commands.

### Temporary file recovery

* By default, the movie adapter accepts at most 16 GiB, six hours and 4,096 × 2,304 pixels by area. These bounds apply to preparation. Native playback can still handle larger sources. Work is serialized and limited to two hours. The adapter checks free space before starting and while working, reserves 192 MiB and rejects truncated outputs.
* When possible, keep the video bitstream in Matroska on Android or MP4 on iOS. For HEVC with an unknown or zero level, normalize length-prefixed units and regenerate the level in the parameter sets. Require a positive level, matching dimensions, duration and track counts after writing.
* Keep up to eight audio tracks and 64 supported subtitle tracks. Copy AAC or convert incompatible audio to stereo AAC. An explicit audio repair can also convert unplayable AAC. Copy compatible Matroska subtitles and convert supported text subtitles to timed text on iOS. Bitmap subtitles have limited platform support.
* Software fallback decodes locally to make a temporary MPEG-4 Part 2 copy, capped at 854 pixels on the long edge and 30 fps. Lower frame rates keep their cadence. Playback still runs through the platform player. This costs time, storage, battery and picture detail. Set `allowSoftwareVideo` to false to permit only original-quality video and audio repair.

For repeated opens in an app, optionally pass one shared `MovieReplayCache` to each movie adapter. Call `adapter.keepForReplay(source)` only after confirming a playable frame and before disposing that route's controller. The idle cache holds one temporary copy for up to five minutes and 256 MiB by default. The next controller checks source size, modification time and copy length before taking ownership. Call `clear()` to release an idle copy or `dispose()` at app teardown. An active controller retains ownership of its own file.

Call `MovieReplayCache.reclaimAbandonedCopies()` once at app startup on Android and iOS. It can run asynchronously while the library opens. Each job holds a file lock in the adapter's private temporary directory through preparation, playback and replay handoff. On a later launch the adapter can reclaim abandoned outputs even if an earlier process was killed before the expiry timer ran. It skips current processes, locked files, unrecognized contents and links.

## Short feed input and output

- A `file:` source with `LocalVideoCompatibility()` also gets on-demand recovery after a rejection, within the short-feed limits. An active virtual source uses one native player with at most one compressed neighbour. Assets and downloads retain completed-file recovery. Prefer a local file URI when testing interrupted playback or very large clips.
- Without `download`, inputs are readable local files or Flutter assets. Nothing on the network is fetched by the adapter. Use files in preference to large bundled assets since a Flutter asset must first be loaded into memory.
- The optional downloader accepts a set of HTTPS origins such as `Uri.parse('https://media.example.org')`. It streams a single progressive file, rejects redirects and non-200 responses, honors `no-store` and checks the byte limit as data arrives. It does not forward credentials. For authenticated downloads supply a `DownloadClip` callback. Write only to the assigned destination, stop when the cancellation future completes and enforce the byte limit.
- The default input limits are 64 MiB, 45 seconds and 4,096 × 2,304 pixels by area. A 30-second job timer cancels long preparations. Unknown duration or dimensions are rejected. At most one job runs at a time per adapter. Only the explicit 8K laboratory tests raise the pixel limit.
- On an unsupported container, the adapter first tries [FFmpeg stream copy](https://ffmpeg.org/ffmpeg.html#Streamcopy) for 8-bit YUV 4:2:0 H.264 or HEVC video from Matroska, MPEG-TS, FLV and AVI. This preserves the compressed video. It copies AAC audio or encodes the first other audio track as AAC. The result is a temporary MP4.
- If repackaging fails, the adapter can re-encode to MPEG-4 Part 2 video and optional stereo AAC in MP4. This path targets 30 fps and at most 854 pixels on the long edge, with square pixels. Short clips with identified PQ or HLG signals use the same SDR conversion as the windowed player. Both routes skip attached cover images. A lost codec service bypasses stream copy. A rejected remux gets at most one smaller encode, and the controller never cycles back to the remux.
- At most three completed copies are kept per adapter, keyed by source URI. Eviction and disposal delete only adapter-created temporary directories. The input is never overwritten. A failed or canceled encode is never promoted. OS eviction can remove cached files.
- On a swipe back, the native preload window can prepare the completed MP4 directly. The controller reads the hint using `peek` without disk access or changing eviction order, then checks the file on selection. An existing H.264 stream copy can qualify for a warm decoder. Newly encoded copies use a single player.
- For a known difficult clip, `await adapter.prepare(source)` makes a copy available to the next selection. Use `adapter.isRemuxed(output)` to check whether it preserved the video and `await adapter.transcode(source)` to force a smaller encode. Stop playing a cached copy before replacing it. A cache hit avoids the initial conversion delay. `adapter.trim()` removes unused copies. Never use the adapter to prepare DRM or adaptive manifests.

## Build considerations

The iOS player bundle declares [Apple's disk space reason E174.1](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons). The adapter uses the result locally to stop temporary writes when free space is low. The host can display `FeedFailure.storage` and offer a retry.

This is an optional native binary dependency. Check binary size, platform compatibility and distribution terms before shipping. The pinned Android dependency currently emits a Kotlin Gradle Plugin migration warning. The core plugin builds without this dependency. The sample includes it as a development dependency to exercise fallback.

From this directory run `fvm flutter pub get`, `fvm flutter analyze --no-pub` and `fvm flutter test --no-pub`. The [integration tests](../../example/integration_test/compatibility_test.dart) exercise conversion, reuse, cancellation and original-file preservation on both virtual targets.

On a POSIX host, run `fvm dart tool/check_movie_lease.dart` to verify that another process cannot reclaim a live movie and that cleanup succeeds once the owner exits without disposing the player.

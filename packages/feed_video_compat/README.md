# Optional video compatibility adapter

Use `feed_video_compat` to recover rejected local files, Flutter assets and eligible progressive network clips. The [core player][core-guide] can run on its own. The adapter adds `ffmpeg_kit_flutter_new_full` 2.5.2 and hands playback back to Media3 or AVPlayer.

With the repository beside your Flutter app, add both paths to the app’s `pubspec.yaml` and run `flutter pub get`. The adapter requires Android API 24 or iOS 14 and later.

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
    compatibility: LocalVideoCompatibility(rangeOrigins: {mediaOrigin}),
  );
}
```

Pass an origin such as `Uri.parse('https://media.example.org')` to `createFeed`. For local files and assets alone, use `LocalVideoCompatibility()`. Call `select` to open an entry and `dispose` when the route closes. Give each controller its own adapter. The controller cancels pending work on selection changes, background release or memory pressure and disposes the adapter on teardown. FFmpegKit cancellation targets the job's own session ID.

## Recovery limits

These defaults apply to the input before conversion. Native playback has its own decoder and memory checks.

| Adapter and operation | Input size | Duration | Result |
|---|---:|---:|---|
| `LocalVideoCompatibility()` with a local file or an approved range URL, converting sections on demand | 512 MiB | 10 minutes | One virtual stream |
| `LocalVideoCompatibility()` inspecting local MP4 labels or indexing Matroska | 64 MiB | 45 seconds | Original compressed video in a virtual MP4 |
| `LocalVideoCompatibility()` preparing a complete feed clip | 64 MiB | 45 seconds | Temporary MP4, up to three copies per adapter |
| `LocalVideoCompatibility.movie()` with a local file | 16 GiB | 6 hours | Virtual stream or a single completed movie copy |

All rows default to `4096 * 2304` input pixels by area. Individual formats have additional limits. On the feed constructor, explicitly setting `maxInputBytes` or `maxSeconds` replaces that default for **both** streaming and completed copies. An explicit `maxSeconds` must be between 1 and 120, even though leaving it unset allows ten minutes for on-demand conversion. The movie constructor accepts up to 64 GiB and 12 hours.

## Progressive network playback

`rangeOrigins` opts in by scheme, host and port. Supply trusted HTTPS origins without a path beyond `/`, credentials, query or fragment. The test harness uses an explicitly listed `http://127.0.0.1` origin with a port. Use stable versioned video URLs without fragments. Signed query parameters stay with the upstream request. The adapter does not follow redirects or forward login credentials.

1. **Native playback.** The controller opens the original and can try a supplied `alternative` before recovery. Android requests up to 128 KiB on open or seek for eligible URLs, then up to 2 MiB per subsequent range. At offset zero it can accept a sequential `200` response. AVPlayer manages its own native reads on iOS.
2. **Software recovery.** After a qualifying failure, the adapter requests [byte ranges](https://www.rfc-editor.org/rfc/rfc9110.html#section-14.2) from the original or refreshed URL. Use unencrypted progressive MP4 or MOV beginning with an `ftyp` box. A trailing index is supported. The clip must be at least 1.5 seconds long, with at most one audio track and no supported subtitle tracks. HLS and DASH stay on the native path.
3. **Server responses.** The adapter requires `206 Partial Content` with matching `Content-Range` offsets, a stable total length and identity encoding. It checks a strong ETag or, when available instead, `Last-Modified`. It rejects `no-store`, changed validators, incomplete data and whole-file responses. A nonempty `rangeOrigins` disables the complete downloader for every origin, including unlisted ones.

The adapter maps HTTP 401, 403 and 410 to `FeedFailure.expired`. The controller can call `refreshSource` once per selection. It opens the refreshed URL even if an alternate failed earlier. The replacement must also match an allowed origin for range recovery. An ignored range or inconsistent response yields `FeedFailure.network`. A failed resource check can report `FeedFailure.storage`, `FeedFailure.memoryPressure` or `FeedFailure.thermal`. See the [example guide][example-guide] for `tool/test_range_playback.py`.

The adapter retains up to 28 compressed 512 KiB pages, including the first and last. It reads one extra page at startup and up to four during playback. After consecutive section reads it prepares one additional section on the same worker. FFmpeg receives only a random, job-specific IPv4 loopback URL. Its MOV demuxer can request up to 128 KiB at a time, with external track loading disabled. Swiping away closes the listener and the upstream HTTP client. The software stream writes only one temporary converted section at a time. Watching to the end still transfers the source bytes and seeking may refetch evicted pages.

Check `adapter.networkBytes` for bytes received by the active compatibility stream. This counter excludes native startup, HTTP overhead and cache hits. It returns zero after release. `adapter.softwareWindows` counts generated sections, including any regenerated after a seek. Set `adapter.allowSoftwareVideo = false` to disable new video encodes.

## Local movie playback

```dart
final adapter = LocalVideoCompatibility.movie(allowSoftwareVideo: true);
final player = FeedPlayerController(
  videos: movies,
  mode: FeedPlaybackMode.movie,
  compatibility: adapter,
);
```

Use `Uri.file(absolutePath)` for each readable movie. Keep discovery, permissions and controls in the app. Set both the controller mode and the adapter constructor as shown. Observe `player.preparation` for inspection and completed-file jobs. Its fraction is nullable. Stop, controller disposal, a new selection or background release cancels the active job.

### On-demand local playback

Without a cached copy, the controller tries the original first. On Android, movie mode can start indexing a local `.mkv` alongside native playback. The indexer waits for the controller to claim the stream before decoding audio. Local virtual sources are seekable, bypass the replay cache and require no loopback server.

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

The software route supports additional local RealMedia, DV and MXF input. For identified 10-bit 4:2:0 BT.2020 non-constant luminance PQ or HLG input it can [tone-map linear light to BT.709 SDR](https://ffmpeg.org/ffmpeg-filters.html#tonemap). Check `adapter.toneMapped` while `controller.isStreamingSoftware` is true. The result does not preserve HDR. Unknown or contradictory HDR metadata does not authorize this conversion. Completed feed clips can use the same SDR conversion. The completed **movie** encoder excludes PQ and HLG.

Use `controller.isStreamingMovie` to identify any virtual source, `controller.isStreamingAudio` for a windowed replacement soundtrack and `controller.isStreamingSoftware` for reduced-quality video. The [verification notes][movie-checks] include the actual tested formats and commands.

### Temporary file recovery

* By default, the movie adapter accepts at most 16 GiB, six hours and 4,096 × 2,304 pixels by area. These bounds apply to preparation. Native playback can still handle larger sources. Work is serialized and limited to two hours. The adapter checks free space before starting and while working, reserves 192 MiB and rejects truncated outputs.
* When possible, keep the video bitstream in Matroska on Android or MP4 on iOS. For HEVC with an unknown or zero level, normalize length-prefixed units and regenerate the level in the parameter sets. Require a positive level, matching dimensions, duration and track counts after writing.
* Keep up to eight audio tracks and 64 supported subtitle tracks. Copy AAC or convert incompatible audio to stereo AAC. An explicit audio repair can also convert unplayable AAC. Copy compatible Matroska subtitles and convert supported text subtitles to timed text on iOS. Bitmap subtitles have limited platform support.
* Software fallback decodes locally to make a temporary MPEG-4 Part 2 copy, capped at 854 pixels on the long edge and 30 fps. Lower frame rates keep their cadence. Playback still runs through the platform player. This costs time, storage, battery and picture detail. Set `allowSoftwareVideo` to false to permit only original-quality video and audio repair.

For repeated opens in an app, optionally pass one shared `MovieReplayCache` to each movie adapter. Call `adapter.keepForReplay(source)` only after confirming a playable frame and before disposing that route's controller. The idle cache holds one temporary copy for up to five minutes and 256 MiB by default. The next controller checks source size, modification time and copy length before taking ownership. Call `clear()` to release an idle copy or `dispose()` at app teardown. An active controller retains ownership of its own file.

Call `MovieReplayCache.reclaimAbandonedCopies()` once at app startup on Android and iOS. It can run asynchronously while the library opens. Each job holds a file lock in the adapter's private temporary directory through preparation, playback and replay handoff. On a later launch the adapter can reclaim abandoned outputs even if an earlier process was killed before the expiry timer ran. It skips current processes, locked files, unrecognized contents and links.

## Short feed input and output

- A `file:` source with `LocalVideoCompatibility()` gets on-demand recovery after rejection. A virtual stream uses one native player and allows at most one compressed neighbor. The [input limits](#recovery-limits) depend on the recovery path.
- With no network configuration the adapter only opens local files and Flutter assets. Use file URIs for large clips. Bundled assets are first loaded into memory.
- For the older complete-download path, use `download: httpsClipDownloader(allowedOrigins: {mediaOrigin})` with no range origins. It waits for a complete HTTP 200 response, rejects redirects and honors `no-store`. For authenticated downloads supply a `DownloadClip` callback. Write only to the assigned destination, stop when cancellation completes and enforce the byte limit. Configuring range origins disables whole-file network recovery.
- Completed feed copies have a 30-second job timeout. Unknown duration or dimensions are rejected. At most one preparation job runs at a time per adapter.
- On an unsupported container, the adapter first tries [FFmpeg stream copy](https://ffmpeg.org/ffmpeg.html#Streamcopy) for 8-bit YUV 4:2:0 H.264 or HEVC video from Matroska, MPEG-TS, FLV and AVI. This preserves the compressed video. It copies AAC audio or encodes the first other audio track as AAC. The result is a temporary MP4.
- If repackaging fails, the adapter can re-encode to MPEG-4 Part 2 video and optional stereo AAC in MP4. This path targets 30 fps and at most 854 pixels on the long edge, with square pixels. Short clips with identified PQ or HLG signals use the same SDR conversion as the windowed player. Both routes skip attached cover images. A lost codec service bypasses stream copy. A rejected remux gets at most one smaller encode, and the controller never cycles back to the remux.
- At most three completed copies are kept per adapter, keyed by source URI. Eviction and disposal delete only adapter-created temporary directories. The input is never overwritten. A failed or canceled encode is never promoted. OS eviction can remove cached files.
- On a swipe back, the native preload window can prepare the completed MP4 directly. The controller reads the hint using `peek` without disk access or changing eviction order, then checks the file on selection. An existing H.264 stream copy can qualify for a warm decoder. Newly encoded copies use a single player.
- For a known difficult clip, `await adapter.prepare(source)` makes a copy available to the next selection. Use `adapter.isRemuxed(output)` to check whether it preserved the video and `await adapter.transcode(source)` to force a smaller encode. Stop playing a cached copy before replacing it. A cache hit avoids the initial conversion delay. `adapter.trim()` removes unused copies. Never use the adapter to prepare DRM or adaptive manifests.

## Build considerations

The iOS player bundle declares [Apple's disk space reason E174.1](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons). The adapter uses the result locally to stop temporary writes when free space is low. The host can display `FeedFailure.storage` and offer a retry.

This is an optional native binary dependency. Check binary size, platform compatibility and distribution terms before shipping. The pinned Android dependency currently emits a Kotlin Gradle Plugin migration warning. The core plugin builds without this dependency. The sample includes it as a development dependency to exercise fallback.

From this directory run `fvm flutter pub get`, `fvm flutter analyze --no-pub` and `fvm flutter test --no-pub`. The [integration tests][compatibility-test] exercise conversion, reuse, cancellation and original-file preservation on both virtual targets.

On a POSIX host, run `fvm dart tool/check_movie_lease.dart` to verify that another process cannot reclaim a live movie and that cleanup succeeds once the owner exits without disposing the player.

[core-guide]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/README.md
[example-guide]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/example/README.md
[movie-checks]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/docs/local-movies.md
[compatibility-test]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/example/integration_test/compatibility_test.dart

# Flutter Native Video Player

A Flutter plugin for short-video feeds and local movie playback on Android and iOS. Flutter owns scrolling, posters, controls and layout. Media3 on Android and AVPlayer on iOS handle playback, buffering, decoding and textures.

| Use case | Setup |
|---|---|
| Play assets, files, progressive URLs or adaptive streams | Start with the [core plugin](#use-in-a-flutter-app) and [example feed][feed-example]. No FFmpeg dependency is required. |
| Recover a rejected feed clip | Add the [optional adapter](#on-demand-recovery-for-files-and-network-clips). Network recovery requires an explicit opt-in. |
| Play a local movie library | Use [movie mode](#local-movies) for one playback slot and optional longer preparation. The [Luma player app](https://github.com/FridaySteven/luma_player) uses this setup. |

[Flutter controls](#control-playback-from-flutter) · [Swipe behavior](#what-happens-on-a-swipe) · [Platform support](#platform-behavior) · [Recovery and limits](#recovery-and-limits) · [Tests and measurements](#verify)

## Use in a Flutter app

The [core package][core-pubspec] requires Dart `^3.12.2` and Flutter `>=3.44.0`. This workspace pins Flutter 3.44.9 through FVM. The core plugin declares Android API 24 and iOS 13 as minimums. The optional adapter's FFmpeg dependency requires iOS 14. The example targets iOS 15.

Clone this repository beside your Flutter app. Both packages use local paths. Merge the dependency and any bundled assets into the existing sections of your app’s `pubspec.yaml`.

```sh
git clone https://github.com/FridaySteven/flutter_native_video_player.git
```

```yaml
dependencies:
  flutter_native_video_player:
    path: ../flutter_native_video_player

flutter:
  assets:
    - assets/portrait.mp4
    - assets/landscape.mp4
```

For the sample below, copy [portrait.mp4][portrait-clip] and [landscape.mp4][landscape-clip] into your app’s `assets/` directory. Run `flutter pub get` in the app, or `fvm flutter pub get` if it uses FVM. Use one controller per feed and a stable, unique ID for each entry, even when entries share a URL.

```dart
import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';

class VideoFeed extends StatefulWidget {
  const VideoFeed({super.key});

  @override
  State<VideoFeed> createState() => _VideoFeedState();
}

class _VideoFeedState extends State<VideoFeed> {
  final pages = PageController();
  late final FeedPlayerController feed;

  @override
  void initState() {
    super.initState();
    feed = FeedPlayerController(
      videos: [
        FeedVideo.asset('first', 'assets/portrait.mp4'),
        FeedVideo.asset('second', 'assets/landscape.mp4'),
      ],
      muted: true,
    )..select(0);
  }

  @override
  Widget build(BuildContext context) => NotificationListener<ScrollEndNotification>(
    onNotification: (event) {
      if (event.depth == 0) feed.settle(pages.page!.round());
      return false;
    },
    child: PageView.builder(
      controller: pages,
      scrollDirection: Axis.vertical,
      itemCount: feed.videos.length,
      onPageChanged: (i) => feed.select(i, scrolling: true),
      itemBuilder: (_, i) => NativeVideoSurface(
        controller: feed,
        videoId: feed.videos[i].id,
        fit: BoxFit.contain,
        placeholder: const ColoredBox(color: Colors.black),
      ),
    ),
  );

  @override
  void dispose() {
    pages.dispose();
    feed.dispose();
    super.dispose();
  }
}
```

- For a progressive URL, stream or device file, use `FeedVideo(id: id, uri: uri)`. Use HTTPS for remote media. HTTP follows the host's platform network policy. File URLs must be readable by the host. Use the `.m3u8` or `.mpd` extension for adaptive manifests.
- Set `alternative` to an existing fallback rendition. Use `qualities` for renditions the viewer can select. Use `refreshSource` to supply a replacement HTTP or HTTPS URL for an expired source. The controller allows one refresh per selection, waits up to eight seconds and discards late replies.
- Call `replaceVideos` to append or reorder entries, then align the pager with `feed.value.index` if an entry is still selected. Removing the active ID stops playback. Changing its primary URI or alternative, or removing the selected rendition URI, normally reopens the clip. During an [explicit scroll hold](#what-happens-on-a-swipe), these changes stop playback until you select a page.
- Pause or stop when another route covers the feed. A second controller taking ownership revokes the first on the same engine. Dispose the controller with the route.
- Listen to `feed` and read `feed.value` for phase, failure, position, buffer, first-frame timing, displayed size, frame counters, player count and preload diagnostics. `NativeVideoSurface` follows the active, preview and outgoing frames. It shows the placeholder until a frame matches its `videoId`.

## Control playback from Flutter

Use one `FeedPlayerController` for the entire pager. It is a `ValueListenable<FeedPlayback>`. Rebuild controls from that listenable and draw text from `feed.caption`. The core plugin creates no buttons, overlays or gesture handlers.

| Action | Controller API | Behavior |
|---|---|---|
| Start and pause | `select(i, autoplay: false)`, `play()`, `pause()`, `togglePlayPause()`, `replay()` | Replay starts the current seekable clip at zero on the same player. Toggle also replays an ended clip or retries a failed one. Use `playWhenReady` for forward play intent during buffering and `value.isPlaying` for actual playback. |
| Resume when opening | `select(i, initialPosition: savedTime)` | Pass a nonnegative `Duration` within the video. The native player opens at that position with the requested autoplay, mute and loop state. This overrides the controller’s remembered position for this selection. Use `seekTo` for an already active item. |
| Move in time | `seekTo(time)`, `seekForward([by])`, `seekBackward([by])` | Relative jumps default to 10 seconds. Rapid jumps add up and clamp to a known duration. Check `value.isSeekable`. |
| Change speed | `setSpeed(rate)`, `fastForward([rate])`, `endFastForward()` | Both regular and temporary rates support 0.1–4×. A hold defaults to 2×. Call `fastForward(rate)` again to switch rates during the hold. Call `endFastForward()` on release or gesture cancellation. Pausing also restores the chosen speed. Actual cadence depends on the media and device. |
| Adjust sound | `setVolume(level)`, `mute()`, `unmute()`, `toggleMute()` | Volume ranges from 0 to 1. Unmute restores the last nonzero level. Read `volume` and `muted`. |
| Repeat | `setLooping(enabled)`, `loop` | Applies immediately and carries across selections. Looping defaults to on. |
| Navigate | `canGoNext`, `canGoPrevious`, `next()`, `previous()` | Both methods return false at the boundary. On success move the Flutter pager to `feed.value.index`. Set `resumeOnReturn: true` to remember positions for up to 32 ID and URI pairs. |
| Mark a cue | `await readPosition()` | Reads the native clock once without pausing. Returns a nullable duration. Use `value.position` for ordinary progress updates. |
| Inspect frames | `await stepForward()`, `await stepBackward()`, `await playReverse([rate])` | Stepping pauses. Rewind is silent, accepts 0.25–3×, stops at zero and exposes `value.isReversing`. Use `play()` to resume forward. |
| Preview a seek | `await thumbnailAt(time, maxSize: 240)` | Returns a JPEG as `Uint8List?`. The maximum edge must be 32–512 pixels. Show the time alone if unavailable. |
| Manage resources | `trimMemory()`, `retry()`, `stop()`, `dispose()` | Trim drops speculative work and can cancel an active preparation with `FeedFailure.memoryPressure`. Retry restarts the current selection. Stop releases the pool and clears saved positions. Select an index again to restart. Dispose ends the controller's lifetime. |

Steps and reverse return whether the command was accepted. The displayed picture arrives asynchronously. Android uses local presentation timestamps for steps and rate-based estimates when timestamps are unavailable. AVPlayer uses native stepping and reverse rates when supported. Both engines can fall back to paced seeks. Variable-rate video, long keyframe intervals and remote streams can limit precision and cadence.

The [example slider][example-controls] samples a drag and seeks once on release. Preview requests are best effort for seekable AVC and HEVC up to 1920 × 1088 pixels by area. A preview can use a short-lived system image decoder. It releases the spare playback slot first. Memory pressure, excessive heat, a superseding request, an unsupported source or a swipe can return null. Android also requires the active decoder to report support for at least two simultaneous instances. It uses the progressive playback cache and bounds the bytes, range changes and time spent on each remote preview.

For local fragmented MP4 and Matroska, Android uses Media3 frame extraction and reuses the recovered seek table when present. It discards a preview if the file changed, the request expired or the picture timestamp differs from the requested time by more than 100 ms. When the drag target changes, clear the previous image before requesting the next one.

### Audio tracks, captions and quality

After the first picture, call `await feed.getTracks()`. Each `FeedTrack` belongs to one playback attempt. Refresh the list after changing the source, retrying or restoring a released session. Stale handles return false. Empty lists mean no choices were advertised.

```dart
final tracks = await feed.getTracks();
if (tracks.audio.length > 1) {
  await feed.selectAudioTrack(tracks.audio.last);
}
if (tracks.subtitles.isNotEmpty) {
  await feed.selectSubtitleTrack(tracks.subtitles.first);
}
if (tracks.qualities.isNotEmpty) {
  await feed.setQuality(tracks.qualities.first);
}
```

Pass null to restore automatic audio, switch subtitles off or return to automatic video quality. Render `feed.caption` with a Flutter `ValueListenableBuilder<String>`. It contains plain text, including an empty string between cues. Bitmap subtitles and styled cue layouts are outside this interface.

Android uses [Media3 track selection](https://developer.android.com/media/media3/exoplayer/track-selection). For a short HLS clip it reopens the selected variant on the same player at the current position. On iOS 15 and later HLS choices with `isLimit` set use an AVPlayer [bitrate preference](https://developer.apple.com/documentation/avfoundation/avplayeritem/preferredpeakbitrate) and resolution ceiling. The actual picture may differ. Read `value.width` and `value.height` for displayed size.

For fixed files pass an optional `qualities: {'360p': smallerUri}` to `FeedVideo`. Each URI must be distinct and share the original timeline. A named rendition reopens at the current position and preserves pause. A broken rendition or failed adaptive override can return to Auto once. A memory refusal or a lost decoder follows the [recovery limits](#recovery-and-limits) and skips a fallback URL that just failed. A successful command acknowledges the switch request. Wait for a frame to confirm playback. The plugin never creates a quality ladder.

### Optional system playback

Both features are off by default. Hosts opt in to each platform's system capabilities. In-app UI stays in Flutter. Android supplies the required media notification and each OS draws its own picture-in-picture window.

- After selecting a clip, check `await feed.isPictureInPictureSupported()`. Wait for a frame before calling `await feed.enterPictureInPicture()` and handle a false return. Watch `feed.isInPictureInPicture` for actual transitions. Use `await feed.exitPictureInPicture()` to request a return. Android PiP shows the host Activity, so hide Flutter overlays while the window is small. AVKit uses the same AVPlayer as the texture.
- Call `await feed.setBackgroundAudio(true)` while an audible clip is playing in the foreground. Inspect `feed.backgroundAudioEnabled`. Disable with `setBackgroundAudio(false)`. Pause, mute, end of playback, source replacement, swipe and disposal cancel background audio. The session depends on the owning Flutter engine. It does not restart after app termination.
- Unsupported devices, missing host declarations and denied requests leave foreground playback available. Android can report device PiP capability even if the Activity does not declare support. Always check the entry result.

For [Android PiP](https://developer.android.com/develop/ui/views/picture-in-picture) on API 26+, set `android:supportsPictureInPicture="true"` on the Flutter Activity. Keep Flutter's configuration change handling. For [background media playback](https://developer.android.com/develop/background-work/services/fgs/service-types#media), add the following permissions under `manifest` and the service inside the existing `application`, as in the [example manifest][android-manifest].

```xml
<uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
<uses-permission android:name="android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK" />

<application>
    <service
        android:name="dev.nativevideo.flutter_native_video_player.FeedAudioService"
        android:exported="false"
        android:stopWithTask="true"
        android:foregroundServiceType="mediaPlayback" />
</application>
```

For a custom Android notification icon, set `android:icon` on the service to the host app's white-on-transparent drawable. The service uses the system play icon when no icon is specified.

On iOS, enable **Background Modes → Audio, AirPlay, and Picture in Picture** for the host target. This adds `audio` to `UIBackgroundModes` in [Info.plist][ios-plist]. See [Apple's custom player guide](https://developer.apple.com/documentation/avkit/adopting-picture-in-picture-in-a-custom-player). While an opt-in is active the plugin requests the playback audio session and movie playback mode. It restores the previous category, mode and options on exit if the host has left them unchanged.

## What happens on a swipe

If the destination index or URL is unknown, call `holdForScroll()` once when the drag starts. This silences the current clip, cancels pending recovery and keeps matching pictures visible without a timer. Skip intermediate selections. Call `select(finalIndex)` when the destination is ready, even if the drag returns to the same page. Call `stop()` on cancellation. Backgrounding during this hold also stops playback. A held picture survives a list update only while its ID, primary URI and alternative still match.

When every URL is known, follow the example’s `select(index, scrolling: true)` and `settle(index)` flow.

1. The first moving selection pauses the outgoing slot and invalidates prior events. More page changes replace the pending index. An explicit settle commits the index immediately. An 80 ms timer covers missed settle notifications.
2. A prepared neighbor may show its silent first frame while dragging. The outgoing cell can retain its own paused frame at the same time. Each page paints only its own texture, and the held frame is cleared at commit or under pressure. With `resumeOnReturn`, the pool reuses the exact paused picture when it still belongs to the saved selection. If that slot was recycled or a seek was still pending, the clip reopens at the saved position.
3. `DecoderPolicy.adaptive` keeps one active player and permits at most one muted standby for light H.264 media. Both clips must pass eligibility checks. Low memory, heat, power saving, unknown frame rate or unsupported hardware keep it on one player. `DecoderPolicy.single` explicitly prohibits the second player. Compressed preloading remains available in both modes.
4. Once the active clip is delivering frames and has buffer headroom, native code prioritizes the next direction, the reverse neighbor, then an additional forward entry. The window holds at most three neighbors. Constrained targets use two, and metered remote playback uses one. When promoting a standby, the pool keeps a usable reverse frame for at least 450 ms before preparing ahead. After two consecutive one-page commits in the same direction that window drops to 160 ms.
5. A burst of dropped frames suspends speculative work. For a feed clip up to 1920 × 1088 pixels by area, two steady intervals on the same texture can restore one compressed neighbor while keeping a single player. A second burst, a manual trim or an OS memory warning disables this recovery for the selection. Virtual streams and movie mode skip it.
6. Backgrounding releases native resources by default. Foregrounding restores the selected position and respects manual pause. Active system playback keeps just the current clip. App audio interruptions pause playback.

Repeated explicit settles can outrun Android decoder startup. On a single active player, a switch during the first 100 ms of an unfinished opening or a newly allocated decoder starts a short wait. Only the latest selection starts after 80 ms without another request. A 450 ms deadline keeps a continuous stream of changes moving. If a pending start was superseded, new selections within the next 500 ms use the same guard. Reusing an established decoder does not restart its allocation clock.

Standby promotions, returns to the retained clip and fresh recovery attempts bypass this wait. Transport commands apply to the new selection immediately. A late picture from the outgoing decoder cannot start an intermediate clip. Before publishing a frame, Android checks the source period, output surface and attachment time.

For small H.264 clips, Android can keep one hardware decoder through changes between portrait, landscape and square videos. The player asks [Media3](https://developer.android.com/reference/androidx/media3/exoplayer/video/MediaCodecVideoRenderer) for [adaptive decoder limits](https://developer.android.com/reference/android/media/MediaFormat#KEY_MAX_HEIGHT) of 720 × 720 when both dimensions fit, the frame rate is known and at most 30 fps, and the device supports that size. This reserves room for a possible neighbor. The player retains each original resolution. It skips the extra reservation on low-memory signals, with less than 32 MiB above the system threshold, or for tracks with multiple formats. Media3 still decides if the next format is compatible.

### Platform behavior

| | Android | iOS |
|---|---|---|
| Playback | Kotlin and Media3 ExoPlayer 1.11.2 | Swift and [AVPlayer](https://developer.apple.com/documentation/avfoundation/avplayer) |
| Output | Flutter SurfaceTexture with the Android buffer transform | AVPlayerItemVideoOutput and a shared display link |
| Preload | [Media3 preload manager](https://developer.android.com/media/media3/exoplayer/preloading-media/preloadmanager/manage-play) with bounded compressed sample ranges | AVURLAsset inspection, one speculative HTTP transfer and optional preroll |
| Progressive HTTP | 96 MiB LRU for recognized progressive URLs, keyed by full URI | Short complete files up to 6 MiB each within the active window |
| Adaptive | [HLS and DASH](https://developer.android.com/media/media3/exoplayer/supported-formats) | [HLS](https://developer.apple.com/streaming/). Provide an HLS alternative for DASH |
| Muting | Removes the audio track from playback until unmuted | Mutes AVPlayer |

Use versioned URLs for replaceable media. Android's disk cache can retain bytes and URLs across feed sessions. Keep sensitive or ephemeral media outside that cache, for example through host-managed local files. `cacheHit` means the source was marked as preloaded. It does not imply a complete download or a warm decoder. `warmHit` indicates a reused first frame.

### Recovery and limits

Treat the [media_kit format list](https://github.com/media-kit/media-kit) as a reference when choosing test cases. A video codec and its container are separate compatibility decisions. For example, the iOS simulator opened the H.264 track from an MKV after the adapter copied it into MP4. [Media3 uses the platform's decoders by default](https://developer.android.com/media/media3/exoplayer/supported-formats). The [measurements][playback-report] apply to the named virtual targets and specific files.

On selection the controller checks for a completed compatibility copy, then opens the original if none is available. Android prefers fully supported tracks. If none qualify, the active player can try hardware for clear AVC, HEVC, VP9 or AV1 up to 4096 × 2304 in either orientation at up to 60 fps or an unspecified rate. The decoder must still support the profile and picture size. [Media3 distinguishes functional support from performance](https://developer.android.com/reference/androidx/media3/exoplayer/mediacodec/MediaCodecInfo). Standby players never take this extra step. On constrained devices and emulators the player checks [AV1 bit depth](https://aomediacodec.github.io/av1-isobmff/) before admitting software decoding. iOS checks playability and video tracks before opening progressive media.

Android uses the [SurfaceTexture transform](https://developer.android.com/reference/android/graphics/SurfaceTexture#getTransformMatrix(float%5B%5D)) to keep padding outside the sampled picture. On iOS the plugin checks the clean aperture and AVC or HEVC parameter sets against the decoded dimensions. Only padded buffers receive a texture crop. Use `NativeVideoSurface` for automatic cropping or read `controller.sourceRectFor(frame)` before rotation if drawing your own texture.

Above 1920 × 1088 pixels, the player estimates space for eight decoded 8-bit 4:2:0 frames before allocating video resources. Android checks [available RAM above the system low-memory threshold](https://developer.android.com/reference/android/app/ActivityManager.MemoryInfo). iOS checks [per-app memory headroom](https://developer.apple.com/documentation/os/os_proc_available_memory) and reserves another 64 MiB. On the simulator only, a missing per-app limit uses free and inactive host memory for this check. That estimate cannot authorize a second player. Actual decoder memory varies. On `FeedFailure.memoryPressure`, the controller skips automatic retry and local conversion. Supply an existing lighter alternate or continue swiping.

For local H.264 above 4K at up to 30 fps, iOS requests [AVPlayer preroll](https://developer.apple.com/documentation/avfoundation/avplayer/preroll%28atrate%3Acompletionhandler%3A%29) for up to 900 ms on initial play. It primes at 1.25× to build a small reserve, then [schedules the normal playback rate](https://developer.apple.com/documentation/avfoundation/avplayer/setrate%28_%3Atime%3Aathosttime%3A%29) 120–250 ms ahead. Prerolls longer than 200 ms use more lead time. The first image can appear before the playback clock advances. Startup measurements include the wait for preroll. A timeout hands buffering back to AVPlayer. Pausing, seeking and switching clips invalidate that request. Remote streams, seeks and ordinary feed resolutions use normal AVPlayer timing.

One shared display link checks for new pictures at the display's normal cadence. Duplicate opening timestamps count once. Above 4K, neighbor preparation waits for 24 active frames with at most 10% drops. For large local H.264 at 15–30 fps, the player defers nearby work if the video falls behind during startup. If the clock outruns the picture by more than eight frames and 280 ms with over 250 ms remaining, the slot can seek once to the current playback time. It keeps the last picture visible. A stall during this recovery still counts against smooth playback.

The watchdog separately tracks frame movement, a usable texture, playback position and buffer progress. It never uses black pixels to decide that a video is broken. Recovery resumes at the last advancing frame or an explicit seek. On iOS, AVC High 10, 4:2:2 and 4:4:4 tracks get an early check if video time advances without any picture. An enabled track is insufficient to declare success.

Once a remote clip is showing frames, a rebuffer can trigger a fresh attempt after four seconds without new frames, position change or buffer growth. The same four-second check covers a local first attempt once the native player reports a slot, even before track metadata arrives. Receiving the duration gives the player another four seconds. The watchdog checks once per second. Remote startup and an already retried source retain a longer timeout. A swipe can select a different video immediately during these waits. AVPlayer suppresses output while a seek is pending so an opening frame cannot replace the requested paused picture.

For a paused seek on iOS, the texture requests the picture at the completed item time. Some local HEVC streams need reference pictures from an earlier group of frames. If AVPlayer keeps returning a stale picture, the slot can prime the same player once from up to eight frames earlier. It displays only the requested picture and restores the exact paused time. A later seek, output replacement or selection change revokes the request. If the display link goes idle, AVFoundation can wake it for a late picture.

For progressive MPEG-TS, Android searches up to 2 MiB for clock references. When seeking a local transport stream it can read up to three seconds before the target to recover dependent pictures. The rendering clock stays at the requested position.

For a local fragmented MP4 or Matroska file that Media3 reports as unseekable, Android can build an in-memory seek table before opening the first picture. It uses independently decodable video fragments or clusters, with their own timestamps and byte offsets. In fragmented MP4, each sample's timing, size and flags come from the run (`trun`), the fragment header (`tfhd`) or the matching video track's defaults (`moov/mvex/trex`), in that order. The scan keeps the original tracks, never rewrites the source and does not require the compatibility adapter. Existing seek tables and network sources bypass this scan.

For a diagnostic host build, pass `collectDiagnostics: true` to `FeedPlayerController` and read `playbackDiagnostics` alongside the current playback state. Android reports extractor and seek-table decisions, playback capabilities, codec information and error codes. The controller keeps the latest snapshot and up to two failed attempts in memory for the current selection. It does not log, upload or copy these details. This option is off by default.

The fallback reads up to 64 MiB of header pages with a 1.5-second scan budget and at most 32,768 points. It requires a stable file of at most 16 GiB, a single video timeline up to 12 hours, and usable points no more than 60 seconds apart. A short MP4 of at most 45 seconds and 64 MiB can use one fragment if its sample table confirms another independent keyframe inside it. Unsupported layouts, unsafe offsets and incomplete indexes keep the original playback behavior. Check `value.isSeekable` and the actual first position before reporting that a saved position was restored.

The Android emulator can corrupt colors on HEVC seeks or stall on H.264 seeks when a padded input dimension differs from the unaligned output dimension. Only the affected Goldfish decoders restart for those seeks. The emulator can choose another supported system decoder for a verified left or top crop or unaligned UHD AVC up to 30 fps. A subsequent ordinary clip can return to the hardware path. These decoder choices are specific to Goldfish.

A stalled or frozen active stream can get one fresh single-player retry. A dead Android codec service bypasses the identical retry. If playback never produced a frame and another source is available, the controller can switch directly. A terminal network failure can resume once on reconnection. Sustained drops shed preloads before a lower-cost source is considered. A bad clip eventually reports a typed `FeedFailure` and releases its slot. Swiping away cancels pending recovery.

If Media3 [times out while releasing a player](https://developer.android.com/reference/androidx/media3/exoplayer/ExoTimeoutException), the plugin avoids the last configured video decoder for 30 seconds on that Flutter engine. Named C2 and OMX decoders from the same provider can share a service, so the pause applies to that provider's video decoders. A different native decoder may still play the original. The pool disables standby and preview decoding during this interval. Audio selection is unchanged. The list holds at most four recent failures.

### On-demand recovery for files and network clips

Add the [optional compatibility package][adapter-guide] to the host. Give each controller its own adapter. Use `LocalVideoCompatibility()` for local files and bundled assets. For network recovery, list the HTTPS origins you trust, including any non-default port. Replace the example origin and clip path with your own.

```dart
import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';

final origin = Uri.parse('https://media.example.org');
final adapter = LocalVideoCompatibility(rangeOrigins: {origin});
final player = FeedPlayerController(
  videos: [FeedVideo(id: 'clip', uri: origin.resolve('/video.mp4'))],
  compatibility: adapter,
)..select(0);
```

Native playback and a supplied `alternative` take priority over software recovery. The adapter can convert eligible `file:` clips and rejected progressive MP4 or MOV URLs one section at a time. The defaults are 512 MiB and ten minutes for on-demand conversion. Bundled assets need a completed temporary copy, limited by default to 64 MiB and 45 seconds.

For network recovery, the server must return valid `206 Partial Content` responses. A nonempty `rangeOrigins` disables whole-file downloads by the adapter, including when a range request fails. Native players still make their own requests. During software playback, `adapter.networkBytes` counts only the compressed bytes fetched by the adapter.

Software recovery uses one playback slot and can reduce resolution, frame rate and dynamic range. Check `player.isStreamingSoftware` and `adapter.toneMapped` while the stream is active. The adapter preserves the original. Throughput, device speed and temperature can affect playback.

## Local movies

The default `FeedPlaybackMode.feed` allows adaptive pooling. Set `mode: FeedPlaybackMode.movie` to use one active player and at most one neighbor for compressed preloading. Pass [`LocalVideoCompatibility.movie()`][movie-setup] to enable longer local recovery. The controller mode controls the player pool and the adapter constructor sets the preparation limits.

After a native rejection the adapter can repair mismatched MP4 labels, expose indexed Matroska video as MP4, supply a replacement soundtrack or convert short sections of unsupported video. Media3 and AVFoundation request bounded ranges from the selection owner. Listen to `controller.preparation` for the current step. Its fraction can be null during inspection. A new selection cancels the job and discards late callbacks.

If native and indexed playback both fail, the adapter prefers a compatible container rewrite for clips up to 45 seconds and 64 MiB. Beyond either limit it tries on-demand video first when eligible and enabled. Other layouts can still need a completed stream copy or software conversion. With sound enabled, the controller can try one repair of an unsupported local soundtrack. Inspect `FeedPlayback.audioUnsupported` and `audioSelected` separately. A missing track alone does not establish a decoding failure.

Set `adapter.allowSoftwareVideo = false` to keep container and audio repairs while disabling new video encodes. A playable movie keeps its current decoder under load when no lighter source is available. Handle `FeedFailure.storage`, `FeedFailure.thermal` and `FeedFailure.memoryPressure` separately so a temporary resource shortage does not appear as an unsupported format.

### Identify the active source

These flags apply in both feed and movie modes. Check `controller.value.hasFrame` before counting a successful opening. A terminal `FeedPhase.failed` is a rejection.

| Controller flag | What is playing |
|---|---|
| `isStreamingMovie` | A virtual source supplied by the adapter, including local container repairs, replacement audio and local or network software streams. Ordinary native HTTP, HLS and DASH playback leave this false. |
| `isStreamingAudio` | The adapter converts a soundtrack in short sections while preserving the compressed video, either inside a virtual MP4 or as a separate WAV on Android. |
| `isStreamingSoftware` | The adapter is decoding and re-encoding short sections at up to 854 pixels on the long edge and 30 fps. Supported HDR inputs are tone-mapped to SDR on this route. |

`controller.value.usedAlternative` covers a supplied fallback, a completed copy or a virtual stream. It cannot tell you whether picture quality changed. For a completed copy, `adapter.isRemuxed(output)` identifies a preserved video bitstream. Completed copies leave all three streaming flags false.

## Verify

Start with the [example and test commands][example-guide], including `tool/test_range_playback.py` for progressive network recovery. The reports record separate runs on specific virtual devices. They distinguish original playback, container repairs, reduced-quality playback and rejected inputs.

- [Controller checks][controller-checks] cover the [Flutter controls][example-controls], gestures, preloading and lifecycle.
- [Feed measurements][playback-report] include [continuous playback][adaptive-results], [rendered output][output-results] and [isolated originals and copies][playback-results].
- [Local movie checks][movie-checks] cover 4K playback, cropping, seeks, audio recovery and [per-file results][movie-results].

[feed-example]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/example/lib/main.dart
[core-pubspec]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/pubspec.yaml
[portrait-clip]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/example/assets/portrait.mp4
[landscape-clip]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/example/assets/landscape.mp4
[example-controls]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/example/lib/controls.dart
[android-manifest]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/example/android/app/src/main/AndroidManifest.xml
[ios-plist]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/example/ios/Runner/Info.plist
[playback-report]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/docs/playback-results.md
[adapter-guide]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/packages/feed_video_compat/README.md
[movie-setup]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/packages/feed_video_compat/README.md#local-movie-playback
[example-guide]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/example/README.md
[controller-checks]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/docs/controller-tests.md
[adaptive-results]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/docs/adaptive-playback.csv
[output-results]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/docs/rendered-output.csv
[playback-results]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/docs/playback-results.csv
[movie-checks]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/docs/local-movies.md
[movie-results]: https://github.com/FridaySteven/flutter_native_video_player/blob/main/docs/local-movies.csv

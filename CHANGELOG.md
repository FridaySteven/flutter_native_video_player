## Unreleased

- Android seek previews for local fragmented MP4 and Matroska files now use Media3's frame timestamps and reuse the recovered seek table when available. The player discards previews that are stale or more than 100 ms from the requested time.
- Forward playback now accepts 0.1× through 4×. Calling `fastForward(rate)` while holding changes the temporary rate and preserves the previous speed for release.
- Android can now seek and resume supported local fragmented MP4 and Matroska recordings that lack a seek table, including MP4 fragments that inherit frame timing from the video track's `trex` box. The fallback reads headers and keeps the original picture and sound.
- Hosts can enable `collectDiagnostics` to inspect Android seek decisions and playback errors for the current selection. Reports stay in memory and exclude source paths and media identifiers.

- Added `holdForScroll()` to pause a feed until the host knows the final page or URL. Matching pictures can stay visible across list changes during the hold.
- Light feed clips can resume one compressed preload after a brief burst of frame drops. A second burst or a memory warning keeps preloading off for that selection.
- Added on-demand software playback for eligible local and remote feed videos. The [default limits](packages/feed_video_compat/README.md#recovery-limits) are 512 MiB and ten minutes for section-by-section conversion, and 64 MiB and 45 seconds for completed feed copies.
- Added [HTTP range recovery](packages/feed_video_compat/README.md#progressive-network-playback) for approved origins. Android bounds native range requests on eligible URLs. The adapter rejects invalid ranges without starting a whole-file download. Hosts can inspect `networkBytes` during playback.
- Android tries a compatible hardware decoder when a stream exceeds its published level or performance rating. The active player can open more 4K60 originals while retaining profile, size, memory, and standby checks.
- Android now samples the decoder's crop and rotation through SurfaceTexture. iOS reconciles AVC and HEVC parameter sets with the container and clips padded textures before rotation.
- The local movie adapter repairs inconsistent MP4 labels, supports additional Matroska layouts up to 4K60, and supplies short sections of software-decoded movies on demand. Both platforms can replace certain unsupported soundtracks while playing the original picture.
- Added real-file, edge-pixel, audio, seek, cancellation, and sustained playback checks. See the [local movie verification notes](docs/local-movies.md) and [progressive network test](example/README.md#check-progressive-network-recovery).

- Added seekable local movie streams to Media3 and AVFoundation. The optional adapter indexes compatible legacy HEVC Matroska movies and decodes 5.1 AC-3 on demand without preparing a movie file.

- Added opt-in local movie playback with one native player, cancellable preparation progress, audio recovery and a bounded replay cache in the optional adapter.
- Added startup cleanup for abandoned movie copies with file locks protecting active playback and replay.
- Added repair of invalid HEVC levels and support for preserving Matroska pictures, stereo AAC and text subtitles across Android and iOS. Fixed seek colors on the affected Android emulator decoder.
- Fixed paused seeks on iOS that could update the timeline while leaving the previous scene on screen.
- Kept playable movies running under load when the host disables software video conversion and has no lighter source.
- Added `select(initialPosition: ...)` to open a new selection at a saved time in one native request. Superseded selections discard their pending offsets.
- Added an on-demand native playback position read for placing cues during playback.

- Android hosts can set a monochrome notification icon on the background audio service.
- Restored the current local text cue on iOS when choosing subtitles after changing audio while paused, and when seeking inside a cue.
- Added replay, relative jumps, temporary fast-forward, runtime looping, volume restoration, feed navigation and optional position memory.
- Added frame stepping, silent reverse, bounded seek previews, audio and caption tracks, adaptive quality controls and named renditions.
- Added per-clip picture-in-picture and background audio opt-ins on Android and iOS. Host configuration is documented in the README.
- Added Flutter gestures and settings to the example, plus controller, system lifecycle and cancellation tests on virtual devices.
- Bounded Android decoder replacements during rapid selections, verified first-frame ownership by media period and shortened recovery for stalled local openings.
- Allowed compatible small AVC clips to share an adaptive Android hardware decoder across resolution changes. Added emulator codec service death checks.
- After an Android release timeout, avoid the affected video decoder provider for 30 seconds and allow another native decoder to play the original.
- Preserved the parked picture on quick returns to a saved position and respected host audio mixing changes on iOS.
- Restored standby preparation after pause and replay, including an Android preload skipped while a parked player held the clip.

## 0.1.0

- Added native Media3 and AVPlayer feed playback with a bounded player pool and directional preloading.
- Added playback health checks, recovery, scoped events, source refresh and lifecycle controls.
- Added an optional local compatibility adapter and an offline Android and iOS test feed.

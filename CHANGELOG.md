## Unreleased

- Android tries a compatible hardware decoder when a stream exceeds its published level or performance rating. The active player can open more 4K60 originals while retaining profile, size, memory, and standby checks.
- Android now samples the decoder's crop and rotation through SurfaceTexture. iOS reconciles AVC and HEVC parameter sets with the container and clips padded textures before rotation.
- The local movie adapter repairs inconsistent MP4 labels, supports additional Matroska layouts up to 4K60, and supplies short sections of software-decoded movies on demand. Both platforms can replace certain unsupported soundtracks while playing the original picture.
- Added real-file, edge-pixel, audio, seek, cancellation, and sustained playback checks. See [the verification notes](docs/local-movies.md).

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

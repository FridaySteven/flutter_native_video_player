# Playback results on virtual devices

**400 continuous-feed selections passed** on 5 virtual configurations. 265 played the original, 8 kept the video stream and changed its container, and 127 used a smaller local copy. The slowest first frame took 4,132 ms including conversion.

Those runs enabled the optional local adapter and raised its input limit for 8K. The pass threshold allows some dropped frames and caps the required cadence at 60 fps. Separate cold starts of 8K H.264 on iOS were less reliable. These results describe the tested virtual devices and files only.

[Resolution comparison](#original-playback-by-display-size) · [Continuous feed](#continuous-adaptive-feed) · [Swipes](#feed-interaction) · [800 picture checks](#visible-texture-output) · [Measurement limits](#measurement-limits) · [Individual files](#every-fixture)

80 generated sources per platform. The [measurement file](playback-results.csv) includes original and fallback timings, geometry, frame counts, stalls, errors, decoder labels and source checksums. The playback and picture results use the same generated inputs.

The sample covers 21 display sizes, 14 video codecs, 8 audio codecs and 12 file extensions. It includes 144p through 8K, portrait, landscape, square, rotation, non-square pixels, variable frame rate, 15–120 fps, silent clips and 10-bit sources. Coverage is limited to the specific combinations listed below.

- Video codecs include av1, ffv1, flv1, h263, h264, hevc, mjpeg, mpeg2, mpeg4, prores, theora, vp8, vp9, wmv2.
- Audio codecs include aac, flac, mp2, mp3, opus, pcm_s16le, vorbis, wmav2.
- File extensions include 3gp, avi, flv, m4v, mkv, mov, mp4, mpg, ogv, ts, webm, wmv.
- FFmpeg checked the first decoded picture of 3 PQ and 1 HLG test patterns for 10-bit pixels, BT.2020 primaries and the declared transfer. They support playback checks only. HDR accuracy remains unverified.

| Label | Virtual device | OS | CPUs | Guest RAM GiB | Page KiB |
|---|---|---|---|---|---|
| Android API 36 (4 KiB) | arm64-v8a emulator | API 36 | 2 | 2.41 | 4 |
| iOS 27.0 | iPhone 18 Pro simulator | iOS 27.0 | — | — | — |
| Android API 36 (16 KiB) | arm64-v8a emulator | API 36 | 4 | 5.86 | 16 |
| Android API 37 (16 KiB) | arm64-v8a emulator | API 37 | 2 | 3.87 | 16 |
| iOS 27.2 | iPhone 17 simulator | iOS 27.2 | — | — | — |

The Android runs use Media3 1.11.2. Guest RAM comes from Android MemTotal after system reservations. The iOS simulator shares host resources.

The API 37 emulator ran with its virtual ultra-wideband radio disabled for this launch. At first boot the radio service crashed every five seconds even before the app launched. The [test setup](../example/README.md#compare-other-os-versions) explains the workaround. The same crash checks apply to all three Android configurations.

The higher-memory Android API 36 (16 KiB) run enabled audio for its continuous and preloaded handoffs. The other configurations muted those two tests.

## Original playback and recovery

| Platform | Smooth originals | Degraded originals | Rejected originals | Smooth after remux | Smooth after automatic re-encode | Smooth after explicit preparation |
|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 58 | 0 | 22 | 0 | 20 | 2 |
| iOS 27.0 | 46 | 0 | 34 | 4 | 30 | 0 |
| Android API 36 (16 KiB) | 58 | 0 | 22 | 0 | 20 | 2 |
| Android API 37 (16 KiB) | 57 | 0 | 23 | 0 | 21 | 2 |
| iOS 27.2 | 46 | 0 | 34 | 4 | 30 | 0 |

The three original columns total the fixture count. The last three columns retest clips that missed the target. The optional adapter can copy a supported video stream into MP4. If a re-encode is needed, the temporary MPEG-4/AAC file is limited to 854 pixels on the long edge at 30 fps. Re-encoding can change detail, cadence, color and audio. The 8K preparation tests explicitly raised the normal 4K input budget.

### Original playback by display size

**37** files met the original playback target on every guest. **30** did so on some guests. **13** needed a different playback route on all guests.

Files needing a fallback everywhere include `10bit-av1.mp4`, `av1-2160.webm`, `av1-webm-10bit.webm`, `ffv1.mkv`, `high10.mp4`, `high422.mp4`, `mpeg-ps.mpg`, `mpeg2.ts`, `portrait-odd.mp4`, `prores.mov`, `spark.flv`, `theora.ogv`, `wmv.wmv`.

Original playback differed between configurations of the same operating system for `vp8-2160.webm`.

Each platform column counts smooth originals out of the files at that display size. A size can include several codecs, frame rates and containers. Portrait and landscape sizes are separate. The [fixture tables](#every-fixture) show the outcome and copy size for each input.

| Display | Files | Android API 36 (4 KiB) | Android API 36 (16 KiB) | Android API 37 (16 KiB) | iOS 27.0 | iOS 27.2 |
|---|---|---|---|---|---|---|
| 256×144 | 1 | 1 | 1 | 1 | 1 | 1 |
| 320×240 | 3 | 1 | 1 | 1 | 1 | 1 |
| 352×288 | 1 | 1 | 1 | 1 | 0 | 0 |
| 426×240 | 1 | 1 | 1 | 1 | 1 | 1 |
| 360×640 | 1 | 1 | 1 | 1 | 1 | 1 |
| 640×360 | 20 | 13 | 13 | 13 | 8 | 8 |
| 361×641 | 1 | 0 | 0 | 0 | 0 | 0 |
| 640×480 | 3 | 3 | 3 | 3 | 2 | 2 |
| 720×480 | 2 | 0 | 0 | 0 | 0 | 0 |
| 854×480 | 1 | 1 | 1 | 1 | 1 | 1 |
| 960×540 | 1 | 1 | 1 | 1 | 1 | 1 |
| 720×1280 | 3 | 2 | 2 | 2 | 3 | 3 |
| 1280×720 | 16 | 15 | 15 | 15 | 7 | 7 |
| 1080×1080 | 1 | 1 | 1 | 1 | 1 | 1 |
| 1920×816 | 1 | 1 | 1 | 1 | 1 | 1 |
| 1080×1920 | 2 | 1 | 1 | 1 | 2 | 2 |
| 1920×1080 | 8 | 7 | 7 | 7 | 5 | 5 |
| 2560×1440 | 2 | 2 | 2 | 2 | 2 | 2 |
| 2160×3840 | 2 | 2 | 2 | 2 | 2 | 2 |
| 3840×2160 | 8 | 4 | 4 | 3 | 5 | 5 |
| 7680×4320 | 2 | 0 | 0 | 0 | 2 | 2 |

### Startup cost for the smooth route

First frame in milliseconds, including conversion where needed. The automatic path includes the original failure. Explicit preparation adds the separate conversion time to the time needed to open the copy. These clips vary in resolution, codec and preload availability.

| Platform | Route | Clips | Median | P95 | Max |
|---|---|---|---|---|---|
| Android API 36 (4 KiB) | Original | 58 | 92.0 | 199 | 285 |
| Android API 36 (4 KiB) | Automatic re-encode | 20 | 391.5 | 2222 | 3177 |
| Android API 36 (4 KiB) | Explicit preparation | 2 | 3419.5 | 3971 | 3971 |
| iOS 27.0 | Original | 46 | 47.0 | 98 | 364 |
| iOS 27.0 | MP4 repackaging | 4 | 187.0 | 238 | 238 |
| iOS 27.0 | Automatic re-encode | 30 | 280.5 | 1264 | 2880 |
| Android API 36 (16 KiB) | Original | 58 | 91.5 | 174 | 220 |
| Android API 36 (16 KiB) | Automatic re-encode | 20 | 310.0 | 2038 | 2887 |
| Android API 36 (16 KiB) | Explicit preparation | 2 | 2986.5 | 3504 | 3504 |
| Android API 37 (16 KiB) | Original | 57 | 70 | 170 | 240 |
| Android API 37 (16 KiB) | Automatic re-encode | 21 | 335 | 2073 | 2923 |
| Android API 37 (16 KiB) | Explicit preparation | 2 | 3127.5 | 3677 | 3677 |
| iOS 27.2 | Original | 46 | 47.0 | 98 | 234 |
| iOS 27.2 | MP4 repackaging | 4 | 180.0 | 236 | 236 |
| iOS 27.2 | Automatic re-encode | 30 | 271.5 | 1246 | 2813 |

### Preserving the compressed video

These inputs failed in their original containers. The adapter copied their video into MP4 and retained the original dimensions. AAC was copied and Opus was converted to AAC. Where available, the last columns show the earlier approach that re-encoded the video.

| Platform | Source | Output | Decoder | Frames | First ms | Earlier output | Earlier first ms |
|---|---|---|---|---|---|---|---|
| iOS 27.0 | avc-mkv.mkv | 1280×720 | AVPlayer/avc1 | 72 | 238 | 854×480 | 414 |
| iOS 27.0 | avc-ts.ts | 1280×720 | AVPlayer/avc1 | 72 | 210 | 854×480 | 379 |
| iOS 27.0 | avc-flv.flv | 640×360 | AVPlayer/avc1 | 72 | 164 | 640×360 | 264 |
| iOS 27.0 | hevc-mkv.mkv | 640×360 | AVPlayer/hvc1 | 72 | 130 | 640×360 | 181 |
| iOS 27.2 | avc-mkv.mkv | 1280×720 | AVPlayer/avc1 | 72 | 236 | — | — |
| iOS 27.2 | avc-ts.ts | 1280×720 | AVPlayer/avc1 | 72 | 197 | — | — |
| iOS 27.2 | avc-flv.flv | 640×360 | AVPlayer/avc1 | 72 | 163 | — | — |
| iOS 27.2 | hevc-mkv.mkv | 640×360 | AVPlayer/hvc1 | 72 | 139 | — | — |

## Continuous adaptive feed

A separate [per-clip run](adaptive-playback.csv) selected all files in order in a single controller with audio and adaptive pooling. Each source started in its original form. No file was manually prepared and no results from the isolated tests influenced routing. The optional adapter was enabled with its **8K lab input limit**. This permits expensive conversions that the default input budget would decline.

Every listed selection completed within the playback thresholds below. Warm counts prepared frames reused on selection. Worst startup includes any time spent creating a copy. Max MiB is the highest app resident memory sample at a clip end. Temporary peaks between these samples may be higher.

First-frame times in milliseconds run from the committed selection to the first available picture. These samples mix local files at different resolutions. A dash indicates a playback route that was never needed.

| Platform | Original median | Original P95 | Remux median | Encode median | Encode P95 | Slowest input |
|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 88.5 | 197 | — | 370.5 | 2996 | hevc-4320.mp4 |
| iOS 27.0 | 48.0 | 67 | 143.0 | 280.5 | 1268 | av1-2160.webm |
| Android API 36 (16 KiB) | 88.5 | 161 | — | 332.5 | 2856 | hevc-4320.mp4 |
| Android API 37 (16 KiB) | 72 | 184 | — | 379 | 3245 | hevc-4320.mp4 |
| iOS 27.2 | 47.5 | 85 | 148.5 | 280.5 | 1238 | av1-2160.webm |

A pass can include frame drops. The minimum percentage compares the frame count of each clip to its target over the full duration. The target is the source rate up to 60 fps, or 30 fps for re-encodes. The last column lists frame counts for higher-rate inputs separately. A 2.4-second 120 fps source has 288 frames and a target of 144. These are native output counts. The display can present fewer frames.

| Platform | Stalls | Clips with drops at ≤60 fps | Lowest % of target | Lowest input below 100% | Frames for sources >60 fps |
|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 0 | 0 of 78 | 98.6% | vertical-2160.mov | h264 145, hevc 145 |
| iOS 27.0 | 0 | 3 of 78 | 91.7% | vertical-720.mp4 | h264 145, hevc 145 |
| Android API 36 (16 KiB) | 0 | 0 of 78 | 100.0% | — | h264 145, hevc 145 |
| Android API 37 (16 KiB) | 0 | 0 of 78 | 98.6% | avc-2160.mp4 | h264 145, hevc 145 |
| iOS 27.2 | 0 | 3 of 78 | 98.6% | hevc-2160-60.mp4 | h264 145, hevc 145 |

| Platform | Clips | Original | Remuxed | Encoded | Warm | Peak players | Worst startup ms | Max MiB |
|---|---|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 80 | 58 | 0 | 22 | 0 | 1 | 4132 | 455.5 |
| iOS 27.0 | 80 | 46 | 4 | 30 | 0 | 1 | 2782 | 963.0 |
| Android API 36 (16 KiB) | 80 | 58 | 0 | 22 | 8 | 2 | 3612 | 497.9 |
| Android API 37 (16 KiB) | 80 | 57 | 0 | 23 | 0 | 1 | 4096 | 466.4 |
| iOS 27.2 | 80 | 46 | 4 | 30 | 0 | 1 | 2781 | 957.8 |

## Feed interaction

Times are milliseconds from committing a selection to the first matching native frame event. They exclude finger movement, page settling and physical display latency.

| Platform | Test | Commits | Median | P95 | P99 | Max | Peak players | Retries |
|---|---|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | Preloaded | 100 | 60 | 87 | 112 | 171 | 1 | 0 |
| Android API 36 (4 KiB) | Continuous | 1000 | 53 | 77 | 92 | 220 | 1 | 0 |
| Android API 36 (4 KiB) | Rapid requests | 20 | 55 | 69 | — | 75 | 1 | — |
| iOS 27.0 | Preloaded | 100 | 64 | 81 | 81 | 82 | 1 | 0 |
| iOS 27.0 | Continuous | 1000 | 31 | 65 | 81 | 82 | 1 | 0 |
| iOS 27.0 | Rapid requests | 20 | 47 | 48 | — | 48 | 1 | — |
| Android API 36 (16 KiB) | Preloaded | 100 | 31 | 79 | 145 | 149 | 2 | 0 |
| Android API 36 (16 KiB) | Continuous | 1000 | 79 | 100 | 109 | 197 | 2 | 0 |
| Android API 36 (16 KiB) | Rapid requests | 20 | 63 | 78 | — | 78 | 1 | — |
| Android API 37 (16 KiB) | Preloaded | 100 | 43 | 62 | 96 | 100 | 1 | 0 |
| Android API 37 (16 KiB) | Continuous | 1000 | 32 | 48 | 71 | 96 | 1 | 0 |
| Android API 37 (16 KiB) | Rapid requests | 20 | 43 | 71 | — | 145 | 1 | — |
| iOS 27.2 | Preloaded | 100 | 64 | 81 | 81 | 82 | 1 | 0 |
| iOS 27.2 | Continuous | 1000 | 32 | 65 | 81 | 82 | 1 | 0 |
| iOS 27.2 | Rapid requests | 20 | 32 | 34 | — | 48 | 1 | — |

Preloaded waits for the native neighbor-ready signal before each handoff. Continuous alternates forward and reverse through 31 feed IDs without waiting for preload. Both use three repeating landscape, portrait and square assets. Rapid requests groups 1,000 index changes into 20 committed targets. Each commit checks the expected picture dimensions.

The continuous tests sampled app process resident memory every 50 selections. Early and late medians use the first and last five readings. The maximum is the highest of 20 samples. These debug builds include Flutter and the test host. Separate decoder services and some graphics allocations are outside the process.

| Platform | Early MiB | Late MiB | Max MiB | Final MiB |
|---|---|---|---|---|
| Android API 36 (4 KiB) | 354.4 | 365.0 | 383.6 | 383.6 |
| iOS 27.0 | 413.7 | 421.0 | 425.6 | 425.6 |
| Android API 36 (16 KiB) | 404.3 | 414.8 | 418.4 | 418.4 |
| Android API 37 (16 KiB) | 392.5 | 407.3 | 408.5 | 407.3 |
| iOS 27.2 | 408.8 | 416.4 | 419.4 | 414.3 |

| Platform | Cold | Forward | Back | Reversed drag | Skip hanging request | Recover 503 | First encode | Reuse encode | Reuse remux |
|---|---|---|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 587 | 64 | 54 | 2 | 44 | 3826 | 353 | 43 | 73 |
| iOS 27.0 | 273 | 17 | 25 | 33 | 31 | 739 | 140 | 81 | 181 |
| Android API 36 (16 KiB) | 316 | 2 | 3 | 3 | 42 | 3799 | 298 | 44 | 28 |
| Android API 37 (16 KiB) | 407 | 150 | 49 | 6 | 36 | 3807 | 316 | 30 | 48 |
| iOS 27.2 | 458 | 9 | 26 | 29 | 15 | 752 | 177 | 65 | 166 |

The last two columns measure swipe-back after a completed copy entered the native preload window. Both routes required a cache hit, one playback attempt and a moving picture.

The feed suite also exercises paging, pause, seek, lifecycle notifications, memory pressure, multiple controllers, audio selection, a malformed file, audio-only input, byte ranges, transport-stream HLS, Android DASH and iOS HLS using the same fMP4 segments, HTTP 403 refresh, looping and conversion cancellation. A known-good clip must play after each matrix.

### Delayed HTTP responses

Each platform alternated 20 paired trials with a single player and audio enabled. A local HTTP server delayed every response header by 300 ms. Each URL was unique and served the same short MP4. Preparation measures the wait for neighbor readiness before selection. Cold jumps started without a prior request. Request counts cover selection through initial moving video. This isolates response latency and does not simulate bandwidth limits or a CDN.

| Platform | Prep median ms | Prep P95 ms | Ready median ms | Ready P95 ms | Cold median ms | Cold P95 ms | Ready requests | Cold requests |
|---|---|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 350 | 380 | 74 | 95 | 382 | 478 | 0 | 20 |
| iOS 27.0 | 549 | 552 | 81 | 97 | 663 | 674 | 0 | 40 |
| Android API 36 (16 KiB) | 349 | 351 | 70 | 82 | 379 | 388 | 0 | 20 |
| Android API 37 (16 KiB) | 350 | 352 | 62 | 78 | 364 | 377 | 0 | 20 |
| iOS 27.2 | 549 | 552 | 81 | 87 | 663 | 668 | 0 | 40 |

### Mixed-format scrolling

Flutter drags forward and back across nine videos and a broken file with audio enabled. Cases include portrait and landscape 4K, rotated MP4, HEVC, VP9 WebM and 10-bit AV1. The broken file must fail cleanly on both passes. Each valid landing checks the display aspect, moving video and audio track selection when the fixture has audio. The last two columns count landings that reported dropped frames and the highest drop count observed on one landing. Fast startup can still be followed by dropped video frames.

| Platform | Drags | Originals | Copies | Broken | Original P95 ms | Worst copy ms | Peak players | With drops | Max drops |
|---|---|---|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 18 | 14 | 2 | 2 | 150 | 361 | 1 | 0 | 0 |
| iOS 27.0 | 18 | 12 | 4 | 2 | 62 | 331 | 1 | 0 | 0 |
| Android API 36 (16 KiB) | 18 | 14 | 2 | 2 | 153 | 348 | 2 | 0 | 0 |
| Android API 37 (16 KiB) | 18 | 14 | 2 | 2 | 121 | 298 | 1 | 1 | 1 |
| iOS 27.2 | 18 | 12 | 4 | 2 | 66 | 356 | 1 | 0 | 0 |

A second exercise deliberately commits selections faster than the decoder can settle. Each wave must land on the intended clip in one attempt. Wrong counts mismatched IDs or display geometry. Build and raster P95 come from Flutter frame timings during the drags in debug mode. These timings are separate from the native video frame counts.

| Platform | Starts | Landings | Wrong | Landing P95 ms | Peak players | Flutter frames | Build P95 ms | Raster P95 ms |
|---|---|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 96 | 12 | 0 | 104 | 1 | 196 | 11.78 | 6.88 |
| iOS 27.0 | 96 | 12 | 0 | 65 | 1 | 168 | 5.89 | 3.57 |
| Android API 36 (16 KiB) | 96 | 12 | 0 | 94 | 2 | 189 | 9.04 | 4.37 |
| Android API 37 (16 KiB) | 96 | 12 | 0 | 84 | 1 | 169 | 11.05 | 13.2 |
| iOS 27.2 | 96 | 12 | 0 | 65 | 1 | 170 | 5.39 | 3.56 |

### Visible texture output

The pixel test samples the center of the composited Flutter video after every switch between red and blue clips of identical size. A green placeholder differentiates missing video from a black frame. The intentional black clip must keep delivering frames for at least 5.8 seconds without a retry. The production player does no pixel readback.

| Platform | Reversals | Red RGB | Blue RGB | Black RGB | Black ms | Black frames |
|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 24 | 255, 0, 0 | 1, 0, 255 | 1, 0, 1 | 6005 | 182 |
| iOS 27.0 | 24 | 255, 0, 0 | 1, 0, 255 | 1, 0, 1 | 5993 | 180 |
| Android API 36 (16 KiB) | 24 | 255, 0, 0 | 1, 0, 255 | 1, 0, 1 | 6028 | 183 |
| Android API 37 (16 KiB) | 24 | 255, 0, 0 | 1, 0, 255 | 1, 0, 1 | 5998 | 182 |
| iOS 27.2 | 24 | 255, 0, 0 | 1, 0, 255 | 1, 0, 1 | 5994 | 180 |

In a [separate readback test](rendered-output.csv), every selected fixture had to paint its six synthetic colour bands in the expected order, including the rotated video. Two Flutter images taken at least 600 ms apart each had to match at least 36 of 54 sampled locations. At least 16 pixels inside the video had to change by more than 32 on one or more RGB channels. These checks detect blank, frozen and incorrectly oriented patterns. They do not measure full-resolution fidelity.

| Platform | Clips | Readbacks | Fewest matches of 54 | Fewest changed pixels |
|---|---|---|---|---|
| Android API 36 (4 KiB) | 80 | 160 | 46 | 460 |
| iOS 27.0 | 80 | 160 | 46 | 726 |
| Android API 36 (16 KiB) | 80 | 160 | 45 | 467 |
| Android API 37 (16 KiB) | 80 | 160 | 45 | 481 |
| iOS 27.2 | 80 | 160 | 46 | 726 |

A separate test paused a high-resolution original at its first picture, sought to one second and resumed it. The next attempt was interrupted by a paused blue clip. After 600 ms the replacement had to stay paused near zero and look blue. An additional iOS check switched during startup and verified a paused replacement after 1.1 seconds. Pending records whether the first image was still outstanding.

| Platform | Original | Pending | First pause ms | Replacement ms | RGB |
|---|---|---|---|---|---|
| Android API 36 (4 KiB) | avc-2160.mp4 | — | 69 | 0 | 1, 0, 255 |
| iOS 27.0 | avc-4320.mp4 | Yes | 0 | 0 | 1, 0, 255 |
| Android API 36 (16 KiB) | avc-2160.mp4 | — | 86 | 0 | 1, 0, 255 |
| Android API 37 (16 KiB) | avc-2160.mp4 | — | 36 | 0 | 1, 0, 255 |
| iOS 27.2 | avc-4320.mp4 | Yes | 0 | 0 | 1, 0, 255 |

### Adaptive player pool

Each run first played the portrait clip and allowed up to 3.5 seconds for a spare frame after the next compressed clip became ready. Timing, memory and hardware availability can change the result. A spare frame requires a second player.

| Platform | Players | Preloaded neighbors | Spare frame | Active decoder |
|---|---|---|---|---|
| Android API 36 (4 KiB) | 1 | 2 | No | c2.goldfish.h264.decoder |
| iOS 27.0 | 1 | 2 | No | AVPlayer/avc1 |
| Android API 36 (16 KiB) | 2 | 2 | Yes | c2.goldfish.h264.decoder |
| Android API 37 (16 KiB) | 1 | 2 | No | c2.goldfish.h264.decoder |
| iOS 27.2 | 1 | 2 | No | AVPlayer/avc1 |

The separate [iOS native tests](../example/ios/RunnerTests/RunnerTests.swift) can simulate sufficient hardware and memory availability to exercise two AVPlayers and verify standby removal when available memory falls.

### Prepared frames on Android with 4 CPUs, 5.86 GiB usable RAM and 16 KiB pages

100 immediate reversals between two already decoded frames used 2 textures and 2 players. Median 4 ms, P95 5 ms, max 8 ms. Memory pressure then removed the standby.

During a separate drag the two visible textures measured RGB [255, 0, 0] on the outgoing page and [1, 0, 255] on the destination page. The destination texture was promoted on the same player when the drag settled.

A separate run with audio enabled waited for the next decoded frame before each of 30 forward handoffs. Preparation took 253 ms at the median and 306 ms at P95, measured from the previous selection. Once ready, promotion took 7 ms at the median, 19 ms at P95 and 19 ms at most. Swiping faster can outrun this preparation.

### Repeated preload cancellation

This extra run commits each selection as soon as the destination preload finishes. Other callbacks can still be pending when the player changes the preload window. It reverses direction every 30 selections. Warm counts decoded frames reused. Times are milliseconds from selection to first frame and exclude the preload wait.

| Platform | Preloaded | Warm | Median | P95 | Max | Peak players | Retries |
|---|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 1000 | 0 | 56 | 68 | 138 | 1 | 0 |
| iOS 27.0 | 1000 | 0 | 65 | 82 | 98 | 1 | 0 |
| Android API 36 (16 KiB) | 1000 | 178 | 28 | 60 | 257 | 2 | 0 |
| Android API 37 (16 KiB) | 1000 | 0 | 41 | 54 | 202 | 1 | 0 |
| iOS 27.2 | 1000 | 0 | 65 | 82 | 83 | 1 | 0 |

### Swipe latency with and without audio

Each pair uses the same guest. Continuous covers 1,000 commits and Preloaded covers 100. One run per pair also appears in the main table above. Each run had zero retries. Audio On uses a volume of 0.001. The landscape clip has no audio. Warm counts reused frames and Tracks counts audio selections at first-frame time. Android disables the audio track when muted. AVPlayer can keep a track selected while silencing output. A compressed preload can finish before a frame is decoded.

| Platform | Test | Audio | Warm | Tracks | Median ms | P95 ms | P99 ms | Max ms | Peak players |
|---|---|---|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | Continuous | Muted | 0 | 0 | 53 | 77 | 92 | 220 | 1 |
| Android API 36 (4 KiB) | Continuous | On | 0 | 667 | 63 | 92 | 125 | 245 | 1 |
| Android API 36 (4 KiB) | Preloaded | Muted | 0 | 0 | 60 | 87 | 112 | 171 | 1 |
| Android API 36 (4 KiB) | Preloaded | On | 0 | 67 | 70 | 87 | 89 | 102 | 1 |
| iOS 27.0 | Continuous | Muted | 0 | 667 | 31 | 65 | 81 | 82 | 1 |
| iOS 27.0 | Continuous | On | 0 | 667 | 48 | 71 | 81 | 86 | 1 |
| iOS 27.0 | Preloaded | Muted | 0 | 67 | 64 | 81 | 81 | 82 | 1 |
| iOS 27.0 | Preloaded | On | 0 | 67 | 64 | 85 | 97 | 104 | 1 |
| Android API 36 (16 KiB) | Continuous | Muted | 4 | 0 | 57 | 75 | 146 | 497 | 2 |
| Android API 36 (16 KiB) | Continuous | On | 16 | 659 | 79 | 100 | 109 | 197 | 2 |
| Android API 36 (16 KiB) | Preloaded | Muted | 18 | 0 | 30 | 84 | 109 | 139 | 2 |
| Android API 36 (16 KiB) | Preloaded | On | 16 | 52 | 31 | 79 | 145 | 149 | 2 |
| Android API 37 (16 KiB) | Continuous | Muted | 0 | 0 | 32 | 48 | 71 | 96 | 1 |
| Android API 37 (16 KiB) | Continuous | On | 0 | 667 | 52 | 76 | 89 | 145 | 1 |
| Android API 37 (16 KiB) | Preloaded | Muted | 0 | 0 | 43 | 62 | 96 | 100 | 1 |
| Android API 37 (16 KiB) | Preloaded | On | 0 | 67 | 61 | 77 | 86 | 88 | 1 |
| iOS 27.2 | Continuous | Muted | 0 | 667 | 32 | 65 | 81 | 82 | 1 |
| iOS 27.2 | Continuous | On | 0 | 667 | 38 | 70 | 81 | 88 | 1 |
| iOS 27.2 | Preloaded | Muted | 0 | 67 | 64 | 81 | 81 | 82 | 1 |
| iOS 27.2 | Preloaded | On | 0 | 67 | 64 | 82 | 86 | 87 | 1 |

An earlier 6 GiB Android emulator run with 4 KiB pages and audio enabled recorded 111 ms P95 for continuous selections and 125 ms P95 after compressed preload. The configurations differ, so the measurements do not isolate the effect of page size.

### Failure injection

The server withheld response headers until the controller retried. A separate file carried one second of video and eighteen seconds of audio. The player had to stop retrying the frozen picture and let a new clip start.

| Platform | HTTP retry at ms | Recovered frame ms | Frozen attempts | Terminal reason | Next clip ms |
|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 12738 | 12858 | 2 | rendering | 115 |
| iOS 27.0 | 12760 | 12938 | 2 | rendering | 46 |
| Android API 36 (16 KiB) | 12753 | 12875 | 2 | rendering | 79 |
| Android API 37 (16 KiB) | 12756 | 12860 | 2 | rendering | 66 |
| iOS 27.2 | 12751 | 12913 | 2 | rendering | 62 |

A separate MP4 stream stopped delivering bytes at the halfway point. All range requests were subject to the same cutoff until the fresh attempt began. Playback had to resume within 350 ms of the last reported picture position and play through the end with audio selected.

| Platform | Requests | Retry at ms | Saved ms | Resumed ms | End ms |
|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 3 | 7721 | 1915 | 1915 | 4022 |
| iOS 27.0 | 4 | 7710 | 1901 | 1901 | 4000 |
| Android API 36 (16 KiB) | 3 | 7716 | 1899 | 1899 | 4025 |
| Android API 37 (16 KiB) | 3 | 7743 | 1925 | 1925 | 4029 |
| iOS 27.2 | 4 | 7712 | 1902 | 1902 | 4000 |

Before the early rebuffer check, the same iOS transfer reached the retry at 15709 ms from selection. The revised player checks for four seconds of simultaneous buffer, position and frame inactivity after playback begins. Initial loading and the recovery attempt retain a longer timeout.

### Real home-screen transitions

Each virtual OS backgrounded the test app twice. It had to clear both surfaces, restore moving playback on the first return, stay paused near 1,300 ms on the second, and play the next selection. The paused video starts red and turns blue after one second. The first restored picture must be blue. Return timings start at the Flutter resume event.

| Platform | Resumed frame ms | Resumed drops | Paused frame ms | Paused position ms | Paused RGB | Next clip ms |
|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | 98 | 0 | 59 | 1300 | 1, 0, 255 | 45 |
| iOS 27.0 | 40 | 0 | 37 | 1300 | 1, 0, 255 | 30 |
| Android API 36 (16 KiB) | 120 | 0 | 102 | 1300 | 1, 0, 255 | 80 |
| Android API 37 (16 KiB) | 84 | 0 | 77 | 1300 | 1, 0, 255 | 58 |
| iOS 27.2 | 35 | 0 | 34 | 1300 | 1, 0, 255 | 29 |

## Measurement limits

- Flutter debug builds on virtual targets. No physical phone was used. The matrix uses single-player mode. The adaptive pool is measured separately.
- Smooth requires playback to end with a visible frame, aspect ratio within 2%, audio track selection matching the fixture, at least 90% of expected frames, zero observed post-start buffering events, and elapsed playback within ±15% of source duration plus 120 ms of tolerance. Originals must finish on the first attempt. Originals and remuxes must preserve display dimensions and stay within the source frame count. The minimum frame budget uses up to 60 fps for originals and remuxes and 30 fps for re-encodes. Constant-rate conversion can fill one final partial interval, for example 73 frames for the 2.433-second AVI container.
- The matrix enables audio at a volume of 0.001. Track selection cannot prove audible output or lip sync. Android counts renderer output and iOS counts pixel buffers handed to the texture. Neither measures every physical refresh. Android reports renderer drops. iOS estimates drops from timestamp gaps and nominal frame rate, so variable frame cadence can produce gaps even when all source frames arrive. The 120 fps cases use the 60 fps budget. Startup cost is separate from playback. No HDR fidelity, sound quality, network CDN, battery, physical decoder concurrency or thermal claim follows from these measurements.

### Crash regressions

During development, the emulator software codec process crashed twice on 10-bit AV1. The player survived. The Android guard now screens high-bit-depth or unidentified AV1 on constrained and virtual devices and prevents unsafe software fallback.

A separate Android abort in the optional adapter reproduced during metadata inspection when the FFprobe pixel limit was smaller than the input. It reproduced once in the feed and once in isolation. The adapter now checks reported dimensions before applying the pixel limit to conversion. Every feed suite in this report rejected twelve over-budget clips and then completed a valid conversion in the same app process.

On the API 36 emulator with 16 KiB pages, an earlier muted preload test crashed the app in Media3 1.9.2. The playback thread ran a queued callback after its preload period was cleared (`PreloadMediaSource.java` line 539). The [1.11.2 source](https://dl.google.com/dl/android/maven2/androidx/media3/media3-exoplayer/1.11.2/media3-exoplayer-1.11.2-sources.jar) checks for the cleared period before accessing it. The Android timing tables use new runs after the upgrade. Earlier comparisons are labeled separately.

The runner compares the Android crash buffer before and after each suite. The Android matrix, fallback and feed runs reported here had zero new crash signals. The earlier failures are excluded from timing distributions.

### Repeatability

An earlier Android pass during heavy host load recorded 3 degraded originals (bench-h263.3gp, bench-vp9-1080.webm, bench-vp9-2160.webm). The CSV retains its outcomes, including drops and observed stalls, separately from the full rerun below. The four later HDR inputs have no comparable data in that earlier pass.

An earlier, shorter iOS matrix delivered 32 of 72 frames for 8K H.264. The host load and simulator decoder can affect results.

An earlier iOS pager test reported 7 early drops on bench-avc-2160.mp4 despite reaching a first frame in 52 ms. The mixed-format table shows the latest pass.

Before the scheduled local AVC start, the three iOS 8K H.264 runs took 2784 / 2950 / 2815 ms after the first frame.

### Earlier 8K H.264 failures

These additional development runs missed the smoothness target. They are separate from the repeated launches below. A successful retest does not guarantee that a cold 8K original will play smoothly when the system is busy. The extra wait on a new player increased startup time and was removed after another stall.

| Platform | Trial | Frames of 72 | First ms | Playback ms | Stalls |
|---|---|---|---|---|---|
| iOS 27.0 | Fixed 150 ms start | 30 | 190 | 2525 | 0 |
| iOS 27.0 | Memory check | 38 | 82 | 2566 | 0 |
| iOS 27.0 | Before preload change | 31 | 168 | 2876 | 0 |
| iOS 27.0 | After readbacks | 60 | 394 | 2595 | 0 |
| iOS 27.2 | After readbacks | 58 | 448 | 3151 | 1 |
| iOS 27.2 | After conversions | 50 | 302 | 3477 | 1 |
| iOS 27.2 | Extra wait after readbacks | 60 | 642 | 3086 | 1 |

### 8K H.264 as the first clip on iOS

Each attempt starts a separate simulator test process with the 8K original first. The OS may keep file data between launches. All rows include their slow attempts. Preroll prepares the decoder before the playback clock starts. The player counts a repeated opening timestamp once. Times are in launch order.

| Player | Smooth | Launches | Frames of 72 | First ms | Playback ms |
|---|---|---|---|---|---|
| Preroll only | 2 | 3 | 71 / 72 / 72 | 195 / 157 / 148 | 3110 / 2760 / 2724 |
| 220 ms cap | 4 | 5 | 31 / 72 / 72 / 72 / 72 | 155 / 155 / 136 / 253 / 142 | 2710 / 2694 / 2710 / 2677 / 2709 |
| 300 ms cap | 4 | 5 | 72 / 63 / 72 / 72 / 72 | 143 / 271 / 155 / 150 / 147 | 2676 / 2879 / 2693 / 2693 / 2659 |
| 30 Hz video callbacks | 4 | 5 | 72 / 72 / 72 / 71 / 72 | 181 / 172 / 151 / 147 / 152 | 2725 / 2642 / 2675 / 2676 / 2893 |
| Buffered at 30 Hz | 4 | 5 | 72 / 72 / 68 / 72 / 64 | 298 / 292 / 300 / 285 / 370 | 2542 / 2527 / 2543 / 2526 / 2560 |
| Display refresh | 5 | 5 | 72 / 72 / 72 / 72 / 71 | 311 / 275 / 328 / 275 / 273 | 2527 / 2558 / 2544 / 2578 / 2561 |

### Cold 8K handoff diagnostics on iOS 27.0

Each launch played H.264 first, HEVC second, then a small recovery clip. Values are in launch order. Both 8K originals contain 72 frames. These separate experiments include failed suites and do not contribute to any benchmark distribution. A recovered stall remains a failure. The retained player uses variable clock lead and primes at 1.25×. Matched rates primed at 1×. Conditions on the shared host varied across these small samples.

| Build | Pairs passed | AVC frames | AVC first ms | AVC playback ms | AVC stalls | HEVC frames |
|---|---|---|---|---|---|---|
| Initial pair | 2/3 | 70 / 30 / 71 | 269 / 162 / 164 | 2660 / 2960 / 2642 | 0 / 0 / 0 | 72 / 72 / 72 |
| Delayed preload | 4/5 | 30 / 71 / 72 / 71 / 70 | 208 / 168 / 145 / 248 / 172 | 2657 / 2774 / 2660 / 2644 / 2627 | 0 / 0 / 0 / 0 / 0 | 72 / 72 / 72 / 72 / 71 |
| Late frame recovery | 1/4 | 65 / 66 / 33 / 70 | 221 / 218 / 169 / 146 | 3384 / 3617 / 2680 / 2741 | 1 / 1 / 0 / 0 | 72 / 72 / 72 / 72 |
| Buffered start | 4/4 | 72 / 72 / 72 / 72 | 377 / 292 / 293 / 307 | 2559 / 2536 / 2628 / 2577 | 0 / 0 / 0 / 0 | 72 / 72 / 72 / 72 |
| Buffered at 30 Hz | 5/5 | 72 / 72 / 72 / 72 / 71 | 291 / 374 / 286 / 283 / 302 | 2557 / 2573 / 2545 / 2526 / 2576 | 0 / 0 / 0 / 0 / 0 | 72 / 72 / 72 / 72 / 72 |
| Display refresh | 5/5 | 72 / 72 / 72 / 72 / 72 | 287 / 292 / 280 / 292 / 291 | 2526 / 2544 / 2543 / 2553 / 2544 | 0 / 0 / 0 / 0 / 0 | 72 / 72 / 72 / 72 / 72 |
| Variable clock lead | 5/5 | 72 / 72 / 72 / 72 / 72 | 345 / 288 / 296 / 289 / 286 | 2568 / 2544 / 2562 / 2526 / 2571 | 0 / 0 / 0 / 0 / 0 | 72 / 72 / 72 / 72 / 72 |

### Cold 8K handoff diagnostics on iOS 27.2

Each launch played H.264 first, HEVC second, then a small recovery clip. Values are in launch order. Both 8K originals contain 72 frames. These separate experiments include failed suites and do not contribute to any benchmark distribution. A recovered stall remains a failure. The retained player uses variable clock lead and primes at 1.25×. Matched rates primed at 1×. Conditions on the shared host varied across these small samples.

| Build | Pairs passed | AVC frames | AVC first ms | AVC playback ms | AVC stalls | HEVC frames |
|---|---|---|---|---|---|---|
| Variable clock lead | 4/5 | 72 / 59 / 72 / 72 / 72 | 351 / 300 / 283 / 286 / 290 | 2560 / 3226 / 2561 / 2559 / 2554 | 0 / 1 / 0 / 0 / 0 | 72 / 72 / 72 / 72 / 72 |
| New player wait | 5/5 | 72 / 72 / 72 / 71 / 72 | 634 / 624 / 614 / 737 / 623 | 2528 / 2523 / 2561 / 2424 / 2541 | 0 / 0 / 0 / 0 / 0 | 72 / 72 / 70 / 72 / 72 |
| Matched rates | 3/5 | 51 / 72 / 60 / 72 / 72 | 410 / 362 / 377 / 287 / 293 | 3223 / 2587 / 3071 / 2544 / 2545 | 1 / 0 / 1 / 0 / 0 | 54 / 72 / 72 / 72 / 72 |

### Repeated 4K and 8K playback

The original run and two extra passes used the same six files. Each file received three native attempts in separate test runs. Frame counts, first-frame times and time from first picture to end follow run order. A rejected clip has no first frame. These 2.4-second clips have a playback limit of 2,880 ms after the first frame.

| Platform | Source | Smooth | Degraded | Rejected | Frames | First ms | Playback ms |
|---|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | avc-2160.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 135 / 278 / 271 | 2569 / 2476 / 2525 |
| Android API 36 (4 KiB) | avc-4320.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 36 (4 KiB) | avc-2160-60.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 36 (4 KiB) | hevc-2160.mp4 | 3 | 0 | 0 | 71 / 72 / 72 | 199 / 153 / 155 | 2396 / 2633 / 2556 |
| Android API 36 (4 KiB) | hevc-4320.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 36 (4 KiB) | hevc-2160-60.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| iOS 27.0 | avc-2160.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 64 / 185 / 142 | 2566 / 2512 / 2542 |
| iOS 27.0 | avc-4320.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 364 / 250 / 197 | 2449 / 2591 / 2566 |
| iOS 27.0 | avc-2160-60.mp4 | 3 | 0 | 0 | 144 / 144 / 144 | 64 / 96 / 114 | 2597 / 2565 / 2598 |
| iOS 27.0 | hevc-2160.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 33 / 33 / 48 | 2516 / 2517 / 2514 |
| iOS 27.0 | hevc-4320.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 65 / 64 / 32 | 2581 / 2596 / 2581 |
| iOS 27.0 | hevc-2160-60.mp4 | 3 | 0 | 0 | 144 / 144 / 144 | 48 / 32 / 32 | 2528 / 2528 / 2529 |
| Android API 36 (16 KiB) | avc-2160.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 136 / 311 / 286 | 2530 / 2561 / 2588 |
| Android API 36 (16 KiB) | avc-4320.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 36 (16 KiB) | avc-2160-60.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 36 (16 KiB) | hevc-2160.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 160 / 193 / 130 | 2439 / 2413 / 2608 |
| Android API 36 (16 KiB) | hevc-4320.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 36 (16 KiB) | hevc-2160-60.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 37 (16 KiB) | avc-2160.mp4 | 3 | 0 | 0 | 72 / 72 / 71 | 129 / 346 / 336 | 2493 / 2453 / 2402 |
| Android API 37 (16 KiB) | avc-4320.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 37 (16 KiB) | avc-2160-60.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 37 (16 KiB) | hevc-2160.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 197 / 215 / 197 | 2412 / 2581 / 2469 |
| Android API 37 (16 KiB) | hevc-4320.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| Android API 37 (16 KiB) | hevc-2160-60.mp4 | 0 | 0 | 3 | 0 / 0 / 0 | — / — / — | — / — / — |
| iOS 27.2 | avc-2160.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 64 / 131 / 132 | 2566 / 2543 / 2542 |
| iOS 27.2 | avc-4320.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 234 / 205 / 197 | 2562 / 2616 / 2565 |
| iOS 27.2 | avc-2160-60.mp4 | 3 | 0 | 0 | 144 / 144 / 144 | 64 / 115 / 98 | 2599 / 2565 / 2595 |
| iOS 27.2 | hevc-2160.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 48 / 64 / 32 | 2514 / 2512 / 2518 |
| iOS 27.2 | hevc-4320.mp4 | 3 | 0 | 0 | 72 / 72 / 72 | 49 / 32 / 64 | 2581 / 2581 / 2597 |
| iOS 27.2 | hevc-2160-60.mp4 | 3 | 0 | 0 | 144 / 144 / 144 | 32 / 32 / 32 | 2516 / 2501 / 2529 |

### Optional 8K input budget

A separate run raised the local converter limit and selected the original first with an empty copy cache. First-frame time includes any rejection and conversion. This configuration can have a high peak memory cost. The default 4K input limit applies to the converter only. It does not restrict native playback.

A separate test prepared both short 8K clips locally before selection, including on simulators capable of decoding the originals. Those times show the cost of a lower-resolution fallback. These preparations do not count toward original playback or the continuous feed.

| Platform | Source | Copy size | Prepare ms | Open ms | Frames | Stalls |
|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | avc-4320.mp4 | 854×480 | 2490 | 162 | 72 | 0 |
| Android API 36 (4 KiB) | hevc-4320.mp4 | 854×480 | 3639 | 62 | 72 | 0 |
| iOS 27.0 | avc-4320.mp4 | 854×480 | 2272 | 111 | 72 | 0 |
| iOS 27.0 | hevc-4320.mp4 | 854×480 | 3325 | 23 | 72 | 0 |
| Android API 36 (16 KiB) | avc-4320.mp4 | 854×480 | 2413 | 165 | 72 | 0 |
| Android API 36 (16 KiB) | hevc-4320.mp4 | 854×480 | 3398 | 60 | 72 | 0 |
| Android API 37 (16 KiB) | avc-4320.mp4 | 854×480 | 2610 | 165 | 72 | 0 |
| Android API 37 (16 KiB) | hevc-4320.mp4 | 854×480 | 4280 | 80 | 72 | 0 |
| iOS 27.2 | avc-4320.mp4 | 854×480 | 2331 | 139 | 72 | 0 |
| iOS 27.2 | hevc-4320.mp4 | 854×480 | 3442 | 31 | 72 | 0 |

The original-first run follows.

| Platform | Source | Route | Output | First ms | Frames | Drops |
|---|---|---|---|---|---|---|
| Android API 36 (4 KiB) | avc-4320.mp4 | Local copy | 854×480 | 2885 | 72 | 0 |
| Android API 36 (4 KiB) | hevc-4320.mp4 | Local copy | 854×480 | 3836 | 72 | 0 |
| iOS 27.0 | avc-4320.mp4 | Original | 7680×4320 | 327 | 65 | 7 |
| iOS 27.0 | hevc-4320.mp4 | Original | 7680×4320 | 114 | 72 | 0 |
| Android API 36 (16 KiB) | avc-4320.mp4 | Local copy | 854×480 | 2573 | 72 | 0 |
| Android API 36 (16 KiB) | hevc-4320.mp4 | Local copy | 854×480 | 3618 | 72 | 0 |
| Android API 37 (16 KiB) | avc-4320.mp4 | Local copy | 854×480 | 3136 | 72 | 0 |
| Android API 37 (16 KiB) | hevc-4320.mp4 | Local copy | 854×480 | 4039 | 72 | 0 |
| iOS 27.2 | avc-4320.mp4 | Original | 7680×4320 | 374 | 72 | 0 |
| iOS 27.2 | hevc-4320.mp4 | Original | 7680×4320 | 96 | 72 | 0 |

## Every fixture

Copy times include preparation plus startup. Remuxed and Encoded start after native rejection. Prepared means the test explicitly made a copy before selection. A dash means the original passed and required no copy.

### Android

| Source | Codec | Display | fps | Android API 36 (4 KiB) original | Android API 36 (4 KiB) copy | Android API 36 (16 KiB) original | Android API 36 (16 KiB) copy | Android API 37 (16 KiB) original | Android API 37 (16 KiB) copy |
|---|---|---|---|---|---|---|---|---|---|
| avc-144.mp4 | h264 | 256×144 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-240.mp4 | h264 | 426×240 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-360.mp4 | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-480.mp4 | h264 | 854×480 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-540.mp4 | h264 | 960×540 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-720.mp4 | h264 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-1080.mp4 | h264 | 1920×1080 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-1440.mp4 | h264 | 2560×1440 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-2160.mp4 | h264 | 3840×2160 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-4320.mp4 | h264 | 7680×4320 | 30 | Rejected (unsupported) | Prepared 854×480 · 2868 ms | Rejected (unsupported) | Prepared 854×480 · 2469 ms | Rejected (unsupported) | Prepared 854×480 · 2578 ms |
| avc-720-60.mp4 | h264 | 1280×720 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — | Smooth · 144 frames | — |
| avc-1080-60.mp4 | h264 | 1920×1080 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — | Smooth · 144 frames | — |
| avc-2160-60.mp4 | h264 | 3840×2160 | 60 | Rejected (unsupported) | Encoded 854×480 · 1857 ms | Rejected (unsupported) | Encoded 854×480 · 1375 ms | Rejected (unsupported) | Encoded 854×480 · 1364 ms |
| hevc-360.mp4 | hevc | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-720.mp4 | hevc | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-1080.mp4 | hevc | 1920×1080 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-1440.mp4 | hevc | 2560×1440 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-2160.mp4 | hevc | 3840×2160 | 30 | Smooth · 71 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-4320.mp4 | hevc | 7680×4320 | 30 | Rejected (unsupported) | Prepared 854×480 · 3971 ms | Rejected (unsupported) | Prepared 854×480 · 3504 ms | Rejected (unsupported) | Prepared 854×480 · 3677 ms |
| hevc-2160-60.mp4 | hevc | 3840×2160 | 60 | Rejected (unsupported) | Encoded 854×480 · 1720 ms | Rejected (unsupported) | Encoded 854×480 · 1573 ms | Rejected (unsupported) | Encoded 854×480 · 1714 ms |
| main10-pq-1080.mp4 | hevc | 1080×1920 | 30 | Rejected (unsupported) | Encoded 480×854 · 906 ms | Rejected (unsupported) | Encoded 480×854 · 814 ms | Rejected (unsupported) | Encoded 480×854 · 790 ms |
| main10-pq-2160.mp4 | hevc | 3840×2160 | 30 | Rejected (unsupported) | Encoded 854×480 · 2222 ms | Rejected (unsupported) | Encoded 854×480 · 2038 ms | Rejected (unsupported) | Encoded 854×480 · 2073 ms |
| avc-portrait.mp4 | h264 | 1080×1920 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| 120fps.mp4 | h264 | 1280×720 | 120 | Smooth · 145 frames | — | Smooth · 145 frames | — | Smooth · 145 frames | — |
| avc-mov.mov | h264 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-mkv.mkv | h264 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-ts.ts | h264 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| h263.3gp | h263 | 352×288 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| mpeg4.mp4 | mpeg4 | 640×480 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| mpeg4-avi.avi | mpeg4 | 640×480 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| mpeg2.ts | mpeg2 | 720×480 | 30 | Rejected (unsupported) | Encoded 720×480 · 346 ms | Rejected (unsupported) | Encoded 720×480 · 321 ms | Rejected (unsupported) | Encoded 720×480 · 281 ms |
| prores.mov | prores | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 677 ms | Rejected (unsupported) | Encoded 640×360 · 296 ms | Rejected (unsupported) | Encoded 640×360 · 280 ms |
| theora.ogv | theora | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 284 ms | Rejected (unsupported) | Encoded 640×360 · 260 ms | Rejected (unsupported) | Encoded 640×360 · 289 ms |
| vp8-360.webm | vp8 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| vp8-720.webm | vp8 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| vp8-1080.webm | vp8 | 1920×1080 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| vp8-2160.webm | vp8 | 3840×2160 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Rejected (unsupported) | Encoded 854×480 · 827 ms |
| vp9-360.webm | vp9 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| vp9-720.webm | vp9 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| vp9-1080.webm | vp9 | 1920×1080 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| vp9-2160.webm | vp9 | 3840×2160 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| av1-360.webm | av1 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| av1-720.webm | av1 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| av1-1080.webm | av1 | 1920×1080 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| av1-2160.webm | av1 | 3840×2160 | 30 | Rejected (unsupported) | Encoded 854×480 · 3177 ms | Rejected (unsupported) | Encoded 854×480 · 2887 ms | Rejected (unsupported) | Encoded 854×480 · 2923 ms |
| av1-mp4.mp4 | av1 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| vp9-mp4.mp4 | vp9 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| rotated.mp4 | h264 | 360×640 | 30 | Smooth · 90 frames | — | Smooth · 90 frames | — | Smooth · 90 frames | — |
| vertical-720.mp4 | h264 | 720×1280 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — | Smooth · 144 frames | — |
| vertical-2160.mov | hevc | 2160×3840 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| square-1080.mp4 | h264 | 1080×1080 | 25 | Smooth · 60 frames | — | Smooth · 60 frames | — | Smooth · 60 frames | — |
| ultrawide.mp4 | h264 | 1920×816 | 24 | Smooth · 60 frames | — | Smooth · 60 frames | — | Smooth · 60 frames | — |
| portrait-odd.mp4 | h264 | 361×641 | 30 | Rejected (unsupported) | Encoded 360×640 · 306 ms | Rejected (unsupported) | Encoded 360×640 · 267 ms | Rejected (unsupported) | Encoded 360×640 · 259 ms |
| high10.mp4 | h264 | 1280×720 | 30 | Rejected (unsupported) | Encoded 854×480 · 426 ms | Rejected (unsupported) | Encoded 854×480 · 362 ms | Rejected (unsupported) | Encoded 854×480 · 368 ms |
| high422.mp4 | h264 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 309 ms | Rejected (unsupported) | Encoded 640×360 · 279 ms | Rejected (unsupported) | Encoded 640×360 · 227 ms |
| hevc-hlg.mov | hevc | 720×1280 | 30 | Rejected (unsupported) | Encoded 480×854 · 582 ms | Rejected (unsupported) | Encoded 480×854 · 553 ms | Rejected (unsupported) | Encoded 480×854 · 524 ms |
| hevc-1080-60.mp4 | hevc | 1920×1080 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — | Smooth · 144 frames | — |
| 10bit-vp9.webm | vp9 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| 10bit-av1.mp4 | av1 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 354 ms | Rejected (unsupported) | Encoded 640×360 · 300 ms | Rejected (unsupported) | Encoded 640×360 · 322 ms |
| tail-index.mp4 | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| fragmented.mp4 | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| m4v.m4v | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| vfr.mp4 | h264 | 640×360 | 45 | Smooth · 108 frames | — | Smooth · 108 frames | — | Smooth · 108 frames | — |
| 15fps.mp4 | h264 | 320×240 | 15 | Smooth · 36 frames | — | Smooth · 36 frames | — | Smooth · 36 frames | — |
| avc-silent.mp4 | h264 | 720×1280 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-flv.flv | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| spark.flv | flv1 | 320×240 | 30 | Rejected (unsupported) | Encoded 320×240 · 235 ms | Rejected (unsupported) | Encoded 320×240 · 218 ms | Rejected (unsupported) | Encoded 320×240 · 202 ms |
| wmv.wmv | wmv2 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 311 ms | Rejected (unsupported) | Encoded 640×360 · 284 ms | Rejected (unsupported) | Encoded 640×360 · 265 ms |
| mjpeg.avi | mjpeg | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 254 ms | Rejected (unsupported) | Encoded 640×360 · 242 ms | Rejected (unsupported) | Encoded 640×360 · 335 ms |
| ffv1.mkv | ffv1 | 320×240 | 30 | Rejected (unsupported) | Encoded 320×240 · 239 ms | Rejected (unsupported) | Encoded 320×240 · 228 ms | Rejected (unsupported) | Encoded 320×240 · 308 ms |
| hevc-mkv.mkv | hevc | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-3gp.3gp | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| av1-webm-10bit.webm | av1 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 370 ms | Rejected (unsupported) | Encoded 640×360 · 320 ms | Rejected (unsupported) | Encoded 640×360 · 707 ms |
| vp9-pq.webm | vp9 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| main10-sdr.mp4 | hevc | 1920×1080 | 30 | Rejected (unsupported) | Encoded 854×480 · 796 ms | Rejected (unsupported) | Encoded 854×480 · 694 ms | Rejected (unsupported) | Encoded 854×480 · 738 ms |
| avc-vertical-2160.mp4 | h264 | 2160×3840 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-120fps.mp4 | hevc | 1280×720 | 120 | Smooth · 145 frames | — | Smooth · 145 frames | — | Smooth · 145 frames | — |
| avc-bframes.mp4 | h264 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| anamorphic.mp4 | h264 | 640×480 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — | Smooth · 72 frames | — |
| mpeg-ps.mpg | mpeg2 | 720×480 | 30 | Rejected (unsupported) | Encoded 720×480 · 413 ms | Rejected (unsupported) | Encoded 720×480 · 283 ms | Rejected (unsupported) | Encoded 720×480 · 271 ms |

### iOS

| Source | Codec | Display | fps | iOS 27.0 original | iOS 27.0 copy | iOS 27.2 original | iOS 27.2 copy |
|---|---|---|---|---|---|---|---|
| avc-144.mp4 | h264 | 256×144 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-240.mp4 | h264 | 426×240 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-360.mp4 | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-480.mp4 | h264 | 854×480 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-540.mp4 | h264 | 960×540 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-720.mp4 | h264 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-1080.mp4 | h264 | 1920×1080 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-1440.mp4 | h264 | 2560×1440 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-2160.mp4 | h264 | 3840×2160 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-4320.mp4 | h264 | 7680×4320 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-720-60.mp4 | h264 | 1280×720 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — |
| avc-1080-60.mp4 | h264 | 1920×1080 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — |
| avc-2160-60.mp4 | h264 | 3840×2160 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — |
| hevc-360.mp4 | hevc | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-720.mp4 | hevc | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-1080.mp4 | hevc | 1920×1080 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-1440.mp4 | hevc | 2560×1440 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-2160.mp4 | hevc | 3840×2160 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-4320.mp4 | hevc | 7680×4320 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-2160-60.mp4 | hevc | 3840×2160 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — |
| main10-pq-1080.mp4 | hevc | 1080×1920 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| main10-pq-2160.mp4 | hevc | 3840×2160 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-portrait.mp4 | h264 | 1080×1920 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| 120fps.mp4 | h264 | 1280×720 | 120 | Smooth · 144 frames | — | Smooth · 145 frames | — |
| avc-mov.mov | h264 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-mkv.mkv | h264 | 1280×720 | 30 | Rejected (unsupported) | Remuxed 1280×720 · 238 ms | Rejected (unsupported) | Remuxed 1280×720 · 236 ms |
| avc-ts.ts | h264 | 1280×720 | 30 | Rejected (unsupported) | Remuxed 1280×720 · 210 ms | Rejected (unsupported) | Remuxed 1280×720 · 197 ms |
| h263.3gp | h263 | 352×288 | 30 | Rejected (unsupported) | Encoded 352×288 · 135 ms | Rejected (unsupported) | Encoded 352×288 · 115 ms |
| mpeg4.mp4 | mpeg4 | 640×480 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| mpeg4-avi.avi | mpeg4 | 640×480 | 30 | Rejected (unsupported) | Encoded 640×480 · 172 ms | Rejected (unsupported) | Encoded 640×480 · 186 ms |
| mpeg2.ts | mpeg2 | 720×480 | 30 | Rejected (unsupported) | Encoded 720×480 · 297 ms | Rejected (unsupported) | Encoded 720×480 · 296 ms |
| prores.mov | prores | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 213 ms | Rejected (unsupported) | Encoded 640×360 · 213 ms |
| theora.ogv | theora | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 148 ms | Rejected (unsupported) | Encoded 640×360 · 163 ms |
| vp8-360.webm | vp8 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 181 ms | Rejected (unsupported) | Encoded 640×360 · 180 ms |
| vp8-720.webm | vp8 | 1280×720 | 30 | Rejected (unsupported) | Encoded 854×480 · 216 ms | Rejected (unsupported) | Encoded 854×480 · 245 ms |
| vp8-1080.webm | vp8 | 1920×1080 | 30 | Rejected (unsupported) | Encoded 854×480 · 347 ms | Rejected (unsupported) | Encoded 854×480 · 330 ms |
| vp8-2160.webm | vp8 | 3840×2160 | 30 | Rejected (unsupported) | Encoded 854×480 · 664 ms | Rejected (unsupported) | Encoded 854×480 · 647 ms |
| vp9-360.webm | vp9 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 201 ms | Rejected (unsupported) | Encoded 640×360 · 196 ms |
| vp9-720.webm | vp9 | 1280×720 | 30 | Rejected (unsupported) | Encoded 854×480 · 338 ms | Rejected (unsupported) | Encoded 854×480 · 314 ms |
| vp9-1080.webm | vp9 | 1920×1080 | 30 | Rejected (unsupported) | Encoded 854×480 · 464 ms | Rejected (unsupported) | Encoded 854×480 · 492 ms |
| vp9-2160.webm | vp9 | 3840×2160 | 30 | Rejected (unsupported) | Encoded 854×480 · 1264 ms | Rejected (unsupported) | Encoded 854×480 · 1246 ms |
| av1-360.webm | av1 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 247 ms | Rejected (unsupported) | Encoded 640×360 · 246 ms |
| av1-720.webm | av1 | 1280×720 | 30 | Rejected (unsupported) | Encoded 854×480 · 531 ms | Rejected (unsupported) | Encoded 854×480 · 530 ms |
| av1-1080.webm | av1 | 1920×1080 | 30 | Rejected (unsupported) | Encoded 854×480 · 930 ms | Rejected (unsupported) | Encoded 854×480 · 913 ms |
| av1-2160.webm | av1 | 3840×2160 | 30 | Rejected (unsupported) | Encoded 854×480 · 2880 ms | Rejected (unsupported) | Encoded 854×480 · 2813 ms |
| av1-mp4.mp4 | av1 | 1280×720 | 30 | Rejected (unsupported) | Encoded 854×480 · 530 ms | Rejected (unsupported) | Encoded 854×480 · 514 ms |
| vp9-mp4.mp4 | vp9 | 1280×720 | 30 | Rejected (unsupported) | Encoded 854×480 · 314 ms | Rejected (unsupported) | Encoded 854×480 · 313 ms |
| rotated.mp4 | h264 | 360×640 | 30 | Smooth · 90 frames | — | Smooth · 90 frames | — |
| vertical-720.mp4 | h264 | 720×1280 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — |
| vertical-2160.mov | hevc | 2160×3840 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| square-1080.mp4 | h264 | 1080×1080 | 25 | Smooth · 60 frames | — | Smooth · 60 frames | — |
| ultrawide.mp4 | h264 | 1920×816 | 24 | Smooth · 60 frames | — | Smooth · 60 frames | — |
| portrait-odd.mp4 | h264 | 361×641 | 30 | Rejected (rendering) | Encoded 360×640 · 897 ms | Rejected (rendering) | Encoded 360×640 · 880 ms |
| high10.mp4 | h264 | 1280×720 | 30 | Rejected (rendering) | Encoded 854×480 · 997 ms | Rejected (rendering) | Encoded 854×480 · 983 ms |
| high422.mp4 | h264 | 640×360 | 30 | Rejected (rendering) | Encoded 640×360 · 901 ms | Rejected (rendering) | Encoded 640×360 · 897 ms |
| hevc-hlg.mov | hevc | 720×1280 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-1080-60.mp4 | hevc | 1920×1080 | 60 | Smooth · 144 frames | — | Smooth · 144 frames | — |
| 10bit-vp9.webm | vp9 | 1280×720 | 30 | Rejected (unsupported) | Encoded 854×480 · 347 ms | Rejected (unsupported) | Encoded 854×480 · 347 ms |
| 10bit-av1.mp4 | av1 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 248 ms | Rejected (unsupported) | Encoded 640×360 · 247 ms |
| tail-index.mp4 | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| fragmented.mp4 | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| m4v.m4v | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| vfr.mp4 | h264 | 640×360 | 45 | Smooth · 108 frames | — | Smooth · 108 frames | — |
| 15fps.mp4 | h264 | 320×240 | 15 | Smooth · 36 frames | — | Smooth · 36 frames | — |
| avc-silent.mp4 | h264 | 720×1280 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-flv.flv | h264 | 640×360 | 30 | Rejected (unsupported) | Remuxed 640×360 · 164 ms | Rejected (unsupported) | Remuxed 640×360 · 163 ms |
| spark.flv | flv1 | 320×240 | 30 | Rejected (unsupported) | Encoded 320×240 · 247 ms | Rejected (unsupported) | Encoded 320×240 · 230 ms |
| wmv.wmv | wmv2 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 264 ms | Rejected (unsupported) | Encoded 640×360 · 247 ms |
| mjpeg.avi | mjpeg | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| ffv1.mkv | ffv1 | 320×240 | 30 | Rejected (unsupported) | Encoded 320×240 · 147 ms | Rejected (unsupported) | Encoded 320×240 · 116 ms |
| hevc-mkv.mkv | hevc | 640×360 | 30 | Rejected (unsupported) | Remuxed 640×360 · 130 ms | Rejected (unsupported) | Remuxed 640×360 · 139 ms |
| avc-3gp.3gp | h264 | 640×360 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| av1-webm-10bit.webm | av1 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 248 ms | Rejected (unsupported) | Encoded 640×360 · 215 ms |
| vp9-pq.webm | vp9 | 640×360 | 30 | Rejected (unsupported) | Encoded 640×360 · 231 ms | Rejected (unsupported) | Encoded 640×360 · 239 ms |
| main10-sdr.mp4 | hevc | 1920×1080 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| avc-vertical-2160.mp4 | h264 | 2160×3840 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| hevc-120fps.mp4 | hevc | 1280×720 | 120 | Smooth · 130 frames | — | Smooth · 144 frames | — |
| avc-bframes.mp4 | h264 | 1280×720 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| anamorphic.mp4 | h264 | 640×480 | 30 | Smooth · 72 frames | — | Smooth · 72 frames | — |
| mpeg-ps.mpg | mpeg2 | 720×480 | 30 | Rejected (unsupported) | Encoded 720×480 · 164 ms | Rejected (unsupported) | Encoded 720×480 · 148 ms |


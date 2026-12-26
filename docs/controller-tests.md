# Playback controller checks

The example uses the same public Flutter API as a consuming application. Its buttons, menu, caption text, timeline and gestures are Flutter widgets. The [test guide](../example/README.md#test-the-controller) covers the fixtures, commands and Home actions. Only Android emulators and iOS simulators were used.

This report records the controller test runs before the later [4K and local movie checks](local-movies.md) and [progressive network tests](../example/README.md#check-progressive-network-recovery). Test counts, routes and timings below belong to those controller runs.

The verification set contains 126 passing integration cases across 43 runs, including deliberate repeats. It covers two Android API 36 emulator configurations, an iPhone simulator and an iPad simulator. The six extended mixed runs together checked 960 landings from 7,680 rapid requests, plus 960 individual H.264 and HEVC switches. No landing showed the wrong clip. Earlier failures and the changes they prompted are described below.

Static analysis and Android lint passed. The local suites passed 62 core Flutter tests, 10 example tests, 7 adapter tests, 12 Kotlin tests, 14 native iOS tests and 20 Python harness tests. The normal example also launched outside the test runner on both platforms. The iOS simulator build needs the [default local signing step](../example/README.md#set-up-the-workspace) for its optional adapter frameworks.

## Virtual-device results

| Target | Controller tests | System tests | PiP result | Time hidden | Playback advance |
|---|---:|---:|---|---:|---:|
| Android API 36, two cores, 4 KiB pages | 7/7 | 3/3 | Entered and exited | 2,028 ms | 2,272 ms |
| iPhone 18 Pro, iOS 27.0 | 7/7 | 3/3 | Unavailable and safely declined | 4,551 ms | 5,196 ms |
| iPad Pro 11-inch (M5), iOS 27.2 | 7/7 | 3/3 | Entered and exited | 4,376 ms | 5,333 ms |

The Home cycle compares the last position available at the app pause event with a new frame after return. The test deducts the foreground wait for that frame. The last position at pause can predate the transition, so the result measures continuity and can exceed the time hidden.

An earlier iPad test read the cached position immediately on resume and failed. In the first instrumented repeat, the cached value showed only 1,167 ms of progress. A fresh picture arrived 57 ms later with a playback position of 8,954 ms, up from 3,085 ms at pause. Three consecutive iPad repeats and the final run above passed the original thresholds after excluding the wait for a fresh picture.

A second Flutter host depended only on the core plugin. It had no local compatibility adapter, media playback service or PiP declarations. On both the Android emulator and the iPhone simulator, background audio and PiP entry returned false. Video kept advancing, a paused seek replayed on the same texture, and Next started the second original with one slot. Android reported PiP capability on this guest even with the host opted out, so the app must also check the entry result.

With system playback off, the Android and iPhone tests released the native slots on Home twice. Each restored a playing clip and a paused clip. The first picture after restoring the paused seek was blue at 1.3 seconds.

When a drag reversed before the next page settled, all three guests reused the same paused picture at exactly 2.3 seconds. The controller reported that picture after 4 ms on Android, 1 ms on iPhone and 4 ms on iPad. This measured a retained picture with one playback slot and `resumeOnReturn` enabled. Once the player had loaded another clip, all three guests restored the saved position through a new decode.

### Two-player behavior

The [standby suite](../example/integration_test/warm_pool_test.dart) required a second slot on a separate Android API 36 emulator with four cores, 6 GiB configured RAM and 16 KiB pages. Both the outgoing red frame and the incoming blue frame were visible during a drag. All four tests passed.

| Action | Count | Median | 95th percentile | Maximum |
|---|---:|---:|---:|---:|
| Reverse to a retained picture | 100 | 3 ms | 6 ms | 18 ms |
| Advance to an already prepared picture | 30 | 3 ms | 8 ms | 11 ms |

These switches reused two textures. Preparing each forward picture took a separate median of 249 ms and a 95th percentile of 343 ms. A user swiping before that work finishes can wait longer. With position memory on, a quick reversal returned to the retained picture at 750 ms. When the pool later offered the opening frame of the same clip on another texture, the controller decoded the saved position at 750 ms instead.

An earlier pause test timed out because Media3 had skipped a preload owned by a parked player. Releasing that player now lets the pool resubmit the preload window. Both native pools also re-enable standby preparation when replaying a clip after it ended. The [iOS native test](../example/ios/RunnerTests/RunnerTests.swift) exercises this with real AVPlayers, Flutter textures and simulated resource headroom. It includes 100 reversals, a preview while paused, replay and a pressure-triggered return to one player.

The larger emulator also passed all seven controller tests, all four mixed tests and the same-size picture test. All 24 red/blue reversals reused a retained frame. None of 32 interrupted starts showed a stale picture. The mixed run allowed two playback slots, with zero wrong clips in 160 rapid landings and a 95th percentile of 144 ms. Forcing one slot for 160 alternating H.264 and HEVC originals gave a 78 ms median and a 103 ms 95th percentile.

Two additional 1,000-selection runs used the adaptive policy with audio enabled. The continuous run reused 13 prepared pictures and measured 53 ms median and 75 ms at the 95th percentile. Switching as soon as compressed preloading completed reused 738 prepared pictures, with a 9 ms median and 58 ms at the 95th percentile. Both runs selected all 667 expected audio tracks and finished without retries or a third slot. Audio was pending at the first picture check twice in the continuous run and 324 times in the preloaded run. A muted standby can show its retained frame before audio is selected.

An instrumented repeat measured the gap from the first picture notification to the selected audio track. On the larger Android guest, the 95th percentile was 23 ms and the maximum was 54 ms across 667 clips with audio. This repeat used `--suite preload-race --audio-track`, reused 764 prepared pictures in 1,000 switches and had zero retries. On the iPhone simulator, `--suite preloaded --audio-track` used one slot and 100 preloaded switches. All 67 clips with audio already reported the selected track at the first picture. These are controller notifications. Audible output was outside this test.

### Recovery and sustained playback

Both platforms passed the 11 feed checks and three [recovery tests](../example/integration_test/recovery_test.dart). The local test server withheld HTTP headers, then released them after the first timeout. Both players started on the second attempt. When the server interrupted an MP4 midstream, the first recovered position matched the last visible position at 1,917 ms on Android and 1,902 ms on iOS. A separate video with a frozen picture and advancing audio failed after one retry on both targets. Each pool released every slot and played the next clip on its first attempt.

| Test with audio enabled | Android API 36 | iPhone simulator |
|---|---:|---:|
| Continuous forward and backward selections | 1,000 | 1,000 |
| Continuous first-frame median / 95th percentile | 49 / 72 ms | 36 / 71 ms |
| Selections immediately after preload completion | 1,000 | 1,000 |
| Preloaded first-frame median / 95th percentile | 47 / 65 ms | 65 / 86 ms |
| Peak playback slots / retries in either run | 1 / 0 | 1 / 0 |
| Mixed feed visits on originals | 14 | 12 |
| Mixed feed visits on compatibility copies | 2 | 4 |
| Deliberate broken-input rejections | 2 | 2 |
| Wrong clips per 1,280 rapid selections and 160 landings | 0 | 0 |

The endurance timing starts when a selection is committed and ends when a native frame becomes available. It excludes dragging, preload wait, physical screen scanout and network fetches. Two of the three repeating clips have audio. The tests used `--suite endurance --audio-track` and `--suite preload-race --audio-track`. Every run in the table counted 667 audio selections.

The second run reversed direction every 30 selections and switched as soon as the destination preload completed, while other callbacks could still be pending. All 1,000 selections on each target reused a preload. Neither guest kept a decoded standby during this test. Compressed preloading still requires decoding when the page becomes active.

The test sampled app resident memory every 50 selections. The early and late values are medians of the first and last five samples. These include the Flutter debug host, caches and native playback. They do not measure decoder memory in isolation or establish that prolonged use is leak-free.

| Target and run | Early MiB | Late MiB | Peak sample MiB |
|---|---:|---:|---:|
| Android, continuous | 359.1 | 374.5 | 378.1 |
| Android, after preload | 359.2 | 378.7 | 380.8 |
| Larger Android, continuous | 403.3 | 413.5 | 415.5 |
| Larger Android, after preload | 408.8 | 421.7 | 426.1 |
| iPhone, continuous | 368.0 | 375.2 | 378.8 |
| iPhone, after preload | 413.9 | 357.5 | 414.8 |

An earlier Android endurance run stalled before the opening picture at selection 478. While testing rapid changes between codecs, one run reported a 1,080-pixel width for a 640-pixel clip. Another stayed in preparation for ten seconds before metadata arrived.

Android now checks that the first-frame callback belongs to a period in the current timeline. During decoder startup the pool keeps only the latest replacement. The next control can start the selected clip immediately. The local watchdog covers a stalled native opening even before duration is known. It allows one early retry after four seconds without progress. The stress test still fails any landing that needs a retry.

Two later Android runs stopped at selection 446 with audio and selection 85 on a silent clip. A fresh player also stalled. The Android crash buffer stayed empty, but `init` reported that the Goldfish video codec service died from signal 31 during teardown in both cases. The test runner now checks both logs. Changing software AAC queueing alone did not prevent the second failure. The player keeps Media3's default audio queueing.

The failed 85-selection run logged 87 H.264 decoder allocations including the opening clip and the retry. With [bounded adaptive decoder sizing](../android/src/main/kotlin/dev/nativevideo/flutter_native_video_player/CodecAdmission.kt), the emulator logged one H.264 allocation in each of the next two 1,000-selection runs. Both kept the original 270 × 480, 640 × 360 and 400 × 400 resolutions and completed without a retry or a new crash signal. The logs establish the reduction in decoder allocations. They do not establish the precise cause of the service failure.

An isolated Android test host simulated a slow release by blocking the playback thread for 850 ms just before releasing the first player. Only the test copy contained that delay. After Media3 reported a release timeout, the next clip played through `c2.android.avc.decoder`. After 31 seconds, a third clip again used `c2.goldfish.h264.decoder`, the first decoder. All three originals played at 270 × 480 with audio, one slot and one attempt each. The test verifies the 30-second exclusion and return to the preferred decoder. A real driver failure may leave no working decoder.

### Preloading over HTTP

The [loopback test](../example/integration_test/latency_test.dart) delayed every HTTP response by 300 ms and used one playback slot. Each target played 20 pairs of cold and preloaded clips with audio. No extra request reached the server after any preloaded clip was selected. The preload time is the work done while the current clip was playing. A swipe before that work finishes can take longer.

| Target | Median preload time | Cold start median / p95 | After preload median / p95 | Cold requests |
|---|---:|---:|---:|---:|
| Android API 36 | 350 ms | 368 / 382 ms | 54 / 77 ms | 20 |
| iPhone simulator | 550 ms | 662 / 668 ms | 80 / 88 ms | 40 |

### Rapid selection and Flutter timing

Each [mixed test](../example/integration_test/mixed_test.dart) starts with 18 Flutter drags and verifies controls on an original 1080p HEVC file. With `--mixed-waves 160`, it then sends 160 alternating bursts of eight selections spaced 12–48 ms apart. The pool can skip superseded requests. Every reported frame must match the selected ID and aspect ratio. Original frames must also match both display dimensions.

An earlier Android run stalled after 120 confirmed landings. The log showed 473 Goldfish video decoder allocations and a codec service death during teardown. Waiting 64 ms when a first picture was still pending cut that count to 383, 367 and 345 in three complete runs. A fourth run stalled after 120 confirmed landings and 289 Goldfish allocations. It had opened AVC, VP9 and HEVC decoders within 125 ms. A replacement software decoder was configured after a release timeout but never produced a picture. The runner rejected this result.

The [Android policy](../android/src/main/kotlin/dev/nativevideo/flutter_native_video_player/PlaybackPolicy.kt) now checks how recently a decoder was initialized, even if its first picture has arrived. The pool keeps the latest request through 80 ms of quiet and bounds the wait at 450 ms per burst. An overlapping request extends protection to the next half second. Playback controls can end the wait immediately.

The same Android checks now logged 15, 20, 15 and 15 Goldfish video decoder allocations. Across 5,120 rapid requests, all 640 Android landings reached moving playback on the first attempt. No new crash signal appeared. The guard increased median time from final selection to first frame by 17–18 ms compared with the three earlier complete runs. Each run used one playback slot.

| Target and run | Median first frame | 95th percentile | Slowest landing | Flutter build p95 | Flutter raster p95 |
|---|---:|---:|---:|---:|---:|
| Android, first | 135 ms | 164 ms | 195 ms | 26.55 ms | 10.21 ms |
| Android, second | 135 ms | 158 ms | 170 ms | 18.12 ms | 7.37 ms |
| Android, third | 134 ms | 164 ms | 199 ms | 16.61 ms | 3.70 ms |
| Android, fourth | 134 ms | 164 ms | 199 ms | 18.50 ms | 9.55 ms |
| iPhone | 32 ms | 66 ms | 82 ms | 7.87 ms | 3.16 ms |

The first three measurements cover each burst's final selection to first native frame. Build and raster times come from the separate Flutter drag portion in debug mode. The example reuses the slider and unchanged buttons across updates. Host load and decoder work can also change this timing. Some builds still exceeded 16.7 ms, the frame interval at 60 Hz. These tests cannot establish a steady physical display rate.

### Switching codecs with Next and Previous

The [mixed suite](../example/integration_test/mixed_test.dart) finishes by alternating between 360p H.264 and 1080p HEVC originals with the adapter disabled. Every switch must show moving video, the correct dimensions and a selected audio track on its first attempt. Each of the four Android repeats made 160 switches with one texture and one slot. The log showed 161 hardware video decoder allocations per repeat including the initial clip. Median time to first frame ranged from 78 to 81 ms and the 95th percentile from 107 to 115 ms.

The iPhone simulator also completed 160 alternating switches on one texture and one slot. Its median was 81 ms, the 95th percentile was 88 ms and the maximum was 98 ms. The separate rapid test landed on the correct video all 160 times on its first attempt.

The [same-size picture test](../example/integration_test/pixels_test.dart) reads the first reported Flutter texture after each switch. Its red, blue and black files are all 320 × 320. Each target reused a single texture across 24 reversals and 32 interrupted starts. The expected red or blue channel exceeded 180 on every landing. An intentionally black video then advanced for six seconds on the first attempt, with 183 reported frames on Android and 181 on iOS.

## Format regression with the controller

### Native playback without the adapter

The `--suite originals --label reused` run used one playback slot and no local compatibility adapter. The 80 fixtures covered 14 video codecs and 21 distinct source sizes. No original was counted as smooth unless it played to the end at its expected dimensions and met the timing, audio and frame checks.

| Target | Smooth originals | Unsupported | No usable picture after retry | Played below threshold |
|---|---:|---:|---:|---:|
| Android API 36, two cores | 58 | 22 | 0 | 0 |
| iPhone 18 Pro simulator | 46 | 31 | 3 | 0 |

The three iOS rendering failures were the odd-sized portrait, High 10 and High 4:2:2 AVC samples. All 22 Android and 34 iOS failures ended with a typed error and zero playback slots. Both targets played the known-good recovery video after the matrix.

### Original-first playback with local compatibility

Both targets ran the [80-clip adaptive suite](../example/README.md) with the optional compatibility adapter, audio enabled and one controller per feed. The tests used `--suite adaptive --allow-8k --label reused`. The lab flag raises the local preparation budget for 8K. The production default remains 4,096 × 2,304 pixels by area.

The [per-file results](controller-results.csv) include codec, source and playback dimensions, playback path, frame counts, startup time and the independent texture samples. The `originalOnly` columns preserve the outcome of the first run. The [report checks](../tool/playback_report.py) require a matching target and source hash across all three runs. The adaptive and texture runs must also agree on playback path and displayed size.

| Target | Original | Video repackaged into MP4 | Locally re-encoded copy | Rejected | Met timing and frame thresholds |
|---|---:|---:|---:|---:|---:|
| Android API 36, two cores | 58 | 0 | 22 | 0 | 80/80 |
| iPhone 18 Pro simulator | 46 | 4 | 30 | 0 | 80/80 |

Both runs stayed at one playback slot, recorded zero rebuffering events after startup and played a known-good clip after the matrix. Each clip had to reach the end, deliver at least 90% of its expected frames up to 60 fps, match the expected audio selection and pass [timing and geometry checks](../example/integration_test/format_matrix_test.dart). Conversion time can delay the first picture. Re-encoded copies were evaluated at their output resolution and 30 fps.

Originals reached the first frame in a median of 90 ms on Android and 47 ms on iOS. The iPhone simulator kept the video streams from H.264 in MKV, TS and FLV, and HEVC in MKV, by repackaging them into MP4. Their median time to first frame was 166.5 ms. For local re-encodes, the median was 350.5 ms on Android and 267 ms on iOS. The slowest starts were 3,805 ms for 8K HEVC on Android and 2,764 ms for 4K AV1 on iOS.

The iPhone simulator delivered 105 of the expected 108 frames on the variable-rate clip. Its timestamp counter flagged nine gaps there and one on a fragmented clip that delivered all 72 expected frames. A timestamp gap does not always indicate a missing picture. Android reported zero dropped frames for the tested playback paths. The two 120 fps inputs use a 60 fps display target. Both guests delivered 145 pictures per 120 fps file.

For the H.264 and HEVC fixtures, both targets played the original 4K 30 fps clips. The Android guest used 854 × 480 copies for both 4K 60 fps and both 8K clips. The iPhone simulator played all four originals, delivering 144 frames per 4K 60 fps clip and 72 per 8K clip. These measurements apply to the supplied files on these virtual targets.

The largest app resident-memory sample was 438.5 MiB for 4K HEVC on Android and 954.2 MiB for 8K HEVC on the iPhone simulator. The simulator can draw on host memory. A physical device can refuse a large picture when memory headroom is low.

The independent [rendered-picture check](../example/integration_test/output_test.dart) ran with `--suite output --allow-8k --label reused`. It sampled each Flutter texture twice, at least 600 ms apart in video time. Each pair had to keep the same playback attempt, texture, dimensions and source choice. All 80 clips on each target showed motion and the expected orientation. Both targets matched at least 45 of the 54 color samples in every picture. The smallest observed change was 468 pixels on Android and 728 on iOS. A paused replacement stayed blue at zero after leaving a large clip, including a pending 8K start on iOS.

## What was exercised

| Check | Required result |
|---|---|
| Transport | Play, pause, replay, stop, runtime looping, clamped repeated jumps, restored volume, rate changes and temporary 2× playback work across clip changes. Pause and seek during a burst must land on a blue frame at 1.3 seconds. Stop during another burst must leave no texture. Opening the same clip again while paused must show red at zero. |
| Swipe back | A canceled drag at 2.3 seconds keeps the paused position and texture on the single-player policy. After committing another clip on that policy, returning restores the position on a fresh decode. |
| Frames | A 10 fps AVC clip is red at 900 ms, blue at 1,000 ms and red again after stepping back. The test reads the center pixel of the Flutter surface. Silent reverse crosses the same cut, stops at zero and can return to forward playback. |
| Preview | Local and HTTP thumbnails decode as bounded JPEGs with the expected color. A burst of 20 requests keeps only the latest result. A superseded or trimmed preview returns null. On Android the two later HTTP previews add no requests to the loopback origin. |
| Flutter gesture | A drag shows a preview while paused. Releasing commits the seek and resumes playback. A stale slider gesture cannot pause, seek or restart another clip. Next and Previous move the Flutter pager and select the matching texture. |
| Tracks | Select Spanish while muted, keep it selected on unmute, receive Spanish and English text cues, turn captions off and reject stale track handles after navigation. |
| Quality | Switch to a named file at a paused position, return to the original and recover from an intentionally broken rendition. Exercise two HLS variants and Auto. Android verifies both decoded heights. AVPlayer verifies the requested ceiling. |
| Resource pressure | Interrupt reverse with 80 page changes. Check the landing color, trim an in-flight preview, then confirm the next clip plays on the first attempt. The single-player policy permits at most one playback slot. |
| System controls | Exercise actual PiP entry and exit when available. Disable an in-flight audio request, then pause during five consecutive background-audio starts, mute, play to completion and change clips. Press Home with audio enabled. Check time against elapsed background time, new video frames after returning, and a single playback attempt. |

## Follow-up on local captions

Changing audio while paused on iOS could suppress the current line of text until the next subtitle began. A seek within the same line could also clear Flutter's text without triggering a replacement. The local text selection now refreshes on selection and after the current player's confirmed seek. The refresh skips remote assets and HLS.

In two additional controller runs, all seven cases passed on both the 16 KiB Android API 36 emulator and the iPadOS 27.2 simulator. The track case checks the Spanish cue at 800 ms, the same cue after seeking back to 500 ms, English at 1 second, an empty gap at 4.5 seconds and the next English cue at 5.5 seconds. It then disables text and rejects stale track handles. These runs are separate from the earlier totals.

## Interpretation

- The tests use generated media, including two distinct audio tones. Audio selection is verified through the native track state and background playback clock. No physical speaker, headphone or Bluetooth output was measured.
- The iPhone simulator reported PiP unavailable. The rejection path kept the current clip playing. The iPad simulator exercised AVKit PiP.
- The Android cancellation check reproduces a service-start race found during development. Each foreground start now posts its media notification before a matching stop request can take effect. An old stop cannot end a newer session.
- The native iOS standby test supplies resource values to the admission policy while using real AVPlayers and textures. The normal simulator and the constrained Android guest can decline the second slot.
- Slot counts describe the playback pool. A short-lived platform image extractor can use codec resources while generating a preview. A preview may be declined under pressure or for a large picture. No preview is required for seeking.
- Successful playback, a compatibility copy and safe rejection are separate outcomes. These checks cannot establish universal decoder support, physical-device performance or guaranteed swipe latency. See the [format measurements](playback-results.md) for the separate video matrix and its thresholds.

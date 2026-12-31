# Reproduce the playback tests

The example is a vertical Flutter pager. It starts muted and remembers the last position of recently viewed clips. Tap to play or pause, double tap the left or right half to jump two seconds and hold for temporary 2× playback. Drag the timeline to preview a seek. Previous and Next move the pager. The settings button opens replay, frame stepping, reverse, stop, speed, volume, loop and the available track and system controls.

The fourth clip has two audio tracks, English and Spanish captions, a 90p rendition and a red-to-blue cut at one second. The other clips repeat portrait, landscape and square patterns under different IDs. The footer shows the selected page, display dimensions, selection-to-frame time and native player count. See [controller behavior and platform configuration](../README.md#control-playback-from-flutter).

All commands below start at the repository root. Set `EMULATOR` to the serial of a running Android emulator, for example `emulator-5580`, and `SIMULATOR` to the UUID of a booted iOS simulator from `xcrun simctl list devices booted`. Run only the commands for your selected virtual target. The measurement runners refuse physical-device identifiers and do not auto-select a target.

## Set up the workspace

Keep the checkout directory named `flutter_native_video_player`. The example’s Xcode project uses that identity for the local Swift package. On a fresh checkout, the first Android build generates the Gradle wrapper used by the Kotlin tests.

```sh
fvm install
fvm flutter pub get
(cd packages/feed_video_compat && fvm flutter pub get)
(cd example && fvm flutter pub get)
fvm flutter analyze --no-pub
fvm flutter test --no-pub
(cd example && fvm flutter test --no-pub)
(cd packages/feed_video_compat && fvm flutter analyze --no-pub)
(cd packages/feed_video_compat && fvm flutter test --no-pub)
python3 -B -m unittest discover -s tool -p 'test_*.py'
if [ ! -x example/android/gradlew ]; then
  (cd example && fvm flutter build apk --debug --no-pub)
fi
(cd example/android && ./gradlew :flutter_native_video_player:testDebugUnitTest)
```

Use an Android SDK with API 36 and Java 17 or later. The example uses Xcode on macOS with Swift Package Manager and an iOS simulator. Native XCTest cases are in [example/ios/RunnerTests](ios/RunnerTests). The normal demo uses the core plugin. Integration tests also exercise the optional adapter.

```sh
(cd example && fvm flutter run --no-pub -d "$EMULATOR")
(cd example && fvm flutter run --no-pub -d "$SIMULATOR")
```

For a standalone simulator app, use `(cd example && fvm flutter build ios --simulator --debug --no-pub --target lib/main.dart)`. Keep Xcode's default local simulator signing. On the iOS 27 simulator, adding `--no-codesign` to the build left the adapter's embedded FFmpeg frameworks unsigned. The build succeeded but the dynamic loader refused to launch the example. The core plugin has no FFmpeg dependency.

## Generate synthetic media

The small demonstration assets, malformed input, audio-only file, HLS segment and shared DASH/HLS fragments are provided. The optional matrix takes about 250 MiB under `build/fixtures`. The runner temporarily links the selected cases into the example for matrix tests. Normal example builds and plugin consumers do not include those files.

Use an FFmpeg build with x264, x265, libaom, libvpx, Theora, Vorbis, Opus and MP3 encoders. The recorded run used the following isolated installation.

```sh
python3 -m pip install --only-binary=:all: --no-deps --target build/fixture_tools imageio-ffmpeg==0.6.0
FFMPEG=$(python3 -c 'import sys; sys.path.insert(0, "build/fixture_tools"); import imageio_ffmpeg; print(imageio_ffmpeg.get_ffmpeg_exe())')
python3 tool/generate_fixtures.py --matrix --ffmpeg "$FFMPEG"
```

With an equivalent FFmpeg on PATH, set `FFMPEG=ffmpeg` and run `python3 tool/generate_fixtures.py --matrix`. The generator uses animated test patterns and a quiet sine wave. No user media or backend is required.

For the four 10-bit PQ and HLG patterns, the generator sets BT.2020 and transfer characteristics after pixel conversion, then checks the first decoded picture with FFmpeg. These are tests of playback with HDR metadata. They do not establish display brightness, tone mapping or HDR color accuracy. The runner checks the SHA-256 of each generated file against the manifest before the matrix runs. The report also compares the logged input IDs against that manifest. If the inputs change, rerun the affected matrices and output checks before rebuilding the report.

## Check progressive network recovery

The `feed` suite checks that a compatible AVC clip still plays and seeks natively with `rangeOrigins` enabled. To exercise [software recovery](../packages/feed_video_compat/README.md#progressive-network-playback), set `VIDEO` to a regular, non-symlink `.mp4`, `.mov` or `.m4v` file with a simple filename, visible motion and one audio track. Choose a clip long enough to span several two-second sections and large enough that playback starts before the server sends the entire file. Android must reject the original and play a reduced-quality stream. An iOS simulator may play the original directly.

```sh
python3 -B tool/test_range_playback.py android "$EMULATOR" "$VIDEO" --mib-per-second 4
python3 -B tool/test_range_playback.py ios "$SIMULATOR" "$VIDEO" --mib-per-second 4
```

The [runner](../tool/test_range_playback.py) serves one file on loopback. Android uses a temporary reverse port on the named emulator. The default run checks first-frame bytes, visible motion, audio selection, natural completion, rebuffering, a seek to 72% and release on a swipe. Android also checks cancellation and expects `FeedFailure.network` when the origin ignores ranges. That rejection is a separate check. Only then is the local file staged for a separate play-through.

Use `--exercise network`, `--exercise seek`, `--exercise local` or Android-only `--exercise guards` to isolate a case. Add `--trace` for the requested byte ranges. The rate limit is per request. `FEED_HTTP_FIRST` counts server writes, including native probing and socket buffering. The `bytes` field in `FEED_RANGE_FIRST` counts only source bytes received by the adapter and stays zero for native playback.

## Check local files and decoder edges

The [local movie runner](../tool/test_local_movies.py) stages files outside the bundle and verifies playback, audio, presentation time, seeking and subsequent recovery. See the [public cases and results](../docs/local-movies.md). Use the FFmpeg executable from the fixture setup and an explicit Android emulator or a booted iOS simulator UUID.

```sh
python3 tool/test_local_movies.py android "$EMULATOR" --edges --originals --ffmpeg "$FFMPEG"
python3 tool/test_local_movies.py ios "$SIMULATOR" --labels --no-copies --no-software --require-audio
python3 tool/test_local_movies.py android "$EMULATOR" --soundtracks --no-copies --play-through --require-audio --ffmpeg "$FFMPEG"
```

For the edge test, the encoded buffer has green and black strips outside the intended crop. A white border must remain visible around a blue centre both before and after seeking. The label test changes container identifiers in disposable copies of a bundled AVC/AAC clip. The soundtrack test requires the generated matrix. It changes audio while retaining compressed video and includes a Matroska file named as MP4. The optional `--allow-8k` switch raises the local runner's input pixel budget for that run only.

The [per-file measurements](../docs/local-movies.csv) separate direct playback from the local movie recovery paths. Use `--timeline` with `--play-through` to track elapsed time and buffered position each second. Use `--seek-ms` with `--compare` to check a particular point in a video.

## Run on virtual devices

Generate the matrix before running `all`, `mixed` or the format and output suites. The runner checks the AVD with a targeted `adb -s` call. It also compares Android crash entries and codec service deaths logged by `init` against the starting logs after each test. Run one platform at a time to reduce contention.

```sh
python3 tool/test_playback.py android "$EMULATOR" --allow-8k
python3 tool/test_playback.py android "$EMULATOR" --suite preload-race
python3 tool/test_playback.py ios "$SIMULATOR" --allow-8k
python3 tool/test_playback.py ios "$SIMULATOR" --suite preload-race
python3 tool/playback_report.py
```

The `--allow-8k` switch raises the adapter's lab budget for explicit high-resolution preparation. It never changes production defaults. Use a focused suite to omit this step. Logs are written under `build/`. The report generator requires complete runs on both targets and writes the [summary](../docs/playback-results.md) and [measurements](../docs/playback-results.csv).

| Optional `--suite` | Exercise |
|---|---|
| `feed` | Real page gestures, autoplay, controls, simulated lifecycle and memory callbacks, rapid reversals, malformed and audio-only clips, loopback streaming, failures, cache reuse and cancellation |
| `controls` | Playback commands, frame colors and reverse, real Flutter scrubbing, preview cancellation, pressure, multilingual tracks, named renditions, HLS and HTTP range reuse |
| `recovery` | Withheld HTTP headers, a stalled transfer halfway through playback, and a stopped picture with advancing audio |
| `latency` | 20 pairs of cold and preloaded single-player selections with a 300 ms delay on every HTTP response |
| `pixels` | Read same-size red and blue textures and confirm a deliberate black video keeps playing |
| `endurance` | 1,000 committed forward and back selections without waiting for preload, with resident memory sampled every 50 selections |
| `preloaded` | 100 selections after native preload completion |
| `warm` | Check native standby admission and, if available, confirm reverse promotion and texture reuse. Use `--require-standby` to require both slots |
| `mixed` | Drag across 4K, rotated, broken and incompatible videos. Check preview refusal on large pictures, controls on a 1080p HEVC original and stale output during interrupted starts |
| `originals` | Every generated source in single-player mode, then known-good recovery |
| `copies` | Automatically recover rejected originals within the default preparation budget. Preserve the video when only the container has to change |
| `prepared` | Explicitly prepare the degraded or oversized cases, then play them |
| `all` | The twelve suites above in order |
| `preload-race` | 1,000 more selections immediately after the next preload finishes. Exercises cancellation and reversal while other callbacks may still be queued |
| `adaptive` | Additional original-first run of the complete matrix through one controller with adaptive pooling, audio and automatic fallback. Requires `--allow-8k` |
| `output` | Read Flutter textures twice per fixture to verify motion and colour band orientation separately from the timing run. Requires `--allow-8k` |
| `large` | Additional 8K original-first test with a larger conversion budget. Requires `--allow-8k` |
| `large-prepared` | Prepare a smaller local copy of each 8K clip before selection and measure preparation and playback separately. Requires `--allow-8k` |
| `budgets` | Isolate 12 input size rejections, a successful encode, malformed input, download abort and encode cancellation |
| `adapter` | Repackage video, replace a cached stream copy, verify conversion, eviction, input preservation and cancellation |
| `lifecycle` | Additional two real home and resume cycles, with external input on the selected virtual device |
| `system-controls` | OS picture-in-picture, background-audio cancellation and one real Home and resume cycle with audio enabled |

### Test the controller

```sh
python3 tool/test_playback.py android "$EMULATOR" --suite controls
python3 tool/test_playback.py ios "$SIMULATOR" --suite controls
python3 tool/test_playback.py android "$EMULATOR" --suite mixed --mixed-waves 160 --label stress
python3 tool/test_playback.py ios "$SIMULATOR" --suite mixed --mixed-waves 160 --label stress
python3 tool/test_playback.py android "$EMULATOR" --suite system-controls
python3 tool/test_playback.py ios "$SIMULATOR" --suite system-controls
```

The `mixed` suite normally sends 12 bursts of eight selections, alternating directions. Use `--mixed-waves` to choose 1–240 bursts. The test checks each reported picture against the selected clip's ID, aspect ratio and, for originals, exact display dimensions. Every landing must reach moving playback on its first attempt.

The suite also uses Next and Previous to switch between original 360p H.264 and 1080p HEVC files as many times as the requested burst count. It waits for motion and checks audio, dimensions, the active texture and a single playback slot on every switch. The local adapter is absent for this test.

For each `system-controls` run, wait for `FEED_HOME_READY`. Press Home on that virtual device, leave the example in the background for about two seconds and reopen the same app. A one-minute clip avoids ambiguous position comparisons across a loop. The test requires a fresh video frame after return, then subtracts the time spent waiting in the foreground. Playback must advance by more than one second and 75% of the measured background time.

The suite also checks a single playback attempt, switching off background audio during startup, pausing during five consecutive starts, mute, end of playback and changing clips. It requires actual PiP entry and exit on capable targets. On a simulator where AVKit reports PiP unsupported, it verifies safe refusal and continued inline playback. Use an iPad simulator to exercise AVKit's system window.

The ordinary `controls` suite needs no external interaction. Generate just the included small assets with `python3 tool/generate_fixtures.py` when changing the fixtures. The scripts never require personal media.

From the example directory, run `fvm flutter test --no-pub -d "$EMULATOR" integration_test/local_seek_index_test.dart` on an explicitly targeted Android emulator. The test assembles a temporary local MP4 from the bundled fragments without their streaming indexes. It mixes video track defaults (`trex`) and fragment defaults (`tfhd`), compares decoded previews with the indexed source at three positions, and verifies preview reads leave the paused clock alone. It also checks that each committed seek renders a new picture, reopens at a saved offset and verifies the file bytes are unchanged.

To reproduce the [controller swipe tests](../docs/controller-tests.md), run these with the small Android guest and the iPhone simulator. Each endurance run checks the first picture and audio selection on every switch. The test allows one second for track selection after promoting a muted standby. It records the original first-frame time even when the audio track is still pending. For clips with audio, `audioLagP95` and `audioLagMax` measure milliseconds from the first matching picture notification to a matching selected track. A track already selected on that notification counts as zero. These measurements cannot establish audible output or lip sync.

```sh
for suite in endurance preload-race
do
  python3 tool/test_playback.py android "$EMULATOR" --suite "$suite" --label reused --audio-track
  python3 tool/test_playback.py ios "$SIMULATOR" --suite "$suite" --label reused --audio-track
done
```

To reproduce the [controller measurements](../docs/controller-results.csv), generate the full matrix first. Run all three suites on each virtual target with the same label. The report checks the guest profile and source hash across runs. The adaptive and rendered-picture tests must also agree on the playback path and output size. The `originalOnly` columns show the separate result without the adapter. This command updates only the controller CSV.

```sh
python3 tool/test_playback.py android "$EMULATOR" --suite originals --label reused
python3 tool/test_playback.py android "$EMULATOR" --suite adaptive --allow-8k --label reused
python3 tool/test_playback.py android "$EMULATOR" --suite output --allow-8k --label reused
python3 tool/test_playback.py ios "$SIMULATOR" --suite originals --label reused
python3 tool/test_playback.py ios "$SIMULATOR" --suite adaptive --allow-8k --label reused
python3 tool/test_playback.py ios "$SIMULATOR" --suite output --allow-8k --label reused
python3 tool/playback_report.py --controller-label reused
```

The `copies` and `prepared` suites derive their fixture lists from the platform's completed original run. The original matrix accepts a typed safe rejection outside the required baseline clips. The report keeps these separate from successful originals. A timeout, wrong source, wrong aspect, missing recovery or excess player fails the test. Compatibility runs require smooth playback. The matrix selects audio when present at volume 0.001.

For the Android preload regression, run `python3 tool/test_playback.py android "$EMULATOR" --suite preload-race` using the same `--label` as the matching full run. This repeats the timing that previously exposed a Media3 1.9.2 crash. A crash record fails the run even if Flutter reports success. The runner logs the Media3 version pinned in the plugin. Rerun Android measurements after changing it. Use `./gradlew :app:dependencyInsight --configuration debugRuntimeClasspath --dependency androidx.media3:media3-exoplayer` in `example/android` to check the app's resolved version.

The timing test and the report generator independently check the frame count, playback duration, display size, aspect ratio, selected audio and rebuffering. A 2.4-second, 30 fps original must show at least 65 and at most 72 frames in 1,920–2,880 ms after its first picture. Startup latency is separate. See the [measurement limits](../docs/playback-results.md#measurement-limits) for other rates and conversion.

For the additional [continuous adaptive measurements](../docs/adaptive-playback.csv), run these commands on the same virtual guests as their isolated runs. Every clip must play through to the end with no manual preparation, then a known-good local video must play. The extra budget permits expensive conversions of 8K files. The production default remains 4,096 × 2,304 pixels by area.

```sh
python3 tool/test_playback.py android "$EMULATOR" --suite adaptive --allow-8k
python3 tool/test_playback.py ios "$SIMULATOR" --suite adaptive --allow-8k
python3 tool/test_playback.py android "$EMULATOR" --suite output --allow-8k
python3 tool/test_playback.py ios "$SIMULATOR" --suite output --allow-8k
```

The [rendered output check](../docs/rendered-output.csv) samples a Flutter repaint boundary twice per clip. It checks the synthetic colour band order and looks for movement between the two images. The full suite also interrupts the first picture of 8K H.264 on iOS and 4K H.264 on Android, then verifies the replacement stays paused and blue.

For a focused test after fixture generation, use `--clip-filter`. The copy and preparation tests require a full original log for the same target and label.

```sh
python3 tool/test_playback.py android "$EMULATOR" --suite originals --clip-filter av1
python3 tool/test_playback.py ios "$SIMULATOR" --suite copies --clip-filter 'portrait-odd|high10|high422'
python3 tool/test_playback.py ios "$SIMULATOR" --suite output --allow-8k --clip-filter 'rotated|4320|anamorphic'
```

For `--suite lifecycle`, wait for each `FEED_HOME_READY` line. Use Home on the selected emulator or simulator, wait until the example backgrounds and reopen the same example from the launcher. Do this twice in the same run. The first trip checks moving video. The second checks a paused frame at 1.3 seconds. This test video starts red and turns blue at one second, so reading the first restored pixel can detect a stale opening frame. Leave the app process running between visits.

For the optional repeatability table, repeat the 4K and 8K tests with two different labels, then regenerate the report.

```sh
for label in repeat1 repeat2
do
  python3 tool/test_playback.py android "$EMULATOR" --suite originals --label "$label" --clip-filter '^bench-(avc|hevc)-(2160(-60)?|4320)\.mp4$'
done
for label in repeat1 repeat2
do
  python3 tool/test_playback.py ios "$SIMULATOR" --suite originals --label "$label" --clip-filter '^bench-(avc|hevc)-(2160(-60)?|4320)\.mp4$'
done
python3 tool/test_playback.py android "$EMULATOR" --suite large --allow-8k
python3 tool/test_playback.py ios "$SIMULATOR" --suite large --allow-8k
python3 tool/test_playback.py android "$EMULATOR" --suite large-prepared --allow-8k
python3 tool/test_playback.py ios "$SIMULATOR" --suite large-prepared --allow-8k
for launch in 1 2 3 4 5
do
  python3 tool/test_playback.py ios "$SIMULATOR" --suite originals --label "nativecadence$launch" --clip-filter '^bench-avc-4320\.mp4$'
done
for launch in 1 2 3 4 5
do
  python3 tool/test_playback.py ios "$SIMULATOR" --suite large --allow-8k --label "display$launch"
done
python3 tool/playback_report.py
```

The two five-launch iOS checks measure 8K H.264 on a cold app start, first in isolation and then with 8K HEVC queued. Each run restarts the example process. File data may remain in the simulator's cache. Historical development trials appear in the report only when their original logs are present. A failed diagnostic stays separate from successful timing distributions.

## Compare a larger virtual device

The second Android configuration uses a 6 GiB API 36 AVD with four virtual CPUs and 16 KiB pages. This does not override the native admission checks. A device that cannot safely provide a second decoder should stay single. `--require-standby` turns that decision into a test failure for this specific benchmark. `--audio-track` runs the swipe benchmarks with audio enabled at a low level. The runner records the OS, ABI, core count, visible guest RAM and memory page size for the Android report.

```sh
python3 tool/test_playback.py android "$EMULATOR" --suite all --audio-track --label high --allow-8k
python3 tool/test_playback.py android "$EMULATOR" --suite preload-race --label high
python3 tool/test_playback.py android "$EMULATOR" --suite adaptive --label high --allow-8k
python3 tool/test_playback.py android "$EMULATOR" --suite output --label high --allow-8k
python3 tool/test_playback.py android "$EMULATOR" --suite large --label high --allow-8k
python3 tool/test_playback.py android "$EMULATOR" --suite large-prepared --label high --allow-8k
for label in high-repeat1 high-repeat2
do
  python3 tool/test_playback.py android "$EMULATOR" --suite originals --label "$label" --clip-filter '^bench-(avc|hevc)-(2160(-60)?|4320)\.mp4$'
done
python3 tool/test_playback.py android "$EMULATOR" --suite warm --require-standby
python3 tool/playback_report.py
```

In the warm test, 100 reversals reuse two frames. A drag must show a red outgoing page and a blue destination at the same time. With position memory enabled, a quick return must keep the parked picture. After that slot is recycled, the controller must reopen at the saved time even if it already has the first frame of the same clip. Resuming after a preview and replaying after the clip ends must both restore the standby. A further 30 forward commits wait for each next first frame. The report keeps the time spent waiting for that frame separate from the time to display an already prepared frame.

## Compare other OS versions

Our Android 17 (API 37) system image with 16 KiB pages failed the crash check before playback could be assessed. The guest's ultra-wideband radio service (`android.hardware.uwb-service`) aborted every five seconds starting at boot. We added `-feature -Uwb` to that emulator launch only, following [Chromium's Android 17 emulator workaround](https://chromium.googlesource.com/chromium/src/tools/android/+/1a3187790f6f4674b20f2099407c52810ff94c1c). This leaves the host SDK settings, video codecs and the runner's crash detection unchanged.

To record a second OS version independently, set `EMULATOR` or `SIMULATOR` to the exact additional virtual guest and use the label `next`. The same guest must be used for every suite with that label. Run the following once for each platform, setting `platform` and `guest` for that run.

```sh
platform=android
guest="$EMULATOR"
# For iOS, use platform=ios and guest="$SIMULATOR".
for suite in all adaptive output large large-prepared
do
  python3 tool/test_playback.py "$platform" "$guest" --suite "$suite" --label next --allow-8k
done
python3 tool/test_playback.py "$platform" "$guest" --suite preload-race --label next
for label in next-repeat1 next-repeat2
do
  python3 tool/test_playback.py "$platform" "$guest" --suite originals --label "$label" --clip-filter '^bench-(avc|hevc)-(2160(-60)?|4320)\.mp4$'
done
for suite in endurance preloaded
do
  python3 tool/test_playback.py "$platform" "$guest" --suite "$suite" --label next-audio --audio-track
done
```

For additional home-screen tests, apply the same `--label next` or `--label high` to `--suite lifecycle` while that guest is running. Regenerate the report after all selected suites have finished.

## Compare audio on the same virtual device

The main Android and iOS commands use muted swipe trials. With the same virtual target still running, repeat both swipe trials with audio enabled. The high-memory Android command above already enables audio, so run its comparison muted. These extra pairs are optional for the report. The matrix and delayed HTTP tests always exercise audio independently.

```sh
# On the smaller Android emulator and the iOS simulator
for suite in endurance preloaded
do
  python3 tool/test_playback.py android "$EMULATOR" --suite "$suite" --label audio --audio-track
  python3 tool/test_playback.py ios "$SIMULATOR" --suite "$suite" --label audio --audio-track
done

# With EMULATOR set to the larger Android emulator
for suite in endurance preloaded
do
  python3 tool/test_playback.py android "$EMULATOR" --suite "$suite" --label high-muted
done
python3 tool/playback_report.py
```

## Native iOS pool tests

The native suite uses an idle Flutter test host so it can own both video slots. A simulator-only XCTest supplies simulated hardware and memory availability, exercises two AVPlayers, then lowers available memory. This tests the switching logic independently of whether a real device advertises support. The regular feed uses the system's capability checks.

Run with the UUID of an iOS simulator in `SIMULATOR`. The last command restores the normal example entry point.

```sh
cd example
fvm flutter build ios --simulator --debug --config-only --no-pub --target test/native_host.dart
xcodebuild test -workspace ios/Runner.xcworkspace -scheme Runner -configuration Debug \
  -destination "platform=iOS Simulator,id=$SIMULATOR" -parallel-testing-enabled NO
fvm flutter build ios --simulator --debug --config-only --no-pub --target lib/main.dart
```

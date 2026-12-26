# Local movie playback checks

The iPhone and Android virtual devices run the Flutter example with one playback slot and a file URI per movie. The tests log the first frame, decoder, dimensions, rendered and dropped frames, selected audio, and any preparation stages. The [runner](../tool/test_local_movies.py) stages each sample in the example's private temporary directory, checks the selected device type and compares Android crash signals before and after each run. The external samples stay outside the repository and app bundle.

The [earlier feed measurements](playback-results.md) predate the Android 4K60 changes below. The local results here cover file playback. For HTTP byte ranges, use the separate [progressive network test](../example/README.md#check-progressive-network-recovery).

## What changed

* A 4K60 H.264 MP4 and a 4K60 HEVC MP4 were rejected before their first picture on Android. [Media3 can refuse a track based on its reported level or performance](https://developer.android.com/reference/androidx/media3/exoplayer/trackselection/DefaultTrackSelector.Parameters.Builder). Both files now open directly. The player still checks the profile, supported size, memory, decoder cooldown, and speculative-player restrictions.
* [Flutter documents an Android backend that omits crop and rotation](https://api.flutter.dev/javadoc/io/flutter/view/TextureRegistry.SurfaceProducer.html). An [Android edge report](https://github.com/flutter/flutter/issues/46628) describes padding visible on some devices. The new Android output follows the decoder's [buffer transform](https://developer.android.com/reference/android/graphics/SurfaceTexture#getTransformMatrix(float%5B%5D)). This avoids guessing an alignment or permanently zooming every video.
* The 12 edge fixtures put lime and black strips outside the visible AVC or HEVC picture. They cover 2, 10, 14 and 22 extra columns, a rotated track, a 3840 × 2160 buffer, nonzero crop origins and containers that already specify one or both cropped dimensions. The test reads all four edges of the rendered Flutter texture and a central blue area before and after seeking. Red markers near the right and bottom of the shifted pictures catch loss of real content.
* On iOS, Core Media reported the visible dimensions without the starting offset. The plugin now checks the [H.264 frame crop](https://www.itu.int/rec/T-REC-H.264) or [H.265 conformance window](https://www.itu.int/rec/T-REC-H.265) against those dimensions. Each axis is handled independently. One AVC file lost the right marker even when the output requested a larger buffer. For an unencrypted local MP4 with a verified offset and matching decoder configuration, the native reader can expose the coded width and height in the sample entry. Only that four-byte field is overlaid. The original file is never written.
* On Android, the right and bottom edge fixtures passed on the emulator even before the change to SurfaceTexture. Only the shifted left and top cases reproduced green and black strips on this target. The two Goldfish decoders discarded pixels on the opposite side. Those cases now prefer an alternative supported system decoder. An actual Xiaomi file and phone would still be needed to confirm the original symptom.
* Each platform passed 24 edge checks across the 12 files, including a seek per file. The smaller Android guest passed twice with different playback orders. A trial that requested a larger AVC buffer on iOS hid the green line but lost the right-hand marker. That approach was discarded.
* The [optional movie adapter](../packages/feed_video_compat/README.md) can preserve compressed pictures, stream replacement audio, or produce reduced-quality video one section at a time. The first-frame measurement includes the rejected original and opening the replacement. Building an index can read much of a local file. No video decode is performed by the indexer.
* In a 3840 × 1714 HEVC excerpt from the [Media3 example streams](https://github.com/androidx/media/blob/release/demos/main/src/main/assets/media.exolist.json), the opening 12 frames occupy 19.24 MiB. Android logged a full 16 MiB target with under 500 ms playable, then stalled twice. Prioritizing [buffer time over byte targets](https://developer.android.com/reference/androidx/media3/exoplayer/DefaultLoadControl.Builder) let all 192 frames play in a single original attempt, with no drops or stalls. The first frame took 650 ms in the isolated run. Media3 still checks heap headroom and keeps preloading byte-limited.
* AVPlayer rejected that file's `hev1` tag. It accepted an in-memory `hvc1` view with VPS, SPS and PPS in the header. AVFoundation initially reported the entire timeline buffered before the first keyframe had finished loading. Allowing explicit byte ranges, initial pictures and seeks to finish resolved the resulting stall. In an isolated run, the iOS simulator rendered 192 pictures, reported one timing gap and had no stalls. First frame took 665 ms.
* The Android emulator's HEVC decoder corrupted colour on two seeks even at widths divisible by 16. On one file the mean chroma error rose from 1.91 to 39.14. Reopening this specific Goldfish decoder on a seek brought the error back below 2. A separately materialized MP4 had the same failure and recovery. This workaround does not apply to Qualcomm decoders.

## Public input measurements

The example used Flutter 3.44.9, Media3 1.11.2 on the API 36 arm64 emulator with 16 KiB pages, four virtual cores and 6 GiB configured RAM, and AVPlayer on an iPhone 18 Pro simulator running iOS 27.0. The first number measures the first picture. The second measures the first player report with multiple pictures and an advancing clock. Both count from selection. Progress events can lag actual display. Native preloading and host load affect timings. Neither target models the Xiaomi Mi 9T's Qualcomm decoder.

**Original** means direct playback of the tested file. **Indexed** means the player used a virtual MP4 with the original compressed picture. **Label** means an MP4 header was corrected in memory. **Software** means the adapter re-encoded short sections to MPEG-4 Part 2 at up to 854 pixels on the long edge and up to 30 fps. No completed compatibility file was used in these runs.

| Input | Android route, first frame / motion (ms) | iOS route, first frame / motion (ms) |
|---|---:|---:|
| [Big Buck Bunny, 3840 × 2160 HEVC at 60 fps, 5.1 AAC](https://www.libde265.org/hevc-bitstreams/bbb-3840x2160-cfg02.mkv) | Indexed 349 / 396 | Indexed 159 / 344 |
| [Spreed, 1920 × 1080 HEVC at 29.97 fps, AAC](https://www.libde265.org/hevc-bitstreams/spreed-1080p.mkv) | Indexed 186 / 514 | Indexed 46 / 263 |
| [Tears of Steel, 1720 × 720 HEVC, AC-3, 20 text tracks](https://www.libde265.org/hevc-bitstreams/tos-1720x720-cfg01.mkv) | Indexed 181 / 511 | Indexed 224 / 556 |
| [Variable-rate AVC with header-stripped AC-3](https://samples.ffmpeg.org/archive/audio/ac3/matroska+h264+ac3+0x0000-dvdsub+dsmux-with_minimize-output-file-size.mkv) | Indexed 248 / 278 | Indexed 292 / 609 |
| [WMV3 with WMA Pro](https://samples.ffmpeg.org/archive/video/wmv3/asf+wmv3+0x0162++video_stalls_at_start.wmv) | Software 370 / 503 | Software 228 / 679 |
| [DV with PCM](https://samples.ffmpeg.org/V-codecs/DVSD/pond.dv) | Software 381 / 520 | Software 189 / 423 |
| [RealVideo 3 with Cook audio](https://samples.ffmpeg.org/real/VC-RV30/hi1.rm) | Software 282 / 427 | Software 80 / 297 |
| [RealVideo 4 with Cook audio](https://samples.ffmpeg.org/real/VC-RV40/Sample.rmvb) | Software 223 / 368 | Software 73 / 307 |
| [AVC UHD excerpt with AAC](https://storage.googleapis.com/wvmedia/clear/h264/tears/tears_uhd.mpd) | Original 190 / 687 | Original 356 / 507 |
| [HEVC UHD excerpt with AAC](https://storage.googleapis.com/wvmedia/clear/hevc/tears/tears_uhd.mpd) | Original 431 / 849 | Label 406 / 523 |
| [VP9 UHD excerpt with Vorbis](https://storage.googleapis.com/wvmedia/clear/vp9/tears/tears_uhd.mpd) | Original 140 / 444 | Software 823 / 1790 |
| Generated MPEG-2 and PCM in MXF | Software 302 / 444 | Software 106 / 340 |

The three UHD excerpts use the unencrypted video and English audio tracks from Google's manifests. The host combined eight seconds starting at 8.90 seconds with FFmpeg stream copy. These are local playback tests. They do not measure DASH adaptation or Internet speed. The eight other public downloads were unmodified.

The following prefixes of the media files are sufficient to reproduce the excerpts. Resolve each name relative to the corresponding linked manifest above. Use a new directory and keep the audio from the matching representation.

| Codec | Video name | First bytes of video | Audio name | First bytes of audio |
|---|---|---:|---|---:|
| AVC | `tears_h264_high_uhd_30000.mp4` | 52,428,800 | `tears_audio_eng.mp4` | 1,048,576 |
| HEVC | `tears_hevc_uhd_20000.mp4` | 104,857,600 | `tears_audio_eng.mp4` | 1,048,576 |
| VP9 | `tears_vp9_uhd_20000.webm` | 41,943,040 | `tears_vorbis_audio_eng.webm` | 1,048,576 |

Set `VIDEO` and `AUDIO` to the two local paths and `EXCERPT` to a new MP4 or WebM of the same container type. Use output seeking so FFmpeg starts the copy at the intended keyframe.

```sh
"$FFMPEG" -n -i "$VIDEO" -i "$AUDIO" -map 0:v:0 -map 1:a:0 \
  -ss 8.90 -t 8 -c copy "$EXCERPT"
```

Each case had selected audio, reached motion, then resumed at a seek to 62% of the timeline. The host compared 16 × 12 grids sampled from Flutter with FFmpeg frames within 400 ms of the reported time. On the 12 common cases the highest mean luma and chroma errors were 4.29 and 3.78 on Android and 2.97 and 3.84 on iOS. Test limits are 15 and 12 on a 0–255 scale. These checks detect wrong scenes and strong colour shifts. They cannot establish exact frame timing, speaker output, lip sync or HDR display accuracy.

## Continuous playback

The [80-file results](local-movies.csv) include input dimensions, codecs, frame rate, pixel format, SHA-256 and the measured route on each platform. A blank original error indicates direct playback. For a rejected original the row shows the separate local recovery run, including its initial native attempt. Blank playback metrics on a rejected row mean no playable result. The lab-only 8K override is excluded. Android counts decoder drops and iOS infers gaps from timestamps.

### Android format matrix

| Playback path | Files | Evidence |
|---|---:|---|
| Original | 60 | The original-only suite classified all 60 as smooth, including the 3840 × 2160 60 fps AVC and HEVC files. The AVC video bitrate was about 89 Mbit/s. |
| Lower-quality on-demand video | 18 | Every remaining file within the standard movie budget started after one short section, had selected audio, passed both rendered pattern checks and reached its natural end without stalls. |
| Rejected under normal limits | 2 | The 8K AVC and HEVC files exceeded the emulator's decoder support and the adapter's normal preparation budget. |

The two suites use different inputs to the controller. The original matrix reads bundled test assets with no adapter. The second suite passes the same file bytes as local URIs in movie mode with completed copies prohibited. The latter includes HEVC Main 10 SDR, PQ and HLG, 4K and 10-bit AV1, AVC High 10, 4:2:2 and an odd-size portrait video, MPEG-2, MPEG program stream, ProRes, Theora, Sorenson Spark, WMV, motion JPEG and FFV1. The PQ and HLG fallbacks produce SDR. The shortest and longest first-frame times on the 18-file run were 162 and 880 ms.

The separate feed texture test permits completed, lower-resolution copies and explicitly raises the 8K lab limit. All 80 files passed its picture checks. That result does not establish 8K playback at source resolution.

In the local movie tests, the default budget rejected both 8K inputs in one attempt each. Raising the pixel limit for a separate lab run allowed both to play as 854-pixel software streams with completed copies disabled. The first frames took 1,030 and 1,281 ms. The raised limit applies only to that test.

### iOS format matrix

| Playback path | Files | Evidence |
|---|---:|---|
| Original | 46 | The original-only suite classified 46 as smooth. This includes 4K60 AVC and HEVC. |
| Original compressed picture, on demand | 2 | Indexed AVC with AAC, and HEVC with replacement audio from Opus. Both sources were Matroska. |
| Original compressed picture, completed file | 3 | AVC in TS and FLV needed a new MP4 container. MPEG-4 Part 2 in AVI also needed AAC audio conversion. These short files took 128–247 ms to open. |
| Lower-quality on-demand video | 29 | Started in 79–862 ms, retained audio and passed the moving picture checks. This includes 4K VP8, VP9 and AV1. |

The 34 local fallback tests reached their natural ends with one inferred timing gap in total and no reported stalls. Completed file recovery was allowed in this suite. The three completed files still require preparation time that grows with file size.

The separate bundled-asset test also passed all 80 rendered picture checks, with 46 originals, four container rewrites and 30 completed lower-resolution encodes. A malformed MP4 and an audio-only M4A were rejected separately on both platforms. Each run verified that the following valid video played.

### Sustained playback and audio

The Android Big Buck Bunny run started the indexed 4K60 stream in 741 ms and kept one player for 634.533 seconds. It rendered 38,071 of 38,072 source frames, reported one drop and no stalls, and reached the end in 634.664 seconds after first frame. Software video and completed copies were disabled.

The smaller API 36 emulator used 4 KiB pages and four virtual cores. It raised the requested RAM to its minimum of 2,560 MiB. In this profile Media3 targets 8 MiB. The indexed 4K60 movie opened in 486 ms, reported motion at 639 ms, and displayed all 38,072 pictures in 634.642 seconds after first frame with no reported drops or stalls. The three original UHD excerpts finished with no stalls or drops. HEVC displayed all 192 pictures after a 446 ms start. The two 4K60 originals also passed, as did software playback of 4K AV1, 4K PQ and the 37.72-second WMV sample.

The iOS simulator played the same stream under the same restrictions. It started in 332 ms, reported 38,071 pictures, one inferred frame gap and no stalls, and reached the end in 634.783 seconds after first frame. Android counts decoder outputs. iOS counts distinct presentation timestamps delivered to Flutter.

The 37.72-second WMV file required only the first two-second section before displaying video. Both virtual targets reported 943 frames and zero drops or stalls in complete playback runs. The last decoded picture precedes the container end by about 0.4 seconds. The adapter holds it for the short remaining interval. This result uses a software stream.

In longer tests, the host repeated the 4K test bitstreams to about 22.5 seconds. Android played VP9 directly, used software for AV1 and tone-mapped HEVC PQ. It reported zero drops and stalls. On iOS, the native HEVC PQ test had 11 inferred timing gaps and no stalls. The VP9 and AV1 software paths each showed all 676 pictures, used 12 sections and reported no gaps or stalls. On both targets the first AV1 frame appeared after just one section, in about one second.

The Android audio replacement runs kept the original picture for 24 seconds of 4K HEVC with E-AC-3, 12 seconds of 4K60 AVC with AC-3 and AVC/DTS in both MKV and MP4. Each completed without a reported stall or drop. The AC-3 test's video bitrate was about 88 Mbit/s. On iOS, AVPlayer omitted audio in two MP4 inputs with DTS and MP3. With the replacement track both passed the audio-selection, full playback and seek checks. These checks do not measure speaker output.

A separate test requests 200 ms of a 240 Hz reference tone near the beginning, after a seek to 15.6 seconds and across a three-second conversion boundary. Both platforms returned 47 positive-going cycles in all three requests, within two cycles of the expected 48. Only the three requested audio sections were generated.

### High-bitrate Matroska and timing

The 52-second 4K60 AVC and E-AC-3 test produced a 546 MiB Matroska file. It previously exceeded the indexer's file limit. Indexing now skips large compressed packets and bounds total header reads. Android opened the original picture with replacement audio in 509 ms and reported motion at 601 ms. iOS indexed 12,584,243 bytes, displayed the first picture in 446 ms and reported motion at 750 ms. Each needed one audio section to start. Neither used a completed copy.

Both reached the end with no stalls. Of the 3,072 source pictures Android reported 3,071 outputs and no drops. iOS reported 3,068 pictures and 46 inferred gaps. The 21 joins in the source have 54 or 55 ms between adjacent timestamps, equivalent to 42 gaps by the same nominal-rate calculation.

Four additional 4K Matroska inputs covered joined AAC soundtracks and files with audio starting 84 ms before the picture. Each passed start and seek reference comparisons on both targets with completed copies and video re-encoding disabled.

### Longer files and transport streams

The three short iOS cases that required complete files were also exercised with longer inputs. After native rejection, the 48.5-second FLV, AVI and MPEG-TS inputs each opened with one of 25 software sections, delivered all 1,455 output pictures and ended without a reported stall. A 72 MiB 3840 × 1714 AVC transport stream opened at 854 × 382 in 892 ms, reported motion at 1,993 ms and delivered 485 pictures. All four passed the comparison at 62% of their timelines. The reference decoder reads transport streams from the beginning to avoid changing the clock at a fast input seek.

On Android, the final program clock reference in the large transport stream was 256,620 bytes from the end, beyond [Media3's default search range](https://developer.android.com/reference/androidx/media3/extractor/ts/TsExtractor). The duration was missing. The new 2 MiB bound restored duration and seeking. Seeking to a clock reference between keyframes could then display a future picture. Starting the extractor up to three seconds earlier while keeping the requested renderer target fixed restored the correct scene.

The Goldfish AVC decoder also took 26.2 seconds to present a continuous 20-second MP4 excerpt from the same public stream. The clock slowed even with several seconds already buffered. Larger audio and data buffers did not help. The other supported system decoder, `c2.android.avc.decoder`, delivered all 480 frames in 20.28 seconds in MP4 and 20.18 seconds in MPEG-TS. The joined 4K transport stream finished in 19.89 seconds with two drops. The next normal clip returned to the Goldfish decoder. These tests retained source resolution and audio and disabled the compatibility adapter.

The smaller emulator repeated the joined transport stream in 20.03 seconds with four drops and no stalls, down from 26.07 seconds. It also delivered all 480 pictures of the uninterrupted source in both containers, taking 20.24 seconds in MP4 and 20.19 seconds in MPEG-TS. Decoder names and the performance of these virtual devices differ from the [Mi 9T's Snapdragon 730](https://www.mi.com/lk/mi-9-t/specs/). The Goldfish workaround does not override Android's decoder preference on that phone.

To repeat the continuous UHD test, use the first 104,857,600 bytes of the AVC video and the same English audio listed above. Change the excerpt length to `-t 20`. For the joined test use the original eight-second AVC excerpt as `EXCERPT`.

```sh
"$FFMPEG" -n -stream_loop 3 -i "$EXCERPT" -t 20 -c copy \
  -bsf:v h264_mp4toannexb build/avc-4k.ts
python3 tool/test_local_movies.py android "$EMULATOR" build/avc-4k.ts \
  --originals --play-through --timeline --fps 24 --require-audio
python3 tool/test_local_movies.py android "$EMULATOR" build/avc-4k.ts \
  --originals --compare --require-audio --ffmpeg "$FFMPEG"
```

## Reproduction

Use the [example setup and fixture generator](../example/README.md). Download the public samples separately, preserving the file extensions and using simple filenames without spaces. The runner records a SHA-256 digest for each source. Use the same platform and explicitly selected virtual target for each command.

```sh
platform=android
target=emulator-5580
# For iOS, set platform=ios and target to the UUID of the booted simulator.
python3 tool/test_local_movies.py "$platform" "$target" --edges --originals --ffmpeg "$FFMPEG"
python3 tool/test_local_movies.py "$platform" "$target" --labels --no-copies --no-software --require-audio
python3 tool/test_local_movies.py "$platform" "$target" --compare --ffmpeg "$FFMPEG" \
  --require-audio --no-copies build/samples/*.mkv build/samples/*.wmv
python3 tool/test_local_movies.py "$platform" "$target" --play-through --fps 60 \
  --require-audio --no-software --no-copies build/samples/bbb-3840x2160-cfg02.mkv
python3 tool/test_local_movies.py "$platform" "$target" --soundtracks \
  --ffmpeg "$FFMPEG" --no-copies --no-software --require-audio --play-through
python3 tool/test_local_movies.py "$platform" "$target" --expect-rejected \
  example/assets/bad.mp4 example/assets/audio.m4a

# Use a new output path. The generated video needs about 550 MiB.
"$FFMPEG" -n -v error -stream_loop 25 -i build/fixtures/bench-avc-2160-60.mp4 \
  -t 52 -map 0:v:0 -map 0:a:0 -c:v copy -c:a eac3 -ac 6 -b:a 448k -ar 48000 \
  build/avc-60-large.mkv
python3 tool/test_local_movies.py "$platform" "$target" --play-through --fps 60 \
  --require-audio --no-copies --no-software build/avc-60-large.mkv
```

Use `--originals` to exclude the adapter, `--no-copies` to reject completed conversions, and `--no-software` to prohibit video re-encoding. The `--compare` flag is intended for unmodified SDR references. The `--play-through` flag measures natural end instead of seeking. It checks no new playback attempts, no rebuffers after motion begins and elapsed time within 15% plus 120 ms of the expected duration. For software streams or an explicit `--fps`, it also requires at least 90% of the expected picture count. Run lengthy samples separately to stay within the 15-minute integration-test timeout.

For a specific seek, add `--seek-ms 1600` to a comparison run. For a slow file, add `--timeline` to a continuous playback run. This records elapsed time, playback position, buffered position and picture counts each second. A clock that only advances 750 ms per second can still report a playing state.

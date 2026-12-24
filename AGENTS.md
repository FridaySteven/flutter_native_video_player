# Flutter Native Video Player

- This repository is a reusable Flutter plugin. Keep host-specific UI, branding, credentials, app services and release configuration outside the player.
- Use Flutter 3.44.9 through FVM. Resolve packages at the root and in `packages/feed_video_compat` with `fvm flutter pub get`.
- Keep native playback in Kotlin/Media3 and Swift/AVFoundation. The optional compatibility adapter is a separate package. Do not introduce a transcoder dependency in the core player.
- Keep selection messages bounded. Before publishing a frame or retrying, check ownership of both the playback selection and native output. Never retain a decoder for every feed cell.
- Use `codegraph init -y .` on a fresh checkout, `codegraph query FeedPlayerController` for navigation and `codegraph sync .` after changes.
- Run `fvm flutter analyze --no-pub` and `fvm flutter test --no-pub` in the root, then `fvm flutter test --no-pub` in `example` and `packages/feed_video_compat`. Run `./gradlew :flutter_native_video_player:testDebugUnitTest` under `example/android` for Kotlin.
- Use only explicitly targeted Android emulators and iOS simulators for integration tests unless the user later authorizes a physical device. The test commands and fixture generation are in the README.
- Report original playback, lower-quality compatibility copies and safe rejection separately. A rejected file is never a smooth playback result.
- Preserve user files and original media. Commits, publishing and deployments require explicit authorization.

# Developing Rewynd

How to build, test and find your way around the code. What Rewynd is meant to be is in [VISION.md](../VISION.md).

## Requirements

- iOS / iPadOS 18 or later
- Xcode with the iOS 18 SDK or later, [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- Two devices for real use; the simulator works for development (see below)

## Build and run

```bash
brew install xcodegen
```

```bash
xcodegen generate
```

```bash
open Rewynd.xcodeproj
```

The Xcode project is generated from `project.yml` and not checked in. Signing is automatic; to build for your own devices, set `DEVELOPMENT_TEAM` in `project.yml` to your team and change `bundleIdPrefix` if needed.

## Tests

The logic lives in a Swift package and is tested on the Mac, no simulator needed:

```bash
swift test --package-path RewyndKit
```

The tests cover the ring buffer and replay timing, the wire protocol, pairing and reconnecting over real TCP and TLS on localhost (and over Bonjour), the HEVC encoder, thumbnails and the export to a movie file.

The checklist for iPhone and iPad is in [device-test.md](device-test.md).

## Releases and TestFlight

Pushing a version tag builds the app, uploads it to App Store Connect, where it appears in
TestFlight, and then creates the GitHub release for the tag (`.github/workflows/testflight.yml`).
Pushes and pull requests run the package tests and build the app for the simulator
(`.github/workflows/tests.yml`).

**Versions and tags.** An app has two numbers: the version testers and users see (`0.3.0`) and
the build number, which only has to go up with every upload. TestFlight takes many builds of one
version, and only the first build of a version goes through Beta App Review in full; later ones
usually reach external testers without a new review. So a new version is for a new set of
features, and fixes go out as further builds of the same version:

| Tag | Uploads | GitHub release |
|---|---|---|
| `v0.3.0-beta.1` | version 0.3.0, next build | "Rewynd 0.3.0 beta 1", pre-release |
| `v0.3.0-beta.2` | version 0.3.0, next build | "Rewynd 0.3.0 beta 2", pre-release |
| `v0.3.0` | version 0.3.0, next build | "Rewynd 0.3.0" (pre-release below 1.0) |

The plain tag marks the finished version, the build meant for the App Store. Once a version is
released in the App Store, App Store Connect takes no more builds of it: fixes then need the next
version (`v0.3.1-beta.1`). For 0.2.0, which was tagged `v0.2.0` before betas existed, fixes
continue as `v0.2.0-beta.2` and so on.

**To release:**

```bash
git tag v0.3.0-beta.1 && git push origin v0.3.0-beta.1
```

The version comes from the tag, the build number from the workflow run, so every upload has a
higher one. The release is only created once the upload went through.

**Release notes** are the tagged commit's message (trailers like `Co-Authored-By` left out). They
become the GitHub release's text and, once App Store Connect has processed the build, its
"What to Test" in TestFlight (`ci/testflight_notes.py`, via the App Store Connect API). That text
is set for the app's primary language, `en-US` unless the repository variable `ASC_LOCALE` says
otherwise. So write the commit you tag as the notes you want testers to read.

**Signing** happens in Apple's cloud with an App Store Connect API key; no certificates or profiles
are kept in the repository. One-time setup:

1. In App Store Connect, create the app with the bundle id `me.raddatz.rewynd`.
2. Under Users and Access › Integrations › App Store Connect API, create a team key with the
   **Admin** role (needed for cloud-managed distribution certificates) and download the `.p8` file.
3. In the GitHub repository, under Settings › Secrets and variables › Actions, add:
   - `ASC_KEY_ID`: the key's ID
   - `ASC_ISSUER_ID`: the issuer ID shown above the keys
   - `ASC_KEY_P8`: the whole content of the `.p8` file

The key is written to a temporary file for the build only and removed afterwards. Builds go to
internal testers without review; external testers need Beta App Review in App Store Connect.

The app declares `ITSAppUsesNonExemptEncryption = NO` (it only uses the system's TLS) and ships a
privacy manifest (`App/Resources/PrivacyInfo.xcprivacy`): no tracking, no collected data, and
UserDefaults only for its own settings.

The hosted runners have no multicast, so CI skips the Bonjour tests; run them locally.

The workflows run on GitHub's Xcode 27 image (`xcode-27`) with its newest Xcode, since App Store
Connect requires the iOS 27 SDK from April 2027. macOS runners are sometimes scarce: a job that gets
no runner within 15 minutes is cancelled and can simply be re-run.

## Developing without a second device

- In the simulator the camera role sends a synthetic picture with a clock and a frame counter, so two simulators can stream to each other. On a device it can be forced with the launch argument `-testSource YES`.
- On the monitor, **Settings › Für Entwickler › Testkameras** adds up to four synthetic cameras on the same device, to try the grid without more devices.
- The ⓘ button on the monitor shows buffer, frame rates, dropped frames, memory and temperature.

Comparing the clock in the test picture with a real clock shows the actual delay.

## Project layout

```
App/                 SwiftUI app: welcome, role choice, camera, monitor, settings
RewyndKit/           Swift package with the testable modules
  Sources/Media      Shared value types: timestamps, stream format, encoded samples
  Sources/Buffer     Ring buffer, playout timing, playback cursor, replay (no UI, no network)
  Sources/Transport  Bonjour discovery, pairing, wire protocol, camera link, monitor receiver
  Sources/Capture    Camera, synthetic test source, HEVC encoder
  Sources/Playback   Display via AVSampleBufferDisplayLayer, thumbnails, export to a movie
docs/                Milestone plans and the device checklist
project.yml          XcodeGen spec
```

[VISION.md](../VISION.md) describes what Rewynd is meant to be, its design decisions and milestones.

## Implementation notes

- **Network:** `NWListener`, `NWBrowser` and `NWConnection` with `includePeerToPeer`, TLS with a pre-shared key per camera, Bonjour service `_rewynd._tcp`. Messages are framed by hand (`[type][length][payload]`, see `WireProtocol.swift`), which keeps the parser a pure, unit-tested value type. The newer `NetworkConnection` API would need iOS 26.
- **Buffer:** each camera has a ring buffer of compressed frames. Live, delay and replay are only different positions in it, not separate pipelines. Its size follows the delay.
- **Timing:** the monitor plays frames at `presentationTime + offset`, an offset that only moves later, so frames that arrive in bursts (peer-to-peer Wi-Fi does that) still play at their original pace. The delay is measured against the monitor's own clock.
- **Back pressure:** above about one second of unsent video the camera drops frames until the queue has drained and the next keyframe arrives, so the monitor only receives decodable runs. With several cameras the monitor tells each one its bit rate.
- **Display:** `AVSampleBufferDisplayLayer.sampleBufferRenderer`; frames needed only to reach a seek target are marked `DoNotDisplay`.
- **Encoder:** real-time HEVC without frame reordering, a keyframe every second. The low-latency rate control mode is not used: it forces an endless GOP.
- **Rotation:** frames are sent in sensor orientation with the rotation from `AVCaptureDevice.RotationCoordinator`; the monitor rotates the layer, and an exported movie gets it as its track transform.
- **Export:** `AVAssetWriter` in passthrough mode with an edit list, so the movie starts exactly at the replay's start handle; saved with add-only access to Photos.
- **Pitfall:** don't store a closure directly as a `Mutex` value. In debug builds every access wraps it in another reabstraction thunk until the stack overflows. Box it in a class (`ReportSink`) or keep it as a field of a struct.
- **Pitfall:** `VTCompressionSessionInvalidate` waits for frames still being encoded, so never call it while holding a lock the output callback takes.

## Languages

English is the development language and the fallback for every language Rewynd has no
translation for; German is the translation. UI text lives in `App/Resources/Localizable.xcstrings`,
permission prompts in `App/Resources/InfoPlist.xcstrings`. Write new UI text in English, as
`Text("…")` or `String(localized: "…")` (a plain `String` passed to `Text` is shown as is): the
English text is the key. Xcode adds new keys to the catalog when building in the IDE; `xcodebuild`
does not, so after a command-line build add the German translation for any new key by hand or in
Xcode. CI fails if a text has no German translation (`tools/check-strings.py`).

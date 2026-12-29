# Rewynd

Delayed video replay between iPhone and iPad, entirely local. See [VISION.md](VISION.md).

Current state: **M1** on `main` (one camera, one monitor, live or fixed 20 s delay, no pairing).
**M2** in progress on `m2`: QR pairing with TLS, remembered cameras, adjustable delay, replay of
twice the delay with filmstrip, start/end handles, frame steps and 0.25x to 2x. See [docs/M2-plan.md](docs/M2-plan.md).
**M3** in progress on `m3`: up to 4 cameras in a grid, tap to enlarge, synchronised replay, bit rate
shared between cameras, test cameras in the settings. See [docs/M3-plan.md](docs/M3-plan.md).
**M4** in progress on `m3`: replay selection saved to Photos without re-encoding, welcome screen with
the three phases, switcher named Live | Delay X s | Replay. See [docs/M4-plan.md](docs/M4-plan.md).

## Layout

```
App/                 SwiftUI app: role picker, camera screen, monitor screen
RewyndKit/           Swift package with the testable modules
  Sources/Media      Shared value types: timestamps, stream format, encoded samples
  Sources/Buffer     Ring buffer, playout timing, playback cursor (no UI, no network)
  Sources/Transport  Bonjour discovery, wire protocol, camera link, monitor receiver
  Sources/Capture    Camera, synthetic test source, HEVC encoder
  Sources/Playback   Sample buffers and display via AVSampleBufferDisplayLayer
project.yml          XcodeGen spec; the .xcodeproj is generated and not checked in
```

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

Signing uses team `MDQY93XVHF` with automatic signing, bundle id `me.raddatz.rewynd`.

## Tests

The modules are tested on the Mac, no simulator needed:

```bash
swift test --package-path RewyndKit
```

## Test source

In the simulator the camera role always uses a synthetic picture with a clock and a
frame counter, so two simulators can stream to each other. On a device the test source
can be forced with the launch argument `-testSource YES`.

Comparing the clock shown on the monitor with a real clock shows the actual delay.

## Languages

German is the development language, English the second one. UI text lives in
`App/Resources/Localizable.xcstrings`, permission prompts in `App/Resources/InfoPlist.xcstrings`.
Write new UI text in German, as `Text("…")` or `String(localized: "…")` (a plain `String` passed to
`Text` is shown as is). Xcode adds new keys to the catalog when building in the IDE; `xcodebuild`
does not, so after a command-line build add the English translation for any new key by hand or in Xcode.

## Implementation notes

- **Network:** classic `NWListener`/`NWBrowser`/`NWConnection` with `includePeerToPeer`. The newer
  structured `NetworkConnection` API needs iOS 26. Messages are framed by hand
  (`[type][length][payload]`, see `WireProtocol.swift`) instead of with `NWProtocolFramer`, which keeps
  the parser a pure, unit-tested value type.
- **Back pressure:** above about 1 s of unsent video the camera drops frames until the queue has
  drained and the next keyframe arrives, so the monitor only receives decodable runs.
- **Timing:** the monitor plays frames at `presentationTime + offset`, an offset that only moves
  later. Frames that arrive in bursts (peer-to-peer Wi-Fi does that) still play at their original
  pace. The delay is measured against the monitor's own clock.
- **Display:** `AVSampleBufferDisplayLayer.sampleBufferRenderer`; enqueueing on the layer itself is
  deprecated since iOS 18. The renderer decodes; frames needed only to reach a seek target are
  marked `DoNotDisplay`.
- **Encoder:** real-time HEVC without frame reordering, keyframe at most every second. The
  low-latency rate control mode is not used: it forces an endless GOP.
- **Rotation:** frames are sent in sensor orientation with the rotation from
  `AVCaptureDevice.RotationCoordinator`; the monitor rotates the layer.
- **Pitfall:** don't store a closure directly as a `Mutex` value. In debug builds every access
  wraps it in another reabstraction thunk until the stack overflows. Box it in a class
  (`ReportSink`) or keep it as a field of a struct.

## Testing on devices

The full checklist for iPhone and iPad is in [docs/device-test.md](docs/device-test.md).

## M1 acceptance test on real devices

1. iPad: **Monitor**. iPhone: **Kamera**, tap the iPad in the list.
2. Align the camera in **Live**, then switch to **Delay 20 s**.
3. Tap the info button on the monitor: the panel shows buffer size, frame rates, dropped
   frames and the app's memory footprint.
4. Let it run for 30 minutes. Memory must level off after about 3 minutes (the buffer is
   then full and old frames are evicted) and must not grow after that.
5. Repeat without a router: Wi-Fi switched **on** on both devices but not joined to any
   network. The devices then use Wi-Fi peer-to-peer (AWDL).

## License

MIT, see [LICENSE](LICENSE). Source: https://github.com/raddatzk/rewynd

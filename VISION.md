# Rewynd – Vision

> Do it once, watch it as often as you like.

## Idea

Set up an iPhone, perform an action, walk over to the iPad and watch yourself doing it. No need to start a recording, no rewinding, no cloud.

Rewynd is an app for iPhone and iPad. Each device takes one of two roles:

- **Camera**: films and streams.
- **Monitor**: receives one or more cameras, buffers them and shows them delayed or as a replay.

## Why

Existing apps are subscriptions, run on a single device only, need internet, or are not available in Germany. Rewynd runs locally, with multiple cameras and without an account.

## Principles

1. **Hands-free.** After setup, nobody has to touch a device during training.
2. **Local.** No server, no account, no tracking. Video never leaves the paired devices.
3. **Miss nothing.** The buffer keeps running, even while a replay is being watched.
4. **Ready fast.** Open the app, pick a role, scan the code, done.

## Flow

1. On first launch a welcome screen explains the three phases: **Live** to set up the cameras, **Delay** to practise until an attempt feels right, **Replay** to look at it in detail and save it. It stays reachable from the role choice.
2. On the iPad, choose "Monitor". The first time, it asks for a name (e.g. "Gym left"). It then shows its name, its colour and a QR code.
3. On the iPhone, choose "Camera" and hold it up to the QR code. It pairs and connects on its own.
   A camera that was paired before lists the monitor by name and colour. Tapping it makes that monitor light up in its colour; the camera only connects after the user confirms it is the right one. With several monitors set up side by side, nothing connects to the wrong one by itself.
4. The monitor shows the picture, initially live so the camera can be aligned.
5. Set a delay. After an attempt, switch to the replay and watch it again, slower if needed.
6. With additional cameras a grid appears. Tapping a tile enlarges it; a grid button goes back. The controls stay the same and act on all cameras.

## Monitor features

| Mode | Behavior |
|---|---|
| Live | Picture as direct as possible, for alignment |
| Delayed | Runs permanently offset by X seconds |
| Replay | The last 2 × X seconds up to now are frozen, also from the delay: the attempt made while the delay ran has not been on screen yet. The last X seconds, one attempt, are selected and play, starting at the picture the delay was showing; handles widen or narrow the part |

- Delay: 5 to 120 seconds, default 20. The delay is the time an attempt takes, so the replay is derived from it.
- The three modes are one switcher: Live | Delay X s | Replay, so every phase is named. The selected part always shows the current mode.
- Replay is the second step of the delay, not a mode of its own: exercise until an attempt felt right, then look at it.
- Replay controls, top to bottom: back to the delay, single frame back/forward, play/pause, auto-replay (repeat or stop at the end), 0.25x to 2x; below them a filmstrip of the 2 × X seconds with handles for start and end and the playhead on it. The start handle begins in the middle.
- "Back to the delay" ends the replay; the delayed picture continues without a gap.
- "Sichern" saves the selected part to Photos at real speed, without re-encoding: the camera's own frames go into the file. One camera shown: that one. In the grid it asks which cameras, with each one's size, since several videos fill the storage quickly; every camera becomes its own video, all starting at the same moment. Rewynd only asks to add to Photos, never to read.
- Grid: 1 to 4 cameras. The number of columns is the one that shows the pictures largest, each counted with its own format (upright or landscape) (2×2 on a landscape iPad, rows on top of each other in portrait). A camera that drops or pauses keeps its tile until it comes back or is disconnected. Disconnecting frees the place and keeps the pairing; the camera comes back only when connected again on the iPhone. Forgetting also deletes the pairing.
- In the grid the replay is synchronised: every camera freezes the same instants on the monitor's clock and all follow one playhead, so one attempt is seen from every angle. One camera leads: its pictures fill the filmstrip (its name is shown under it) and the frame steps follow its frames. The camera last enlarged leads, also back in the grid; until one was enlarged, the one whose replay covers the window best.
- The monitor's own camera can be one of the cameras (settings, front or back). Front: it films you while you watch. Back: someone else holds the monitor and films you, with the replay in their hands. It is encoded like an iPhone's and goes straight into the buffer, without the network, and it takes one of the four places. The front camera is not mirrored, so it matches the other angles.

## Design

### Colours
A small palette, each tone with one meaning:

| Tone | Hex | Meaning |
|---|---|---|
| Muted Twilight | `#3B3A4F` (background darkened to `#16151F`) | Background, surfaces |
| Linen | `#FBF1EA` | Text |
| Lavender Gray | `#8E7F94` (text: `#B3A6B8`) | Secondary text, lines |
| Apricot | `#F4C9B5` | Accent: controls |
| Muted Pool | `#88C9D4` | Delayed mode (normal operation) |
| Lavender | `#A893C2` | Replay |
| Deep Blush | `#D9A5A0` | "On air" and attention: live, camera sending, warnings, errors |

The app icon uses the same tones. Every colour has a variant for Increase Contrast.

### Never colour alone
Everything must stay recognisable in grayscale, with colour blindness and with Increase Contrast. Every colour-coded meaning also has a symbol and text: live is a broadcast symbol, delayed a clock with "Delay 20 s", replay a circular back arrow; connection states have their own symbols. The tones are also spaced in lightness, so they stay apart in grayscale.

### Monitor identity
Each monitor has a name, chosen on first start and changeable in the settings, and a random identification colour (a hex code), changeable in the settings as well. The colour is not part of the name and is not one of the palette's tones: it only marks the monitor (badge, camera list, lighting up), always next to the name.

## Architecture

### Core idea

Each camera has a ring buffer of **compressed** frames. Live, Delayed and Replay are just different playback positions in that buffer, not separate pipelines.

```
Camera:   AVCaptureSession -> VideoToolbox (HEVC) -> Network.framework
Monitor:  Network.framework -> RingBuffer -> PlaybackCursor -> AVSampleBufferDisplayLayer
```

### Technology

- Swift, SwiftUI, Swift Concurrency. No external dependencies without good reason.
- Target: iOS/iPadOS 18 or newer.
- **Discovery:** Bonjour via `NWBrowser` and `NWListener`, with `includePeerToPeer = true`, so it also works without a router.
- **Security:** The monitor shows the QR code and the camera scans it with its own camera (`AVCaptureMetadataOutput`, generated with `CIQRCodeGenerator`). The code carries the monitor's identity and a random 256-bit pairing key, so it cannot be brute-forced the way a short PIN can (a PIN used as a PSK can be cracked offline from one captured handshake, just like a weak WPA2 password). The key is used as the pre-shared key for TLS, as in Apple's Network.framework sample project (Tic-Tac-Toe). On first pairing the monitor gives each camera its own long-term key over the encrypted connection; both devices store it in the Keychain, so known cameras reconnect without scanning. The QR code is renewed per monitor session and only needed for new cameras. One code on the monitor serves any number of cameras. Once a camera is connected, the code is hidden behind an "Add camera" button.
- **Video:** Hardware HEVC, 1080p, 30 fps, around 8 Mbit/s, no B-frames, roughly one keyframe per second for fast seeking.
- **Time:** The delay refers to arrival at the monitor. Device clocks do not need to be in sync.

### Buffer rules

- Memory: about 60 MB per minute and camera at 8 Mbit/s.
- Fixed upper limit per camera; oldest frames are dropped first, always up to a keyframe.
- Size follows the delay: 3 × X + 15 seconds per camera (a replay of 2 × X up to now, the delay, and some margin). React to memory warnings by shrinking, never below what the delay needs.
- A replay holds on to its window. New frames keep arriving in parallel.

### Modules

- `Transport`: discovery, pairing, frame protocol, reconnect
- `Capture`: camera and encoder
- `Buffer`: ring buffer and playback cursor, no UI or network dependencies, fully testable
- `Playback`: decoding and display
- `App`: SwiftUI, role selection, tiles, full screen

## Known pitfalls

- In the background or when the device is locked, the camera stops. Keep the display awake, show the interruption on the monitor, reconnect automatically.
- `Info.plist` needs `NSCameraUsageDescription`, `NSLocalNetworkUsageDescription` and `NSBonjourServices`.
- The simulator has no camera. `Capture` needs a test source so transport, buffer and display can be tested without an iPhone.
- On a slow network, prefer lowering the bitrate or dropping frames up to the next keyframe over buffering without limit.
- Mind iPhone rotation, heat and battery drain during long sessions.
- Multiple streams load Wi-Fi and the decoder. The monitor tells each camera its bit rate (8 Mbit/s alone, 6 with two, 4 each with three or four). Later, maybe request a lower resolution for tiles.

## Milestones

### M1: Walking skeleton
One iPhone, one iPad, fixed delay of 20 seconds, no pairing yet.

**Done when:** 30 minutes of operation on real devices run without dropouts and without growing memory use, once on Wi-Fi and once without a router.

### M2: Usable
QR code pairing with TLS, remembered cameras, adjustable delay, replay with scrubbing and slow motion, automatic reconnect.

**Done when:** an unknown or invalid key is rejected, nothing is lost during a replay, and the connection comes back on its own after briefly locking the iPhone.

### M3: Multiple cameras
Up to 4 cameras, tile view, full screen.

**Done when:** 4 streams run smoothly for 15 minutes and the failure of one camera does not disturb the others.

### M4: Export and welcome
Save the replay's selection to Photos; a welcome screen with the three phases.

**Done when:** the selected part lands in Photos in full quality, from one camera or from all, and a first launch explains live, delay and replay before the role choice.

### Later, maybe
Several cameras composed into one video, audio, 60 fps, Mac or Apple TV as monitor, App Store release.

## Non-goals

- No streaming over the internet
- No accounts, no cloud
- No AI motion analysis
- No Android

## Decisions

- Minimum version iOS/iPadOS 18: **yes**.
- Mode and delay apply to **all cameras together**, not per camera.
- The monitor **remembers known cameras**, so pairing is only needed once.
- Pairing uses a **QR code shown by the monitor and scanned by the camera** instead of a 6-digit PIN. A short PIN as PSK is open to offline brute force.

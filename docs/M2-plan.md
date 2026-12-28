# M2 plan: usable

Goal from [VISION.md](../VISION.md): QR code pairing with TLS, remembered cameras, adjustable delay,
loop with scrubbing and slow motion, automatic reconnect.

**Done when:** an unknown or invalid key is rejected, nothing is lost during a loop, and the
connection comes back on its own after briefly locking the iPhone.

M2 is built on branch `m2` while M1 is tested on real devices from `main`. Parts that need real
devices come last and wait for that test.

## Status

| Part | State |
|---|---|
| 1. Replay, scrubbing, speeds | Done, unit-tested, checked in the simulator; reworked into a replay with filmstrip (see below) |
| 2. Pairing and TLS | Done, tested over localhost and real Bonjour; checked in the simulator |
| 3. App | Done; QR scanning itself still needs a real camera |
| 4a. Reconnect after locking | Built; checked in the simulator (Home button on camera and monitor); needs a device check |
| 4b. Bitrate, rotation, peer-to-peer tuning | Waiting for the M1 device test |

Changes against the plan below:
- Paired cameras no longer connect on their own. Tapping a monitor makes it light up full
  screen in its colour ("<camera> möchte sich verbinden"); the camera connects after the user
  confirms. A dropped connection of a running session still reconnects automatically.
  While a monitor shows a picture, only its edge lights up with a small note, so nobody
  watching is disturbed; the full-screen colour is used only while it waits for a camera.
- Each monitor has a user-chosen name and a colour, advertised in Bonjour (TXT `c`), since
  `UIDevice.current.name` only returns "iPad" since iOS 16. Renaming restarts the listener;
  connected cameras stay connected.
- From delayed mode the loop ends at the picture being shown, so it repeats what was just
  watched; from live it ends at the newest frame. Speeds are 0.25x, 0.5x, 1x and 2x.
- The loop became a **replay** after the first device test: it holds 2 × delay up to the picture
  shown and starts with the last delay selected (start handle in the middle). A filmstrip of
  keyframe thumbnails (decoded small with VideoToolbox) carries handles for start and end and
  the playhead; auto-replay repeats the part or stops at its end. The separate loop length
  setting is gone, and the ring buffer is sized from the delay (3 × delay + 15 s) instead of a
  fixed 3 minutes.
- Over a Bonjour service endpoint a rejected TLS key never fails the connection, it stays in
  `preparing`. Both sides therefore give up after a 10 s handshake timeout. A camera with a
  scanned code treats that as "code invalid"; a camera with a stored key reports "monitor does
  not answer" after three attempts but keeps its key, since a timeout is no proof of rejection.

Fixed after a code review (each with a regression test where the package can reproduce it):
- The QR scanner reports a code with nearly every frame and restarted pairing each time. It now
  only runs while nothing else is going on, accepts a code once and never retries a refused one.
- The monitor assigns camera IDs itself instead of trusting the camera's claim, and the pairing
  key changes after every pairing, so a photographed QR code is useless once it was used.
- Listener restarts can no longer lose key or name changes made in quick succession.
- "Forget all cameras" cuts off connected cameras at once.
- Silent connections are closed after 5 s (handshake) or 6 s (no hello); up to 16 may wait.
- A camera link follows its monitor to a new Bonjour name after a rename.
- After memory warnings the buffer still holds 135 s at the measured bit rate.
- Smaller fixes: loop clip with equal playout times, events of a replaced link, TLS errors after
  the handshake no longer count as a rejected key.

Locking and background:
- Camera to background (lock, Home): it sends "paused", closes cleanly within a short background
  task and does not retry; back in front it reconnects at once and asks for a keyframe. The monitor
  shows "paused, comes back by itself" instead of "connection lost"; the delayed view shows the gap.
- Monitor back in front: it starts a fresh listener, since iOS may have suspended or torn down the
  old one; a failed listener also restarts by itself with back-off. Connected cameras stay up.

## 1. Loop, scrubbing, slow motion (`Buffer`) — no devices needed

- Entering the loop copies the last *X* seconds (from the keyframe before the start) into a
  **loop clip**. The frames' `Data` is shared with the ring buffer, so this costs no memory
  until the ring buffer evicts them. The ring buffer keeps receiving and evicting as before:
  nothing is missed while a loop is watched.
- A **loop player** plays the clip: position, rate (1x, 0.5x, 0.25x), pause, scrub to a position,
  step one frame forward or back, wrap around at the end.
- Leaving the loop returns to the previous mode (live or delayed) with a seek.
- Seeking and stepping back decode from the previous keyframe with `DoNotDisplay` frames, as the
  delayed cursor already does. Shared scheduling code for both.
- Loop length and delay: 5 to 120 s, default 20, apply to all cameras together (M3).

## 2. Pairing and TLS (`Transport`) — no devices needed

Verified on this SDK (experiment over localhost): a listener can hold several PSKs at once,
rejects an unknown identity (`unknown PSK identity`) and a wrong key (`bad MAC`), and accepted
connections survive a listener restart.

- The monitor has a persistent **monitor ID**, advertised in the Bonjour TXT record.
- Each monitor session creates a random 256-bit **pairing key**. The QR code holds monitor ID,
  name and pairing key. A key this long cannot be brute-forced, unlike a 6-digit PIN.
- TLS 1.2 with `TLS_PSK_WITH_AES_128_GCM_SHA256`. The listener holds the pairing key (identity
  `pair`) plus one key per known camera (identity `cam:<camera ID>`).
- A camera that scanned the code connects with the pairing key and asks to pair. The monitor
  creates a key for this camera, stores it, restarts its listener with the new key list and
  sends the key back. Both store it in the Keychain. The stream continues on the same connection.
- Next time the camera sees the monitor's ID in Bonjour, it connects on its own with its key.
  No scan needed.
- Monitor: "forget all cameras". Camera: a rejected key (monitor forgot it) deletes the stored
  entry and asks for a new scan.
- Wire protocol version 2: hello carries device ID and a pairing request; new `paired` message.
- Tests: pairing over loopback, reconnect with the stored key, unknown and wrong keys rejected,
  QR payload round trip, in-memory key store.

## 3. App — no devices needed, except scanning

- Monitor: QR code while waiting, later behind "Kamera hinzufügen"; settings for delay and loop
  length; loop controls (play/pause, frame step, 1x/0.5x/0.25x, scrubber, leave loop).
- Camera: QR scanner on the camera image; auto-connect to known monitors. In the simulator, and as
  a fallback, the code can be pasted as text.

## 4. Needs the M1 device test first

- Reconnect after locking the iPhone: capture interruption, foreground return, connection
  re-establishment over peer-to-peer Wi-Fi.
- Lowering the bitrate on a slow network (today only frames are dropped).
- Anything the device test turns up (rotation, AWDL bursts, thermal behaviour).

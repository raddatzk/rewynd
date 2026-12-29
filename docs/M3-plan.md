# M3 plan: multiple cameras

Up to 4 cameras, tile view, full screen.

**Done when:** 4 streams run smoothly for 15 minutes and the failure of one camera does not disturb
the others.

Built on branch `m3`. The remaining M1/M2 device checks follow later (user's decision, 2026-12-28).

## Status

| Part | State |
|---|---|
| 1. Transport | Done: up to 4 cameras, per-camera events, bit-rate and monitor-full messages (protocol 3), loopback tests |
| 2. Buffer | Done: clips cut at shared instants, endless replays wrap in step, limits follow the bit rate; tests |
| 3. Monitor model | Done: one feed per camera, test cameras |
| 4. UI | Done: grid, enlarging, tile notes, grid button, settings reachable before a camera came; one camera can be disconnected (tile long press) or forgotten (settings list), via a `dismissed` message so it does not reconnect by itself |
| 4b. Own camera | Done: the monitor's front or back camera as a tile, counted as a place; encoder invalidation no longer deadlocks (found while switching cameras) |
| 5. Checks | Simulator: 1 real + 3 test cameras, grid, enlarging, synchronised replay, lost tile. Devices: open |

Notes from building it:
- A paired camera now says hello with the ID the monitor gave it (it used its own device ID
  before), so the monitor can keep its place; unknown IDs are closed.
- Frame steps follow the enlarged (or first) camera's frames; the others go to the same instant.
- Cameras that started later show their first picture until the replay reaches them.
- The grid picks the column count that shows 16:9 (or 9:16) pictures largest.

## View

- **Grid:** 1 camera fills the screen as before; 2 side by side (stacked in portrait); 3–4 in a
  2×2 grid. Each tile shows the camera's name and state (connected, paused, lost).
- **One level deeper:** tapping a tile enlarges it to full screen with a smooth transition; a
  grid button at the top left goes back. The other cameras keep running and buffering.
- **One control bar for all:** the bar at the bottom is the same as before and acts on all
  cameras (mode and delay were shared from the start).
- **Synchronised replay:** in the grid every camera freezes the same moment; handles, playhead,
  speed and pause apply to all, so one attempt is seen from every angle. Enlarging a tile keeps
  the replay position. The filmstrip shows the enlarged camera, in the grid the first one.
- **Stable places:** a camera that drops keeps its tile ("Verbindung verloren") until it comes
  back or is removed, so pictures never jump.

## Technology

- **Transport:** the monitor accepts up to 4 cameras at once, each with its own buffer and
  player; a fifth gets "monitor full" (new wire message, protocol version 3). Events carry the
  camera ID. A camera reconnecting replaces its own connection, never another camera's.
- **Bit rate:** the monitor tells every camera its bit rate (new wire message): 8 Mbit/s with one
  camera, 6 with two, 4 each with three or four. The encoder changes it on the fly.
- **Memory:** about 800 MB shared, split between the cameras. At 4 Mbit/s four cameras still hold
  a full replay at 120 s delay.
- **One clock:** all streams are timed on the monitor's clock, so "−20 s" is the same moment on
  every tile and a replay can end at the same instant for all.
- **Test cameras:** a switch in the diagnostics adds up to 4 synthetic cameras generated on the
  iPad itself, to check the grid and the 15-minute run without four iPhones.

## Order

1. Transport: several cameras, per-camera events, bit-rate message, tests.
2. Buffer: replay window shared by several buffers, memory budget, tests.
3. Monitor model: one session per camera, test cameras.
4. UI: grid, enlarging with a transition, tile states, one control bar for all.
5. Check in the simulator and on devices; docs (VISION.md, this file, device test checklist).

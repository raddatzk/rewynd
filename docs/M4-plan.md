# M4: Export and welcome

Two parts: saving the replay to Photos, and a welcome screen that explains the three phases.

**Done when:** the selected part of a replay lands in Photos in full quality, from one camera or from all, and a first launch explains live, delay and replay before the role choice.

## 1. Export to Photos

### What the user sees
- The replay controls get a button **"Sichern"** (`square.and.arrow.down`, with text) in their trailing slot.
- It saves the part between the start and end handles: the attempt, not the whole window.
- Full screen or a single camera: that camera. In the grid it asks first, since several videos fill the storage quickly: one button per camera and one for all, each with its estimated size ("Alle 3 sichern, ca. 42 MB"). Several videos all start at the same instant.
- While saving: the button shows progress. Afterwards, a short note in the banner: "2 Videos in Fotos gesichert", or what went wrong.
- The first time, iOS asks for permission to **add** to Photos only (`.addOnly`): Rewynd never reads the library.
- The replay keeps playing while saving; the live buffer keeps running too.

### How
- **No re-encoding.** The clip already holds the compressed HEVC frames from a keyframe on. `AVAssetWriter` writes them as they are into a `.mov` (passthrough: `outputSettings: nil`, `sourceFormatHint` from the stream's parameter sets). Fast, no quality loss, no extra encoder load next to up to four decoders.
- **Exact start.** The writer starts its session at the start handle (`startSession(atSourceTime:)`); the frames from the keyframe before it are written and cut off by an edit list, so the video starts exactly at the handle.
- **Orientation** via the track's `preferredTransform` from the frames' rotation, the same rotation the monitor applies. The front camera stays unmirrored.
- **Timing** from the camera's own presentation times, so the video plays at real speed with the original frame rhythm.
- **Format change in the clip** (camera rotated, restarted): the video ends there. A replay rarely spans one; a note says the video is shorter.
- Writing into a temporary file, then `PHAssetCreationRequest` with `shouldMoveFile`, so no second copy is made. The temporary file is removed on failure too.
- New: `ClipExporter` in `Playback` (reuses `SampleBufferFactory`); `StreamStore.exportFrames(from:to:)` hands out the frames of the replay's selection; the app part is the button, the permission and the note. `NSPhotoLibraryAddUsageDescription` in the Info.plist, German and English.

### Tests
- Package: export a synthetic clip into a temporary `.mov`, read it back with `AVAsset`: duration matches the selection (±1 frame), first frame at the start handle, frame count, rotation transform, codec HEVC, nothing re-encoded (same byte sizes).
- Device: save from one camera and from the grid, open in Photos, play, check orientation and length.

### Not in M4
- Several cameras composed into one video (side by side): needs re-encoding and a layout; later, if wanted.
- Slow motion baked into the video: the replay speed stays a viewing setting. In Photos the clip can be slowed down anyway.
- Sharing (AirDrop, messages) straight from Rewynd: Photos does that.
- Audio: there is none yet.

## 2. Welcome screen

### What the user sees
- On first launch, before the role choice. Afterwards reachable from the role choice with **"So funktioniert's"**.
- One screen, no swiping: headline, then the three phases in order, then **"Los geht's"**.

| Phase | Symbol and colour (as in the switcher) | Text (draft) |
|---|---|---|
| Live | broadcast symbol, Live colour | **Ausrichten.** Stell die Kameras auf und schau live, ob alles im Bild ist. |
| −X s | clock, Delay colour | **Üben.** Das Bild kommt verzögert. Mach deine Übung so lange, bis du meinst, sie sitzt, und schau dir dazwischen zu. |
| Replay | circular back arrow, Replay colour | **Anschauen.** Halte die letzten Sekunden fest, schau sie langsam und Bild für Bild an und sichere sie in Fotos. |

- Below, one line on the setup: "iPhone filmt, iPad zeigt. Alles bleibt auf deinen Geräten."
- Accessibility: every phase has symbol, word and text, never colour alone; works in grayscale and with Increase Contrast; VoiceOver reads each phase as one element in order; Dynamic Type scrolls rather than cuts off.
- iPhone and iPad, portrait and landscape: phases stack on iPhone, side by side on a landscape iPad.

### How
- `WelcomeScreen` in the app, shown by `RewyndApp` when `hasSeenWelcome` is not set; the phase rows reuse `DisplayMode`'s symbols and colours, so they stay in step with the switcher.
- Strings in the catalog with English.

## Status

| Part | State |
|---|---|
| ClipExporter | Done: passthrough HEVC into .mov, edit list to the start handle, rotation transform, stops at a format change; 4 tests read the file back |
| Saving in the app | Done: "Sichern" in the replay controls, asks in the grid with sizes, Photos add-only, note in the banner, creation date of the attempt |
| Switcher | Done: "Delay X s", mode pill "DELAY X s", VoiceOver "Delay, X Sekunden" |
| Welcome | Done: first launch and "So funktioniert's" |
| Checks | Simulator: welcome on the iPad, grid save dialog with sizes. Photos itself (permission, saved file) not tried in the simulator: device test |

## Order
1. `ClipExporter` with tests (package).
2. Store hand-out of the selected frames, export button, permission, note.
3. Welcome screen.
4. Simulator check (export from test cameras, welcome on iPhone and iPad), then device test.

## Decisions (2026-12-29)
1. Grid: ask before saving, per camera or all, with the size.
2. Real speed; the replay speed is not baked in.
3. One welcome screen for all phases, for now.
4. The switcher's "−X s" becomes "Delay X s", so the phase's name is in it (also in the mode pill and VoiceOver).

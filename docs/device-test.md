# Device test checklist

Build from branch `m2` (it contains M1 plus everything since). Each box is one observation.

## Setup (once)
- [ ] Mac: Xcode › Settings › Accounts is signed in with the Apple ID of team `MDQY93XVHF`.
- [ ] iPhone and iPad: iOS/iPadOS 18 or newer, Developer Mode on (Settings › Privacy & Security › Developer Mode, then restart).
- [ ] `xcodegen generate`, open `Rewynd.xcodeproj`, scheme `Rewynd`, pick the iPhone as run destination, Run. Repeat with the iPad.
- [ ] First launch on each device: allow Camera (iPhone) and Local Network (both).

## Pairing and identity
- [ ] iPad › Monitor asks for a name on first start; the name and a random colour dot appear.
- [ ] iPhone › Camera, point it at the QR code: pairs and streams without tapping anything else.
- [ ] After pairing, the QR code on the iPad changes (Settings › Add camera › Code as text).
- [ ] Leave and re-enter the camera role: the monitor is listed as paired; tapping it lights the iPad up (full screen while waiting, only the edge while a picture is shown); Connect works.
- [ ] Settings › Forget all cameras disconnects the camera at once; reconnecting needs a new scan.

## M1: 30 minutes, twice
Run each for 30 minutes in Delay 20 s with the diagnostics panel open (ⓘ on the monitor).
- [ ] On Wi-Fi: no dropouts; memory levels off after about 75 seconds (buffer: 3 × delay + 15 s) and does not grow after that.
- [ ] Without a router: Wi-Fi switched on on both devices but not joined to any network. Same checks.
- [ ] Rotation: hold the iPhone in portrait and landscape; the picture on the iPad is upright.
- [ ] Note battery level and how warm the iPhone gets (diagnostics shows the thermal state).

## M2
- [ ] Delay 5–120 s in the settings; the shown delay matches (diagnostics: "lag").
- [ ] Live | Delay X s | Replay switcher: delay 10 s, move the camera in seconds 1 to 8, wait 2 s, Replay: the whole movement plays. The selection is the last X seconds up to now and starts at the picture the delay was showing; the start handle sits in the middle of the filmstrip.
- [ ] Filmstrip: pictures appear; dragging a handle shows that picture; tapping or dragging the strip moves the playhead.
- [ ] Pause, one frame back/forward, ¼× ½× 1× 2×; Auto-Replay off stops at the end handle, Play starts again at the start handle.
- [ ] Nothing is lost during a replay: after "Zurück zum Delay" the delayed picture continues normally.
- [ ] Lock the iPhone for 10–30 s: the iPad says the camera is paused; after unlocking it reconnects by itself.
- [ ] Lock the iPad for 10–30 s: after unlocking, the camera reconnects by itself.
- [ ] Wi-Fi off on the iPhone: after a few seconds the camera asks whether Wi-Fi is on.

## M3
- [ ] Monitor settings › Testkameras 3: four tiles; in portrait they stack, in landscape 2×2.
- [ ] Tap a tile: it grows to full screen, the grid button (top left) goes back.
- [ ] Replay in the grid: all tiles show the same moment (compare the clocks of the test pictures).
- [ ] Filmstrip in the grid: its camera's name is shown under it. Enlarge another camera, go back to the grid: the filmstrip now shows that camera and keeps it.
- [ ] Mixed formats: connect an iPhone held upright first, then landscape cameras: landscape iPad shows 2×2, not four upright columns, whatever the order.
- [ ] Two or three real cameras: all stream at once; diagnostics show each camera's fps.
- [ ] Disconnect one camera: its tile says the connection was lost, the others keep running; "Trennen" on the tile frees the place, and when that iPhone comes back it says it was disconnected and stays away until connected on the iPhone.
- [ ] Lock an iPhone: its tile says paused; "Trennen" (button on the tile, long press, or settings list) frees the place. Unlocked, the iPhone says it was disconnected, is still paired and comes back with one tap on the monitor.
- [ ] Long press a tile, in the grid and full screen: "Trennen" and "Vergessen …". Trennen: the tile goes, the iPhone says the monitor disconnected it and does not reconnect by itself; tapping the monitor on the iPhone brings it back. Vergessen asks first, then the iPhone says it needs the QR code again.
- [ ] Settings › Gekoppelte Kameras: each paired camera with "Verbunden"/"Nicht verbunden"; swipe left or the ••• button for "Trennen" and "Vergessen". Forgetting one leaves the others paired.
- [ ] Settings › Dieses iPad › "Eigene Kamera mitnutzen": the iPad asks for camera access once, then shows itself as a tile. Front is not mirrored (raise your right hand: it is on the left of the picture, as on the iPhone cameras). Long press → switch to the back camera: the tile stays, the picture restarts. With the own camera on, only three iPhones fit. Split View or Stage Manager: the tile says the camera is paused. Ten minutes with the own camera and two iPhones: is the iPad getting warm?
- [ ] A fifth camera (e.g. with 3 test cameras and 2 real ones): it is turned away with a message on both sides.
- [ ] 4 streams (real or test) for 15 minutes: smooth, memory levels off.

## M4

- [ ] First launch (delete the app first): the welcome screen with Live, Delay, Replay comes before the role choice; "Los geht's" leads on; "So funktioniert's" on the role choice shows it again. iPhone and iPad, portrait and landscape; in grayscale every phase still reads.
- [ ] Replay with one camera → "Sichern": iOS asks once to add to Photos; the video is in Photos, upright, starts at the start handle, ends at the end handle, plays at real speed, dated when the attempt happened.
- [ ] Grid → "Sichern": asks which cameras, with sizes; "Alle" gives one video per camera, all starting at the same moment.
- [ ] Front camera of the iPad saved: not mirrored, like on the monitor.
- [ ] Photos access denied in Settings → "Sichern": the banner says how to allow it.

## Frame rate
- [ ] Camera screen: the pill next to back says "30 fps"; the menu offers 60 fps (on an iPhone that can't do 1080p at 60 fps there is no pill). Switch to 60 while streaming: the picture continues after a short jolt, the monitor's diagnostics show about 60 fps received and displayed.
- [ ] Replay at 60 fps: ¼× slow motion is visibly smoother; one frame back/forward moves by half as much. A saved video plays at real speed.
- [ ] Back camera and front camera at 60 fps; quit and reopen the app: 60 fps is still chosen.
- [ ] 15 minutes at 60 fps: does the iPhone get warm, does the stream stay smooth?
- [ ] Per monitor: connect to monitor A, choose 60 fps; disconnect, choose 30 fps; connect to A again: the camera goes back to 60 fps. A monitor never used with 60 keeps the rate chosen last.
- [ ] Monitor's own camera: Settings › Dieses iPad › Bildrate and the tile's long press › Bildrate switch between 30 and 60 fps without a new tile; diagnostics show the rate; the choice stays after reopening the app. Switching front/back keeps it where that side can do it.

## Accessibility
- [ ] Settings › Accessibility › Display & Text Size › Color Filters › Grayscale: modes and states still readable.
- [ ] Settings › Accessibility › Display & Text Size › Increase Contrast: text and controls still clear.
- [ ] VoiceOver: role buttons, back, settings, diagnostics, switcher and replay controls (including both handles) are announced.
- [ ] Device language English: the app switches to English.

## Report back
Anything that failed, with the device, iOS version, the mode and what the diagnostics panel showed.

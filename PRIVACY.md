# Privacy Policy

*Rewynd · Last updated: December 29, 2026*

Rewynd lets an iPhone film you and an iPad show you yourself, delayed or as a replay. It works
entirely on your own devices. **The developer receives no data from you, and none of your data
leaves your devices through Rewynd.**

## What Rewynd does not do

- No account, no sign-in.
- No servers, no cloud, no internet connection: Rewynd only talks to your own devices on the local
  network.
- No analytics, no tracking, no advertising, no third-party libraries.
- No microphone: Rewynd records no sound.

## Camera

The camera device films you. The picture goes straight over the local network (Wi-Fi or a direct
peer-to-peer connection) to the monitor device you paired it with, encrypted with a key that only
your two devices know. The camera device does not store the picture.

On the monitor device the picture is kept **in memory only**, for as long as the delay and the
replay need it (at most a few minutes). It is discarded when you leave the monitor or close the
app. The same applies when the monitor uses its own camera.

## Saving to Photos

Only when you tap **Save** does Rewynd write the selected part of a replay into your photo library,
as a video. Rewynd asks for permission to **add** photos only; it cannot see or read your library.
What happens to a saved video afterwards, for example syncing with iCloud Photos, is up to your
settings and Apple's privacy policy.

## Local network

To find each other, your devices announce themselves on the local network (Bonjour). The monitor
shows the name and colour you gave it; a camera tells its paired monitor its device name (on current
iOS versions simply "iPhone" or "iPad"). Other devices on the same network can see that a Rewynd
monitor with this name is there, but they cannot connect to it without being paired.

## Stored on your devices

- **Settings** such as the delay, the monitor's name and colour, and whether the iPad's camera is
  used.
- **Pairing keys**, kept in the device's keychain, so paired devices find each other again.

All of it stays on the device. Settings are removed when you delete the app; iOS may keep keychain
entries after an app is deleted, but they never leave the device. Forgetting a camera in the
monitor's settings removes its pairing.

## TestFlight and the App Store

If you install Rewynd through TestFlight or the App Store, Apple handles the download. If you choose
to share diagnostics or send feedback through TestFlight, Apple may pass crash reports and your
feedback on to the developer. This is controlled in your device's settings and governed by
[Apple's privacy policy](https://www.apple.com/legal/privacy/).

## Children

Rewynd collects no data from anyone, including children.

## Changes

If Rewynd ever starts handling data differently, this policy will be updated first. Its history is
public in the [repository](https://github.com/raddatzk/rewynd/commits/main/PRIVACY.md).

## Contact

Kevin Raddatz · Questions and requests:
[github.com/raddatzk/rewynd/issues](https://github.com/raddatzk/rewynd/issues)

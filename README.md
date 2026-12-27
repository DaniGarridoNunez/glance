# Glance

A minimalist camera and mirror for the Mac. Open it, check how you look, take a photo. It is a native
app written in Blood, drawn with Metal, with a small Objective-C bridge to
AVFoundation.

## Install

Open `Glance.dmg`, drag Glance to Applications and open it. macOS asks for the camera the first time.
You need macOS 15 or newer on a Mac with Apple silicon.

## Privacy

Everything stays on your Mac. Glance makes no network connections and has no account, telemetry or
analytics. The picture is saved only when you take a photo, and the camera is off when Glance is closed.
See [SECURITY.md](SECURITY.md).

## What it does

- **Mirror or True View.** See yourself as in a mirror, or as others see you.
- **Photos hold what you see.** In Fill, a photo is cropped to the window; in Fit, it is the whole
  picture. Mirroring and zoom apply too. Guides cover exactly what the photo will hold.
- **Saved as PNG** in `~/Pictures/Glance`. The camera stays live, so you can take several in a row;
  click the thumbnail to copy, reveal, save elsewhere or delete the last one. Delete asks once more,
  then moves the photo to the Trash.
- **Timer.** 3, 5, 7 or 10 seconds, or any length up to 60. It counts down in the corner and in
  the shutter, clear of your face. Changing the timer, opening a menu or the last photo, or a camera
  that drops out cancels it.
- **Ring light.** Lights your face from the edges of the window: neutral, warm or cool.
- **Freeze, zoom and framing guides** for checking details and lining up a shot.
- **Stay on top** of other windows.
- The controls fade away when you stop moving the pointer.

## Keyboard

| Key | Action |
|---|---|
| Space, Return | Take a photo, or cancel the countdown |
| M | Mirror / True View |
| F | Freeze |
| T | Timer |
| 0 – 4 | Timer off, 3, 5, 7, 10 seconds |
| L | Ring light |
| G | Framing guide |
| A | Fill / Fit |
| + − | Zoom |
| C | Next camera |
| P | Keep on top |
| S | Sound on or off |
| ⌘C | Copy the last photo |
| ⌘S | Save the last photo as… |
| ? | Show the shortcuts |
| Esc | Cancel or close |
| ⌘Q | Quit |

Holding a key down acts once, except for + and −, which go on zooming.

## Build from source

You need macOS 15 or newer, the Xcode Command Line Tools and Blood 0.0.25.

```sh
./scripts/bundle_mac.sh && open dist/Glance.app
```

Open the app bundle rather than the bare binary: only the bundle may ask for the camera. With an "Apple
Development" certificate on your Mac, macOS remembers the camera permission between builds. Without one
the app is signed ad hoc, which works too, but macOS may ask again after a rebuild.

To try it without a camera or any permission, with a synthetic picture:

```sh
open dist/Glance.app --args --demo
```

[CONTRIBUTING.md](CONTRIBUTING.md) explains the tests and what a pull request needs.

To look at the interface without opening a window, draw a scene to a PNG:

```sh
build/Glance --headless-render out.png --scene countdown --width 960 --height 640
```

Scenes: `default`, `trueview`, `timer`, `custom_timer`, `countdown`, `zoomed_countdown`, `ringlight`, `eyeline`,
`preview`, `shortcuts`, `permission`, `tools`, `tools_toast`, `fit`, `delete`.

| File | Holds |
|---|---|
| `src/state.blood` | The app's state, messages and side effects |
| `src/reducer.blood` | Every state change, with no input or output |
| `src/view.blood`, `src/theme.blood` | The interface |
| `src/live.blood` | The window loop, which performs the side effects |
| `src/camera.blood`, `native/` | The camera |
| `src/storage.blood` | Photo files, the Trash, clipboard and Finder |
| `src/scenes.blood`, `src/cli.blood` | Off-screen renders and the command line |

## Make a release

This makes `dist/Glance.dmg`, signed and notarized so that any Mac opens it. It needs a paid Apple
developer account with a "Developer ID Application" certificate, and [uv](https://docs.astral.sh/uv),
which fetches the tool that lays out the disk image. Store your notary credentials once, under any name:

```sh
xcrun notarytool store-credentials <profile>
```

Then, with everything committed:

```sh
NOTARY_PROFILE=<profile> ./scripts/release.sh
```

`SIGN=<name>` picks another certificate.

## License

[MIT](LICENSE). Blood and what it includes have licenses of their own, which the app carries in
`Contents/Resources/Licenses`.

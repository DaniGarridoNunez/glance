# Glance

A minimalist camera and mirror for the Mac. Open it, check how you look, take a photo. It is a native
app written in Blood, drawn with Metal, with a small Objective-C bridge to
AVFoundation.

## Build and open

You need macOS 15 or newer, the Xcode Command Line Tools and Blood 0.0.25.

```sh
./scripts/bundle_mac.sh && open dist/Glance.app
```

macOS asks for the camera the first time. Open the app bundle rather than the bare binary: only the
bundle may ask.

To try it without a camera or any permission, with a synthetic picture:

```sh
open dist/Glance.app --args --demo
```

The app is signed for your own Mac only. macOS may ask for the camera again after a rebuild.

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

## Development

```sh
blood check
blood lint
blood test
./scripts/test_native.sh
```

The last one tests the camera bridge against a scripted capture session. No test touches the camera.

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

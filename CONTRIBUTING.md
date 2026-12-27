# Contributing

Bug reports, ideas and changes are welcome. For anything large, open an issue first, so that nobody works
for nothing.

## Set up

You need macOS 15 or newer, the Xcode Command Line Tools and Blood 0.0.25 on your `PATH`.

```sh
blood check                  # types and ownership
blood lint                   # style and dead code
blood test                   # the app
./scripts/test_native.sh     # the camera bridge, under the address and undefined behavior sanitizers
./scripts/bundle_mac.sh      # dist/Glance.app
```

No test touches the camera: the app's tests use synthetic pictures, the bridge's a scripted capture
session. The app builds without an Apple certificate; it is then signed ad hoc.

## Before a pull request

- All five commands above pass, without warnings.
- A fix comes with a test that fails without it.
- State changes belong in `src/reducer.blood`, which has no input or output. Only `native/` calls Apple's
  camera frameworks.
- `native/camera_bridge.h` and `src/camera_sys.blood` describe the same functions. Change them together.
- A visible change comes with a picture, drawn with `build/Glance --headless-render out.png --scene NAME`.
- Use made up names, paths and faces in tests and pictures, never real ones. Commit no certificates, keys or
  Keychain profile names.

`./scripts/release.sh` makes the notarized download. It needs a paid Apple developer account, so you can
leave it alone.

What you send in is under the [MIT license](LICENSE), like the rest.

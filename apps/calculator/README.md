# Calculator

An Android calculator with a running history. Tap an earlier result to use it in
a new calculation, or hold it to copy the value. Scroll up to see older calculations.

Calculator uses [zui](https://github.com/fakelozic/zui), and
[zui-roid](https://github.com/fakelozic/zui-roid) to run it on Android. It shares its design and calculation rules with
[Tally](https://github.com/fakelozic/ryos/tree/main/apps/tally), the RyOS desktop calculator.

## Using Calculator

- Precedence and brackets: the `( )` key opens or closes the right one, open brackets close
  themselves at the end, and implicit multiplication works (`2π`, `2(3)`, `3√(4)`).
- Percent works the way people use it: `200 + 10%` is 220, and `50%` is 0.5.
- **Science** turns the phone on its side and adds fifteen keys: sin, cos, tan, ln, log, √, x²,
  xʸ, n!, π, e, mod, ±, eˣ and 1/x, with **Deg** / **Rad** beside **Basic**. Basic or the back
  gesture turns it upright again and keeps the sum. Upright it stays an everyday calculator.
- Hold the number, or a sum in the history, to copy its answer.
- Numbers too large or small to write out are shown as `1.049e-9`.
- An optional left column (upright) adds π, xʸ, √, x² and ±.
- Keys act as soon as they go down, with a haptic tick down and up. The sheet's **Vibration**
  switch turns every haptic off (they also follow the phone's own touch-feedback setting). `=` moves the sum up into the
  history as the answer rises into its place.
- Two looks in the sheet, each light, dark or following the system:
  - **Quiet**: no key faces, only Inter labels, and a solid papaya `=`. A press lights the
    label and gathers dots round it.
  - **Dot**: tiles with continuous corners, JetBrains Mono digits and a red `=`. A press runs
    light out from the finger inside the tile.
- Clear in the sheet dissolves the history in dots, with six seconds to undo it. Holding AC for
  two seconds does the same (sliding off the key calls it off).
- The history, the sum being typed, the look and the vibration switch are kept between runs, in
  one small file replaced whole.

## Build and test

Follow the [prerequisites](../../README.md#building), then run these commands from the repository root.

```sh
zig build test-calculator                      # the engine, history file, looks and scenes, on the PC
zig build calculator-shots -- DIR              # each scene's last frame as DIR/NAME.png, no phone needed
shared/android/apk.sh calculator install       # build, sign and install over adb
```

| File | What it does |
| --- | --- |
| `calculator.zig` | its part of the repo build: the library, zui-roid's Kotlin host, the tests and shots |
| `src/main.zig` | the Android entry point: zui-roid's `exportActivity` |
| `src/engine.zig` | keys → sum, working it out, numbers for people (pure, tested) |
| `src/screen.zig` | the screen: layout, keys, display and history, the sheet, animation |
| `src/theme.zig` | the two looks' colours, light and dark |
| `src/label.zig` | key labels and the ⌫ icon, and the soft copy Quiet's press light uses |
| `src/fonts.zig` | the faces: Inter (zui's copy) and JetBrains Mono |
| `src/history.zig` | what is kept between runs, and reading it back |
| `src/scenes.zig` | the screen played headless at the phone's size, for the tests and shots |
| `src/tests.zig` | the tests that run on the PC |

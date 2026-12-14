# Calculator

An everyday calculator for Android, a [zui](https://github.com/fakelozic/zui) app drawn from Zig
behind zui's `ZuiActivity`. It is the phone design of tally, the calculator in
[ryos](https://github.com/fakelozic/ryos) (`apps/tally/design/prototypes.html`), with the same
engine.

- The history is the display: answered sums sit above the one being typed; scroll up for older
  ones, and tap one to carry its answer on.
- Precedence and brackets: the `( )` key opens or closes the right one, open brackets close
  themselves at the end, and implicit multiplication works (`2π`, `2(3)`, `3√(4)`).
- Percent works the way people use it: `200 + 10%` is 220, and `50%` is 0.5.
- An optional left column adds π, xʸ, √, x² and ±.
- Keys act as soon as they go down, with a haptic tick down and up. The sheet's **Vibration**
  switch turns every haptic off (they also follow the phone's own touch-feedback setting). `=` moves the sum up into the
  history as the answer rises into its place.
- Two looks in the sheet, each light, dark or following the system:
  - **Quiet**: no key faces, only light Inter labels, and a solid papaya `=`. A press lights the
    label and gathers dots round it.
  - **Dot**: tiles with continuous corners, JetBrains Mono digits and a red `=`. A press runs
    light out from the finger inside the tile.
- Clear in the sheet dissolves the history in dots, with six seconds to undo it. Holding AC for
  two seconds does the same (sliding off the key calls it off).
- The history, the sum being typed, the look and the vibration switch are kept between runs, in
  one small file replaced whole.

```sh
zig build test-calculator                      # the engine, history file, looks and scenes, on the PC
zig build calculator-shots -- DIR              # each scene's last frame as DIR/NAME.png, no phone needed
shared/android/apk.sh calculator install       # build, sign and install over adb
```

| File | What it does |
| --- | --- |
| `calculator.zig` | its part of the repo build: the library, zui's Kotlin host, the tests and shots |
| `src/main.zig` | the Android entry point: `zui.android.exportActivity` |
| `src/engine.zig` | keys → sum, working it out, numbers for people (pure, tested) |
| `src/screen.zig` | the screen: layout, keys, display and history, the sheet, animation |
| `src/theme.zig` | the two looks' colours, light and dark |
| `src/label.zig` | key labels and the ⌫ icon, and the soft copy Quiet's press light uses |
| `src/fonts.zig` | the faces: Inter (zui's copy) and JetBrains Mono |
| `src/history.zig` | what is kept between runs, and reading it back |
| `src/scenes.zig` | the screen played headless at the phone's size, for the tests and shots |
| `src/tests.zig` | the tests that run on the PC |

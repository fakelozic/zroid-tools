# Calculator

An everyday calculator for Android, drawn on the GPU from Zig on the [kit](../../shared/android/kit).

- Precedence and brackets: the `( )` key opens or closes the right one, and implicit
  multiplication works (`2(3)`).
- Percent works the way people use it: `200 + 10%` is 220, and `50%` is 0.5.
- The result shows live as you type. Numbers are grouped by thousands and rounded to 15
  significant digits, so `0.1 + 0.2` is 0.3.
- Long-press the result to copy it. Hold ⌫ to clear. Tap a past result to use it again.
- History (24 entries), the expression and the theme are kept between runs.
- Three themes in the **Themes** sheet, each in light and dark (following the system):
  - **Material**: your wallpaper's Material You colours, with keys that square off under the finger.
  - **Brutal**: ink on paper, hard shadows the keys sink into, loud flat colours.
  - **Anime Pop**: candy colours, bubbly outlined keys, a thought-bubble display, and sparkles on `=`.

Every theme's text meets WCAG AA contrast, pressed keys included, and a test checks it
(`src/theme.zig`).

```sh
zig build test-calculator                  # the engine and the themes, on the PC
shared/android/apk.sh calculator install   # build, sign and install over adb
```

| File | What it does |
| --- | --- |
| `src/calc.zig` | the engine: keys → expression, evaluation, numbers for people (pure, tested) |
| `src/theme.zig` | the looks: palettes, shapes, contrast checks (pure, tested) |
| `src/app.zig` | the screen: layout, keys, display, history, themes sheet, saving |
| `src/main.zig` | the NativeActivity entry point |

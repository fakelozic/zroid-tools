//! The calculator's one screen, drawn by zui from the design prototype
//! (ryos/apps/tally/design/prototypes.html, the phone): the history is the display itself, the
//! sum and its answer under it, the keypad at the bottom (with an optional left column), and a
//! sheet for the look. Every size here is the prototype's, in logical pixels; `u` is a key cell's
//! shorter side.
//!
//! "Science" at the top left turns the phone on its side: the display goes to the left, and the
//! keypad has tally's fifteen science keys beside the everyday ones, in five full rows, so a key
//! is about as big as upright. "Basic", or back, turns it upright again. What is drawn follows the
//! window's shape, not the button: the window turns a moment after it is asked to.
//!
//! Holding the answer copies it, and holding a sum in the history copies its answer.
//!
//! Keys act when they go down (the prototype's `pointerdown`), with a haptic tick down and up
//! (the sheet's Vibration switch turns every haptic off). Holding AC for two seconds clears the
//! history, as the sheet's Clear does.
//! Quiet lights the label and gathers dots round it; Dot runs light out from the finger inside the
//! tile. = moves the sum up into the history as the answer rises into its place. Clear in the
//! sheet dissolves the history in dots, with six seconds to undo it.

const std = @import("std");
const zui = @import("zui");
const draw = zui.draw;
const text = zui.text;
const motion = zui.motion;
const Ui = zui.Ui;
const Rect = draw.Rect;
const Color = draw.Color;
const ms = motion.ms;

const engine = @import("engine.zig");
const history = @import("history.zig");
const theme = @import("theme.zig");
const fonts_mod = @import("fonts.zig");
const label_mod = @import("label.zig");
const Face = fonts_mod.Face;
const Label = label_mod.Label;

// ── curves (CSS's, as the prototype names them) ─────────────────────────────────────────────

/// CSS `cubic-bezier(x1, y1, x2, y2)` as a zui curve.
fn Bezier(comptime x1: f64, comptime y1: f64, comptime x2: f64, comptime y2: f64) type {
    return struct {
        fn coord(s: f64, a: f64, b: f64) f64 {
            const r = 1 - s;
            return 3 * r * r * s * a + 3 * r * s * s * b + s * s * s;
        }
        fn slopeOf(s: f64, a: f64, b: f64) f64 {
            const r = 1 - s;
            return 3 * r * r * a + 6 * r * s * (b - a) + 3 * s * s * (1 - b);
        }
        /// The curve's own parameter where its x is `t`.
        fn solve(t: f64) f64 {
            var s = t;
            for (0..8) |_| {
                const d = slopeOf(s, x1, x2);
                if (@abs(d) < 1e-6) break;
                s -= (coord(s, x1, x2) - t) / d;
            }
            if (s >= 0 and s <= 1 and @abs(coord(s, x1, x2) - t) < 1e-6) return s;
            // Newton wandered off: halve instead.
            var lo: f64 = 0;
            var hi: f64 = 1;
            s = t;
            for (0..40) |_| {
                if (coord(s, x1, x2) < t) lo = s else hi = s;
                s = (lo + hi) / 2;
            }
            return s;
        }
        fn value(t: f64) f64 {
            return coord(solve(t), y1, y2);
        }
        fn slope(t: f64) f64 {
            const s = solve(t);
            const dx = slopeOf(s, x1, x2);
            return if (@abs(dx) < 1e-9) 0 else slopeOf(s, y1, y2) / dx;
        }
        const curve: motion.Curve = .{ .custom = .{ .value = value, .slope = slope } };
    };
}

/// The left column and the switch's knob: quick, then a long settle.
const settle = Bezier(0.3, 0.7, 0.2, 1).curve;
/// The sheet and the = move.
const glide = Bezier(0.2, 0.8, 0.2, 1).curve;
/// CSS `ease`.
const ease = Bezier(0.25, 0.1, 0.25, 1).curve;
/// CSS `ease-out`.
const ease_out = Bezier(0, 0, 0.58, 1).curve;

/// A number that moves to each new target over a fixed time, from wherever it is (a CSS
/// transition).
const Tween = struct {
    from: f32,
    to: f32,
    at: u64 = 0,
    part: motion.Part,

    fn init(v: f32, length_ms: u64, curve: motion.Curve) Tween {
        return .{ .from = v, .to = v, .part = .{ .length = ms(length_ms), .curve = curve } };
    }

    fn valueAt(tw: Tween, now: u64) f32 {
        const p = tw.part.sample(tw.at, now).value;
        return tw.from + (tw.to - tw.from) * p;
    }

    /// Heads for `target` from now (the event's time), waiting `delay_ms` first.
    fn set(tw: *Tween, ui: *Ui, target: f32, delay_ms: u64) void {
        if (target == tw.to) return;
        const now = ui.eventTime();
        tw.from = if (ui.motion) tw.valueAt(now) else target;
        tw.to = target;
        tw.at = now;
        tw.part.start = ms(delay_ms);
    }

    fn jump(tw: *Tween, v: f32) void {
        tw.from = v;
        tw.to = v;
    }

    /// Where it is in this frame, asking for frames while it moves.
    fn get(tw: *Tween, ui: *Ui) f32 {
        if (tw.from == tw.to) return tw.to;
        const p = ui.progress(tw.part, tw.at);
        if (p >= 1) tw.from = tw.to;
        return tw.from + (tw.to - tw.from) * p;
    }
};

// ── the keys ────────────────────────────────────────────────────────────────────────────────

const Kind = enum { num, func, op, eq, rail, sci };

const KeyDef = struct {
    words: []const u8,
    kind: Kind,
    key: engine.Key,
    back: bool = false,
};

/// The 20 keys, row by row, then the left column from top to bottom, then the science keys row by
/// row, as tally has them. The left column's keys that come up most in everyday sums sit lowest,
/// where a thumb reaches: ± by 0, then x² and √, then xʸ, and π in the hardest corner.
pub const keys = [_]KeyDef{
    .{ .words = "AC", .kind = .func, .key = .clear },
    .{ .words = "( )", .kind = .func, .key = .bracket },
    .{ .words = "%", .kind = .func, .key = .pct },
    .{ .words = "÷", .kind = .op, .key = .{ .op = .div } },
    .{ .words = "7", .kind = .num, .key = .{ .digit = '7' } },
    .{ .words = "8", .kind = .num, .key = .{ .digit = '8' } },
    .{ .words = "9", .kind = .num, .key = .{ .digit = '9' } },
    .{ .words = "×", .kind = .op, .key = .{ .op = .mul } },
    .{ .words = "4", .kind = .num, .key = .{ .digit = '4' } },
    .{ .words = "5", .kind = .num, .key = .{ .digit = '5' } },
    .{ .words = "6", .kind = .num, .key = .{ .digit = '6' } },
    .{ .words = "−", .kind = .op, .key = .{ .op = .sub } },
    .{ .words = "1", .kind = .num, .key = .{ .digit = '1' } },
    .{ .words = "2", .kind = .num, .key = .{ .digit = '2' } },
    .{ .words = "3", .kind = .num, .key = .{ .digit = '3' } },
    .{ .words = "+", .kind = .op, .key = .{ .op = .add } },
    .{ .words = "0", .kind = .num, .key = .{ .digit = '0' } },
    .{ .words = ".", .kind = .num, .key = .point },
    .{ .words = "", .kind = .func, .key = .back, .back = true },
    .{ .words = "=", .kind = .eq, .key = .equals },
    .{ .words = "π", .kind = .rail, .key = .pi },
    .{ .words = "xʸ", .kind = .rail, .key = .{ .op = .pow } },
    .{ .words = "√", .kind = .rail, .key = .{ .func = .sqrt } },
    .{ .words = "x²", .kind = .rail, .key = .square },
    .{ .words = "±", .kind = .rail, .key = .negate },
    .{ .words = "sin", .kind = .sci, .key = .{ .func = .sin } },
    .{ .words = "cos", .kind = .sci, .key = .{ .func = .cos } },
    .{ .words = "tan", .kind = .sci, .key = .{ .func = .tan } },
    .{ .words = "ln", .kind = .sci, .key = .{ .func = .ln } },
    .{ .words = "log", .kind = .sci, .key = .{ .func = .log } },
    .{ .words = "√", .kind = .sci, .key = .{ .func = .sqrt } },
    .{ .words = "x²", .kind = .sci, .key = .square },
    .{ .words = "xʸ", .kind = .sci, .key = .{ .op = .pow } },
    .{ .words = "n!", .kind = .sci, .key = .fact },
    .{ .words = "π", .kind = .sci, .key = .pi },
    .{ .words = "e", .kind = .sci, .key = .e },
    .{ .words = "mod", .kind = .sci, .key = .{ .op = .mod } },
    .{ .words = "±", .kind = .sci, .key = .negate },
    .{ .words = "eˣ", .kind = .sci, .key = .exp },
    .{ .words = "1/x", .kind = .sci, .key = .inv },
};
const key_count = keys.len;
const main_count = 20;
/// Where the science keys begin: the left column's come before them.
pub const sci_first = 25;

/// The keypad's share of the screen (the prototype's grab handle settled on it).
const keypad_share = 0.49;
/// How long a press's light lasts.
const press_ms = 300;
/// How long AC is held to clear the history.
const hold_clear_ms = 2000;
/// How long a number is held to copy it: Android's own long press.
const hold_copy_ms = 400;
/// How long "Copied" stays before it fades, as in tally.
const copied_ms = 1500;
/// AC's place in `keys`.
const ac_key = 0;

// ── what the screen needs from Android ──────────────────────────────────────────────────────

/// What the view is told about the device. On the phone `main.zig` fills it from zui.android's
/// host; tests fill it themselves.
pub const Env = struct {
    insets: zui.android.Insets = .{},
    /// The system's edge-swipe strips (`Host.gestures`): the home swipe's at the bottom.
    gestures: zui.android.Insets = .{},
    /// The system's dark theme is on.
    night: bool = true,
    host: ?*zui.android.Host = null,
    /// The sheet's Vibration switch (`view` sets it from the settings).
    vibrate: bool = true,
    /// Tests count the haptics here, and find the last copied number.
    felt: ?*u32 = null,
    clip: ?*Clip = null,

    fn feel(e: Env, h: zui.android.Haptic) void {
        if (!e.vibrate) return;
        if (e.felt) |n| n.* += 1;
        if (e.host) |x| x.feel(h);
    }

    fn copy(e: Env, words: []const u8) bool {
        if (e.clip) |c| {
            c.* = .{ .len = words.len };
            @memcpy(c.buf[0..words.len], words);
            return true;
        }
        return if (e.host) |x| x.copy(words) else false;
    }
};

/// A clipboard for the tests.
pub const Clip = struct {
    buf: [engine.max_text]u8 = undefined,
    len: usize = 0,

    pub fn words(c: *const Clip) []const u8 {
        return c.buf[0..c.len];
    }
};

// ── state ───────────────────────────────────────────────────────────────────────────────────

const Press = struct { key: u8, at: u64, x: f32, y: f32 };

/// The = move: what the old layout was, so the sum can shrink into the history from where it
/// was and the answer rise from the line under it.
const Tape = struct {
    at: u64,
    /// The sum's size on its own line before =.
    sum_size: f32,
    /// The answer line's size before =.
    res_size: f32,
    /// How far the older rows rise.
    rows_dy: f32,
};

/// A number held down, to be copied.
const Hold = struct { at: u64, what: union(enum) { shown, answer: f64 } };

/// What "Copied" is about: the number on screen, or an answer from the history, which it names.
const Copied = struct { at: u64, answer: ?f64 };

const Wipe = struct {
    /// When it starts.
    at: u64,
    /// Backwards: the undo bringing the history back.
    back: bool,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    saved: history.Saved = .{},
    hist: history.History,
    /// What Clear took, while it can be undone.
    undo: history.History,
    data_dir: []const u8 = "",
    /// The phone is to be on its side, with the science keys. Not kept: it starts upright.
    science: bool = false,

    look_t: Tween = .init(0, 250, ease),
    dark_t: Tween = .init(1, 250, ease),
    rail_t: Tween = .init(0, 380, settle),
    rail_keys: Tween = .init(0, 160, ease_out),
    sheet_open: bool = false,
    sheet_t: Tween = .init(0, 300, glide),
    scrim_t: Tween = .init(0, 260, ease_out),
    switch_bg: Tween = .init(0, 250, ease_out),
    switch_knob: Tween = .init(0, 250, settle),
    feel_bg: Tween = .init(1, 250, ease_out),
    feel_knob: Tween = .init(1, 250, settle),
    tile_on: [2]Tween = .{ .init(1, 250, ease_out), .init(0, 250, ease_out) },
    sky_t: Tween = .init(1, 420, ease),
    morph_t: Tween = .init(1, 450, settle),
    rays_t: Tween = .init(0, 300, ease),
    stars_a: Tween = .init(1, 300, ease),
    stars_s: Tween = .init(1, 450, settle),
    live_t: Tween = .init(1, 220, ease_out),
    toast_t: Tween = .init(0, 220, ease_out),
    /// The tracks start where the saved state says (`settle`), on the first frame.
    settled: bool = false,

    presses: [8]?Press = @splat(null),
    lit_at: [key_count]u64 = @splat(0),
    /// A key held down in the home swipe's strip: it acts when the finger lifts (see `keypad`).
    held_low: [key_count]bool = @splat(false),
    /// When AC went down, while it is held on its key: at `hold_clear_ms` the history clears.
    ac_down: ?u64 = null,

    /// How far the history is scrolled up from its newest sum.
    scroll: motion.Track = .{ .tolerance = .pixels },
    scroll_from: f32 = 0,
    scroll_grab: [2]f32 = .{ 0, 0 },
    scrolling: bool = false,
    /// The drag it took to start scrolling, taken off so the history doesn't jump by it.
    scroll_slop: f32 = 0,

    hold: ?Hold = null,
    /// The hold did its work: the finger coming up does nothing more.
    held_done: bool = false,
    copied: ?Copied = null,
    copied_t: Tween = .init(0, 220, ease_out),

    tape: ?Tape = null,
    toast_at: ?u64 = null,
    toast_n: usize = 0,
    wipe: ?Wipe = null,
    masks: label_mod.Masks(key_count) = .{},

    pub fn init(gpa: std.mem.Allocator) App {
        return .{ .gpa = gpa, .hist = .init(gpa), .undo = .init(gpa) };
    }

    pub fn deinit(app: *App) void {
        app.hist.deinit();
        app.undo.deinit();
        app.masks.deinit(app.gpa);
    }

    /// Starts afresh from what was kept. Android can start the screen again in a process that is
    /// still running, with this app as it was left: read on top of that, every sum would be there
    /// twice.
    pub fn load(app: *App, dir: []const u8) void {
        const gpa = app.gpa;
        app.deinit();
        app.* = .init(gpa);
        app.data_dir = dir;
        history.load(gpa, dir, &app.saved, &app.hist);
    }

    /// Keeps everything now.
    pub fn save(app: *App) void {
        history.save(app.gpa, app.data_dir, &app.saved, &app.hist);
    }

    fn dark(app: *const App, env: Env) bool {
        return switch (app.saved.settings.mode) {
            .system => env.night,
            .dark => true,
            .light => false,
        };
    }
};

// ── layout ──────────────────────────────────────────────────────────────────────────────────

pub const Geo = struct {
    /// The whole window, and the part the system bars leave.
    win: Rect,
    safe: Rect,
    /// On its side: the display at the left, the science and everyday keys at the right.
    wide: bool,
    look_btn: Rect,
    /// The display's inside: the history, the sum and the answer line.
    disp: Rect,
    /// The keypad's grid, inside its padding.
    grid: Rect,
    row_h: f32,
    row_gap: f32,
    col_gap: f32,
    rail_w: f32,
    main_w: f32,
    u: f32,

    pub fn of(size: [2]u32, insets: zui.android.Insets, look: theme.Look, rail: f32) Geo {
        const win: Rect = .{ .w = @floatFromInt(size[0]), .h = @floatFromInt(size[1]) };
        const safe: Rect = .{
            .x = insets.left,
            .y = insets.top,
            .w = @max(win.w - insets.left - insets.right, 0),
            .h = @max(win.h - insets.top - insets.bottom, 0),
        };
        if (win.w > win.h) return onSide(win, safe, look);
        const kh = @round(safe.h * keypad_share);
        const keys_top = safe.bottom() - kh;
        const pad: [4]f32 = switch (look) {
            // top, right, bottom, left. The bottom is 3 more than the prototype's: the phone's
            // round screen corners cut into the bottom keys' corners.
            .quiet => .{ 2, 14, 11, 8 + (6 - 8) * rail },
            .dot => .{ 0, 11, 9, 11 + (6 - 11) * rail },
        };
        const row_gap: f32 = if (look == .quiet) 2 else 0;
        const col_gap: f32 = if (look == .quiet) 6 else 0;
        const grid: Rect = .{
            .x = safe.x + pad[3],
            .y = keys_top + pad[0],
            .w = @max(safe.w - pad[1] - pad[3], 0),
            .h = @max(kh - pad[0] - pad[2], 0),
        };
        // Five columns (the left one may be 0 wide) and their four gaps.
        const main_w = @max(grid.w - 4 * col_gap, 0) / (4 + 0.64 * rail);
        const row_h = @max(grid.h - 4 * row_gap, 0) / 5;
        const top = safe.y + 44;
        return .{
            .win = win,
            .safe = safe,
            .wide = false,
            .look_btn = .{ .x = safe.right() - 14 - 40, .y = safe.y + 4, .w = 40, .h = 40 },
            .disp = .{ .x = safe.x + 26, .y = top, .w = @max(safe.w - 52, 0), .h = @max(keys_top - 12 - top, 0) },
            .grid = grid,
            .row_h = row_h,
            .row_gap = row_gap,
            .col_gap = col_gap,
            .rail_w = 0.64 * rail * main_w,
            .main_w = main_w,
            .u = @max(28, @floor(@min(main_w, row_h))),
        };
    }

    fn onSide(win: Rect, safe: Rect, look: theme.Look) Geo {
        // The keys need seven columns; a third for the display leaves them as big as upright.
        const left_w = @round(safe.w * 0.34);
        const pad: f32 = if (look == .quiet) 6 else 9;
        const gap: [2]f32 = if (look == .quiet) .{ 6, 2 } else .{ 0, 0 };
        const grid: Rect = .{
            .x = safe.x + left_w,
            .y = safe.y + pad,
            .w = @max(safe.w - left_w - 11, 0),
            .h = @max(safe.h - 2 * pad, 0),
        };
        const main_w = @max(grid.w - 6 * gap[0], 0) / 7;
        const row_h = @max(grid.h - 4 * gap[1], 0) / 5;
        const top = safe.y + 48;
        const disp: Rect = .{ .x = safe.x + 20, .y = top, .w = @max(left_w - 20 - 20, 0), .h = @max(safe.bottom() - 14 - top, 0) };
        return .{
            .win = win,
            .safe = safe,
            .wide = true,
            .look_btn = .{ .x = disp.right() - 40 + 7, .y = safe.y + 8, .w = 40, .h = 40 },
            .disp = disp,
            .grid = grid,
            .row_h = row_h,
            .row_gap = gap[1],
            .col_gap = gap[0],
            .rail_w = 0,
            .main_w = main_w,
            .u = @max(28, @floor(@min(main_w, row_h))),
        };
    }

    /// Key `i`'s cell: where a finger counts. Empty for a key this layout doesn't have.
    pub fn cell(g: Geo, i: usize) Rect {
        if (g.wide) {
            if (i >= main_count and i < sci_first) return .{};
            const n = if (i < main_count) i else i - sci_first;
            const across: usize = if (i < main_count) 4 else 3;
            const col: f32 = @floatFromInt(n % across + @as(usize, if (i < main_count) 3 else 0));
            const down: f32 = @floatFromInt(n / across);
            return .{ .x = g.grid.x + col * (g.main_w + g.col_gap), .y = g.grid.y + down * (g.row_h + g.row_gap), .w = g.main_w, .h = g.row_h };
        }
        if (i >= sci_first) return .{};
        const row: f32 = @floatFromInt(if (i < main_count) i / 4 else i - main_count);
        const y = g.grid.y + row * (g.row_h + g.row_gap);
        if (i >= main_count) return .{ .x = g.grid.x, .y = y, .w = g.rail_w, .h = g.row_h };
        const col: f32 = @floatFromInt(i % 4);
        return .{ .x = g.grid.x + g.rail_w + g.col_gap + col * (g.main_w + g.col_gap), .y = y, .w = g.main_w, .h = g.row_h };
    }
};

// ── text helpers ────────────────────────────────────────────────────────────────────────────

fn style(face: Face, size: f32) text.Style {
    return .{ .face = face.id(), .size = size };
}

fn lineOf(ui: *Ui, s: text.Style) f32 {
    return ui.fonts.get(s.face).lineHeight(s.size);
}

/// The biggest size up to `base` at which `words` fits `room` (the prototype's `fit`).
fn fitSize(ui: *Ui, face: Face, words: []const u8, base: f32, min: f32, room: f32) f32 {
    const need = text.measure(ui.fonts, style(face, base), words);
    if (room > 0 and need > room) return @max(min, @floor(base * room / need));
    return base;
}

/// One line drawn with its right edge at `right` and its line box (`line` tall, CSS-style: the
/// glyphs' own box centred in it) ending at `bottom`.
fn rightLine(ui: *Ui, s: text.Style, words: []const u8, right: f32, bottom: f32, line: f32, color: Color) void {
    if (words.len == 0 or color.a <= 0) return;
    const w = text.measure(ui.fonts, s, words);
    const top = bottom - line + (line - lineOf(ui, s)) / 2;
    _ = text.render.addMeasured(&ui.list, ui.fonts, s, right - w, top, color, words, w, null) catch |e| ui.fail(e);
}

fn element(ui: *Ui, name: []const u8) void {
    ui.list.element(zui.ui.id.of(ui.scopeId(), name)) catch |e| ui.fail(e);
}

fn elementN(ui: *Ui, name: []const u8, n: u64) void {
    ui.list.element(zui.ui.id.ofValue(zui.ui.id.of(ui.scopeId(), name), n)) catch |e| ui.fail(e);
}

fn box(ui: *Ui, rect: Rect, s: draw.BoxStyle, shadow: ?draw.Shadow) void {
    ui.list.box(rect, s, shadow) catch |e| ui.fail(e);
}

fn circle(ui: *Ui, cx: f32, cy: f32, r: f32, color: Color) void {
    box(ui, .{ .x = cx - r, .y = cy - r, .w = 2 * r, .h = 2 * r }, .{ .radius = r, .exponent = draw.circle_exponent, .fill = color }, null);
}

fn faded(c: Color, a: f32) Color {
    return c.withAlpha(c.a * a);
}

// ── the view ────────────────────────────────────────────────────────────────────────────────

/// Draws the screen for `ui.time()` and acts on what the hand did.
pub fn view(ui: *Ui, app: *App, given: Env) void {
    const settings = &app.saved.settings;
    var env = given;
    env.vibrate = settings.vibrate;
    const dark = app.dark(env);
    if (!app.settled) {
        app.settled = true;
        settle_tracks(app, dark);
    }
    app.look_t.set(ui, if (settings.look == .dot) 1 else 0, 0);
    app.dark_t.set(ui, if (dark) 1 else 0, 0);
    setRail(app, ui, settings.rail);
    setSwitch(ui, &app.feel_bg, &app.feel_knob, settings.vibrate);
    setMode(app, ui, dark);
    if (env.host) |h| {
        h.lightBars(!dark);
        h.catchBack(app.sheet_open or app.science);
        h.turn(if (app.science) .landscape else .portrait);
    }

    const look_t = app.look_t.get(ui);
    const dark_t = app.dark_t.get(ui);
    const quiet = theme.mixed(&theme.quiet_light, &theme.quiet_dark, dark_t);
    const dot = theme.mixed(&theme.dot_light, &theme.dot_dark, dark_t);
    const pal = theme.mixed(&quiet, &dot, look_t);
    const look = settings.look;
    const rail = app.rail_t.get(ui);
    const g = Geo.of(ui.info.size, env.insets, look, rail);

    ui.column(.{});
    defer ui.end();
    _ = ui.place(g.win.w, g.win.h);

    element(ui, "bg");
    box(ui, g.win, .{ .fill = pal.bg }, null);

    // Input first, top-most last (a later handle is on top), so the frame draws what it did.
    const sheet_t = app.sheet_t.get(ui);
    keypad(ui, app, env, g);
    display(ui, app, env, g, &pal);
    lookButton(ui, app, env, g, &pal);
    topWords(ui, app, env, g, &pal);
    toast(ui, app, env, g, &pal);
    sheet(ui, app, env, g, &pal, &quiet, &dot, sheet_t);
}

fn settle_tracks(app: *App, dark: bool) void {
    const s = app.saved.settings;
    const d: f32 = if (dark) 1 else 0;
    const r: f32 = if (s.rail) 1 else 0;
    app.look_t.jump(if (s.look == .dot) 1 else 0);
    app.dark_t.jump(d);
    app.rail_t.jump(r);
    app.rail_keys.jump(r);
    app.switch_bg.jump(r);
    app.switch_knob.jump(r);
    const f: f32 = if (s.vibrate) 1 else 0;
    app.feel_bg.jump(f);
    app.feel_knob.jump(f);
    app.tile_on[0].jump(if (s.look == .quiet) 1 else 0);
    app.tile_on[1].jump(if (s.look == .dot) 1 else 0);
    app.sky_t.jump(d);
    app.morph_t.jump(d);
    app.rays_t.jump(1 - d);
    app.stars_a.jump(d);
    app.stars_s.jump(d);
    app.live_t.jump(if (app.saved.calc.done) 0 else 1);
}

fn setRail(app: *App, ui: *Ui, on: bool) void {
    const v: f32 = if (on) 1 else 0;
    app.rail_t.set(ui, v, 0);
    setSwitch(ui, &app.switch_bg, &app.switch_knob, on);
    // The column's keys fade out at once and in once it has opened most of the way.
    app.rail_keys.part.length = ms(if (on) 220 else 160);
    app.rail_keys.set(ui, v, if (on) 200 else 0);
}

fn setSwitch(ui: *Ui, bg: *Tween, knob: *Tween, on: bool) void {
    const v: f32 = if (on) 1 else 0;
    bg.set(ui, v, 0);
    knob.set(ui, v, 0);
}

fn setMode(app: *App, ui: *Ui, dark: bool) void {
    const v: f32 = if (dark) 1 else 0;
    app.sky_t.set(ui, v, 0);
    app.morph_t.set(ui, v, 0);
    // The rays come back a moment after the disc starts to shrink; the stars come out once the
    // moon is most of the way there.
    app.rays_t.set(ui, 1 - v, if (dark) 0 else 80);
    app.stars_a.set(ui, v, if (dark) 150 else 0);
    app.stars_s.set(ui, v, if (dark) 150 else 0);
}

// ── keypad ──────────────────────────────────────────────────────────────────────────────────

/// What key `i` looks like in `look`.
const KeyLook = struct {
    label: Label,
    ink: Color,
    /// Its face, if it has one, and the face's shape.
    face: ?Rect,
    face_color: Color,
    radius: f32,
    exponent: f32,
    /// A press: light out from the finger in the face (burst), or dots round the label (glow).
    burst: bool,
    light: Color,
    /// Quiet's label colour for the moment after a press.
    lit: ?Color,
};

fn keyLook(i: usize, look: theme.Look, cell: Rect, u: f32, pal: *const theme.Palette) KeyLook {
    const k = keys[i];
    const tabular = k.kind == .num;
    switch (look) {
        .quiet => {
            const face: Face = if (k.kind == .rail) .display else .light;
            const size: f32 = switch (k.kind) {
                .num, .eq => 0.46,
                .func => 0.36,
                .op => 0.54,
                .rail => 0.3,
                .sci => 0.32,
            };
            var s = style(face, size * u);
            s.tabular = tabular;
            const label: Label = if (k.back) .{ .back = 0.4 * u } else .{ .text = .{ .words = k.words, .style = s } };
            const ink = switch (k.kind) {
                .num => pal.key_ink,
                .func => pal.fn_ink,
                .op => pal.op_ink,
                .eq => pal.eq_ink,
                .rail => pal.muted,
                .sci => pal.sci_ink,
            };
            if (k.kind == .eq) {
                const d = 0.84 * u;
                const f: Rect = .{ .x = cell.x + (cell.w - d) / 2, .y = cell.y + (cell.h - d) / 2, .w = d, .h = d };
                return .{ .label = label, .ink = ink, .face = f, .face_color = pal.eq, .radius = d / 2, .exponent = draw.circle_exponent, .burst = true, .light = pal.eq_ink, .lit = null };
            }
            return .{
                .label = label,
                .ink = ink,
                .face = null,
                .face_color = .transparent,
                .radius = 0,
                .exponent = 2,
                .burst = false,
                .light = pal.op_ink,
                .lit = if (k.kind == .op) pal.ink else pal.op_ink,
            };
        },
        .dot => {
            const face: Face = if (k.kind == .num) .mono else .display;
            const size: f32 = switch (k.kind) {
                .num, .op, .eq => 0.42,
                .func => 0.34,
                .rail => 0.3,
                .sci => 0.3,
            };
            var s = style(face, size * u);
            s.tabular = tabular;
            const label: Label = if (k.back) .{ .back = 0.4 * u } else .{ .text = .{ .words = k.words, .style = s } };
            // Face, label, light.
            const c: [3]Color = switch (k.kind) {
                .num => .{ pal.key, pal.key_ink, pal.ink },
                .func => .{ pal.fn_face, pal.fn_ink, pal.ink },
                .op => .{ pal.op, pal.op_ink, pal.op_ink },
                .eq => .{ pal.eq, pal.eq_ink, pal.eq_ink },
                .rail => .{ Color.transparent, pal.muted, pal.ink },
                .sci => .{ pal.sci, pal.sci_ink, pal.ink },
            };
            const fill, const ink, const light = c;
            return .{
                .label = label,
                .ink = ink,
                .face = cell.inset(3.5),
                .face_color = fill,
                .radius = 0.3 * u,
                .exponent = 4,
                .burst = true,
                .light = light,
                .lit = null,
            };
        },
    }
}

fn keypad(ui: *Ui, app: *App, env: Env, g: Geo) void {
    const now = ui.time();
    const rail_a = app.rail_keys.get(ui);
    // Presses first: a key acts as it goes down, for fast typing. Not in the strip at the bottom
    // where a swipe up goes home (there with the gesture bar hidden too): a swipe starts with a
    // touch down, and the system takes it away only once it moves. A key touched there acts when
    // the finger lifts on it; a swipe ends in a cancel, and presses nothing.
    const low = g.win.h - env.gestures.bottom;
    var handles: [key_count]?zui.ui.drag.Handle = @splat(null);
    for (0..key_count) |i| {
        const cell = g.cell(i);
        if (cell.w < 1 or (keys[i].kind == .rail and rail_a <= 0 and !app.saved.settings.rail)) continue;
        var name: [8]u8 = undefined;
        const h = ui.handle(std.fmt.bufPrint(&name, "key{d}", .{i}) catch unreachable, cell);
        handles[i] = h;
        while (ui.dragged(h)) |d| switch (d.phase) {
            .grab => {
                if (env.gestures.bottom > 0 and d.y >= low) {
                    app.held_low[i] = true;
                    continue;
                }
                env.feel(.press);
                hitKey(ui, app, g, i, d.x, d.y);
                if (i == ac_key) app.ac_down = ui.eventTime();
            },
            .release => {
                if (i == ac_key) app.ac_down = null;
                if (!app.held_low[i]) {
                    env.feel(.release);
                    continue;
                }
                app.held_low[i] = false;
                if (!cell.contains(d.x, d.y)) continue;
                env.feel(.press);
                hitKey(ui, app, g, i, d.x, d.y);
            },
            .cancel => {
                app.held_low[i] = false;
                if (i == ac_key) app.ac_down = null;
            },
            // Sliding off AC lets go of the hold.
            .move => if (i == ac_key and !cell.contains(d.x, d.y)) {
                app.ac_down = null;
            },
        };
    }
    if (app.ac_down) |at| {
        const due = at + ms(hold_clear_ms);
        if (now >= due) {
            app.ac_down = null;
            if (app.hist.items().len > 0) {
                env.feel(.long_press);
                clearHistory(app, ui, 0);
            }
        } else ui.request(.{ .at = due });
    }

    const pal_now = currentPalette(app, ui);
    for (0..key_count) |i| {
        const cell = g.cell(i);
        if (cell.w < 1) continue;
        const in_rail = keys[i].kind == .rail;
        const alpha: f32 = if (in_rail) rail_a else 1;
        if (alpha <= 0) continue;
        const kl = keyLook(i, app.saved.settings.look, cell, g.u, &pal_now);
        elementN(ui, "key", i);
        if (in_rail) ui.list.pushClip(cell) catch |e| ui.fail(e);
        defer if (in_rail) ui.list.popClip() catch |e| ui.fail(e);
        if (kl.face) |f| if (kl.face_color.a > 0) {
            box(ui, f, .{ .radius = kl.radius, .exponent = kl.exponent, .fill = faded(kl.face_color, alpha) }, null);
        };
        // With reduced motion a held key only darkens, as the prototype's :active does.
        if (!ui.motion) if (handles[i]) |h| if (h.held) if (kl.face) |f| {
            box(ui, f, .{ .radius = kl.radius, .exponent = kl.exponent, .fill = faded(kl.ink, 0.16) }, null);
        };
        if (ui.motion) pressLight(ui, app, i, kl, cell, now);
        var ink = kl.ink;
        if (kl.lit) |lit| if (app.lit_at[i] != 0) {
            // The accent at once for 110 ms, then back over 0.4 s.
            const fade = ui.progress(.{ .start = ms(110), .length = ms(400), .curve = ease_out }, app.lit_at[i]);
            ink = lit.mix(kl.ink, fade);
            if (fade >= 1) app.lit_at[i] = 0;
        };
        label_mod.add(&ui.list, ui.fonts, kl.label, cell, faded(ink, alpha)) catch |e| ui.fail(e);
    }
}

fn currentPalette(app: *App, ui: *Ui) theme.Palette {
    const look_t = app.look_t.get(ui);
    const dark_t = app.dark_t.get(ui);
    const quiet = theme.mixed(&theme.quiet_light, &theme.quiet_dark, dark_t);
    const dot = theme.mixed(&theme.dot_light, &theme.dot_dark, dark_t);
    return theme.mixed(&quiet, &dot, look_t);
}

fn addPress(app: *App, p: Press) void {
    // A key's new press replaces its old one; otherwise a free slot, or the oldest.
    var slot: usize = 0;
    var oldest: u64 = std.math.maxInt(u64);
    for (app.presses, 0..) |q, i| {
        if (q) |old| {
            if (old.key == p.key) {
                slot = i;
                break;
            }
            if (old.at < oldest) {
                oldest = old.at;
                slot = i;
            }
        } else if (oldest != 0) {
            oldest = 0;
            slot = i;
        }
    }
    app.presses[slot] = p;
}

fn pressLight(ui: *Ui, app: *App, i: usize, kl: KeyLook, cell: Rect, now: u64) void {
    for (&app.presses) |*slot| {
        const p = slot.* orelse continue;
        if (p.key != i) continue;
        const t = @as(f32, @floatFromInt(now -| p.at)) / @as(f32, @floatFromInt(ms(press_ms)));
        if (t >= 1) {
            slot.* = null;
            continue;
        }
        ui.request(.frame);
        if (kl.burst) {
            const f = kl.face orelse cell;
            ui.list.dithered(f, .{ .burst = .{ .radius = kl.radius, .exponent = kl.exponent, .light = .{
                .from = .{ p.x, p.y },
                .t = t,
                .color = kl.light,
            } } }) catch |e| ui.fail(e);
        } else if (app.masks.get(app.gpa, ui.fonts, ui.info.scale, i, kl.label, cell)) |m| {
            ui.list.glow(m.rect, .{ .t = t, .color = kl.light }, m.w, m.h, m.near) catch |e| ui.fail(e);
        }
    }
}

/// Key `i` pressed at (x, y): its light, its burst from there, and what it does.
fn hitKey(ui: *Ui, app: *App, g: Geo, i: usize, x: f32, y: f32) void {
    const at = ui.eventTime();
    app.lit_at[i] = at;
    addPress(app, .{ .key = @intCast(i), .at = at, .x = x, .y = y });
    pressKey(ui, app, g, keys[i].key);
}

fn pressKey(ui: *Ui, app: *App, g: Geo, key: engine.Key) void {
    const calc = &app.saved.calc;
    // A key takes the line back from "Copied".
    app.copied = null;
    app.copied_t.jump(0);
    if (key != .equals) {
        var answered: ?f64 = null;
        _ = calc.press(key, &answered);
        app.live_t.set(ui, if (calc.done) 0 else 1, 0);
        return;
    }
    if (calc.len == 0 or calc.done) return;
    // What the screen shows now, for the move.
    var sum_buf: [engine.max_shown]u8 = undefined;
    const sum = engine.show(calc.sum(), &sum_buf);
    var res_buf: [engine.max_signed + 2]u8 = undefined;
    const res = previewText(calc, &res_buf);
    const disp_face: Face = if (app.saved.settings.look == .dot) .mono else .display;
    const sum_size = fitSize(ui, disp_face, sum, big_sum, 16, g.disp.w);
    const res_size = fitSize(ui, disp_face, res, 24, 13, g.disp.w);

    var answered: ?f64 = null;
    if (calc.press(.equals, &answered) != .answered) return;
    const v = answered.?;
    app.hist.add(sum, v, history.nowMs()) catch {};
    // The older rows rise by the new row (and a new day's heading), and by the change in the
    // lines under them; only when the newest was in view.
    const was_bottom = app.scroll.value(ui.time()) < 1;
    app.scroll.jump(0) catch {};
    const old_lines = 1.22 * sum_size + 1.2 * res_size;
    var ans_buf: [engine.max_signed]u8 = undefined;
    const answer = engine.signed(v, &ans_buf);
    const new_size = fitSize(ui, disp_face, answer, big_answer, 16, g.disp.w);
    const new_lines = 1.22 * new_size + 1.2 * 24.0;
    const items = app.hist.items();
    const added = rowHeight(ui, app.saved.settings.look) + if (items.len < 2 or history.Day.of(items[items.len - 2].ms).n != history.Day.of(items[items.len - 1].ms).n) dayHeight(ui) else 0;
    app.tape = .{
        .at = ui.eventTime(),
        .sum_size = sum_size,
        .res_size = res_size,
        .rows_dy = if (was_bottom) added + new_lines - old_lines else 0,
    };
    app.live_t.jump(0);
    app.save();
}

fn previewText(calc: *const engine.Calc, buf: *[engine.max_signed + 2]u8) []const u8 {
    const v = calc.preview() orelse return "";
    var f: [engine.max_signed]u8 = undefined;
    const s = engine.signed(v, &f);
    // "=10", without a space, as the sum above it.
    return std.fmt.bufPrint(buf, "={s}", .{s}) catch "";
}

// ── copying ─────────────────────────────────────────────────────────────────────────────────

/// Copies what is held once it has been held long enough. The number goes without separators, as
/// every program reads it.
fn copyHeld(ui: *Ui, app: *App, env: Env) void {
    const h = app.hold orelse return;
    const due = h.at + ms(hold_copy_ms);
    if (ui.time() < due) return ui.request(.{ .at = due });
    app.hold = null;
    const v = switch (h.what) {
        .shown => app.saved.calc.value(),
        .answer => |v| v,
    } orelse return;
    var buf: [engine.max_text]u8 = undefined;
    if (!env.copy(engine.plain(v, &buf))) return;
    app.held_done = true;
    env.feel(.long_press);
    app.copied = .{ .at = due, .answer = if (h.what == .answer) v else null };
    app.copied_t.set(ui, 1, 0);
}

/// How much "Copied" shows in the line under the sum, 0 to 1.
fn copiedNow(ui: *Ui, app: *App) f32 {
    const c = app.copied orelse return 0;
    const until = c.at + ms(copied_ms);
    if (ui.time() < until) ui.request(.{ .at = until }) else app.copied_t.set(ui, 0, 0);
    const a = app.copied_t.get(ui);
    if (a <= 0 and app.copied_t.to == 0) app.copied = null;
    return a;
}

// ── display ─────────────────────────────────────────────────────────────────────────────────

const row_pad = 3;
/// How far a finger moves on the history before it scrolls rather than taps.
const scroll_slop: f32 = 8;
/// The big number: the sum being typed, then the answer after =.
const big_sum = 52;
const big_answer = 64;
/// A history row's sum, then its answer under it.
const row_sum = 18;
const row_answer = 24;

fn rowFace(look: theme.Look) Face {
    return if (look == .dot) .mono else .text;
}

fn rowHeight(ui: *Ui, look: theme.Look) f32 {
    const f = rowFace(look);
    return row_pad + lineOf(ui, style(f, row_sum)) + lineOf(ui, style(f, row_answer)) + row_pad;
}

fn dayHeight(ui: *Ui) f32 {
    return 12 + lineOf(ui, style(.text, 11)) + 4;
}

fn display(ui: *Ui, app: *App, env: Env, g: Geo, pal: *const theme.Palette) void {
    const now = ui.time();
    const look = app.saved.settings.look;
    const calc = &app.saved.calc;
    const disp_face: Face = if (look == .dot) .mono else .display;
    const room = g.disp.w;

    // The sum (or the answer) and the line under it.
    var expr_buf: [engine.max_shown]u8 = undefined;
    const expr = if (calc.done and calc.len == 1 and calc.tokens[0] == .num)
        engine.signed(calc.tokens[0].num, expr_buf[0..engine.max_signed])
    else
        engine.show(calc.sum(), &expr_buf);
    const empty = calc.len == 0;
    const expr_words = if (empty) "0" else expr;
    const expr_size = fitSize(ui, disp_face, expr_words, if (calc.done) big_answer else big_sum, 16, room);
    var res_buf: [engine.max_signed + 2]u8 = undefined;
    const res: []const u8 = if (calc.failed) |f| f.text() else if (!calc.done) previewText(calc, &res_buf) else "";
    const res_size = fitSize(ui, disp_face, res, 24, 13, room);
    const res_line = 1.2 * res_size;
    const expr_line = 1.22 * expr_size;
    const right = g.disp.right();
    const res_bottom = g.disp.bottom();
    const expr_bottom = res_bottom - res_line;
    const scroll_rect: Rect = .{ .x = g.disp.x, .y = g.disp.y, .w = g.disp.w, .h = @max(expr_bottom - expr_line - g.disp.y, 0) };

    // Holding the number copies it.
    const shown: Rect = .{ .x = g.disp.x, .y = scroll_rect.bottom(), .w = g.disp.w, .h = res_bottom - scroll_rect.bottom() };
    const hs = ui.handle("shown", shown);
    while (ui.dragged(hs)) |d| switch (d.phase) {
        .grab => app.hold = .{ .at = ui.eventTime(), .what = .shown },
        .move => if (@max(@abs(d.dx), @abs(d.dy)) > scroll_slop) {
            app.hold = null;
        },
        .release, .cancel => {
            app.hold = null;
            app.held_done = false;
        },
    };

    // The = move.
    var tape_p: f32 = 1;
    if (app.tape) |t| {
        tape_p = ui.progress(.{ .length = ms(340), .curve = glide }, t.at);
        if (tape_p >= 1) app.tape = null;
    }

    history_rows(ui, app, g, scroll_rect, pal, tape_p, now);
    copyHeld(ui, app, env);

    element(ui, "expr");
    ui.list.pushClip(.{ .x = g.safe.x, .y = g.disp.y, .w = g.safe.w, .h = g.disp.h + 12 }) catch |e| ui.fail(e);
    if (app.tape) |t| {
        // The answer rises from the line under the sum and grows into place.
        const from_line = 1.2 * t.res_size;
        const scale = std.math.lerp(from_line / expr_line, 1, tape_p);
        const bottom = std.math.lerp(res_bottom, expr_bottom, tape_p);
        rightLine(ui, style(disp_face, expr_size * scale), expr_words, right, bottom, expr_line * scale, pal.ink);
    } else {
        rightLine(ui, style(disp_face, expr_size), expr_words, right, expr_bottom, expr_line, if (empty) pal.muted else pal.ink);
    }
    element(ui, "res");
    const copied_a = copiedNow(ui, app);
    rightLine(ui, style(disp_face, res_size), res, right, res_bottom, res_line, faded(if (calc.failed != null) pal.err else pal.muted, 1 - copied_a));
    if (app.copied) |c| {
        var number: [engine.max_signed]u8 = undefined;
        var buf: [engine.max_signed + 8]u8 = undefined;
        const words = if (c.answer) |v| std.fmt.bufPrint(&buf, "Copied {s}", .{engine.signed(v, &number)}) catch "Copied" else "Copied";
        rightLine(ui, style(disp_face, fitSize(ui, disp_face, words, 16, 11, room)), words, right, res_bottom, res_line, faded(pal.muted, copied_a));
    }
    ui.list.popClip() catch |e| ui.fail(e);
}

fn history_rows(ui: *Ui, app: *App, g: Geo, area: Rect, pal: *const theme.Palette, tape_p: f32, now: u64) void {
    const look = app.saved.settings.look;
    const face = rowFace(look);
    // While Clear's wipe runs (and waits to), what it is wiping is still shown.
    var wipe_t: ?f32 = null;
    var source = &app.hist;
    if (app.wipe) |w| {
        const x = ui.progress(.{ .length = ms(780), .curve = .linear }, w.at);
        const eased = if (x < 0.5) 2 * x * x else 1 - (-2 * x + 2) * (-2 * x + 2) / 2;
        if (x >= 1) {
            app.wipe = null;
        } else {
            wipe_t = if (w.back) 1 - eased else eased;
            if (!w.back) source = &app.undo;
        }
    }
    const items = source.items();
    const row_h = rowHeight(ui, look);
    const day_h = dayHeight(ui);
    const sum_line = lineOf(ui, style(face, row_sum));
    const ans_line = lineOf(ui, style(face, row_answer));

    // How tall it all is, for the scroll's ends.
    var total: f32 = 0;
    {
        var prev_day: ?i64 = null;
        for (items) |e| {
            const d = history.Day.of(e.ms).n;
            if (prev_day == null or prev_day.? != d) total += day_h;
            prev_day = d;
            total += row_h;
        }
    }
    const most = @max(total - area.h, 0);

    // Scrolling, and a tap on a row to use its answer.
    const h = ui.handle("history", area);
    while (ui.dragged(h)) |d| switch (d.phase) {
        .grab => {
            app.scroll.stop(ui.eventTime());
            // Caught past an end on its way back: from the drag that would put it there.
            app.scroll_from = @floatCast(zui.motion.unrubber(app.scroll.value(ui.eventTime()), 0, most, area.h / 2));
            app.scroll_grab = .{ d.x, d.y };
            app.scrolling = false;
            app.hold = if (rowAt(ui, app, items, area, d.y)) |v| .{ .at = ui.eventTime(), .what = .{ .answer = v } } else null;
        },
        .move => {
            if (@max(@abs(d.dx), @abs(d.dy)) > scroll_slop) app.hold = null;
            if (!app.scrolling and @abs(d.dy) > scroll_slop) {
                app.scrolling = true;
                app.scroll_slop = std.math.copysign(scroll_slop, d.dy);
            }
            // Past the newest or the oldest sum it still follows the finger, held back.
            if (app.scrolling) app.scroll.jump(zui.motion.rubber(app.scroll_from + d.dy - app.scroll_slop, 0, most, area.h / 2)) catch {};
        },
        .release => {
            if (app.scrolling) {
                const here = app.scroll.value(ui.eventTime());
                if (here < 0 or here > most) {
                    app.scroll.throwTo(std.math.clamp(here, 0, most), d.velocity[1], ui.eventTime()) catch {};
                } else app.scroll.fling(d.velocity[1], .{}, ui.eventTime()) catch {};
            } else if (!app.held_done) if (rowAt(ui, app, items, area, d.y)) |v| {
                pressKey(ui, app, g, .{ .use = v });
            };
            app.scrolling = false;
            app.hold = null;
            app.held_done = false;
        },
        .cancel => {
            app.scrolling = false;
            app.hold = null;
            app.held_done = false;
        },
    };
    const offset = ui.followWithin(&app.scroll, 0, most).value;

    const live_a = app.live_t.get(ui);
    const rise = if (app.tape) |t| t.rows_dy * (1 - tape_p) else 0;
    ui.list.pushClip(area) catch |e| ui.fail(e);
    var today_buf: [16]u8 = undefined;
    const today = history.Day.of(history.nowMs());
    var y = area.bottom() + offset;
    var i = items.len;
    var amount_buf: [engine.max_signed]u8 = undefined;
    while (i > 0) {
        i -= 1;
        const e = items[i];
        const newest = i == items.len - 1 and source == &app.hist;
        const shift: f32 = if (newest) 0 else rise;
        const bottom = y + shift;
        const top = bottom - row_h;
        y -= row_h;
        if (top < area.bottom() and bottom > area.y) {
            elementN(ui, "row", @bitCast(e.ms +% @as(i64, @intCast(i))));
            const right = area.right();
            const sum_bottom = top + row_pad + sum_line;
            // The newest sum is drawn flying while = moves it (below).
            if (!(newest and app.tape != null))
                rightLine(ui, style(face, row_sum), e.sum, right, sum_bottom, sum_line, pal.muted);
            // The answer just given is shown big under it, not here.
            const a: f32 = if (newest) live_a else 1;
            rightLine(ui, style(face, row_answer), engine.signed(e.value, &amount_buf), right, sum_bottom + ans_line, ans_line, faded(pal.ink, 0.88 * a));
        }
        // A heading over the first sum of each day.
        const day = history.Day.of(e.ms);
        if (i == 0 or history.Day.of(items[i - 1].ms).n != day.n) {
            const hb = y + shift;
            if (hb - day_h < area.bottom() and hb > area.y) {
                elementN(ui, "day", @bitCast(e.ms));
                const s: text.Style = .{ .face = Face.text.id(), .size = 11, .spacing = 0.88 };
                const words = day.name(today, &today_buf);
                const w = text.measure(ui.fonts, s, words);
                const line = lineOf(ui, s);
                _ = text.render.addMeasured(&ui.list, ui.fonts, s, area.x + (area.w - w) / 2, hb - 4 - line, pal.muted, words, w, null) catch |err| ui.fail(err);
            }
            y -= day_h;
        }
        if (y + shift < area.y - 400) break;
    }
    if (wipe_t) |t| {
        element(ui, "wipe");
        ui.list.dithered(area, .{ .wipe = .{
            .t = t,
            .under = pal.bg,
            .edge = if (look == .dot) pal.eq else pal.op_ink,
            .dot = if (look == .dot) 4 else 2,
            .round = look == .dot,
        } }) catch |err| ui.fail(err);
    }
    // Older sums fade out under the top bar.
    element(ui, "fade");
    var grad: draw.Gradient = .{ .rect = .{ .x = area.x - 26, .y = area.y, .w = area.w + 52, .h = 28 }, .angle = 180, .stop_count = 2 };
    grad.stops[0] = .{ .at = 0, .color = pal.bg };
    grad.stops[1] = .{ .at = 1, .color = pal.bg.withAlpha(0) };
    ui.list.gradient(grad) catch |err| ui.fail(err);
    ui.list.popClip() catch |err| ui.fail(err);

    // The sum of the newest row, shrinking into it from where it was.
    if (app.tape) |t| if (source == &app.hist and items.len > 0) {
        const e = items[items.len - 1];
        const to_bottom = area.bottom() + offset - row_h + row_pad + sum_line;
        const from_line = 1.22 * t.sum_size;
        // It was the line above the old answer line, which ended at the display's bottom.
        const from_bottom = g.disp.bottom() - 1.2 * t.res_size;
        const scale = std.math.lerp(from_line / sum_line, 1, tape_p);
        const bottom = std.math.lerp(from_bottom, to_bottom, tape_p);
        element(ui, "flying");
        rightLine(ui, style(face, row_sum * scale), e.sum, area.right(), bottom, sum_line * scale, pal.muted);
    };
    _ = now;
}

fn rowAt(ui: *Ui, app: *App, items: []const history.Entry, area: Rect, y_tap: f32) ?f64 {
    const row_h = rowHeight(ui, app.saved.settings.look);
    const day_h = dayHeight(ui);
    var y = area.bottom() + app.scroll.value(ui.time());
    var i = items.len;
    while (i > 0) {
        i -= 1;
        if (y_tap <= y and y_tap > y - row_h) return items[i].value;
        y -= row_h;
        if (i == 0 or history.Day.of(items[i - 1].ms).n != history.Day.of(items[i].ms).n) y -= day_h;
        if (y < area.y) break;
    }
    return null;
}

// ── the look button ─────────────────────────────────────────────────────────────────────────

fn lookButton(ui: *Ui, app: *App, env: Env, g: Geo, pal: *const theme.Palette) void {
    const r = g.look_btn;
    const h = ui.handle("look", r);
    while (ui.dragged(h)) |d| switch (d.phase) {
        .release => if (r.contains(d.x, d.y)) openSheet(app, ui, env, true),
        else => {},
    };
    element(ui, "lookbtn");
    if (h.held) circle(ui, r.x + 20, r.y + 20, 20, faded(pal.muted, 0.16));
    // It shows the look you are in: its ink and its =.
    const cy = r.y + 20;
    const x0 = r.x + 20 - 13;
    if (app.saved.settings.look == .dot) {
        box(ui, .{ .x = x0, .y = cy - 8, .w = 16, .h = 16 }, .{ .radius = 5, .exponent = 4, .fill = pal.key_ink }, null);
    } else circle(ui, x0 + 8, cy, 8, pal.key_ink);
    circle(ui, x0 + 18, cy, 10, pal.bg);
    circle(ui, x0 + 18, cy, 8, pal.eq);
}

/// The words at the top left: "Science" upright; on its side "Basic", and how sin, cos and tan
/// read their number.
fn topWords(ui: *Ui, app: *App, env: Env, g: Geo, pal: *const theme.Palette) void {
    const s: text.Style = .{ .face = Face.text.id(), .size = 13 };
    const deg = app.saved.calc.angle == .deg;
    const words = [_][]const u8{ if (g.wide) "Basic" else "Science", if (deg) "Deg" else "Rad" };
    // Their boxes reach 12 round them, so the words line up with the display's edge.
    var x = g.disp.x - 12;
    for (words[0..if (g.wide) 2 else 1], 0..) |w, i| {
        const r: Rect = .{ .x = x, .y = g.look_btn.y, .w = @max(text.measure(ui.fonts, s, w) + 24, 48), .h = 40 };
        x = r.right();
        const h = ui.handle(if (i == 0) "science" else "angle", r);
        while (ui.dragged(h)) |d| switch (d.phase) {
            .release => if (r.contains(d.x, d.y)) {
                env.feel(.tick);
                if (i == 0) app.science = !g.wide else {
                    app.saved.calc.angle = if (deg) .rad else .deg;
                    app.save();
                }
            },
            else => {},
        };
        elementN(ui, "top", i);
        if (h.held) box(ui, r.inset(4), .{ .radius = 16, .exponent = draw.circle_exponent, .fill = faded(pal.muted, 0.16) }, null);
        _ = text.addText(&ui.list, ui.fonts, s, r.x + 12, r.y + (40 - lineOf(ui, s)) / 2, pal.muted, w, null) catch |e| ui.fail(e);
    }
}

fn openSheet(app: *App, ui: *Ui, env: Env, open: bool) void {
    app.sheet_open = open;
    const v: f32 = if (open) 1 else 0;
    app.sheet_t.set(ui, v, 0);
    app.scrim_t.set(ui, v, 0);
    _ = env;
}

/// The back gesture: the sheet closes, or else the phone turns upright again.
pub fn back(app: *App) void {
    if (app.sheet_open) app.sheet_open = false else app.science = false;
}

// ── the undo card ───────────────────────────────────────────────────────────────────────────

const toast_ms = 6000;

fn toast(ui: *Ui, app: *App, env: Env, g: Geo, pal: *const theme.Palette) void {
    const now = ui.time();
    if (app.toast_at) |at| {
        if (now >= at + ms(toast_ms)) {
            app.toast_at = null;
            app.undo.clear();
            app.toast_t.set(ui, 0, 0);
        } else ui.request(.{ .at = at + ms(toast_ms) });
    }
    const a = app.toast_t.get(ui);
    if (a <= 0) return;
    const look = app.saved.settings.look;
    const dot = look == .dot;
    const tf: Face = if (dot) .mono else .text;
    const title = style(tf, 16);
    const sub = style(tf, 12);
    const btn = style(if (dot) .mono else .medium, 15);
    const pad_b: f32 = if (dot) 22 else 16;
    const words_h = lineOf(ui, title) + 3 + lineOf(ui, sub);
    const btn_h = 10 + lineOf(ui, btn) + 10;
    const card: Rect = .{
        .x = if (g.wide) g.safe.x + 10 else g.safe.x + 16,
        .y = g.safe.y + 60 - 10 * (1 - a),
        // On its side it stays off the keys.
        .w = @max(if (g.wide) g.grid.x - g.safe.x - 20 else g.safe.w - 32, 0),
        .h = 16 + @max(words_h, btn_h) + pad_b,
    };
    const btn_w = 18 + text.measure(ui.fonts, btn, "Undo") + 18;
    const btn_rect: Rect = .{ .x = card.right() - 14 - btn_w, .y = card.y + 16 + (@max(words_h, btn_h) - btn_h) / 2, .w = btn_w, .h = btn_h };

    if (app.toast_at != null) {
        const h = ui.handle("undo", btn_rect);
        while (ui.dragged(h)) |d| switch (d.phase) {
            .release => if (btn_rect.contains(d.x, d.y)) undoClear(app, ui, env),
            else => {},
        };
    }

    element(ui, "toast");
    const radius: f32 = if (dot) 26 else 18;
    const shadow: draw.Shadow = .{ .dy = 10, .blur = 30, .color = Color.black.withAlpha((if (dot) @as(f32, 0.3) else 0.28) * a) };
    box(ui, card, .{
        .radius = radius,
        .exponent = if (dot) 4 else draw.circle_exponent,
        // Quiet's card has no outline: its countdown runs along the bottom edge, square-ended, and
        // an outline round the corners shows the two don't meet.
        .fill = faded(if (dot) pal.key else pal.bg, a),
    }, shadow);
    const tx = card.x + 20;
    const ty = card.y + 16 + (@max(words_h, btn_h) - words_h) / 2;
    _ = text.addText(&ui.list, ui.fonts, title, tx, ty, faded(pal.ink, a), "History cleared", btn_rect.x - tx - 8) catch |e| ui.fail(e);
    var n_buf: [32]u8 = undefined;
    const n_words = std.fmt.bufPrint(&n_buf, "{d} {s}", .{ app.toast_n, if (app.toast_n == 1) "sum" else "sums" }) catch "";
    _ = text.addText(&ui.list, ui.fonts, sub, tx, ty + lineOf(ui, title) + 3, faded(pal.ink, 0.6 * a), n_words, null) catch |e| ui.fail(e);
    if (dot) {
        box(ui, btn_rect, .{ .radius = 14, .exponent = 4, .fill = faded(pal.eq, a) }, null);
    }
    const bw = text.measure(ui.fonts, btn, "Undo");
    _ = text.addText(&ui.list, ui.fonts, btn, btn_rect.x + (btn_rect.w - bw) / 2, btn_rect.y + 10, faded(if (dot) pal.eq_ink else pal.op_ink, a), "Undo", null) catch |e| ui.fail(e);

    // The six seconds, counting down.
    const at = app.toast_at orelse return;
    const gone = @as(f32, @floatFromInt(now -| at)) / @as(f32, @floatFromInt(ms(toast_ms)));
    if (dot) {
        // Twelve dots, one going out each half second.
        for (0..12) |k| {
            const out = now -| at >= ms(500) * (k + 1);
            const c = if (out) pal.faint else pal.eq;
            circle(ui, card.x + 20 + 2.5 + @as(f32, @floatFromInt(k)) * 10, card.bottom() - 10 - 2.5, 2.5, faded(c, a));
            if (!out) ui.request(.{ .at = at + ms(500) * (k + 1) });
        }
    } else {
        ui.list.pushClip(card) catch |e| ui.fail(e);
        box(ui, .{ .x = card.x, .y = card.bottom() - 2, .w = card.w * @max(1 - gone, 0), .h = 2 }, .{ .fill = faded(pal.op_ink, a) }, null);
        ui.list.popClip() catch |e| ui.fail(e);
        ui.request(.frame);
    }
}

/// Clears the history, to be undone for six seconds: what is shown dissolves after `delay_ms`.
fn clearHistory(app: *App, ui: *Ui, delay_ms: u64) void {
    const n = app.hist.items().len;
    if (n == 0) return;
    app.hist.moveTo(&app.undo);
    app.toast_n = n;
    app.toast_at = ui.eventTime();
    app.toast_t.set(ui, 1, 0);
    app.wipe = .{ .at = ui.eventTime() + ms(delay_ms), .back = false };
    app.scroll.jump(0) catch {};
    app.save();
}

fn undoClear(app: *App, ui: *Ui, env: Env) void {
    _ = env;
    if (app.toast_at == null) return;
    // Before any sums worked out since.
    app.hist.putBefore(&app.undo) catch return;
    app.toast_at = null;
    app.toast_t.set(ui, 0, 0);
    // Back it comes the way it went.
    app.wipe = .{ .at = ui.eventTime(), .back = true };
    app.save();
}

// ── the sheet ───────────────────────────────────────────────────────────────────────────────

fn sheet(ui: *Ui, app: *App, env: Env, g: Geo, pal: *const theme.Palette, quiet: *const theme.Palette, dot: *const theme.Palette, sheet_t: f32) void {
    const scrim = app.scrim_t.get(ui);
    if (sheet_t <= 0 and scrim <= 0 and !app.sheet_open) return;
    const settings = &app.saved.settings;

    const head = style(.strong, 13);
    const body = style(.text, 15);
    const strong = style(.strong, 15);
    const head_line = lineOf(ui, head);
    const body_line = lineOf(ui, body);
    const opt_h = 7 + 28 + 7;
    const line_h = 10 + @max(6 + body_line + 6, body_line) + 10;
    // The left column is for upright: on its side its keys are all there.
    const rail_h: f32 = if (g.wide) 0 else opt_h;
    const sheet_h = 14 + 4 + head_line + 12 + 86 + 14 + rail_h + opt_h + line_h + 26 + (g.win.h - g.safe.bottom());
    const top = g.win.h - sheet_h * sheet_t;
    // As wide as upright at most, in the middle.
    const panel_w = if (g.wide) @min(480, g.win.w) else g.win.w;
    const panel_r: Rect = .{ .x = (g.win.w - panel_w) / 2, .y = top, .w = panel_w, .h = sheet_h };
    const inner: Rect = if (g.wide)
        .{ .x = panel_r.x + 20, .y = top + 14, .w = @max(panel_w - 40, 0), .h = sheet_h - 14 }
    else
        .{ .x = g.safe.x + 20, .y = top + 14, .w = @max(g.safe.w - 40, 0), .h = sheet_h - 14 };
    const col_w = @max(inner.w - 86 - 20, 0) / 2;
    const looks_y = inner.y + 4 + head_line + 12;
    const tiles = [3]Rect{
        .{ .x = inner.x, .y = looks_y, .w = col_w, .h = 86 },
        .{ .x = inner.x + col_w + 10, .y = looks_y, .w = col_w, .h = 86 },
        .{ .x = inner.right() - 86, .y = looks_y, .w = 86, .h = 86 },
    };
    const opt_y = looks_y + 86 + 14;
    const feel_y = opt_y + rail_h;
    const line_y = feel_y + opt_h;
    const clear_w = text.measure(ui.fonts, strong, "Clear");
    const clear_rect: Rect = .{ .x = inner.right() - 2 - clear_w - 12, .y = line_y, .w = clear_w + 14, .h = line_h };
    const dark = app.dark(env);

    // Input: the scrim closes it; the controls are on top of the scrim.
    if (app.sheet_open) {
        const hs = ui.handle("scrim", g.win);
        while (ui.dragged(hs)) |d| switch (d.phase) {
            .release => if (!panel_r.contains(d.x, d.y)) openSheet(app, ui, env, false),
            else => {},
        };
        const panel = ui.handle("sheet", panel_r);
        while (ui.dragged(panel)) |_| {}
        for (tiles, 0..) |t, i| {
            var name: [8]u8 = undefined;
            const h = ui.handle(std.fmt.bufPrint(&name, "tile{d}", .{i}) catch unreachable, t);
            while (ui.dragged(h)) |d| switch (d.phase) {
                .release => if (t.contains(d.x, d.y)) switch (i) {
                    0, 1 => {
                        const look: theme.Look = if (i == 0) .quiet else .dot;
                        if (settings.look != look) {
                            settings.look = look;
                            env.feel(.tick);
                            app.save();
                        }
                    },
                    else => {
                        // Back to following the system when the choice is the system's.
                        const want_dark = !dark;
                        settings.mode = if (want_dark == env.night) .system else if (want_dark) .dark else .light;
                        env.feel(if (want_dark) .toggle_on else .toggle_off);
                        app.save();
                    },
                },
                else => {},
            };
        }
        if (!g.wide) {
            const opt_rect: Rect = .{ .x = inner.x, .y = opt_y, .w = inner.w, .h = opt_h };
            const hr = ui.handle("rail", opt_rect);
            while (ui.dragged(hr)) |d| switch (d.phase) {
                .release => if (opt_rect.contains(d.x, d.y)) {
                    settings.rail = !settings.rail;
                    env.feel(if (settings.rail) .toggle_on else .toggle_off);
                    app.save();
                },
                else => {},
            };
        }
        const feel_rect: Rect = .{ .x = inner.x, .y = feel_y, .w = inner.w, .h = opt_h };
        const hf = ui.handle("vibrate", feel_rect);
        while (ui.dragged(hf)) |d| switch (d.phase) {
            .release => if (feel_rect.contains(d.x, d.y)) {
                settings.vibrate = !settings.vibrate;
                // Turned on, it is felt at once; turned off, it is already quiet.
                var now_env = env;
                now_env.vibrate = settings.vibrate;
                now_env.feel(.toggle_on);
                app.save();
            },
            else => {},
        };
        const hc = ui.handle("clear", clear_rect);
        while (ui.dragged(hc)) |d| switch (d.phase) {
            .release => if (clear_rect.contains(d.x, d.y)) {
                openSheet(app, ui, env, false);
                // The sheet gets out of the way first, then what is there dissolves.
                clearHistory(app, ui, 220);
            },
            else => {},
        };
    }
    if (!app.sheet_open and app.sheet_t.to != 0) openSheet(app, ui, env, false);

    element(ui, "scrim");
    box(ui, g.win, .{ .fill = Color.black.withAlpha(0.35 * scrim) }, null);
    if (sheet_t <= 0) return;

    element(ui, "sheet");
    box(ui, .{ .x = panel_r.x, .y = top, .w = panel_w, .h = sheet_h + 40 }, .{ .radius = 26, .exponent = draw.circle_exponent, .fill = pal.sheet }, null);
    _ = text.addText(&ui.list, ui.fonts, head, inner.x, inner.y + 4, pal.muted, "Look", null) catch |e| ui.fail(e);

    lookTile(ui, app, tiles[0], .quiet, quiet, 0);
    lookTile(ui, app, tiles[1], .dot, dot, 1);
    modeTile(ui, app, tiles[2]);

    element(ui, "options");
    if (!g.wide) switchRow(ui, inner, opt_y, opt_h, body, pal, "Left column", app.switch_bg.get(ui), app.switch_knob.get(ui));
    element(ui, "vibrate");
    switchRow(ui, inner, feel_y, opt_h, body, pal, "Vibration", app.feel_bg.get(ui), app.feel_knob.get(ui));

    _ = text.addText(&ui.list, ui.fonts, body, inner.x + 2, line_y + (line_h - body_line) / 2, pal.ink, "History", null) catch |e| ui.fail(e);
    _ = text.addText(&ui.list, ui.fonts, strong, inner.right() - 2 - clear_w, line_y + (line_h - body_line) / 2, pal.accent, "Clear", null) catch |e| ui.fail(e);
}

/// An option's words, and its switch at the right: `on_bg` and `knob` of the way to on.
fn switchRow(ui: *Ui, inner: Rect, y: f32, h: f32, body: text.Style, pal: *const theme.Palette, words: []const u8, on_bg: f32, knob: f32) void {
    _ = text.addText(&ui.list, ui.fonts, body, inner.x + 2, y + (h - lineOf(ui, body)) / 2, pal.ink, words, null) catch |e| ui.fail(e);
    const sw: Rect = .{ .x = inner.right() - 2 - 46, .y = y + 7, .w = 46, .h = 28 };
    box(ui, sw, .{ .radius = 14, .exponent = draw.circle_exponent, .fill = Color.hexAlpha(0x7f7f7f, 0.3).mix(pal.eq, on_bg) }, null);
    const kx = sw.x + 3 + 18 * knob;
    box(ui, .{ .x = kx, .y = sw.y + 3, .w = 22, .h = 22 }, .{ .radius = 11, .exponent = draw.circle_exponent, .fill = .white }, .{ .dy = 1, .blur = 3, .color = Color.black.withAlpha(0.3) });
}

/// A look's tile is that look: its background, one row of its keys (1 2 3 =) and its name in its
/// own type, ringed in its own accent when chosen.
fn lookTile(ui: *Ui, app: *App, t: Rect, look: theme.Look, p: *const theme.Palette, i: usize) void {
    app.tile_on[i].set(ui, if (app.saved.settings.look == look) 1 else 0, 0);
    const on = app.tile_on[i].get(ui);
    const dot = look == .dot;
    const radius: f32 = if (dot) 26 else 20;
    const exponent: f32 = if (dot) 4 else draw.circle_exponent;
    elementN(ui, "tile", i);
    if (on > 0) box(ui, t.inset(-5), .{ .radius = radius + 5, .exponent = exponent, .border = .{ .width = 2, .color = faded(p.eq, on) } }, null);
    box(ui, t, .{ .radius = radius, .exponent = exponent, .fill = p.bg, .border = .{ .width = 1, .color = Color.hexAlpha(0x7f7f7f, 0.25) } }, null);

    const inside: Rect = .{ .x = t.x + 12, .y = t.y + 11, .w = t.w - 24, .h = t.h - 23 };
    // The name, after a dot that grows in when chosen.
    const name_style: text.Style = if (dot)
        .{ .face = Face.mono.id(), .size = 11.5, .spacing = 1.61 }
    else
        .{ .face = Face.light.id(), .size = 14, .spacing = 0.14 };
    const name_line = lineOf(ui, style(.light, 14));
    const dot_w = 7 * on;
    if (dot_w > 0.1) box(ui, .{ .x = inside.x, .y = inside.y + name_line / 2 - 3.5, .w = dot_w, .h = 7 }, .{ .radius = 3.5, .exponent = draw.circle_exponent, .fill = p.eq }, null);
    const nl = lineOf(ui, name_style);
    _ = text.addText(&ui.list, ui.fonts, name_style, inside.x + dot_w + 7, inside.y + (name_line - nl) / 2, p.ink, if (dot) "DOT" else "Quiet", null) catch |e| ui.fail(e);

    // 1 2 3 =
    const kw = (inside.w - 12) / 4;
    const ky = inside.bottom() - 26;
    const ks: text.Style = if (dot) style(.mono, 13) else style(.light, 15);
    const words = [_][]const u8{ "1", "2", "3", "=" };
    for (words, 0..) |w, k| {
        var r: Rect = .{ .x = inside.x + @as(f32, @floatFromInt(k)) * (kw + 4), .y = ky, .w = kw, .h = 26 };
        const eq = k == 3;
        if (eq and !dot) r = .{ .x = r.x + (r.w - 26) / 2, .y = ky, .w = 26, .h = 26 };
        const fill = if (eq) p.eq else p.key;
        if (fill.a > 0) box(ui, r, .{ .radius = if (eq and !dot) 13 else if (dot) 10 else 8, .exponent = if (dot) 4 else draw.circle_exponent, .fill = fill }, null);
        label_mod.add(&ui.list, ui.fonts, .{ .text = .{ .words = w, .style = ks } }, r, if (eq) p.eq_ink else p.ink) catch |e| ui.fail(e);
    }
}

/// The mode switch: a square, sky-coloured for the mode it is in, with the sun or the moon. Sun
/// and moon are one drawing: the disc grows and a second disc slides over it to leave a crescent,
/// while the rays shrink and turn away.
fn modeTile(ui: *Ui, app: *App, t: Rect) void {
    const sky = app.sky_t.get(ui);
    const m = app.morph_t.get(ui);
    const rays_a = app.rays_t.get(ui);
    const stars_a = app.stars_a.get(ui);
    const stars_s = app.stars_s.get(ui);
    const top = theme.mode_light.top.mix(theme.mode_dark.top, sky);
    const bottom = theme.mode_light.bottom.mix(theme.mode_dark.bottom, sky);
    const ink = theme.mode_light.ink.mix(theme.mode_dark.ink, sky);
    elementN(ui, "tile", 2);
    var grad: draw.Gradient = .{ .rect = t, .radius = 16, .exponent = draw.circle_exponent, .angle = 160, .stop_count = 2 };
    grad.stops[0] = .{ .at = 0, .color = top };
    grad.stops[1] = .{ .at = 1, .color = bottom };
    ui.list.gradient(grad) catch |e| ui.fail(e);

    // The drawing's 32-unit box, 34 px wide, in the middle.
    const k: f32 = 34.0 / 32.0;
    const ox = t.x + (t.w - 34) / 2;
    const oy = t.y + (t.h - 34) / 2;
    const disc_r = std.math.lerp(5.6, 9, m);
    circle(ui, ox + 16 * k, oy + 16 * k, disc_r * k, ink);
    // The cut: the sky drawn again over the disc, exactly the tile's gradient where it lies.
    const cx = ox + std.math.lerp(31, 21, m) * k;
    const cy = oy + std.math.lerp(1, 11.5, m) * k;
    const cr = 8 * k;
    if (std.math.hypot(cx - (ox + 16 * k), cy - (oy + 16 * k)) < cr + disc_r * k) {
        const r: Rect = .{ .x = cx - cr, .y = cy - cr, .w = 2 * cr, .h = 2 * cr };
        var cut: draw.Gradient = .{ .rect = r, .radius = cr, .exponent = draw.circle_exponent, .angle = 160, .stop_count = 2 };
        const a = std.math.degreesToRadians(160.0);
        const dir = [2]f32{ @sin(a), -@cos(a) };
        const big = @abs(t.w * dir[0]) + @abs(t.h * dir[1]);
        const small = @abs(r.w * dir[0]) + @abs(r.h * dir[1]);
        const along = (cx - (t.x + t.w / 2)) * dir[0] + (cy - (t.y + t.h / 2)) * dir[1];
        const t0 = (along - small / 2) / big + 0.5;
        const t1 = (along + small / 2) / big + 0.5;
        cut.stops[0] = .{ .at = 0, .color = top.mix(bottom, std.math.clamp(t0, 0, 1)) };
        cut.stops[1] = .{ .at = 1, .color = top.mix(bottom, std.math.clamp(t1, 0, 1)) };
        ui.list.gradient(cut) catch |e| ui.fail(e);
    }
    // Eight rays, turning 60° and shrinking to 0.4 as they go.
    if (rays_a > 0.01) {
        var pts: [8][14][2]f32 = undefined;
        var contours: [8][]const [2]f32 = undefined;
        const turn = std.math.degreesToRadians(60 * m);
        const shrink = 1 - 0.6 * m;
        for (0..8) |ray| {
            const ang = std.math.degreesToRadians(@as(f32, @floatFromInt(ray)) * 45) + turn;
            capsule(&pts[ray], ang, 9.5 * shrink, 12 * shrink, 1.1 * shrink);
            contours[ray] = &pts[ray];
        }
        ui.list.path(.{ .x = ox, .y = oy, .w = 34, .h = 34 }, .{ 32, 32 }, &contours, .{ .fill = faded(ink, rays_a) }) catch |e| ui.fail(e);
    }
    // Two stars, coming out round their middle.
    if (stars_a > 0.01) {
        const s = std.math.lerp(0.4, 1, stars_s);
        const mx = 24.4;
        const my = 10.6;
        const stars = [_][3]f32{ .{ 25.5, 8, 1 }, .{ 23, 13.5, 0.7 } };
        for (stars) |st| {
            circle(ui, ox + (mx + (st[0] - mx) * s) * k, oy + (my + (st[1] - my) * s) * k, st[2] * s * k, faded(ink, stars_a));
        }
    }
}

/// A line from `from` to `to` units out from (16, 16) at angle `ang` (0 is up), `half` wide each
/// side, with round ends: as a filled outline.
fn capsule(out: *[14][2]f32, ang: f32, from: f32, to: f32, half: f32) void {
    const dx = @sin(ang);
    const dy = -@cos(ang);
    const a = [2]f32{ 16 + dx * from, 16 + dy * from };
    const b = [2]f32{ 16 + dx * to, 16 + dy * to };
    // The far end's half circle, then the near end's.
    for (0..7) |i| {
        const th = ang - std.math.pi / 2.0 + std.math.pi * @as(f32, @floatFromInt(i)) / 6.0;
        out[i] = .{ b[0] + half * @sin(th), b[1] - half * @cos(th) };
    }
    for (0..7) |i| {
        const th = ang + std.math.pi / 2.0 + std.math.pi * @as(f32, @floatFromInt(i)) / 6.0;
        out[7 + i] = .{ a[0] + half * @sin(th), a[1] - half * @cos(th) };
    }
}

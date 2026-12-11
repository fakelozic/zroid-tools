//! The calculator's screen: what was worked out (history) at the top, the expression and its
//! live result above the keypad, and the keypad within the thumb's reach.
//!
//! Keys answer a touch at once (they change shape, or sink into their shadow, with a light tick)
//! and act when the finger lifts, so a slide off a key takes it back. Numbers set in tabular
//! Inter, grouped by thousands. Long-press the result to copy it; hold ⌫ to clear; tap a past
//! result to use it again. Three looks (theme.zig), chosen in the Themes sheet.

const std = @import("std");
const kit = @import("kit");
const c = kit.c;
const calc = @import("calc.zig");
const Calc = calc.Calc;
const Key = calc.Key;
const Batch = kit.Batch;
const Color = kit.Color;
const Anim = kit.motion.Anim;
const Spring = kit.motion.Spring;
const alpha = kit.color.alpha;
const theme = @import("theme.zig");
const Palette = theme.Palette;
const Look = theme.Look;
const Shape = theme.Shape;

pub const TextT = kit.Text(TextCfg);

const TextCfg = struct {
    pub const fonts = [_][]const u8{ kit.fonts.regular, kit.fonts.medium, kit.fonts.display_light, kit.fonts.semibold };
    pub const Style = enum { big, big_m, big_s, preview, key, key_fn, bbig, bbig_m, bbig_s, bpreview, bkey, bkey_fn, hist_expr, hist_val, note, caps, title };
    pub const specs = std.enums.EnumArray(Style, kit.text.Spec).init(.{
        .big = .{ .face = 2, .size = 64, .tabular = true, .tracking = -0.01 },
        .big_m = .{ .face = 2, .size = 50, .tabular = true, .tracking = -0.01 },
        .big_s = .{ .face = 2, .size = 38, .tabular = true },
        .preview = .{ .face = 0, .size = 28, .tabular = true, .subpixel = true },
        .key = .{ .face = 0, .size = 32 },
        .key_fn = .{ .face = 1, .size = 22, .subpixel = true },
        .bbig = .{ .face = 3, .size = 60, .tabular = true, .tracking = -0.02 },
        .bbig_m = .{ .face = 3, .size = 47, .tabular = true, .tracking = -0.02 },
        .bbig_s = .{ .face = 3, .size = 36, .tabular = true, .tracking = -0.01 },
        .bpreview = .{ .face = 1, .size = 26, .tabular = true, .subpixel = true },
        .bkey = .{ .face = 3, .size = 30 },
        .bkey_fn = .{ .face = 3, .size = 21, .subpixel = true },
        .hist_expr = .{ .face = 0, .size = 16, .tabular = true, .subpixel = true },
        .hist_val = .{ .face = 1, .size = 22, .tabular = true, .subpixel = true },
        .note = .{ .face = 1, .size = 14, .subpixel = true },
        .caps = .{ .face = 3, .size = 12.5, .tracking = 0.1, .subpixel = true },
        .title = .{ .face = 3, .size = 20, .subpixel = true },
    });
    pub const extras = [_]u21{ 0x2212, 0xD7, 0x2026 };
    pub const Icon = enum { backspace, check };
    pub fn iconDp(id: Icon) f32 {
        return switch (id) {
            .backspace => 28,
            .check => 20,
        };
    }
    pub fn drawIcon(id: Icon, pen: *kit.Pen) void {
        switch (id) {
            .backspace => {
                // A tag pointing left, with a cross inside.
                const pts = [_][2]f32{ .{ 8.6, 5.6 }, .{ 20.4, 5.6 }, .{ 20.4, 18.4 }, .{ 8.6, 18.4 }, .{ 2.8, 12 }, .{ 8.6, 5.6 } };
                pen.polyline(&pts, 1.7);
                pen.line(11.4, 9.2, 16.6, 14.8, 1.7);
                pen.line(16.6, 9.2, 11.4, 14.8, 1.7);
            },
            .check => pen.polyline(&.{ .{ 5.0, 12.6 }, .{ 9.8, 17.4 }, .{ 19.2, 7.2 } }, 2.6),
        }
    }
};
const S = TextCfg.Style;

/// The text styles a look sets its numbers and keys in.
const Type = struct { big: [3]S, preview: S, key: S, key_fn: S };

fn typeOf(sh: Shape) Type {
    return if (sh.bold)
        .{ .big = .{ .bbig, .bbig_m, .bbig_s }, .preview = .bpreview, .key = .bkey, .key_fn = .bkey_fn }
    else
        .{ .big = .{ .big, .big_m, .big_s }, .preview = .preview, .key = .key, .key_fn = .key_fn };
}

const Role = enum { digit, func, clr, op, eq };

const Face = union(enum) { text: []const u8, op: u8, icon: TextCfg.Icon };

const KeyDef = struct { key: Key, face: Face, role: Role };

const keys = [_]KeyDef{
    .{ .key = .clear, .face = .{ .text = "AC" }, .role = .clr },
    .{ .key = .paren, .face = .{ .text = "( )" }, .role = .func },
    .{ .key = .pct, .face = .{ .text = "%" }, .role = .func },
    .{ .key = .div, .face = .{ .op = '/' }, .role = .op },
    .{ .key = .d7, .face = .{ .text = "7" }, .role = .digit },
    .{ .key = .d8, .face = .{ .text = "8" }, .role = .digit },
    .{ .key = .d9, .face = .{ .text = "9" }, .role = .digit },
    .{ .key = .mul, .face = .{ .op = '*' }, .role = .op },
    .{ .key = .d4, .face = .{ .text = "4" }, .role = .digit },
    .{ .key = .d5, .face = .{ .text = "5" }, .role = .digit },
    .{ .key = .d6, .face = .{ .text = "6" }, .role = .digit },
    .{ .key = .sub, .face = .{ .op = '-' }, .role = .op },
    .{ .key = .d1, .face = .{ .text = "1" }, .role = .digit },
    .{ .key = .d2, .face = .{ .text = "2" }, .role = .digit },
    .{ .key = .d3, .face = .{ .text = "3" }, .role = .digit },
    .{ .key = .add, .face = .{ .op = '+' }, .role = .op },
    .{ .key = .d0, .face = .{ .text = "0" }, .role = .digit },
    .{ .key = .dot, .face = .{ .text = "." }, .role = .digit },
    .{ .key = .back, .face = .{ .icon = .backspace }, .role = .func },
    .{ .key = .equals, .face = .{ .op = '=' }, .role = .eq },
};

const cols = 4;
const rows = keys.len / cols;
const long_press_ns: u64 = 450 * std.time.ns_per_ms;

/// What a finger is on.
const Target = union(enum) { none, key: usize, display, history: usize, themes, look: Look, scrim, sheet };

pub const App = struct {
    pub const Text = TextT;

    calc: Calc = .{},
    look: Look = .material,
    // Layout, pixels.
    dp: f32 = 1,
    w: f32 = 0,
    h: f32 = 0,
    pad_top: f32 = 0,
    pad_bottom: f32 = 0,
    key_rects: [keys.len][4]f32 = undefined,
    display: [4]f32 = .{ 0, 0, 0, 0 },
    themes_btn: [4]f32 = .{ 0, 0, 0, 0 },
    hist_rects: [calc.Calc.history_cap][4]f32 = undefined,
    hist_shown: usize = 0,
    sheet_rows: [3][4]f32 = undefined,
    sheet_top: f32 = 0,

    // Touch.
    target: Target = .none,
    down_at: u64 = 0,
    down_x: f32 = 0,
    down_y: f32 = 0,
    /// The long press already acted (⌫ cleared, the result was copied): the lift does nothing.
    held: bool = false,
    press: [keys.len]Anim = @splat(Anim.init(0, Spring.quick, 0.002)),
    flash: Anim = Anim.init(0, Spring.smooth, 0.002),
    /// The result just worked out rises into place (1 → 0).
    rise: Anim = Anim.init(0, Spring.snappy, 0.002),
    shake: Anim = Anim.init(0, .{ .duration = 0.4, .bounce = 0.55 }, 0.01),
    /// Pop's sparkle burst from "=" (0 → 1).
    spark: Anim = Anim.init(1, .{ .duration = 0.9, .bounce = 0 }, 0.002),
    /// The Themes sheet, closed 0 to open 1.
    sheet: Anim = Anim.init(0, Spring.snappy, 0.002),
    sheet_open: bool = false,
    hist_press: ?usize = null,
    btn_press: Anim = Anim.init(0, Spring.quick, 0.002),
    dirty: bool = false,

    data_dir: []const u8 = "",

    pub fn init(app: *App, k: *kit.Kit) void {
        app.data_dir = k.data_dir;
        app.load(k.data_dir);
    }

    /// The look's colours; Material takes the system's Material You colours where it has them.
    fn pal(app: *const App, k: *const kit.Kit) Palette {
        if (app.look != .material) return theme.palette(app.look, k.dark);
        const tones = k.tones orelse return theme.palette(.material, k.dark);
        const m = kit.material.scheme(&tones, k.dark);
        return .{
            .bg = m.surface,
            .ink = m.on_surface,
            .muted = m.on_surface_variant,
            .faint = m.outline,
            .digit = m.surface_container,
            .func = m.secondary_container,
            .func_ink = m.on_secondary_container,
            .clr = m.tertiary_container,
            .clr_ink = m.on_tertiary_container,
            .op = m.primary_container,
            .op_ink = m.on_primary_container,
            .eq = m.primary,
            .eq_ink = m.on_primary,
            .err = m.error_,
            .line = m.outline,
            .panel = m.surface_container,
        };
    }

    pub fn layout(app: *App, k: *kit.Kit) void {
        app.dp = k.dp;
        app.w = k.width;
        app.h = k.height;
        app.pad_top = k.top;
        app.pad_bottom = k.bottom;
        app.place();
    }

    fn place(app: *App) void {
        const dp = app.dp;
        const sh = theme.shape(app.look);
        const side = 16 * dp;
        const gap = 10 * dp;
        // A key's shadow lies within its cell, so every look's keypad has the same footprint.
        const shadow = sh.shadow * dp;
        const cw = (app.w - 2 * side - (cols - 1) * gap) / cols;
        // Keys a little wider than tall, but never taller than 80 dp nor shorter than 60 dp.
        const ch = std.math.clamp(cw * 0.82, 60 * dp, 80 * dp);
        const pad_h = rows * ch + (rows - 1) * gap;
        const pad_y = app.h - app.pad_bottom - 12 * dp - pad_h;
        for (0..keys.len) |i| {
            const col: f32 = @floatFromInt(i % cols);
            const row: f32 = @floatFromInt(i / cols);
            app.key_rects[i] = .{ side + col * (cw + gap), pad_y + row * (ch + gap), cw - shadow, ch - shadow };
        }
        // The display: the expression and its result, over the keypad.
        const disp_h = 150 * dp;
        app.display = .{ 0, pad_y - disp_h - 14 * dp, app.w, disp_h };
        app.themes_btn = .{ 16 * dp, app.pad_top + 10 * dp, 112 * dp, 40 * dp };
    }

    fn setLook(app: *App, l: Look) void {
        app.look = l;
        app.place();
        app.save(app.data_dir);
    }

    pub fn paused(app: *App, k: *kit.Kit) void {
        if (app.dirty) app.save(k.data_dir);
    }

    pub fn back(app: *App, k: *kit.Kit) bool {
        _ = k;
        if (!app.sheet_open) return false;
        app.closeSheet(@import("kit").log.now());
        return true;
    }

    fn closeSheet(app: *App, now: u64) void {
        app.sheet_open = false;
        app.sheet.to(0, now);
    }

    fn hit(app: *const App, x: f32, y: f32) Target {
        if (app.sheet_open) {
            for (app.sheet_rows, 0..) |r, i| if (inside(r, x, y, 0)) return .{ .look = @fromBackingInt(@intCast(i)) };
            return if (y < app.sheet_top) .scrim else .sheet;
        }
        for (app.key_rects, 0..) |r, i| if (inside(r, x, y, 4 * app.dp)) return .{ .key = i };
        if (inside(app.themes_btn, x, y, 6 * app.dp)) return .themes;
        if (inside(app.display, x, y, 0)) return .display;
        for (app.hist_rects[0..app.hist_shown], 0..) |r, i| if (inside(r, x, y, 0)) return .{ .history = i };
        return .none;
    }

    pub fn touch(app: *App, k: *kit.Kit, e: kit.Touch) void {
        switch (e.kind) {
            .down => {
                app.target = app.hit(e.x, e.y);
                app.down_at = e.t;
                app.down_x = e.x;
                app.down_y = e.y;
                app.held = false;
                switch (app.target) {
                    .key => |i| {
                        app.press[i].to(1, e.t);
                        k.feel(.tick);
                    },
                    .themes => {
                        app.btn_press.to(1, e.t);
                        k.feel(.tick);
                    },
                    .history => |i| app.hist_press = i,
                    else => {},
                }
            },
            .move => {
                // Off the key (with a little slop): the press is taken back.
                const slop = 12 * app.dp;
                switch (app.target) {
                    .key => |i| if (!inside(app.key_rects[i], e.x, e.y, slop)) {
                        app.press[i].to(0, e.t);
                        app.target = .none;
                    },
                    .themes => if (!inside(app.themes_btn, e.x, e.y, slop)) {
                        app.btn_press.to(0, e.t);
                        app.target = .none;
                    },
                    .history, .display, .look => if (@abs(e.x - app.down_x) > slop or @abs(e.y - app.down_y) > slop) {
                        app.target = .none;
                        app.hist_press = null;
                    },
                    else => {},
                }
            },
            .up => {
                switch (app.target) {
                    .key => |i| {
                        app.press[i].to(0, e.t);
                        if (!app.held) app.act(k, keys[i].key, e.t);
                    },
                    .themes => {
                        app.btn_press.to(0, e.t);
                        app.sheet_open = true;
                        app.sheet.to(1, e.t);
                    },
                    .look => |l| {
                        if (l != app.look) app.setLook(l);
                        k.feel(.confirm);
                        app.closeSheet(e.t);
                    },
                    .scrim => app.closeSheet(e.t),
                    .history => |i| if (app.hist_press == i) app.useHistory(k, i),
                    else => {},
                }
                app.target = .none;
                app.hist_press = null;
            },
            .cancel => {
                switch (app.target) {
                    .key => |i| app.press[i].to(0, e.t),
                    .themes => app.btn_press.to(0, e.t),
                    else => {},
                }
                app.target = .none;
                app.hist_press = null;
            },
        }
    }

    fn act(app: *App, k: *kit.Kit, key: Key, now: u64) void {
        const out = app.calc.press(key);
        app.dirty = true;
        switch (out) {
            .evaluated => {
                // Kept at once (a small file), not only on pause: a killed app gets no pause.
                app.save(app.data_dir);
                app.rise.toWith(1, 0, 0, now);
                if (theme.shape(app.look).sparkle) app.spark.toWith(0, 1, 0, now);
                k.feel(.click);
            },
            .failed => {
                app.shake.toWith(1, 0, 0, now);
                k.feel(.pop);
            },
            .refused => k.feel(.detent),
            .cleared, .typed => {},
        }
    }

    /// A past result, back into the expression.
    fn useHistory(app: *App, k: *kit.Kit, slot: usize) void {
        const cl = &app.calc;
        const idx = cl.history_len - 1 - slot;
        var tmp: [64]u8 = undefined;
        const s = calc.plain(cl.history[idx].value, &tmp);
        const l = if (cl.len == 0) 0 else cl.buf[cl.len - 1];
        if (cl.len == 0 or cl.shown or !(calc.isOp(l) or l == '(')) {
            cl.set(s);
        } else {
            // A negative value after an operator goes in brackets: "5×(−3)".
            var buf: [calc.max_len]u8 = undefined;
            const add = if (s[0] == '-') std.fmt.bufPrint(&buf, "({s})", .{s}) catch return else s;
            if (cl.len + add.len > calc.max_len) return k.feel(.detent);
            @memcpy(cl.buf[cl.len..][0..add.len], add);
            cl.len += add.len;
        }
        cl.shown = false;
        app.dirty = true;
        k.feel(.tick);
    }

    /// The value the display shows: the result just worked out, else the live preview.
    fn displayed(app: *const App) ?f64 {
        if (app.calc.shown) return switch (calc.evaluate(app.calc.expr())) {
            .value => |v| v,
            .err => null,
        };
        if (app.calc.preview()) |r| switch (r) {
            .value => |v| return v,
            .err => return null,
        };
        return switch (calc.evaluate(app.calc.expr())) {
            .value => |v| v,
            .err => null,
        };
    }

    fn copyResult(app: *App, k: *kit.Kit, now: u64) void {
        const v = app.displayed() orelse return k.feel(.detent);
        var tmp: [64]u8 = undefined;
        const s = calc.plain(v, &tmp);
        if (k.env) |env| kit.jni.copyText(env, k.activity, "Result", s);
        app.flash.toWith(1, 0, 0, now);
        k.feel(.confirm);
    }

    fn longPress(app: *App, k: *kit.Kit, now: u64) void {
        if (app.held or now < app.down_at + long_press_ns) return;
        switch (app.target) {
            .key => |i| if (keys[i].key == .back) {
                app.held = true;
                _ = app.calc.press(.clear);
                app.dirty = true;
                k.feel(.confirm);
            },
            .display => {
                app.held = true;
                app.copyResult(k, now);
            },
            else => {},
        }
    }

    pub fn draw(app: *App, k: *kit.Kit, b: *Batch, t: *const TextT, now: u64) bool {
        const pv = app.pal(k);
        const p = &pv;
        const sh = theme.shape(app.look);
        k.clear = p.bg;
        app.longPress(k, now);
        var more = app.target != .none and !app.held;
        for (&app.press) |*a| more = a.active(now) or more;
        for ([_]*Anim{ &app.flash, &app.rise, &app.shake, &app.spark, &app.sheet, &app.btn_press }) |a| more = a.active(now) or more;

        if (sh.sparkle) app.drawDots(b, p);
        app.drawHistory(b, t, p);
        app.drawThemesButton(b, t, p, sh, now);
        app.drawDisplay(b, t, p, sh, now);
        app.drawKeys(b, t, p, sh, now);
        if (sh.sparkle) app.drawSpark(b, p, now);
        app.drawSheet(b, t, k, now);
        return more;
    }

    /// A key, a button or a panel in the look's shape: border, and a hard shadow it sinks into.
    fn block(app: *const App, b: *Batch, r: [4]f32, radius: f32, fill: Color, p: *const Palette, sh: Shape, sink: f32) void {
        const dp = app.dp;
        const off = sh.shadow * dp;
        if (off > 0) b.rect(.{ r[0] + off, r[1] + off, r[2], r[3] }, radius, p.line, sh.squircle);
        const d = off * sink;
        const rr: [4]f32 = .{ r[0] + d, r[1] + d, r[2], r[3] };
        if (sh.border > 0)
            b.box(rr, @splat(radius), fill, p.line, sh.border * dp, sh.squircle)
        else
            b.rect(rr, radius, fill, sh.squircle);
    }

    fn drawKeys(app: *App, b: *Batch, t: *const TextT, p: *const Palette, sh: Shape, now: u64) void {
        const dp = app.dp;
        const ty = typeOf(sh);
        for (keys, app.key_rects, 0..) |def, r, i| {
            const v = std.math.clamp(app.press[i].get(now), 0, 1);
            const fill, const ink = switch (def.role) {
                .digit => .{ p.digit, p.ink },
                .func => .{ p.func, p.func_ink },
                .clr => .{ p.clr, p.clr_ink },
                .op => .{ p.op, p.op_ink },
                .eq => .{ p.eq, p.eq_ink },
            };
            // Under the finger the key changes shape (Material's pill squares off) or sinks into
            // its shadow, and takes the pressed state layer. Nothing around it moves.
            const radius = r[3] * (sh.radius + (sh.press_radius - sh.radius) * v);
            const tint = if (sh.shadow > 0) v * 0.5 else v;
            app.block(b, r, radius, theme.pressed(fill, ink, tint), p, sh, v);
            const d = sh.shadow * dp * v;
            const cx = r[0] + r[2] / 2 + d;
            const cy = r[1] + r[3] / 2 + d;
            switch (def.face) {
                .text => |s| {
                    const style = if (def.role == .func or def.role == .clr) ty.key_fn else ty.key;
                    t.drawCentered(b, style, cx, t.baselineFor(style, cy), ink, s);
                },
                .op => |op| drawOp(b, op, cx, cy, 13 * dp, @as(f32, if (sh.bold) 3.0 else 2.2) * dp, ink),
                .icon => |id| t.drawIcon(b, id, cx, cy, ink),
            }
        }
    }

    fn drawThemesButton(app: *App, b: *Batch, t: *const TextT, p: *const Palette, sh: Shape, now: u64) void {
        const dp = app.dp;
        const r = app.themes_btn;
        const v = std.math.clamp(app.btn_press.get(now), 0, 1);
        const small: Shape = .{ .radius = sh.radius, .press_radius = sh.radius, .squircle = sh.squircle, .border = @min(sh.border, 2), .shadow = @min(sh.shadow, 3) };
        app.block(b, r, r[3] * sh.radius, theme.pressed(p.func, p.func_ink, v), p, small, v);
        const d = small.shadow * dp * v;
        // Three dots: the look's own key colours.
        const dots = [_]Color{ p.op, p.eq, p.clr };
        for (dots, 0..) |col, i| {
            const cx = r[0] + d + 16 * dp + @as(f32, @floatFromInt(i)) * 9 * dp;
            const rad = 5.5 * dp;
            b.box(.{ cx - rad, r[1] + d + r[3] / 2 - rad, 2 * rad, 2 * rad }, @splat(rad), col, p.func_ink, 1.2 * dp, false);
        }
        _ = t.draw(b, .caps, r[0] + d + 44 * dp, t.baselineFor(.caps, r[1] + d + r[3] / 2), p.func_ink, "THEMES");
    }

    fn drawDisplay(app: *App, b: *Batch, t: *const TextT, p: *const Palette, sh: Shape, now: u64) void {
        const dp = app.dp;
        const d = app.display;
        const ty = typeOf(sh);
        const margin: f32 = @as(f32, if (sh.panel) 36 else 24) * dp;
        const right = d[0] + d[2] - margin;
        const room = d[2] - 2 * margin;
        const flash = std.math.clamp(app.flash.get(now), 0, 1);
        if (sh.panel) {
            const pr: [4]f32 = .{ 16 * dp, d[1], d[2] - 32 * dp - sh.shadow * dp, d[3] };
            app.block(b, pr, if (sh.sparkle) 32 * dp else 8 * dp, theme.pressed(p.panel, p.ink, flash), p, sh, 0);
            if (sh.sparkle) {
                // A thought bubble's trail, rising from the panel's corner.
                const trail: Shape = .{ .radius = 0.5, .press_radius = 0.5, .squircle = false, .border = sh.border, .shadow = 2 };
                for ([_][3]f32{ .{ 34, 14, 8 }, .{ 18, 34, 5 } }) |cdef| {
                    const rad = cdef[2] * dp;
                    const bx = pr[0] + cdef[0] * dp;
                    const by = pr[1] - cdef[1] * dp;
                    app.block(b, .{ bx - rad, by - rad, 2 * rad, 2 * rad }, rad, p.panel, p, trail, 0);
                }
            }
        } else if (flash > 0.001) b.rect(.{ d[0] + 8 * dp, d[1], d[2] - 16 * dp, d[3] }, 22 * dp, alpha(p.ink, 0.07 * flash), true);

        const expr = app.calc.expr();
        const preview_base = d[1] + d[3] - 24 * dp;
        const main_base = preview_base - 50 * dp;
        const rise = app.rise.get(now);
        const shake = app.shake.get(now);
        const dx = @sin(shake * 18) * shake * 10 * dp;

        if (expr.len == 0) {
            _ = t.draw(b, ty.big[0], right - t.width(ty.big[0], "0"), main_base, p.faint, "0");
        } else {
            // The biggest size it fits at; past the smallest, the start is cut.
            var style: S = ty.big[0];
            for (ty.big) |s| {
                style = s;
                if (exprWidth(t, s, expr) <= room) break;
            }
            const ink = if (app.calc.failed != null) p.err else p.ink;
            const y = main_base + rise * 30 * dp;
            b.opacity = 1 - 0.6 * rise;
            // Past the smallest size the start is cut, on a whole character, behind a "…".
            const ell = "\u{2026}";
            var shown = expr;
            if (exprWidth(t, style, expr) > room) {
                const avail = room - t.width(style, ell) - 2 * dp;
                while (shown.len > 1 and exprWidth(t, style, shown) > avail) shown = shown[1..];
                _ = t.draw(b, style, right - room + dx, y, p.muted, ell);
            }
            drawExpr(b, t, style, right - exprWidth(t, style, shown) + dx, y, ink, shown, sh.bold);
            b.opacity = 1;
        }

        // The live result, or why there's none.
        if (app.calc.failed) |e| {
            const msg = switch (e) {
                error.DivideByZero => "Can't divide by zero",
                error.TooBig => "Too big to show",
                error.Invalid => "That isn't a complete calculation",
            };
            _ = t.draw(b, .note, right - t.width(.note, msg) + dx, preview_base, p.err, msg);
        } else if (!app.calc.shown) {
            if (app.calc.preview()) |r| switch (r) {
                .value => |v| {
                    var buf: [48]u8 = undefined;
                    const s = fitNumber(t, ty.preview, v, room, &buf);
                    drawNumber(b, t, ty.preview, right - numberWidth(t, ty.preview, s), preview_base, p.muted, s);
                },
                .err => {},
            };
        } else {
            const hint = "Hold to copy";
            if (app.calc.history_len <= 2) _ = t.draw(b, .note, right - t.width(.note, hint), preview_base, alpha(p.muted, 1 - rise), hint);
        }
    }

    fn drawHistory(app: *App, b: *Batch, t: *const TextT, p: *const Palette) void {
        const dp = app.dp;
        const top = app.themes_btn[1] + app.themes_btn[3] + 8 * dp;
        const right = app.w - 24 * dp;
        const room = app.w - 48 * dp;
        var y = app.display[1] - 10 * dp;
        app.hist_shown = 0;
        const cl = &app.calc;
        if (cl.history_len == 0) {
            const lines = [_][]const u8{ "Your calculations stay here.", "Tap one to use its result again." };
            var yy = top + 40 * dp;
            for (lines) |s| {
                _ = t.draw(b, .note, right - t.width(.note, s), yy, p.faint, s);
                yy += 22 * dp;
            }
            return;
        }
        const row_h = 64 * dp;
        b.clip = .{ 0, top, app.w, app.display[1] };
        var i = cl.history_len;
        // When "=" has just shown a result, the newest entry is that result: not repeated.
        if (cl.shown and i > 0) i -= 1;
        while (i > 0 and y - row_h > top - row_h) {
            i -= 1;
            const e = &cl.history[i];
            const slot = cl.history_len - 1 - i;
            const r: [4]f32 = .{ 8 * dp, y - row_h, app.w - 16 * dp, row_h };
            if (app.hist_press == slot) b.rect(r, 18 * dp, alpha(p.ink, 0.07), true);
            app.hist_rects[slot] = r;
            app.hist_shown = @max(app.hist_shown, slot + 1);
            const ex = e.text();
            const ew = exprWidth(t, .hist_expr, ex);
            drawExpr(b, t, .hist_expr, right - @min(ew, room), y - 38 * dp, p.muted, ex, false);
            var buf: [48]u8 = undefined;
            const s = fitNumber(t, .hist_val, e.value, room, &buf);
            drawNumber(b, t, .hist_val, right - numberWidth(t, .hist_val, s), y - 12 * dp, p.ink, s);
            y -= row_h;
        }
        // Slots not drawn can't be tapped.
        for (app.hist_shown..calc.Calc.history_cap) |s| app.hist_rects[s] = .{ 0, 0, 0, 0 };
        // The list fades out at the top.
        b.gradient(.{ 0, top, app.w, 36 * dp }, 0, p.bg, alpha(p.bg, 0));
        b.clip = Batch.no_clip;
    }

    /// Pop's halftone: dots that shrink away from the top corner.
    fn drawDots(app: *const App, b: *Batch, p: *const Palette) void {
        const dp = app.dp;
        const step = 22 * dp;
        const reach = 260 * dp;
        var y: f32 = app.pad_top;
        while (y < app.pad_top + reach) : (y += step) {
            var x: f32 = app.w;
            var row: u32 = 0;
            while (x > app.w - reach) : (x -= step) {
                const dxx = app.w - x;
                const dyy = y - app.pad_top;
                const dist = @sqrt(dxx * dxx + dyy * dyy) / reach;
                if (dist >= 1) break;
                const rad = (1 - dist) * 5 * dp;
                const ox: f32 = if (@as(u32, @intFromFloat(y / step)) % 2 == 0) 0 else step / 2;
                b.rect(.{ x - ox - rad, y - rad, 2 * rad, 2 * rad }, rad, alpha(p.op, 0.45), false);
                row += 1;
            }
        }
    }

    /// Pop's burst from "=": rays and twinkles that fly out and fade.
    fn drawSpark(app: *App, b: *Batch, p: *const Palette, now: u64) void {
        const v = std.math.clamp(app.spark.get(now), 0, 1);
        if (v >= 0.995) return;
        const dp = app.dp;
        const r = app.key_rects[keys.len - 1];
        const cx = r[0] + r[2] / 2;
        const cy = r[1] + r[3] / 2;
        const fade = 1 - v;
        for (0..10) |i| {
            const a = @as(f32, @floatFromInt(i)) * (std.math.tau / 10.0) + 0.3;
            const r0 = r[3] * 0.55 + 46 * dp * v;
            const len = 14 * dp * fade + 2 * dp;
            const col = if (i % 2 == 0) p.op else p.clr;
            const x0 = cx + @sin(a) * r0;
            const y0 = cy - @cos(a) * r0;
            if (i % 3 == 0) {
                // A four-point twinkle.
                const s = 7 * dp * fade + 1;
                b.line(x0 - s, y0, x0 + s, y0, 2.4 * dp, alpha(col, fade));
                b.line(x0, y0 - s, x0, y0 + s, 2.4 * dp, alpha(col, fade));
            } else b.line(x0, y0, x0 + @sin(a) * len, y0 - @cos(a) * len, 3 * dp, alpha(col, fade));
        }
    }

    fn drawSheet(app: *App, b: *Batch, t: *const TextT, k: *const kit.Kit, now: u64) void {
        const v = std.math.clamp(app.sheet.get(now), 0, 1.05);
        if (v < 0.002) {
            app.sheet_top = app.h;
            return;
        }
        const dp = app.dp;
        // The sheet wears the look in use.
        const pv = app.pal(k);
        const p = &pv;
        const sh = theme.shape(app.look);
        b.rect(.{ 0, 0, app.w, app.h }, 0, alpha(.{ 0, 0, 0, 1 }, 0.42 * @min(v, 1)), false);
        const row_h = 92 * dp;
        const height = 76 * dp + 3 * (row_h + 12 * dp) + app.pad_bottom + 12 * dp;
        const top = app.h - height * v;
        app.sheet_top = top;
        const radius = if (sh.radius > 0.2) 28 * dp else 6 * dp;
        b.box(.{ 0, top, app.w, height + 40 * dp }, .{ radius, radius, 0, 0 }, p.bg, p.line, sh.border * dp, sh.squircle);
        b.rect(.{ app.w / 2 - 18 * dp, top + 10 * dp, 36 * dp, 4 * dp }, 2 * dp, alpha(p.ink, 0.25), false);
        _ = t.draw(b, .title, 24 * dp, top + 50 * dp, p.ink, "Themes");
        var y = top + 70 * dp;
        for (std.enums.values(Look), 0..) |l, i| {
            const r: [4]f32 = .{ 16 * dp, y, app.w - 32 * dp, row_h };
            app.sheet_rows[i] = r;
            const lp = if (l == .material) app.lookPalette(k, l) else theme.palette(l, k.dark);
            const lsh = theme.shape(l);
            const chosen = l == app.look;
            const pressing = switch (app.target) {
                .look => |tl| tl == l,
                else => false,
            };
            const press_v: f32 = if (pressing) 1 else 0;
            const edge_w: f32 = if (chosen) 2.5 else 1.2;
            b.box(r, @splat(18 * dp), theme.pressed(lp.bg, lp.ink, press_v), if (chosen) p.ink else alpha(p.ink, 0.18), edge_w * dp, true);
            // A small preview: four keys in that look.
            const kw = 34 * dp;
            const kh = 30 * dp;
            const fills = [_]Color{ lp.digit, lp.op, lp.clr, lp.eq };
            for (fills, 0..) |f, j| {
                const col: f32 = @floatFromInt(j % 2);
                const rw: f32 = @floatFromInt(j / 2);
                const kr: [4]f32 = .{ r[0] + 14 * dp + col * (kw + 6 * dp), r[1] + 12 * dp + rw * (kh + 6 * dp) - 3 * dp, kw - lsh.shadow * dp * 0.5, kh - lsh.shadow * dp * 0.5 };
                const small: Shape = .{ .radius = lsh.radius, .press_radius = lsh.radius, .squircle = lsh.squircle, .border = @min(lsh.border, 1.6), .shadow = lsh.shadow * 0.5 };
                app.block(b, kr, kr[3] * lsh.radius, f, &lp, small, 0);
            }
            const tx = r[0] + 106 * dp;
            _ = t.draw(b, .title, tx, r[1] + 40 * dp, lp.ink, l.name());
            _ = t.drawFit(b, .note, tx, r[1] + 64 * dp, lp.muted, l.blurb(), r[0] + r[2] - tx - 44 * dp);
            if (chosen) t.drawIcon(b, .check, r[0] + r[2] - 26 * dp, r[1] + r[3] / 2, lp.ink);
            y += row_h + 12 * dp;
        }
    }

    fn lookPalette(app: *const App, k: *const kit.Kit, l: Look) Palette {
        var copy = app.*;
        copy.look = l;
        return copy.pal(k);
    }

    // -----------------------------------------------------------------------------------------
    // Saved between runs: the expression, the look and the history, one line each, in the
    // app's files.

    fn path(dir: []const u8, buf: []u8, name: []const u8) ?[:0]const u8 {
        if (dir.len == 0) return null;
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ dir, name }, 0) catch null;
    }

    fn save(app: *App, dir: []const u8) void {
        var pb: [512]u8 = undefined;
        var tb: [512]u8 = undefined;
        const final = path(dir, &pb, "calc.txt") orelse return;
        const tmp = path(dir, &tb, "calc.txt.new") orelse return;
        const f = c.fopen(tmp.ptr, "w") orelse return;
        var line: [256]u8 = undefined;
        const cl = &app.calc;
        const head = std.fmt.bufPrint(&line, "{s}\t{d}\t{d}\n", .{ cl.expr(), @intFromBool(cl.shown), @backingInt(app.look) }) catch return;
        _ = c.fwrite(head.ptr, 1, head.len, f);
        for (cl.history[0..cl.history_len]) |*e| {
            const s = std.fmt.bufPrint(&line, "{s}\t{e}\n", .{ e.text(), e.value }) catch continue;
            _ = c.fwrite(s.ptr, 1, s.len, f);
        }
        if (c.fclose(f) == 0) _ = c.rename(tmp.ptr, final.ptr);
        app.dirty = false;
    }

    fn load(app: *App, dir: []const u8) void {
        var pb: [512]u8 = undefined;
        const final = path(dir, &pb, "calc.txt") orelse return;
        const f = c.fopen(final.ptr, "r") orelse return;
        defer _ = c.fclose(f);
        var data: [8192]u8 = undefined;
        const n = c.fread(&data, 1, data.len, f);
        const saved = parseSaved(data[0..n]);
        app.calc = saved.calc;
        app.look = saved.look;
    }
};

/// The saved file back into a calculator. Anything malformed is skipped, never trusted: an
/// expression keeps only the characters the keys can type.
pub const Saved = struct { calc: Calc, look: Look };

pub fn parseSaved(data: []const u8) Saved {
    var cl: Calc = .{};
    var look: Look = .material;
    var lines = std.mem.splitScalar(u8, data, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const ex = line[0..tab];
        if (!typable(ex)) continue;
        if (first) {
            first = false;
            cl.set(ex);
            var fields = std.mem.splitScalar(u8, line[tab + 1 ..], '\t');
            cl.shown = std.mem.eql(u8, fields.next() orelse "", "1");
            const l = std.fmt.parseInt(u8, fields.next() orelse "0", 10) catch 0;
            look = std.enums.fromInt(Look, l) orelse .material;
            continue;
        }
        if (cl.history_len == calc.Calc.history_cap) continue;
        const v = std.fmt.parseFloat(f64, line[tab + 1 ..]) catch continue;
        if (!std.math.isFinite(v)) continue;
        var e: calc.Entry = .{ .value = v };
        @memcpy(e.expr[0..ex.len], ex);
        e.expr_len = ex.len;
        cl.history[cl.history_len] = e;
        cl.history_len += 1;
        first = false;
    }
    return .{ .calc = cl, .look = look };
}

fn typable(ex: []const u8) bool {
    if (ex.len > calc.max_len) return false;
    for (ex) |ch| if (!(calc.isDigit(ch) or calc.isOp(ch) or std.mem.indexOfScalar(u8, ".%()E", ch) != null)) return false;
    return true;
}

fn inside(r: [4]f32, x: f32, y: f32, slop: f32) bool {
    return x >= r[0] - slop and x < r[0] + r[2] + slop and y >= r[1] - slop and y < r[1] + r[3] + slop;
}

/// An operator drawn with strokes, crisp at any size: `size` is its half width.
fn drawOp(b: *Batch, op: u8, cx: f32, cy: f32, size: f32, stroke: f32, k: Color) void {
    const s = size;
    switch (op) {
        '+' => {
            b.line(cx - s, cy, cx + s, cy, stroke, k);
            b.line(cx, cy - s, cx, cy + s, stroke, k);
        },
        '-' => b.line(cx - s, cy, cx + s, cy, stroke, k),
        '*' => {
            const d = s * 0.72;
            b.line(cx - d, cy - d, cx + d, cy + d, stroke, k);
            b.line(cx - d, cy + d, cx + d, cy - d, stroke, k);
        },
        '/' => {
            b.line(cx - s, cy, cx + s, cy, stroke, k);
            const r = stroke * 0.85;
            b.rect(.{ cx - r, cy - s * 0.62 - r, 2 * r, 2 * r }, r, k, false);
            b.rect(.{ cx - r, cy + s * 0.62 - r, 2 * r, 2 * r }, r, k, false);
        },
        '=' => {
            b.line(cx - s, cy - s * 0.38, cx + s, cy - s * 0.38, stroke, k);
            b.line(cx - s, cy + s * 0.38, cx + s, cy + s * 0.38, stroke, k);
        },
        else => {},
    }
}

/// An expression's pieces as the screen sets them: numbers (grouped), operators (strokes), the rest as text.
const Piece = union(enum) { number: []const u8, op: u8, text: []const u8 };

fn nextPiece(s: []const u8, i: *usize) ?Piece {
    if (i.* >= s.len) return null;
    const start = i.*;
    const ch = s[start];
    if (calc.isDigit(ch) or ch == '.') {
        while (i.* < s.len and (calc.isDigit(s[i.*]) or s[i.*] == '.')) i.* += 1;
        if (i.* < s.len and s[i.*] == 'E') {
            i.* += 1;
            if (i.* < s.len and s[i.*] == '-') i.* += 1;
            while (i.* < s.len and calc.isDigit(s[i.*])) i.* += 1;
        }
        return .{ .number = s[start..i.*] };
    }
    i.* += 1;
    if (calc.isOp(ch)) return .{ .op = ch };
    return .{ .text = s[start..i.*] };
}

/// A typed number with its whole part grouped: "1234.50" is "1,234.50".
fn groupNumber(s: []const u8, out: *[64]u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, 'E') != null) return s;
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse s.len;
    var n: usize = 0;
    for (s[0..dot], 0..) |ch, i| {
        if (i > 0 and (dot - i) % 3 == 0) {
            out[n] = ',';
            n += 1;
        }
        out[n] = ch;
        n += 1;
    }
    @memcpy(out[n..][0 .. s.len - dot], s[dot..]);
    return out[0 .. n + s.len - dot];
}

fn opWidth(t: *const TextT, style: S) f32 {
    return t.metrics(style).px * 0.62;
}

fn exprWidth(t: *const TextT, style: S, s: []const u8) f32 {
    var w: f32 = 0;
    var i: usize = 0;
    while (nextPiece(s, &i)) |piece| switch (piece) {
        .number => |num| {
            var buf: [64]u8 = undefined;
            w += numberWidth(t, style, groupNumber(num, &buf));
        },
        .op => w += opWidth(t, style),
        .text => |x| w += t.width(style, x),
    };
    return w;
}

fn drawExpr(b: *Batch, t: *const TextT, style: S, x: f32, base: f32, k: Color, s: []const u8, bold: bool) void {
    const m = t.metrics(style);
    var pen = x;
    var i: usize = 0;
    while (nextPiece(s, &i)) |piece| switch (piece) {
        .number => |num| {
            var buf: [64]u8 = undefined;
            const g = groupNumber(num, &buf);
            drawNumber(b, t, style, pen, base, k, g);
            pen += numberWidth(t, style, g);
        },
        .op => |op| {
            const ow = opWidth(t, style);
            drawOp(b, op, pen + ow / 2, base - m.cap * 0.5, m.px * 0.17, @max(m.px * @as(f32, if (bold) 0.07 else 0.045), 1.2), k);
            pen += ow;
        },
        .text => |x2| pen += t.draw(b, style, pen, base, k, x2),
    };
}

/// A number with a minus as "−" (the font's U+2212) rather than a hyphen.
fn numberWidth(t: *const TextT, style: S, s: []const u8) f32 {
    if (s.len > 0 and s[0] == '-') return t.width(style, "\u{2212}") + t.width(style, s[1..]);
    return t.width(style, s);
}

fn drawNumber(b: *Batch, t: *const TextT, style: S, x: f32, base: f32, k: Color, s: []const u8) void {
    if (s.len > 0 and s[0] == '-') {
        const w = t.draw(b, style, x, base, k, "\u{2212}");
        _ = t.draw(b, style, x + w, base, k, s[1..]);
    } else _ = t.draw(b, style, x, base, k, s);
}

/// `v` with as many digits as fit in `room` (15 down to 6).
fn fitNumber(t: *const TextT, style: S, v: f64, room: f32, buf: *[48]u8) []const u8 {
    var sig: usize = 15;
    while (true) : (sig -= 1) {
        const s = calc.format(v, .{ .sig = sig }, buf);
        if (sig == 6 or numberWidth(t, style, s) <= room) return s;
    }
}

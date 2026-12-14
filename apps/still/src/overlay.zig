//! What's drawn over the live picture: the grid, the level, and the buttons that turn them on.

const std = @import("std");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const Rect = gpu_mod.Rect;
const Color = gpu_mod.Color;

pub const yellow: Color = .{ 1.0, 0.84, 0.04, 1 };

/// What the controls are drawn with.
pub const Look = struct {
    paper: Color,
    ink: Color,
    /// Switched on, or set by hand.
    accent: Color,
};

pub const dark: Look = .{ .paper = .{ 0, 0, 0, 1 }, .ink = .{ 1, 1, 1, 1 }, .accent = yellow };
/// While the screen lights the subject: yellow would vanish on white, so the accent is a deep amber.
pub const bright: Look = .{ .paper = .{ 1, 1, 1, 1 }, .ink = .{ 0.07, 0.07, 0.08, 1 }, .accent = .{ 0.62, 0.38, 0, 1 } };

pub fn faded(color: Color, alpha: f32) Color {
    return .{ color[0], color[1], color[2], color[3] * alpha };
}

/// Lines dividing `r` in thirds each way.
pub fn grid(g: *Gpu, r: Rect, dp: f32) void {
    const w = @max(1, 0.75 * dp);
    const color: Color = .{ 1, 1, 1, 0.4 };
    for (1..3) |i| {
        const k: f32 = @floatFromInt(i);
        g.shape(.{ .x = r.x + r.w * k / 3 - w / 2, .y = r.y, .w = w, .h = r.h }, 0, 0, color);
        g.shape(.{ .x = r.x, .y = r.y + r.h * k / 3 - w / 2, .w = r.w, .h = w }, 0, 0, color);
    }
}

pub const Level = struct {
    /// Where the horizon runs on screen (radians clockwise from across).
    horizon: f32,
    /// Where it runs when the phone is held exactly level the way it's held now.
    target: f32,
    /// Within a degree of level.
    level: bool,
};

/// From gravity (x right, y up the screen, z out of it) and how the phone is held (`turn`
/// degrees clockwise). Null while the phone points mostly up or down: then there's no horizon.
pub fn levelOf(gravity: [3]f32, turn: i32) ?Level {
    const x = gravity[0];
    const y = gravity[1];
    const z = gravity[2];
    if ((x * x + y * y) * 3 < z * z) return null;
    const horizon = std.math.atan2(x, y);
    const target = -@as(f32, @floatFromInt(turn)) * std.math.pi / 180.0;
    var off = @mod(horizon - target + std.math.pi, 2 * std.math.pi) - std.math.pi;
    // A line looks the same turned half a circle.
    if (off > std.math.pi / 2.0) off -= std.math.pi;
    if (off < -std.math.pi / 2.0) off += std.math.pi;
    return .{ .horizon = target + off, .target = target, .level = @abs(off) < std.math.pi / 180.0 };
}

/// A line along the horizon through the picture's middle, between two short marks that show
/// level; all three turn yellow and line up when the phone is level.
pub fn level(g: *Gpu, r: Rect, dp: f32, l: Level) void {
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const color = if (l.level) yellow else Color{ 1, 1, 1, 0.9 };
    const width = 2 * dp;
    const half = 48 * dp;
    g.line(cx, cy, half * 2, width, if (l.level) l.target else l.horizon, color);
    const mark = 22 * dp;
    const gap = 12 * dp;
    const d = half + gap + mark / 2;
    const ux = @cos(l.target);
    const uy = @sin(l.target);
    const mark_color = if (l.level) yellow else Color{ 1, 1, 1, 0.6 };
    g.line(cx - ux * d, cy - uy * d, mark, width, l.target, mark_color);
    g.line(cx + ux * d, cy + uy * d, mark, width, l.target, mark_color);
}

/// The grid button's picture: a rounded square split in thirds.
pub fn gridIcon(g: *Gpu, cx: f32, cy: f32, dp: f32, on: bool, look: Look) void {
    const color = if (on) look.accent else faded(look.ink, 0.85);
    const size = 20 * dp;
    const stroke = 1.6 * dp;
    const box: Rect = .{ .x = cx - size / 2, .y = cy - size / 2, .w = size, .h = size };
    g.shape(box, 4 * dp, stroke, color);
    for (1..3) |i| {
        const k: f32 = @floatFromInt(i);
        g.shape(.{ .x = box.x + size * k / 3 - stroke / 2, .y = box.y, .w = stroke, .h = size }, 0, 0, color);
        g.shape(.{ .x = box.x, .y = box.y + size * k / 3 - stroke / 2, .w = size, .h = stroke }, 0, 0, color);
    }
}

/// The level button's picture: the level itself, small.
pub fn levelIcon(g: *Gpu, cx: f32, cy: f32, dp: f32, on: bool, look: Look) void {
    const color = if (on) look.accent else faded(look.ink, 0.85);
    const width = 1.8 * dp;
    g.line(cx, cy, 10 * dp, width, 0, color);
    g.line(cx - 10 * dp, cy, 5 * dp, width, 0, faded(color, 0.75));
    g.line(cx + 10 * dp, cy, 5 * dp, width, 0, faded(color, 0.75));
}

/// The mirror button's picture: a triangle and its mirror image either side of a dashed line,
/// the left one solid. Filled in the accent while selfies are saved mirrored.
pub fn mirrorIcon(g: *Gpu, cx: f32, cy: f32, dp: f32, on: bool, look: Look) void {
    // Opaque, so the strips that fill the solid one don't show where they overlap; over the
    // bar's paper it is the same colour as the other icons' faded ink.
    const ink = look.ink;
    const paper = look.paper;
    const color: Color = if (on) look.accent else .{
        paper[0] + (ink[0] - paper[0]) * 0.85,
        paper[1] + (ink[1] - paper[1]) * 0.85,
        paper[2] + (ink[2] - paper[2]) * 0.85,
        1,
    };
    const w = 1.6 * dp;
    // The dashed line down the middle.
    for ([_]f32{ -7.5, 0, 7.5 }) |y| g.line(cx, cy + y * dp, 4 * dp, w, std.math.pi / 2.0, color);
    // Each triangle: its upright side at the outside, its slope down to the middle.
    const top = cy - 8 * dp;
    const bottom = cy + 8 * dp;
    const outer = 9.5 * dp;
    const inner = 3 * dp;
    for ([_]f32{ -1, 1 }) |side| {
        const xo = cx + side * outer;
        const xi = cx + side * inner;
        g.line(xo, cy, bottom - top + w, w, std.math.pi / 2.0, color);
        g.line((xo + xi) / 2, bottom, @abs(xo - xi) + w, w, 0, color);
        const dx = xi - xo;
        const dy = bottom - top;
        g.line((xo + xi) / 2, cy, @sqrt(dx * dx + dy * dy), w, std.math.atan2(dy, dx), color);
    }
    // The left one filled: thin upright strips, shorter towards the middle.
    const strips = 6;
    for (0..strips) |i| {
        const t = (@as(f32, @floatFromInt(i)) + 0.5) / strips;
        const x = cx - outer + (outer - inner) * t;
        const h = (bottom - top) * (1 - t);
        g.shape(.{ .x = x - (outer - inner) / strips / 2 - 0.3 * dp, .y = bottom - h, .w = (outer - inner) / strips + 0.6 * dp, .h = h }, 0, 0, color);
    }
}

/// The front/back camera button's icon: two arrows chasing each other round a circle.
pub fn switchIcon(g: *Gpu, cx: f32, cy: f32, dp: f32, color: Color) void {
    const r = 11 * dp;
    const w = 2 * dp;
    for ([_]f32{ 0, std.math.pi }) |start| {
        // An arc of about 140°, drawn as short straight pieces.
        const a0 = start + 0.35;
        const a1 = start + std.math.pi - 0.35;
        const n = 10;
        for (0..n) |i| {
            const t0 = a0 + (a1 - a0) * @as(f32, @floatFromInt(i)) / n;
            const t1 = a0 + (a1 - a0) * @as(f32, @floatFromInt(i + 1)) / n;
            const x0 = cx + r * @cos(t0);
            const y0 = cy + r * @sin(t0);
            const x1 = cx + r * @cos(t1);
            const y1 = cy + r * @sin(t1);
            const len = @sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0)) + w * 0.6;
            g.line((x0 + x1) / 2, (y0 + y1) / 2, len, w, std.math.atan2(y1 - y0, x1 - x0), color);
        }
        // The arrowhead at the arc's end, pointing along it (clockwise).
        const ex = cx + r * @cos(a1);
        const ey = cy + r * @sin(a1);
        const along = a1 + std.math.pi / 2.0;
        for ([_]f32{ 0.6, -0.6 }) |spread| {
            const back = along + std.math.pi + spread;
            const len = 6 * dp;
            const hx = ex + len / 2 * @cos(back);
            const hy = ey + len / 2 * @sin(back);
            g.line(hx, hy, len + w * 0.5, w, back, color);
        }
    }
}

/// A stopwatch, also used beside the selected delay.
pub fn timerIcon(g: *Gpu, cx: f32, cy: f32, dp: f32, color: Color) void {
    const w = 1.8 * dp;
    g.circle(cx, cy + dp, 9.5 * dp, w, color);
    g.line(cx, cy - 10.8 * dp, 6 * dp, w, 0, color);
    g.line(cx + 7.5 * dp, cy - 6.5 * dp, 3.4 * dp, w, -std.math.pi / 4.0, color);
    g.line(cx + 1.7 * dp, cy - 0.7 * dp, 6.5 * dp, w, -std.math.pi / 4.0, color);
    g.circle(cx, cy + dp, 1.5 * dp, 0, color);
}

/// A lightning bolt, 19 dp tall; crossed out while there's no extra light.
pub fn boltIcon(g: *Gpu, cx: f32, cy: f32, dp: f32, color: Color, crossed: ?Color) void {
    const w = 1.7 * dp;
    const corners = [_][2]f32{ .{ 2, -8.6 }, .{ -5.4, 1.4 }, .{ -0.6, 1.4 }, .{ -2, 8.6 }, .{ 5.4, -1.4 }, .{ 0.6, -1.4 } };
    for (corners, 0..) |a, i| {
        const b = corners[(i + 1) % corners.len];
        const dx = (b[0] - a[0]) * dp;
        const dy = (b[1] - a[1]) * dp;
        g.line(cx + (a[0] + b[0]) / 2 * dp, cy + (a[1] + b[1]) / 2 * dp, @sqrt(dx * dx + dy * dy) + w, w, std.math.atan2(dy, dx), color);
    }
    const paper = crossed orelse return;
    // The stroke, with a gap of background beside it so it reads over the bolt.
    const gap = 1.8 * dp / @sqrt(2.0);
    g.line(cx + gap, cy - gap, 23 * dp, w * 1.1, std.math.pi / 4.0, paper);
    g.line(cx, cy, 23 * dp, w, std.math.pi / 4.0, color);
}

/// The empty gallery button still looks like a way to open photos.
pub fn galleryIcon(g: *Gpu, cx: f32, cy: f32, dp: f32) void {
    const color: Color = .{ 1, 1, 1, 0.8 };
    g.shape(.{ .x = cx - 12 * dp, .y = cy - 10 * dp, .w = 24 * dp, .h = 20 * dp }, 4 * dp, 1.7 * dp, color);
    g.circle(cx - 5 * dp, cy - 3 * dp, 2.2 * dp, 0, color);
    g.line(cx - 2.5 * dp, cy + 3 * dp, 15 * dp, 1.8 * dp, -std.math.pi / 4.0, color);
    g.line(cx + 7 * dp, cy + 1.5 * dp, 11 * dp, 1.8 * dp, std.math.pi / 4.0, color);
}

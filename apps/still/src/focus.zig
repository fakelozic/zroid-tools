//! Focus on screen: the ring where a tap focused, the AF/MF button, and the manual focus dial
//! (a ruler from far, on the left, to near, that slides under a fixed mark).

const std = @import("std");
const camera = @import("camera.zig");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const Rect = gpu_mod.Rect;
const Color = gpu_mod.Color;
const Font = @import("text.zig").Font;
const yellow = @import("overlay.zig").yellow;

const white: Color = .{ 1, 1, 1, 1 };

/// How strongly the dial favours far distances: most of its length goes to where small
/// changes matter (a few metres to infinity).
const curve = 3.0;

/// Diopters at a position on the dial (0 = infinity .. 1 = nearest).
pub fn diopters(p: f32) f32 {
    const k = (std.math.pow(f32, 2, std.math.clamp(p, 0, 1) * curve) - 1) / (std.math.pow(f32, 2, curve) - 1);
    return k * camera.nearest;
}

/// The dial position for a distance in diopters.
pub fn position(d: f32) f32 {
    const k = std.math.clamp(d / camera.nearest, 0, 1);
    return std.math.log2(k * (std.math.pow(f32, 2, curve) - 1) + 1) / curve;
}

/// "∞", "≈ 2.5 m", "≈ 40 cm". Approximate: this phone reports its focus distance uncalibrated.
pub fn label(buf: []u8, d: f32) []const u8 {
    if (d < 0.05) return "∞";
    const m = 1 / d;
    if (m >= 10) return std.fmt.bufPrint(buf, "≈ {d:.0} m", .{m}) catch "";
    if (m >= 1) return std.fmt.bufPrint(buf, "≈ {d:.1} m", .{m}) catch "";
    return std.fmt.bufPrint(buf, "≈ {d:.0} cm", .{m * 100}) catch "";
}

/// Marked distances on the ruler, in metres (0 = infinity).
const marks = [_]f32{ 0, 3, 1, 0.5, 0.2, 0.1, 0.05 };

/// The dial: a dark strip along `strip`, ticks sliding under a yellow mark at its middle, and
/// the distance above the mark.
pub fn dial(g: *Gpu, font: *const Font, strip: Rect, p: f32, dp: f32) void {
    g.shape(strip, 0, 0, .{ 0, 0, 0, 0.45 });
    const cx = strip.x + strip.w / 2;
    const travel = strip.w * 1.6;
    const base = strip.y + strip.h - 14 * dp;
    var i: usize = 0;
    while (i <= 60) : (i += 1) {
        const tp = @as(f32, @floatFromInt(i)) / 60;
        const x = cx + (tp - p) * travel;
        if (x < strip.x + 56 * dp or x > strip.x + strip.w) continue;
        const tall: f32 = if (i % 5 == 0) 12 * dp else 6 * dp;
        g.shape(.{ .x = x - 0.6 * dp, .y = base - tall, .w = 1.2 * dp, .h = tall }, 0, 0, .{ 1, 1, 1, 0.55 });
    }
    for (marks) |m| {
        const tp = position(if (m == 0) 0 else 1 / m);
        const x = cx + (tp - p) * travel;
        if (x < strip.x + 64 * dp or x > strip.x + strip.w - 12 * dp) continue;
        var buf: [16]u8 = undefined;
        const s = if (m == 0) "∞" else if (m >= 1) std.fmt.bufPrint(&buf, "{d:.0} m", .{m}) catch "" else std.fmt.bufPrint(&buf, "{d:.0} cm", .{m * 100}) catch "";
        font.center(g, s, x, base - 18 * dp, 11 * dp, .{ 1, 1, 1, 0.75 });
    }
    // The mark: where the lens is.
    g.shape(.{ .x = cx - 1 * dp, .y = base - 22 * dp, .w = 2 * dp, .h = 26 * dp }, 1 * dp, 0, yellow);
    var buf: [24]u8 = undefined;
    font.center(g, label(&buf, diopters(p)), cx, strip.y - 10 * dp, 15 * dp, yellow);
}

/// Where a tap focused. `age_ms` animates it in (shrinking onto the point) and down (dimmer
/// after a while); `state` is the camera's autofocus state.
pub fn ring(g: *Gpu, font: *const Font, x: f32, y: f32, dp: f32, age_ms: f32, state: u8, locked: bool) void {
    const in = std.math.clamp(age_ms / 180, 0, 1);
    const ease = 1 - (1 - in) * (1 - in);
    const r = (46 - 12 * ease) * dp;
    const focused = state == 4; // FOCUSED_LOCKED
    const failed = state == 5; // NOT_FOCUSED_LOCKED
    var alpha: f32 = if (failed) 0.55 else 1;
    if (!locked and age_ms > 2500) alpha *= 0.5;
    const color: Color = if (failed) .{ 1, 1, 1, alpha } else .{ yellow[0], yellow[1], yellow[2], alpha };
    g.circle(x, y, r, @as(f32, if (focused or locked) 2.0 else 1.4) * dp, color);
    if (locked) {
        g.circle(x, y, 3 * dp, 0, color);
        const s = "AE/AF LOCK";
        const w = font.width(s, 11 * dp) + 14 * dp;
        const top = y - r - 30 * dp;
        g.shape(.{ .x = x - w / 2, .y = top, .w = w, .h = 20 * dp }, 4 * dp, 0, yellow);
        font.center(g, s, x, top + 14.5 * dp, 11 * dp, .{ 0, 0, 0, 1 });
    }
}

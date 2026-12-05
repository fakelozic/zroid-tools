//! The pro controls: ISO, shutter, focus, white balance and exposure, as a row of buttons under
//! the picture. Tapping one opens its dial on the picture's lower edge (a ruler of stops that
//! slides under a fixed mark); its "A" sets it back to automatic.

const std = @import("std");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const Rect = gpu_mod.Rect;
const Color = gpu_mod.Color;
const Font = @import("text.zig").Font;
const yellow = @import("overlay.zig").yellow;

pub const Control = enum { iso, shutter, focus, wb, ev };

/// ISO in third stops.
pub const isos = [_]i32{ 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800, 16000 };

/// Shutter speeds (seconds) in third stops, from 1/8000 to 30 s.
pub const shutters = [_]f64{
    1.0 / 8000.0, 1.0 / 6400.0, 1.0 / 5000.0, 1.0 / 4000.0, 1.0 / 3200.0, 1.0 / 2500.0, 1.0 / 2000.0,
    1.0 / 1600.0, 1.0 / 1250.0, 1.0 / 1000.0, 1.0 / 800.0,  1.0 / 640.0,  1.0 / 500.0,  1.0 / 400.0,
    1.0 / 320.0,  1.0 / 250.0,  1.0 / 200.0,  1.0 / 160.0,  1.0 / 125.0,  1.0 / 100.0,  1.0 / 80.0,
    1.0 / 60.0,   1.0 / 50.0,   1.0 / 40.0,   1.0 / 30.0,   1.0 / 25.0,   1.0 / 20.0,   1.0 / 15.0,
    1.0 / 13.0,   1.0 / 10.0,   1.0 / 8.0,    1.0 / 6.0,    1.0 / 5.0,    1.0 / 4.0,    0.3,
    0.4,          0.5,          0.6,          0.8,          1,            1.3,          1.6,
    2,            2.5,          3.2,          4,            5,            6,            8,
    10,           13,           15,           20,           25,           30,
};

/// White balance presets, warmest light first: the camera's own modes.
pub const Balance = struct { mode: u8, kelvin: u16, name: []const u8 };
pub const balances = [_]Balance{
    .{ .mode = 2, .kelvin = 2800, .name = "Tungsten" },
    .{ .mode = 4, .kelvin = 3000, .name = "Warm fluorescent" },
    .{ .mode = 3, .kelvin = 4000, .name = "Fluorescent" },
    .{ .mode = 5, .kelvin = 5500, .name = "Daylight" },
    .{ .mode = 6, .kelvin = 6500, .name = "Cloudy" },
    .{ .mode = 8, .kelvin = 7500, .name = "Shade" },
};
pub const awb_auto: u8 = 1;

/// Exposure compensation, −4 to +4 in third stops.
pub const ev_stops = 25;
pub fn evAt(i: usize) f32 {
    return (@as(f32, @floatFromInt(i)) - 12) / 3;
}

pub fn stops(control: Control) usize {
    return switch (control) {
        .iso => isos.len,
        .shutter => shutters.len,
        .wb => balances.len,
        .ev => ev_stops,
        .focus => 0,
    };
}

pub fn nearestIso(iso: i32) usize {
    var best: usize = 0;
    for (isos, 0..) |v, i| if (@abs(@log(@as(f32, @floatFromInt(v))) - @log(@as(f32, @floatFromInt(@max(iso, 1))))) <
        @abs(@log(@as(f32, @floatFromInt(isos[best]))) - @log(@as(f32, @floatFromInt(@max(iso, 1)))))) {
        best = i;
    };
    return best;
}

pub fn nearestShutter(ns: i64) usize {
    const t = @as(f64, @floatFromInt(@max(ns, 1))) / 1e9;
    var best: usize = 0;
    for (shutters, 0..) |v, i| if (@abs(@log(v) - @log(t)) < @abs(@log(shutters[best]) - @log(t))) {
        best = i;
    };
    return best;
}

pub fn nearestEv(ev: f32) usize {
    return @intFromFloat(std.math.clamp(@round(ev * 3 + 12), 0, ev_stops - 1));
}

pub fn shutterNs(i: usize) i64 {
    return @intFromFloat(shutters[i] * 1e9);
}

/// "1/125", "0.5s", "2s", "30s".
pub fn shutterLabel(buf: []u8, seconds: f64) []const u8 {
    if (seconds >= 1) {
        if (@abs(seconds - @round(seconds)) < 0.05) return std.fmt.bufPrint(buf, "{d:.0}s", .{seconds}) catch "";
        return std.fmt.bufPrint(buf, "{d:.1}s", .{seconds}) catch "";
    }
    if (seconds >= 0.3) return std.fmt.bufPrint(buf, "{d:.1}s", .{seconds}) catch "";
    return std.fmt.bufPrint(buf, "1/{d:.0}", .{1 / seconds}) catch "";
}

/// "+1.3", "−0.7", "±0".
pub fn evLabel(buf: []u8, ev: f32) []const u8 {
    if (@abs(ev) < 0.05) return "±0";
    if (ev > 0) return std.fmt.bufPrint(buf, "+{d:.1}", .{ev}) catch "";
    return std.fmt.bufPrint(buf, "−{d:.1}", .{-ev}) catch "";
}

/// What a stop reads on the ruler (short) or above the mark (long).
pub fn stopLabel(buf: []u8, control: Control, i: usize, long: bool) []const u8 {
    return switch (control) {
        .iso => std.fmt.bufPrint(buf, "{s}{d}", .{ if (long) "ISO " else "", isos[i] }) catch "",
        .shutter => shutterLabel(buf, shutters[i]),
        .wb => if (long)
            std.fmt.bufPrint(buf, "{d}K · {s}", .{ balances[i].kelvin, balances[i].name }) catch ""
        else
            std.fmt.bufPrint(buf, "{d}K", .{balances[i].kelvin}) catch "",
        .ev => blk: {
            const s = evLabel(buf, evAt(i));
            if (!long) break :blk s;
            var tmp: [16]u8 = undefined;
            @memcpy(tmp[0..s.len], s);
            break :blk std.fmt.bufPrint(buf, "{s} EV", .{tmp[0..s.len]}) catch "";
        },
        .focus => "",
    };
}

/// Which stops get a label on the ruler: whole stops for the third-stop scales.
fn labelled(control: Control, i: usize) bool {
    return switch (control) {
        .wb => true,
        .shutter => i % 3 == 0,
        else => i % 3 == 0,
    };
}

pub const step_dp = 18;

/// The "A" (automatic) button at the dial's left end.
pub fn autoButton(strip: Rect, dp: f32) [3]f32 {
    return .{ strip.x + 28 * dp, strip.y + strip.h / 2 + 6 * dp, 18 * dp };
}

/// A dial of stops: `pos` is the stop under the mark (fractional while dragging).
pub fn stopDial(g: *Gpu, font: *const Font, strip: Rect, control: Control, pos: f32, auto: bool, dp: f32) void {
    g.shape(strip, 0, 0, .{ 0, 0, 0, 0.45 });
    const cx = strip.x + strip.w / 2;
    const step = step_dp * dp;
    const base = strip.y + strip.h - 14 * dp;
    const left = strip.x + 56 * dp;
    const n = stops(control);
    for (0..n) |i| {
        const x = cx + (@as(f32, @floatFromInt(i)) - pos) * step;
        if (x < left or x > strip.x + strip.w - 6 * dp) continue;
        const major = labelled(control, i);
        const tall: f32 = if (major) 12 * dp else 6 * dp;
        g.shape(.{ .x = x - 0.6 * dp, .y = base - tall, .w = 1.2 * dp, .h = tall }, 0, 0, .{ 1, 1, 1, 0.55 });
        if (major and @abs(x - cx) > 26 * dp) {
            var buf: [24]u8 = undefined;
            font.center(g, stopLabel(&buf, control, i, false), x, base - 18 * dp, 10 * dp, .{ 1, 1, 1, 0.7 });
        }
    }
    g.shape(.{ .x = cx - 1 * dp, .y = base - 22 * dp, .w = 2 * dp, .h = 26 * dp }, 1 * dp, 0, yellow);
    if (!auto) {
        var buf: [40]u8 = undefined;
        const at: usize = @intFromFloat(std.math.clamp(@round(pos), 0, @as(f32, @floatFromInt(n - 1))));
        font.center(g, stopLabel(&buf, control, at, true), cx, strip.y - 10 * dp, 15 * dp, yellow);
    }
    drawAuto(g, font, strip, auto, dp);
}

pub fn drawAuto(g: *Gpu, font: *const Font, strip: Rect, auto: bool, dp: f32) void {
    const a = autoButton(strip, dp);
    if (auto) {
        g.circle(a[0], a[1] - 6 * dp, 15 * dp, 0, yellow);
        font.center(g, "A", a[0], a[1] - 6 * dp + 5.5 * dp, 15 * dp, .{ 0, 0, 0, 1 });
    } else {
        g.circle(a[0], a[1] - 6 * dp, 15 * dp, 1.5 * dp, .{ 1, 1, 1, 0.9 });
        font.center(g, "A", a[0], a[1] - 6 * dp + 5.5 * dp, 15 * dp, .{ 1, 1, 1, 0.9 });
    }
}

pub const Chip = struct {
    caption: []const u8,
    value: []const u8,
    manual: bool,
    open: bool,
    dim: bool = false,
};

/// One of the row's buttons: a caption over a value; the value yellow when set by hand.
pub fn chip(g: *Gpu, font: *const Font, cx: f32, cy: f32, w: f32, dp: f32, c: Chip) void {
    const h = 46 * dp;
    if (c.open) g.shape(.{ .x = cx - w / 2, .y = cy - h / 2, .w = w, .h = h }, 12 * dp, 0, .{ 1, 1, 1, 0.14 });
    const fade: f32 = if (c.dim) 0.35 else 1;
    font.center(g, c.caption, cx, cy - 6 * dp, 9.5 * dp, .{ 1, 1, 1, 0.55 * fade });
    const color: Color = if (c.manual) .{ yellow[0], yellow[1], yellow[2], fade } else .{ 1, 1, 1, fade };
    font.center(g, c.value, cx, cy + 13 * dp, 14 * dp, color);
}

//! The pro controls: ISO, shutter, focus, white balance and exposure, as a row of buttons under
//! the picture. Tapping one opens its dial on the picture's lower edge (a ruler of stops that
//! slides under a fixed mark); its "A" sets it back to automatic.

const std = @import("std");
const camera = @import("camera.zig");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const Rect = gpu_mod.Rect;
const Color = gpu_mod.Color;
const Font = @import("text.zig").Font;
const overlay = @import("overlay.zig");
const yellow = overlay.yellow;
const faded = overlay.faded;
const Look = overlay.Look;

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

/// White balance stops in Kelvin (2200K–8000K in 200K steps), with fallback Camera2 AWB preset.
pub const Balance = struct { mode: u8, kelvin: u16, name: []const u8 };
pub const balances = [_]Balance{
    .{ .mode = 2, .kelvin = 2200, .name = "Candle" },
    .{ .mode = 2, .kelvin = 2400, .name = "Warm bulb" },
    .{ .mode = 2, .kelvin = 2600, .name = "Tungsten" },
    .{ .mode = 2, .kelvin = 2800, .name = "Tungsten" },
    .{ .mode = 4, .kelvin = 3000, .name = "Warm LED" },
    .{ .mode = 4, .kelvin = 3200, .name = "Halogen" },
    .{ .mode = 4, .kelvin = 3400, .name = "Warm white" },
    .{ .mode = 4, .kelvin = 3600, .name = "Warm white" },
    .{ .mode = 3, .kelvin = 3800, .name = "Fluorescent" },
    .{ .mode = 3, .kelvin = 4000, .name = "Neutral" },
    .{ .mode = 3, .kelvin = 4200, .name = "Neutral" },
    .{ .mode = 3, .kelvin = 4400, .name = "Cool white" },
    .{ .mode = 3, .kelvin = 4600, .name = "Cool white" },
    .{ .mode = 5, .kelvin = 4800, .name = "Daylight" },
    .{ .mode = 5, .kelvin = 5000, .name = "Daylight" },
    .{ .mode = 5, .kelvin = 5200, .name = "Daylight" },
    .{ .mode = 5, .kelvin = 5400, .name = "Daylight" },
    .{ .mode = 5, .kelvin = 5600, .name = "Daylight" },
    .{ .mode = 5, .kelvin = 5800, .name = "Daylight" },
    .{ .mode = 6, .kelvin = 6000, .name = "Cloudy" },
    .{ .mode = 6, .kelvin = 6200, .name = "Cloudy" },
    .{ .mode = 6, .kelvin = 6400, .name = "Cloudy" },
    .{ .mode = 6, .kelvin = 6600, .name = "Cloudy" },
    .{ .mode = 6, .kelvin = 6800, .name = "Overcast" },
    .{ .mode = 8, .kelvin = 7000, .name = "Shade" },
    .{ .mode = 8, .kelvin = 7200, .name = "Shade" },
    .{ .mode = 8, .kelvin = 7400, .name = "Shade" },
    .{ .mode = 8, .kelvin = 7600, .name = "Shade" },
    .{ .mode = 8, .kelvin = 7800, .name = "Deep shade" },
    .{ .mode = 8, .kelvin = 8000, .name = "Deep shade" },
};
/// Fallback Camera2 AWB presets used when a camera doesn't support calibrated Kelvin control.
pub const presets = [_]Balance{
    .{ .mode = 2, .kelvin = 2800, .name = "Tungsten" },
    .{ .mode = 4, .kelvin = 3400, .name = "Warm" },
    .{ .mode = 3, .kelvin = 4000, .name = "Fluor" },
    .{ .mode = 5, .kelvin = 5500, .name = "Daylight" },
    .{ .mode = 6, .kelvin = 6500, .name = "Cloudy" },
    .{ .mode = 8, .kelvin = 7500, .name = "Shade" },
};
pub const awb_auto: u8 = 1;

pub fn wbList() []const Balance {
    return if (camera.true_color) &balances else &presets;
}

pub fn wbEntry(i: usize) Balance {
    const list = wbList();
    return list[@min(i, list.len - 1)];
}

pub fn nearestWb(kelvin: u16) usize {
    const list = wbList();
    var best: usize = 0;
    for (list, 0..) |b, i| {
        const d_i = @abs(@as(i32, b.kelvin) - @as(i32, kelvin));
        const d_b = @abs(@as(i32, list[best].kelvin) - @as(i32, kelvin));
        if (d_i < d_b) best = i;
    }
    return best;
}

/// Exposure compensation, −4 to +4 in third stops.
pub const ev_stops = 25;
pub fn evAt(i: usize) f32 {
    return (@as(f32, @floatFromInt(i)) - 12) / 3;
}

/// Inclusive `[min, max]` stop indices supported by the currently open camera.
pub fn bounds(control: Control) [2]usize {
    switch (control) {
        .iso => {
            var lo: usize = 0;
            while (lo + 1 < isos.len and isos[lo] < camera.iso_range[0]) : (lo += 1) {}
            var hi: usize = isos.len - 1;
            while (hi > lo and isos[hi] > camera.iso_range[1]) : (hi -= 1) {}
            return .{ lo, hi };
        },
        .shutter => {
            var lo: usize = 0;
            while (lo + 1 < shutters.len and shutterNs(lo) < camera.exposure_range[0]) : (lo += 1) {}
            var hi: usize = shutters.len - 1;
            while (hi > lo and shutterNs(hi) > camera.exposure_range[1]) : (hi -= 1) {}
            return .{ lo, hi };
        },
        .ev => {
            var lo: usize = 0;
            while (lo + 1 < ev_stops and evAt(lo) < camera.ev_range[0] - 0.05) : (lo += 1) {}
            var hi: usize = ev_stops - 1;
            while (hi > lo and evAt(hi) > camera.ev_range[1] + 0.05) : (hi -= 1) {}
            return .{ lo, hi };
        },
        .wb => return .{ 0, wbList().len - 1 },
        .focus => return .{ 0, 0 },
    }
}

pub fn nearestIso(iso: i32) usize {
    var best: usize = 0;
    for (isos, 0..) |v, i| if (@abs(@log(@as(f32, @floatFromInt(v))) - @log(@as(f32, @floatFromInt(@max(iso, 1))))) <
        @abs(@log(@as(f32, @floatFromInt(isos[best]))) - @log(@as(f32, @floatFromInt(@max(iso, 1))))))
    {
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
        .wb => blk: {
            const b = wbEntry(i);
            if (!camera.true_color) break :blk b.name;
            break :blk if (long)
                std.fmt.bufPrint(buf, "{d}K · {s}", .{ b.kelvin, b.name }) catch ""
            else
                std.fmt.bufPrint(buf, "{d}K", .{b.kelvin}) catch "";
        },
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

/// Which stops get a label on the ruler: whole stops for the third-stop scales, every 600K for WB.
fn labelled(control: Control, i: usize) bool {
    return switch (control) {
        .wb => !camera.true_color or i % 3 == 0,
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
pub fn stopDial(g: *Gpu, font: *Font, strip: Rect, control: Control, pos: f32, auto: bool, dp: f32) void {
    g.shape(strip, 0, 0, .{ 0, 0, 0, 0.45 });
    const cx = strip.x + strip.w / 2;
    const step = step_dp * dp;
    const base = strip.y + strip.h - 14 * dp;
    const left = strip.x + 56 * dp;
    const range = bounds(control);
    for (range[0]..range[1] + 1) |i| {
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
        const at: usize = @intFromFloat(std.math.clamp(@round(pos), @as(f32, @floatFromInt(range[0])), @as(f32, @floatFromInt(range[1]))));
        font.center(g, stopLabel(&buf, control, at, true), cx, strip.y - 10 * dp, 15 * dp, yellow);
    }
    drawAuto(g, font, strip, auto, dp);
}

pub fn drawAuto(g: *Gpu, font: *Font, strip: Rect, auto: bool, dp: f32) void {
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
pub fn chip(g: *Gpu, font: *Font, cx: f32, cy: f32, w: f32, dp: f32, c: Chip, look: Look) void {
    const h = 46 * dp;
    if (c.open) g.shape(.{ .x = cx - w / 2, .y = cy - h / 2, .w = w, .h = h }, 12 * dp, 0, faded(look.ink, 0.14));
    const fade: f32 = if (c.dim) 0.35 else 1;
    font.center(g, c.caption, cx, cy - 6 * dp, 9.5 * dp, faded(look.ink, (if (look.paper[0] > 0.5) @as(f32, 0.7) else 0.55) * fade));
    const color = faded(if (c.manual) look.accent else look.ink, fade);
    font.center(g, c.value, cx, cy + 13 * dp, 14 * dp, color);
}

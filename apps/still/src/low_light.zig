//! Single-exposure low light. On a steady view, trade one stop of electronic
//! gain for one stop of light. Nothing here delays a press or changes pixels.

const std = @import("std");
const ms = std.time.ns_per_ms;

/// One coherent result from the camera callback. A zero ISO means use ordinary AE.
pub const Exposure = packed struct(u64) {
    iso: u32 = 0,
    ns: u32 = 0,
};

/// Stay near 1/50 s or faster. The small tolerance includes 10.00169 ms sensor
/// exposures. Doubling preserves whole lighting cycles where AE found one.
pub fn choose(iso: i32, ns: i64, analogue_limit: i32) Exposure {
    if (analogue_limit <= 0 or iso <= analogue_limit or ns <= 0 or ns > 10_100_000) return .{};
    return .{ .iso = @intCast(@divTrunc(iso, 2) + @mod(iso, 2)), .ns = @intCast(ns * 2) };
}

pub const width = 64;
pub const height = 48;
const block = 4;
const cells = width / block * (height / block);
const Grid = [cells]u16;

/// Reuse the 64x48 metering pass. Average 4x4 patches to reduce the effect
/// of sensor noise. Keep only the preceding grid of brightness sums.
pub const Motion = struct {
    previous: Grid = undefined,
    last: ?u64 = null,
    quiet_since: u64 = 0,

    pub fn reset(self: *Motion) void {
        self.last = null;
    }

    pub fn observe(self: *Motion, rgba: *const [width * height * 4]u8, now: u64) void {
        var grid: Grid = @splat(0);
        for (0..height) |y| for (0..width) |x| {
            const p = rgba[(y * width + x) * 4 ..][0..4];
            const brightness = (@as(u16, p[0]) + 2 * @as(u16, p[1]) + p[2]) / 4;
            grid[(y / block) * (width / block) + x / block] += brightness;
        };
        if (self.last == null or now - self.last.? > 250 * ms or changed(&self.previous, &grid))
            self.quiet_since = now;
        self.previous = grid;
        self.last = now;
    }

    fn changed(before: *const Grid, after: *const Grid) bool {
        var total: u32 = 0;
        const area = block * block;
        for (before, after) |a, b| {
            const delta = @abs(@as(i32, a) - b);
            if (delta > 24 * area) return true;
            total += delta;
        }
        return total > 5 * area * cells;
    }

    pub fn steady(self: *const Motion, now: u64) bool {
        const last = self.last orelse return false;
        return last - self.quiet_since >= 300 * ms and now - last <= 180 * ms;
    }
};

test "trade one stop only beyond analogue ISO and within a handheld exposure" {
    const selected = choose(2222, 10_001_690, 1600);
    try std.testing.expectEqual(1111, selected.iso);
    try std.testing.expectEqual(20_003_380, selected.ns);
    try std.testing.expectEqual(1112, choose(2223, 8_333_333, 1600).iso);
    try std.testing.expectEqual(0, choose(1600, 10_000_000, 1600).iso);
    try std.testing.expectEqual(0, choose(2400, 16_666_667, 1600).iso);
    try std.testing.expectEqual(0, choose(2400, 0, 1600).iso);
    try std.testing.expectEqual(0, choose(2400, 1_000_000, 0).iso);
}

test "a stable view takes time and a stale sample cannot qualify" {
    var m: Motion = .{};
    var pixels: [width * height * 4]u8 = @splat(96);
    try std.testing.expect(!m.steady(0));
    m.observe(&pixels, 0);
    @memset(&pixels, 99);
    m.observe(&pixels, 150 * ms);
    try std.testing.expect(!m.steady(300 * ms));
    m.observe(&pixels, 300 * ms);
    try std.testing.expect(m.steady(450 * ms));
    try std.testing.expect(!m.steady(481 * ms));
    m.observe(&pixels, 600 * ms);
    try std.testing.expect(!m.steady(600 * ms));
    m.observe(&pixels, 750 * ms);
    m.observe(&pixels, 900 * ms);
    try std.testing.expect(m.steady(900 * ms));
    m.reset();
    try std.testing.expect(!m.steady(900 * ms));
}

test "a local moving subject or a large change across the picture resets stability" {
    var m: Motion = .{};
    var pixels: [width * height * 4]u8 = @splat(96);
    for (0..4) |i| m.observe(&pixels, i * 100 * ms);
    try std.testing.expect(m.steady(300 * ms));
    for (20..24) |y| @memset(pixels[(y * width + 32) * 4 ..][0 .. 4 * 4], 180);
    m.observe(&pixels, 400 * ms);
    try std.testing.expect(!m.steady(400 * ms));
    for (5..8) |i| m.observe(&pixels, i * 100 * ms);
    try std.testing.expect(m.steady(700 * ms));
    for (&pixels) |*v| v.* += 8;
    m.observe(&pixels, 800 * ms);
    try std.testing.expect(!m.steady(800 * ms));
}

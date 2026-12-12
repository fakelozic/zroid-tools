//! Self-timer for both the on-screen shutter and hardware keys. Time comes from
//! the same monotonic clock as the looper, independent of preview frame rate.

const std = @import("std");
const second = std.time.ns_per_s;

pub const Delay = enum(u8) {
    off = 0,
    short = 3,
    long = 10,

    pub fn label(self: Delay) []const u8 {
        return switch (self) {
            .off => "",
            .short => "3s",
            .long => "10s",
        };
    }
};

pub const Timer = struct {
    delay: Delay = .off,
    /// The number currently shown. Zero means no pending shot.
    remaining: u8 = 0,
    deadline: u64 = 0,

    pub fn cycle(self: *Timer) void {
        self.cancel();
        self.delay = switch (self.delay) {
            .off => .short,
            .short => .long,
            .long => .off,
        };
    }

    pub fn cancel(self: *Timer) void {
        self.remaining = 0;
        self.deadline = 0;
    }

    /// An instant shot fires on press. Another press during a countdown stops it.
    pub fn press(self: *Timer, now: u64) enum { capture, started, cancelled } {
        if (self.remaining != 0) {
            self.cancel();
            return .cancelled;
        }
        if (self.delay == .off) return .capture;
        self.remaining = @backingInt(self.delay);
        self.deadline = now + @as(u64, self.remaining) * second;
        return .started;
    }

    /// Only the next visible number or the actual shutter needs a wake-up.
    pub fn next(self: Timer) ?u64 {
        if (self.remaining == 0) return null;
        return self.deadline - @as(u64, self.remaining - 1) * second;
    }

    /// Skip missed numbers after a stall. Consume the deadline before calling
    /// the camera, even if submitting the capture fails.
    pub fn tick(self: *Timer, now: u64) enum { idle, redraw, capture } {
        if (now < (self.next() orelse return .idle)) return .idle;
        if (now >= self.deadline) {
            self.cancel();
            return .capture;
        }
        self.remaining = @intCast(1 + (self.deadline - now - 1) / second);
        return .redraw;
    }
};

/// Round a future deadline up to a whole millisecond so polling won't spin
/// during the last fraction. With no deadline the looper sleeps until an event.
pub fn waitMs(now: u64, deadline: ?u64) i32 {
    const at = deadline orelse return -1;
    if (at <= now) return 0;
    return @intCast(1 + (at - now - 1) / std.time.ns_per_ms);
}

test "instant shutter needs no tick and stays instant across rapid presses" {
    var t: Timer = .{};
    for (0..8) |i| try std.testing.expect(t.press(i) == .capture);
    try std.testing.expect(t.next() == null);
    try std.testing.expect(t.tick(10 * second) == .idle);
}

test "the three second countdown presents every number and fires exactly once" {
    var t: Timer = .{};
    t.cycle();
    const start = 13264320000123;
    try std.testing.expect(t.press(start) == .started);
    for (1..4) |n| {
        const at = start + n * second;
        try std.testing.expectEqual(4 - n, t.remaining);
        try std.testing.expectEqual(at, t.next().?);
        try std.testing.expect(t.tick(at - 1) == .idle);
        if (n == 3) {
            try std.testing.expect(t.tick(at) == .capture);
        } else try std.testing.expect(t.tick(at) == .redraw);
    }
    try std.testing.expect(t.tick(start + 3 * second) == .idle);
    try std.testing.expect(t.tick(start + 6 * second) == .idle);
    try std.testing.expect(t.next() == null);
    try std.testing.expect(t.press(start + 7 * second) == .started);
}

test "slow previews do not stretch the ten second countdown" {
    var t: Timer = .{};
    t.cycle();
    t.cycle();
    try std.testing.expect(t.press(0) == .started);
    try std.testing.expectEqual(10, t.remaining);
    try std.testing.expect(t.tick(7 * second + 23) == .redraw);
    try std.testing.expectEqual(3, t.remaining);
    try std.testing.expectEqual(8 * second, t.next().?);
    try std.testing.expect(t.tick(11 * second) == .capture);
    try std.testing.expect(t.tick(12 * second) == .idle);
    t.cycle();
    try std.testing.expect(t.press(13 * second) == .capture);
}

test "cancellation, changing delay and pressing again all disarm a pending shot" {
    for (0..3) |method| {
        var t: Timer = .{ .delay = .short };
        try std.testing.expect(t.press(0) == .started);
        switch (method) {
            0 => t.cancel(),
            1 => t.cycle(),
            else => try std.testing.expect(t.press(3 * second - 1) == .cancelled),
        }
        try std.testing.expect(t.next() == null);
        try std.testing.expect(t.tick(3 * second) == .idle);
        try std.testing.expect(t.press(4 * second) == .started);
        try std.testing.expectEqual(if (method == 1) @as(u8, 10) else 3, t.remaining);
    }
}

test "poll sleeps until a deadline, even below a millisecond" {
    try std.testing.expectEqual(-1, waitMs(5, null));
    try std.testing.expectEqual(0, waitMs(5, 4));
    try std.testing.expectEqual(0, waitMs(5, 5));
    try std.testing.expectEqual(1, waitMs(5, 6));
    try std.testing.expectEqual(1, waitMs(5, 1_000_005));
    try std.testing.expectEqual(2, waitMs(5, 1_000_006));
}

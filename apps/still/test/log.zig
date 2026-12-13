//! Stands in for src/log.zig in the tests on the PC: the fake phone's clock, and silence.

const std = @import("std");
const phone = @import("phone.zig");

/// Print what the app logs, for looking into a failing test.
pub var loud = false;

pub fn info(comptime fmt: []const u8, args: anytype) void {
    if (loud) std.debug.print("{d:>9.1} " ++ fmt ++ "\n", .{ms(0, now())} ++ args);
}

pub const warn = info;
pub const err = info;

pub fn now() u64 {
    return phone.now;
}

/// Milliseconds between two `now()`s.
pub fn ms(from: u64, to: u64) f64 {
    return @as(f64, @floatFromInt(to -| from)) / std.time.ns_per_ms;
}

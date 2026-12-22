//! A tap sets focus and exposure at a point, and doing both at once is slow: the camera holds the
//! lens still until its exposure has settled (about a second on the Phone (2a), 2026-12-22). So the
//! lens goes first and the exposure follows, unless the point is too bright or too dark to focus on
//! as it is. No Android here: tested on the PC.

const std = @import("std");
const light = @import("light.zig");
const ms = std.time.ns_per_ms;

/// Whether a point this bright (0..1, as on screen) shows enough to focus on. Past this it is close
/// to flat white or black.
pub fn visible(luma: f32) bool {
    return luma > 0.08 and luma < 0.88;
}

/// The lens on its way to a tapped point, with the exposure still as it was.
pub const Run = struct {
    /// When the tap was.
    at: u64,
    /// Where exposure was measured before the tap, and still is (null: the whole picture).
    meter: ?[2]f32,
    /// The lens search was seen running.
    running: bool = false,

    /// The state can still be the last tap's for a few frames; past this it is this one's.
    const stale = 600 * ms;
    /// Exposure waits no longer than this, whatever the lens does.
    const longest = 3000 * ms;

    /// True once the exposure may follow; `state` is the newest frame's autofocus state.
    pub fn done(run: *Run, state: u8, now: u64) bool {
        if (state == light.Af.active_scan) run.running = true;
        const ended = state == light.Af.focused_locked or state == light.Af.not_focused_locked;
        return (ended and (run.running or now -| run.at >= stale)) or now -| run.at >= longest;
    }
};

test "the exposure follows when this tap's search has ended, not the last one's" {
    var run: Run = .{ .at = 1000 * ms, .meter = null };
    // Still locked from the tap before.
    try std.testing.expect(!run.done(light.Af.focused_locked, 1030 * ms));
    try std.testing.expect(!run.done(light.Af.focused_locked, 1240 * ms));
    try std.testing.expect(!run.done(light.Af.active_scan, 1250 * ms));
    try std.testing.expect(!run.done(light.Af.active_scan, 2600 * ms));
    try std.testing.expect(run.done(light.Af.focused_locked, 2640 * ms));
    run = .{ .at = 0, .meter = .{ 0.5, 0.5 } };
    try std.testing.expect(!run.done(light.Af.active_scan, 300 * ms));
    try std.testing.expect(run.done(light.Af.not_focused_locked, 330 * ms));
}

test "a search too quick to see, and one that never ends" {
    var run: Run = .{ .at = 0, .meter = null };
    try std.testing.expect(!run.done(light.Af.focused_locked, 590 * ms));
    try std.testing.expect(run.done(light.Af.focused_locked, 610 * ms));
    run = .{ .at = 0, .meter = null };
    try std.testing.expect(!run.done(light.Af.active_scan, 2990 * ms));
    try std.testing.expect(run.done(light.Af.active_scan, 3000 * ms));
    run = .{ .at = 0, .meter = null };
    try std.testing.expect(!run.done(light.Af.passive_scan, 1000 * ms));
}

test "a point close to white or black needs its exposure first" {
    try std.testing.expect(visible(0.46) and visible(0.15) and visible(0.8));
    try std.testing.expect(!visible(0.95) and !visible(0.03));
}

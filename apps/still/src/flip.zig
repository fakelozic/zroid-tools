//! Changing camera, with the wait hidden. On the Phone (2a) closing one camera and opening the
//! other holds the app's thread for 165–190 ms, and the new camera's first frame comes 230–310 ms
//! after that. That wait is the camera's own and can't be cut, so it is covered: the picture on
//! screen blurs at once, and the camera is switched a few frames in (`switch_ns`). By then the
//! picture is well blurred, and the screen holding still during the switch doesn't show. The
//! new camera's first frame takes over under the blur and sharpens into the live picture.
//! Everything else is kept short: the switch is the only thing worth waiting for.
//!
//! Blur is a level from 0 (sharp) to `top` (fully blurred): `gpu.zig` keeps that many steps of
//! a picture and blends between neighbours.

const std = @import("std");

const ms = std.time.ns_per_ms;

pub const Flip = struct {
    /// When the change was asked for.
    at: u64,
    /// The old picture's blur when the change began: 0, or more when a change interrupts one
    /// still running.
    from: f32,
    /// When the camera was actually switched.
    switched: ?u64 = null,
    /// When the new camera's first frame came.
    shown_at: ?u64 = null,

    /// The most blur.
    pub const top: f32 = 3;
    /// How long the old picture takes to go from sharp to fully blurred.
    pub const blur_ns = 150 * ms;
    /// When the camera is switched: by then the blur is past two thirds (cubic ease-out), and
    /// a few frames of it have been drawn.
    pub const switch_ns = 50 * ms;
    /// How long the old picture takes to give way to the new one's first frame.
    pub const swap_ns = 120 * ms;
    /// How long the new picture takes to sharpen, from its first frame (with the swap).
    pub const clear_ns = 250 * ms;
    /// A camera that shows nothing by then isn't waited for any longer.
    pub const give_up_ns = 2500 * ms;

    /// One picture on screen: how blurred, and how much of it shows.
    pub const Layer = struct { blur: f32, alpha: f32 };

    /// What to draw at a moment.
    pub const Look = struct {
        /// The old picture, over the new; null once it has gone.
        old: ?Layer,
        /// The new camera's picture, blurred this much (0: as it is); null while it isn't shown.
        live: ?f32,
    };

    pub fn init(now: u64, from: f32) Flip {
        return .{ .at = now, .from = std.math.clamp(from, 0, top) };
    }

    fn blurTime(f: Flip) u64 {
        return @intFromFloat(@as(f32, @floatFromInt(blur_ns)) * (top - f.from) / top);
    }

    fn switchAt(f: Flip) u64 {
        return f.at + @min(switch_ns, f.blurTime());
    }

    /// Time to switch the camera.
    pub fn switchDue(f: Flip, now: u64) bool {
        return f.switched == null and now >= f.switchAt();
    }

    /// The camera was switched.
    pub fn switchedAt(f: *Flip, now: u64) void {
        f.switched = now;
    }

    /// A frame came in; only the new camera's count.
    pub fn frame(f: *Flip, now: u64) void {
        if (f.switched == null or f.shown_at != null) return;
        f.shown_at = now;
    }

    /// When the swap starts: at the new camera's first frame, or when it is given up on. Not
    /// before the switch.
    fn swapAt(f: Flip) u64 {
        const switched = f.switched orelse return std.math.maxInt(u64);
        const give_up = switched + give_up_ns;
        return if (f.shown_at) |s| @min(s, give_up) else give_up;
    }

    /// The old picture's blur: fast at first, easing into the full blur (cubic ease-out).
    fn ramp(f: Flip, now: u64) f32 {
        const t = part(now -| f.at, f.blurTime());
        return f.from + (top - f.from) * (1 - (1 - t) * (1 - t) * (1 - t));
    }

    pub fn look(f: Flip, now: u64) Look {
        const swap = f.swapAt();
        if (now < swap) return .{ .old = .{ .blur = f.ramp(now), .alpha = 1 }, .live = null };
        const since = now - swap;
        const old: ?Layer = if (since < swap_ns) .{ .blur = f.ramp(now), .alpha = 1 - smooth(part(since, swap_ns)) } else null;
        return .{ .old = old, .live = top * (1 - smooth(part(since, clear_ns))) };
    }

    /// How blurred the screen looks now: where a change made now should start.
    pub fn shown(f: Flip, now: u64) f32 {
        const l = f.look(now);
        if (l.old) |o| if (o.alpha >= 0.5) return o.blur;
        return l.live orelse top;
    }

    /// Something on screen is changing: draw every frame.
    pub fn moving(f: Flip, now: u64) bool {
        if (now < f.at + f.blurTime()) return true;
        if (f.switched == null) return false;
        return now >= f.swapAt() and !f.done(now);
    }

    /// The next moment to wake for without a camera frame: now while moving, the switch, else
    /// the giving up; null once done.
    pub fn next(f: Flip, now: u64) ?u64 {
        if (f.done(now)) return null;
        if (f.moving(now)) return now;
        if (f.switched == null) return f.switchAt();
        return f.swapAt();
    }

    /// The new picture is sharp and alone.
    pub fn done(f: Flip, now: u64) bool {
        return now >= f.swapAt() +| @max(swap_ns, clear_ns);
    }
};

fn part(elapsed: u64, whole: u64) f32 {
    if (whole == 0) return 1;
    return @min(@as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(whole)), 1);
}

fn smooth(t: f32) f32 {
    return t * t * (3 - 2 * t);
}

const testing = std.testing;

test "the picture blurs, the camera switches a few frames in, and the first new frame takes over" {
    var f: Flip = .init(1000 * ms, 0);
    var l = f.look(1000 * ms);
    try testing.expectEqual(Flip.Layer{ .blur = 0, .alpha = 1 }, l.old.?);
    try testing.expectEqual(null, l.live);
    try testing.expect(f.moving(1000 * ms));
    // The old camera's frames don't count; the switch comes once the blur is well on.
    f.frame(1020 * ms);
    try testing.expect(!f.switchDue(1049 * ms));
    try testing.expect(f.switchDue(1050 * ms));
    try testing.expect(f.look(1050 * ms).old.?.blur > 2);
    f.switchedAt(1230 * ms);
    try testing.expect(!f.switchDue(1240 * ms));
    try testing.expectEqual(Flip.top, f.look(1230 * ms).old.?.blur);
    // Waiting for the first frame: nothing moves, and the wake-up is the giving up.
    try testing.expect(!f.moving(1300 * ms));
    try testing.expectEqual(3730 * ms, f.next(1300 * ms).?);
    f.frame(1480 * ms);
    // It takes over as it sharpens.
    l = f.look(1540 * ms);
    try testing.expect(l.old.?.alpha > 0 and l.old.?.alpha < 1);
    try testing.expect(l.live.? > 0 and l.live.? < Flip.top);
    try testing.expect(f.moving(1540 * ms));
    l = f.look(1480 * ms + Flip.swap_ns);
    try testing.expectEqual(null, l.old);
    const end = 1480 * ms + Flip.clear_ns;
    try testing.expect(!f.done(end - 1 * ms));
    try testing.expect(f.done(end));
    try testing.expectEqual(0, f.look(end).live.?);
    try testing.expectEqual(null, f.next(end));
}

test "a switch that never comes keeps the blur and wakes for it; a silent camera is given up on" {
    const waiting: Flip = .init(0, 0);
    try testing.expectEqual(50 * ms, waiting.next(300 * ms).?);
    try testing.expect(!waiting.moving(300 * ms));
    try testing.expect(!waiting.done(1000_000 * ms));
    try testing.expectEqual(1, waiting.look(1000_000 * ms).old.?.alpha);

    var silent: Flip = .init(0, 0);
    silent.switchedAt(200 * ms);
    try testing.expectEqual(1, silent.look(2600 * ms).old.?.alpha);
    try testing.expect(silent.look(2800 * ms).old.?.alpha < 1);
    try testing.expect(silent.done(2700 * ms + Flip.clear_ns));
}

test "a change during a change starts from the blur on screen" {
    var f: Flip = .init(0, 0);
    f.switchedAt(200 * ms);
    f.frame(400 * ms);
    // Mid-sharpening: start the next change from what is shown, not from sharp.
    const shown = f.shown(400 * ms + Flip.clear_ns / 2);
    try testing.expect(shown > 0 and shown < Flip.top);
    const g: Flip = .init(1000 * ms, shown);
    try testing.expectEqual(shown, g.look(1000 * ms).old.?.blur);
    try testing.expectEqual(Flip.top, g.look(1000 * ms + Flip.blur_ns).old.?.blur);
    // Fully blurred already: the switch is due at once.
    const h: Flip = .init(0, Flip.top);
    try testing.expectEqual(Flip.top, h.look(0).old.?.blur);
    try testing.expect(!h.moving(1 * ms));
    try testing.expect(h.switchDue(0));
}

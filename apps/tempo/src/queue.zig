//! Keeps finished pictures from piling up in Android's queue. A window has a few buffers: one on
//! screen, one being drawn, and the rest waiting their turn. When one frame comes late, Tempo
//! still draws at the next vsync, so from then on one more picture waits in the queue, and stays
//! there for as long as something moves: every frame first waits for a free buffer (4 to 9 ms at
//! 120 Hz), and shows a refresh or two after the touch it answers. Nothing is dropped, but it
//! feels loose, and a frame that starts late has less time to finish.
//!
//! The way out is to draw nothing for one refresh: the screen shows the picture that was waiting,
//! and the queue is short again.

const std = @import("std");

pub const Queue = struct {
    /// Frames in a row that waited for a buffer.
    waits: u8 = 0,
    /// Frames still to draw before judging again: those already queued tell of the past.
    settle: u8 = 0,
    /// Refreshes given up without the waiting ending. A GPU that can't keep up waits for ever,
    /// and giving up more refreshes would only make it slower.
    tries: u8 = 0,
    skip: bool = false,

    const settle_frames = 4;
    const most_tries = 3;

    /// After a frame: it waited `wait_ns` for its buffer, on a display with this refresh period.
    pub fn drew(q: *Queue, wait_ns: u64, period_ns: u64) void {
        if (wait_ns * 10 < period_ns * 3) {
            q.waits = 0;
            if (q.settle == 0) q.tries = 0 else q.settle -= 1;
            return;
        }
        if (q.settle > 0) {
            q.settle -= 1;
            return;
        }
        q.waits +|= 1;
        if (q.waits < 2 or q.tries >= most_tries) return;
        q.* = .{ .skip = true, .settle = settle_frames, .tries = q.tries + 1 };
    }

    /// At a vsync: true when this one is to be left out.
    pub fn leaveOut(q: *Queue) bool {
        defer q.skip = false;
        return q.skip;
    }
};

const testing = std.testing;
const period = 8_333_333;

/// A display and its queue: each refresh shows one picture; a frame waits while `most` are queued.
const Sim = struct {
    q: Queue = .{},
    queued: u8 = 1,
    shown_nothing: u32 = 0,
    left_out: u32 = 0,

    fn refresh(s: *Sim, always_slow: bool) void {
        if (s.queued == 0) s.shown_nothing += 1 else s.queued -= 1;
        if (s.q.leaveOut()) {
            s.left_out += 1;
            return;
        }
        s.queued += 1;
        s.q.drew(if (always_slow or s.queued >= 3) 6_000_000 else 400_000, period);
    }
};

test "a backed-up queue drains, one refresh at a time, and the screen always has a picture" {
    var s: Sim = .{ .queued = 4 };
    for (0..60) |_| s.refresh(false);
    try testing.expectEqual(@as(u32, 2), s.left_out);
    try testing.expectEqual(@as(u32, 0), s.shown_nothing);
    try testing.expect(s.queued <= 2);
    // And it does so again the next time.
    s.queued = 3;
    for (0..60) |_| s.refresh(false);
    try testing.expectEqual(@as(u32, 3), s.left_out);
}

test "one slow frame is not a queue" {
    var q: Queue = .{};
    for (0..100) |i| {
        q.drew(if (i % 5 == 0) 7_000_000 else 300_000, period);
        try testing.expect(!q.leaveOut());
    }
}

test "a GPU that can't keep up isn't slowed further" {
    var s: Sim = .{};
    for (0..1000) |_| s.refresh(true);
    try testing.expectEqual(@as(u32, Queue.most_tries), s.left_out);
}

//! Jobs for a dedicated worker. Only the Android looper needs a pollable file descriptor.
const std = @import("std");
const sync = @import("zui").os.sync;

/// A fixed-size queue with one sleeping consumer and any number of producers.
pub fn WorkQueue(comptime T: type, comptime capacity: usize) type {
    return struct {
        items: sync.Queue(T, capacity) = .{},
        posted: sync.Counter = .{},

        /// On failure the caller still owns the item.
        pub fn push(q: *@This(), item: T) bool {
            if (!q.items.push(item)) return false;
            q.posted.add();
            return true;
        }

        /// Snapshot before checking the queue so a push between pop and sleep wakes us too.
        pub fn take(q: *@This()) T {
            while (true) {
                const before = q.posted.get();
                if (q.items.pop()) |item| return item;
                q.posted.waitFor(before +% 1);
            }
        }
    };
}

test "a full worker queue rejects a job without losing or reordering earlier jobs" {
    var q: WorkQueue(u8, 2) = .{};
    try std.testing.expect(q.push(1));
    try std.testing.expect(q.push(2));
    try std.testing.expect(!q.push(3));
    try std.testing.expectEqual(1, q.take());
    try std.testing.expect(q.push(4));
    try std.testing.expectEqual(2, q.take());
    try std.testing.expectEqual(4, q.take());
}

test "a lone job always wakes the sleeping worker, across a counter wrap" {
    // One at a time: with more on the way, a later job would hide a wake that was missed.
    const Q = WorkQueue(u32, 4);
    const rounds = 20_000;
    var q: Q = .{};
    q.posted.value = std.math.maxInt(u32) - rounds / 2;
    var done: std.atomic.Value(u32) = .init(0);
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(jobs: *Q, last: *std.atomic.Value(u32)) void {
            for (0..rounds) |_| last.store(jobs.take(), .release);
        }
    }.run, .{ &q, &done });
    for (1..rounds + 1) |i| {
        try std.testing.expect(q.push(@intCast(i)));
        while (done.load(.acquire) != i) std.atomic.spinLoopHint();
    }
    worker.join();
}

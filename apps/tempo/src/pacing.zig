//! Why a frame missed its vsync: an opt-in log for finding frame-pacing problems on a phone.
//! `adb shell setprop debug.tempo.late 1`, then restart Tempo. Every miss is logged with what
//! the frame before it did, and each animation ends with a count:
//!
//!   late: gap 16.70 ms | prev: callback +1.4, work 5.1 (build 0.4, upload 0.0, blur 1.2,
//!         clear 0.6, backdrop 0.1, draws 0.2), swap 2.3, done +8.8 ms; cpu time 6.8 ms on cpu2
//!   animation: 122 frames, 1 late
//!
//! `debug.tempo.late 2` also logs every frame's vsync and the time its animations were sampled at
//! (`frame: <vsync ns> <sample ns>`), to check that animation time advances evenly.
//!
//! A miss is a frame whose callback came 1.5 vsyncs or more after the previous frame's, when the
//! previous frame had asked for it (an animation was running). A frame asked for later by a touch
//! just had nothing to draw in between, and isn't counted.
//!
//! Reading one: "callback" is how long after the vsync the frame callback started (large: the
//! thread was busy with something else, such as a blocking call); "work" is the CPU side of the
//! frame; "swap" is eglSwapBuffers (large: waiting for a free buffer, so the GPU or display is
//! behind); "done" is when the frame was handed over, after the vsync. "cpu time" against "work"
//! shows waiting, and the cpu number shows which core ran it (on a Nothing Phone (2a), 0-5 are
//! the slow cores and 6-7 the fast ones).

const std = @import("std");
const c = @import("c");
const log = @import("log.zig");

pub const Pacing = struct {
    on: bool = false,
    /// Every frame's times too.
    trace: bool = false,
    /// The previous frame asked for the next one.
    chained: bool = false,
    /// The previous frame, each time from its vsync or as a duration (ns).
    callback: u64 = 0,
    work: u64 = 0,
    stages: [6]u64 = @splat(0),
    swap: u64 = 0,
    done: u64 = 0,
    thread: u64 = 0,
    cpu: usize = 0,
    /// This animation so far.
    frames: u32 = 0,
    late: u32 = 0,

    /// Reads `debug.tempo.late`.
    pub fn init() Pacing {
        var buf: [92]u8 = undefined;
        const n = c.__system_property_get("debug.tempo.late", &buf);
        const on = n > 0 and (buf[0] == '1' or buf[0] == '2');
        const trace = n > 0 and buf[0] == '2';
        if (on) log.info("pacing: logging late frames{s} (debug.tempo.late)", .{if (trace) " and every frame's times" else ""});
        return .{ .on = on, .trace = trace };
    }

    /// At a frame callback: `gap` is the time since the previous frame's vsync.
    pub fn arrived(p: *Pacing, gap: u64, period: u64) void {
        defer p.chained = false;
        if (!p.on or !p.chained or period == 0) return;
        if (gap * 2 <= 3 * period or gap > 100 * std.time.ns_per_ms) return;
        p.late += 1;
        const s = p.stages;
        log.info("late: gap {d:.2} ms | prev: callback +{d:.1}, work {d:.1} (build {d:.1}, upload {d:.1}, blur {d:.1}, clear {d:.1}, backdrop {d:.1}, draws {d:.1}), swap {d:.1}, done +{d:.1} ms; cpu time {d:.1} ms on cpu{d}", .{
            ms(gap),  ms(p.callback), ms(p.work), ms(s[0]),   ms(s[1]),     ms(s[2]),
            ms(s[3]), ms(s[4]),       ms(s[5]),   ms(p.swap), ms(p.done), ms(p.thread),
            p.cpu,
        });
    }

    /// The times a frame was made for: its vsync, and the time its animations show.
    pub fn sampled(p: *const Pacing, vsync: u64, at: u64) void {
        if (p.trace) log.info("frame: {d} {d}", .{ vsync, at });
    }

    /// After a frame was handed over. `more`: it asked for another.
    pub fn drew(p: *Pacing, more: bool) void {
        if (!p.on) return;
        _ = std.os.linux.getcpu(&p.cpu, null);
        p.chained = more;
        p.frames += 1;
        if (more) return;
        if (p.frames > 1) log.info("animation: {d} frames, {d} late", .{ p.frames, p.late });
        p.frames = 0;
        p.late = 0;
    }

    fn ms(ns: u64) f64 {
        return @as(f64, @floatFromInt(ns)) / 1e6;
    }
};

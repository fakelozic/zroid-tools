//! Haptics on a thread of their own. A vibration is a call into Android's vibrator service
//! (Java, then binder), and on a Nothing Phone (2a) each one blocked its caller for 2–9 ms.
//! Made from the frame thread, that delay landed on the frame a tap starts: its vsync callback
//! ran 5–9 ms late and missed the 8.33 ms budget at 120 Hz, about once per tab switch.
//! So the frame thread only queues what to feel; this thread makes the calls.

const std = @import("std");
const c = @import("c");
const jni = @import("jni.zig");
const log = @import("log.zig");
const sync = @import("sync.zig");

pub const Worker = struct {
    /// Waiting to be felt. When it's full, a new one is dropped: haptics that late are no use.
    queue: sync.Queue(jni.Haptic, 8) = .{},
    bell: ?sync.Bell = null,
    quit: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    vm: [*c]c.JavaVM = null,
    activity: c.jobject = null,

    /// Starts the thread. Without it, `feel` does nothing.
    pub fn start(w: *Worker, vm: [*c]c.JavaVM, activity: c.jobject) void {
        w.vm = vm;
        w.activity = activity;
        w.bell = sync.Bell.open() catch {
            log.warn("haptics: no eventfd, so no haptics", .{});
            return;
        };
        w.thread = std.Thread.spawn(.{}, run, .{w}) catch {
            log.warn("haptics: no thread, so no haptics", .{});
            w.bell.?.close();
            w.bell = null;
            return;
        };
    }

    /// Queues a haptic and returns at once.
    pub fn feel(w: *Worker, kind: jni.Haptic) void {
        const bell = w.bell orelse return;
        if (w.queue.push(kind)) bell.ring();
    }

    /// Stops the thread (after the haptics already queued) and frees what it held.
    pub fn stop(w: *Worker) void {
        const thread = w.thread orelse return;
        w.quit.store(true, .release);
        w.bell.?.ring();
        thread.join();
        w.bell.?.close();
        w.bell = null;
        w.thread = null;
    }

    fn run(w: *Worker) void {
        const env = jni.attach(w.vm) catch {
            log.warn("haptics: can't attach the thread to Java, so no haptics", .{});
            return;
        };
        defer jni.detach(w.vm);
        var haptics: jni.Haptics = .{};
        defer haptics.deinit(env);
        while (true) {
            while (w.queue.pop()) |kind| haptics.feel(env, w.activity, kind);
            if (w.quit.load(.acquire)) return;
            w.bell.?.wait();
        }
    }
};

//! A NativeActivity app's two threads. Android's callbacks come on its main thread and are
//! handed to the app's own thread, which owns the window, input and drawing. The main thread
//! waits where Android needs it to: a window or input queue going away must be let go of before
//! the callback returns. (Tempo's main.zig and app.zig, without Tempo.)
//!
//! An app is a type with these declarations (the optional ones may be left out):
//!   pub const Text: type                                        kit.Text(its text config)
//!   pub fn init(app, k: *Kit) void                             once, before any window
//!   pub fn layout(app, k: *Kit) void                           the window's size or insets changed
//!   pub fn draw(app, k: *Kit, b: *Batch, t: *const Text, now: u64) bool
//!       builds a frame for `now` (when it should reach the screen); true asks for the next one
//!   pub fn touch(app, k: *Kit, e: Touch) void                  one pointer: down, move, up, cancel
//!   optional: back(app, k) bool (true: handled), resumed(app, k), paused(app, k),
//!             mainResume(env, activity) on the main thread (to ask for a permission),
//!             wakeNs(app, now) ?u64 (a frame wanted later without a touch)

const std = @import("std");
const c = @import("c");
const log = @import("log.zig");
const sync = @import("sync.zig");
const jni = @import("jni.zig");
const gpu_mod = @import("gpu.zig");
const vsync_mod = @import("vsync.zig");
const Hint = @import("hint.zig").Hint;
const Haptics = @import("haptics.zig").Worker;
const Color = @import("color.zig").Color;
const material = @import("material.zig");

/// The frame budget the performance hint asks for (Tempo's measured 6 ms; see hint.zig).
pub const budget_ns: u64 = 6 * std.time.ns_per_ms;

pub const Touch = struct {
    kind: enum { down, move, up, cancel },
    x: f32,
    y: f32,
    /// Event time, CLOCK_MONOTONIC ns.
    t: u64,
};

/// What the app sees of the platform.
pub const Kit = struct {
    /// The window, pixels, and pixels per dp.
    width: f32 = 0,
    height: f32 = 0,
    dp: f32 = 1,
    /// The safe area's top and bottom, pixels (status bar and cutout, gesture bar).
    top: f32 = 0,
    bottom: f32 = 0,
    /// The system's dark theme is on.
    dark: bool = false,
    /// The system's Material You palettes (Android 12+), read again on every configuration change.
    tones: ?material.Tones = null,
    /// What the frame is cleared to. Apps follow the system's theme (`dark`), and so do the
    /// status bar's icons (set on the main thread, where window calls belong).
    clear: Color = .{ 0, 0, 0, 1 },
    /// The app's private files directory.
    data_dir: []const u8 = "",
    env: ?jni.Env = null,
    activity: c.jobject = null,
    haptics: *Haptics,
    keep_on: bool = false,
    want_keep_on: bool = false,

    pub fn feel(k: *Kit, kind: jni.Haptic) void {
        k.haptics.feel(kind);
    }

    /// Keeps the screen on while `on` (a meter being watched).
    pub fn keepScreenOn(k: *Kit, on: bool) void {
        k.want_keep_on = on;
    }
};

pub const Event = union(enum) {
    window_created: *c.ANativeWindow,
    window_destroyed,
    window_redraw,
    input_created: *c.AInputQueue,
    input_destroyed,
    config_changed,
    resumed,
    paused,
    destroy,
};

pub const Glue = struct {
    activity: [*c]c.ANativeActivity,
    events: sync.Queue(Event, 32) = .{},
    bell: sync.Bell,
    posted: u32 = 0,
    handled: sync.Counter = .{},
    thread: ?std.Thread = null,
    density: f32 = 1,
    insets: [2]i32 = .{ -1, -1 },
    max_hz: f32 = 0,
    /// 1 when the system's dark theme is on (written on the main thread).
    night: u8 = 0,
    main_resume: ?*const fn (jni.Env, c.jobject) void = null,
    created_at: u64,

    fn post(self: *Glue, event: Event, wait: bool) void {
        if (!self.events.push(event)) {
            log.err("glue: event queue full; dropped {t}", .{event});
            return;
        }
        self.posted += 1;
        self.bell.ring();
        if (wait) self.handled.waitFor(self.posted);
    }
};

/// Call from the app's exported `ANativeActivity_onCreate`.
pub fn onCreate(comptime App: type, activity: [*c]c.ANativeActivity) void {
    const created_at = log.now();
    const glue = std.heap.c_allocator.create(Glue) catch return c.ANativeActivity_finish(activity);
    const bell = sync.Bell.open() catch return c.ANativeActivity_finish(activity);
    glue.* = .{ .activity = activity, .bell = bell, .created_at = created_at };
    readConfig(glue);
    if (@hasDecl(App, "mainResume")) glue.main_resume = App.mainResume;
    activity.*.instance = glue;

    const cb = activity.*.callbacks;
    cb.*.onResume = onResume;
    cb.*.onPause = onPause;
    cb.*.onDestroy = onDestroy;
    cb.*.onNativeWindowCreated = onWindowCreated;
    cb.*.onNativeWindowDestroyed = onWindowDestroyed;
    cb.*.onNativeWindowRedrawNeeded = onWindowRedraw;
    cb.*.onNativeWindowResized = onWindowRedraw;
    cb.*.onInputQueueCreated = onInputCreated;
    cb.*.onInputQueueDestroyed = onInputDestroyed;
    cb.*.onConfigurationChanged = onConfigurationChanged;

    glue.thread = std.Thread.spawn(.{}, Runner(App).run, .{glue}) catch {
        log.err("glue: no app thread", .{});
        c.ANativeActivity_finish(activity);
        return;
    };
}

fn readConfig(glue: *Glue) void {
    const config = c.AConfiguration_new() orelse return;
    defer c.AConfiguration_delete(config);
    c.AConfiguration_fromAssetManager(config, glue.activity.*.assetManager);
    const dpi = c.AConfiguration_getDensity(config);
    glue.density = if (dpi > 0) @as(f32, @floatFromInt(dpi)) / 160.0 else 1;
    readNight(glue);
}

/// Through JNI: AConfiguration from the AssetManager is stale inside onConfigurationChanged.
fn readNight(glue: *Glue) void {
    const night = material.night(.{ .e = glue.activity.*.env }, glue.activity.*.clazz) orelse return;
    @atomicStore(u8, &glue.night, @intFromBool(night), .release);
}

fn glueOf(activity: [*c]c.ANativeActivity) *Glue {
    return @ptrCast(@alignCast(activity.*.instance.?));
}

fn onResume(activity: [*c]c.ANativeActivity) callconv(.c) void {
    const glue = glueOf(activity);
    const env = jni.Env{ .e = activity.*.env };
    jni.showStatusBar(env, activity.*.clazz, @atomicLoad(u8, &glue.night, .acquire) == 0);
    if (glue.main_resume) |f| f(env, activity.*.clazz);
    glue.post(.resumed, false);
}

fn onPause(activity: [*c]c.ANativeActivity) callconv(.c) void {
    glueOf(activity).post(.paused, true);
}

fn onDestroy(activity: [*c]c.ANativeActivity) callconv(.c) void {
    const glue = glueOf(activity);
    glue.post(.destroy, true);
    if (glue.thread) |t| t.join();
    glue.bell.close();
    activity.*.instance = null;
    std.heap.c_allocator.destroy(glue);
}

fn onConfigurationChanged(activity: [*c]c.ANativeActivity) callconv(.c) void {
    const glue = glueOf(activity);
    readConfig(glue);
    jni.showStatusBar(.{ .e = activity.*.env }, activity.*.clazz, @atomicLoad(u8, &glue.night, .acquire) == 0);
    glue.post(.config_changed, false);
}

fn onWindowCreated(activity: [*c]c.ANativeActivity, window: ?*c.ANativeWindow) callconv(.c) void {
    const glue = glueOf(activity);
    const env: jni.Env = .{ .e = activity.*.env };
    if (jni.safeInsets(env, activity.*.clazz)) |i| glue.insets = i;
    const hz = jni.maxRefreshRate(env, activity.*.clazz);
    if (hz >= 30) glue.max_hz = hz;
    glue.post(.{ .window_created = window.? }, true);
}

fn onWindowDestroyed(activity: [*c]c.ANativeActivity, window: ?*c.ANativeWindow) callconv(.c) void {
    _ = window;
    glueOf(activity).post(.window_destroyed, true);
}

fn onWindowRedraw(activity: [*c]c.ANativeActivity, window: ?*c.ANativeWindow) callconv(.c) void {
    _ = window;
    const glue = glueOf(activity);
    if (jni.safeInsets(.{ .e = activity.*.env }, activity.*.clazz)) |i| glue.insets = i;
    glue.post(.window_redraw, true);
}

fn onInputCreated(activity: [*c]c.ANativeActivity, queue: ?*c.AInputQueue) callconv(.c) void {
    glueOf(activity).post(.{ .input_created = queue.? }, true);
}

fn onInputDestroyed(activity: [*c]c.ANativeActivity, queue: ?*c.AInputQueue) callconv(.c) void {
    _ = queue;
    glueOf(activity).post(.input_destroyed, true);
}

const id_events = 1;
const id_input = 2;

fn Runner(comptime App: type) type {
    return struct {
        const R = @This();

        glue: *Glue,
        looper: *c.ALooper,
        gpu: gpu_mod.Gpu = .{},
        batch: gpu_mod.Batch = .{},
        text: App.Text = .{},
        text_ready: bool = false,
        app: App = .{},
        kit: Kit,
        haptics: Haptics = .{},
        hint: Hint = .{},
        window: ?*c.ANativeWindow = null,
        input: ?*c.AInputQueue = null,
        choreographer: ?*c.AChoreographer = null,
        timelines: ?vsync_mod.Timelines = null,
        period_ns: u64 = 16_666_667,
        frame_pending: bool = false,
        resumed: bool = false,
        quit: bool = false,
        animating: bool = false,
        pointer: i32 = -1,

        fn visible(r: *const R) bool {
            return r.resumed and r.gpu.ready();
        }

        fn requestFrame(r: *R) void {
            if (r.frame_pending or !r.visible()) return;
            if (r.choreographer) |ch| {
                if (r.timelines) |t| t.post(ch, onVsync, r) else c.AChoreographer_postFrameCallback64(ch, onFrame, r);
                r.frame_pending = true;
            }
        }

        fn handle(r: *R, event: Event) void {
            switch (event) {
                .window_created => |window| {
                    r.window = window;
                    r.gpu.attach(window) catch |e| log.err("glue: can't draw: {t}", .{e});
                    // The display's real maximum refresh rate (120 Hz here), not a 60 Hz default.
                    const hz = r.glue.max_hz;
                    _ = c.ANativeWindow_setFrameRate(window, if (hz >= 30) hz else 0, c.ANATIVEWINDOW_FRAME_RATE_COMPATIBILITY_DEFAULT);
                    if (hz >= 30) r.period_ns = @intFromFloat(1e9 / @as(f64, hz));
                    if (!r.text_ready and r.gpu.ready()) {
                        if (r.text.init(std.heap.c_allocator, &r.gpu, r.glue.density)) {
                            r.text_ready = true;
                        } else |e| log.err("glue: no text: {t}", .{e});
                    }
                    r.layout();
                    log.info("glue: window {d:.0}x{d:.0} @ {d:.0} Hz ({d:.0} ms from start)", .{ r.gpu.width, r.gpu.height, hz, log.ms(r.glue.created_at, log.now()) });
                    r.requestFrame();
                },
                .window_destroyed => {
                    r.gpu.detach();
                    r.window = null;
                },
                .window_redraw => {
                    r.gpu.refreshSize();
                    r.layout();
                    if (r.gpu.ready()) {
                        const now = log.now();
                        r.frame(now, now + r.period_ns);
                    }
                },
                .config_changed => {
                    r.kit.dark = @atomicLoad(u8, &r.glue.night, .acquire) != 0;
                    if (r.kit.env) |env| r.kit.tones = material.read(env, r.kit.activity) orelse r.kit.tones;
                    r.layout();
                    r.requestFrame();
                },
                .input_created => |queue| {
                    c.AInputQueue_attachLooper(queue, r.looper, id_input, null, null);
                    r.input = queue;
                },
                .input_destroyed => {
                    if (r.input) |q| c.AInputQueue_detachLooper(q);
                    r.input = null;
                },
                .resumed => {
                    r.resumed = true;
                    r.kit.dark = @atomicLoad(u8, &r.glue.night, .acquire) != 0;
                    if (@hasDecl(App, "resumed")) r.app.resumed(&r.kit);
                    r.requestFrame();
                },
                .paused => {
                    r.resumed = false;
                    // A finger still down when the app goes away never lifts here.
                    if (r.pointer >= 0) r.app.touch(&r.kit, .{ .kind = .cancel, .x = 0, .y = 0, .t = log.now() });
                    r.pointer = -1;
                    if (@hasDecl(App, "paused")) r.app.paused(&r.kit);
                    r.applyEffects();
                },
                .destroy => {
                    if (r.input) |q| c.AInputQueue_detachLooper(q);
                    r.input = null;
                    r.gpu.deinit();
                    r.quit = true;
                },
            }
        }

        fn layout(r: *R) void {
            const k = &r.kit;
            const dp = r.glue.density;
            const ins = r.glue.insets;
            k.dp = dp;
            k.width = r.gpu.width;
            k.height = r.gpu.height;
            k.top = if (ins[0] >= 0) @max(@as(f32, @floatFromInt(ins[0])), 24 * dp) else 48 * dp;
            k.bottom = if (ins[1] >= 0) @max(@as(f32, @floatFromInt(ins[1])), 16 * dp) else 32 * dp;
            if (k.width > 0) r.app.layout(k);
        }

        fn handleInput(r: *R) void {
            const q = r.input orelse return;
            var event: ?*c.AInputEvent = null;
            while (c.AInputQueue_getEvent(q, &event) >= 0) {
                const e = event orelse continue;
                if (c.AInputQueue_preDispatchEvent(q, e) != 0) continue;
                var handled: c_int = 0;
                switch (c.AInputEvent_getType(e)) {
                    c.AINPUT_EVENT_TYPE_MOTION => {
                        r.motion(e);
                        handled = 1;
                    },
                    c.AINPUT_EVENT_TYPE_KEY => {
                        if (c.AKeyEvent_getKeyCode(e) == c.AKEYCODE_BACK and @hasDecl(App, "back")) {
                            // Handled on the way up; the down is kept only if the up will be.
                            if (c.AKeyEvent_getAction(e) == c.AKEY_EVENT_ACTION_UP) {
                                if (r.app.back(&r.kit)) handled = 1;
                            } else handled = 1;
                            r.applyEffects();
                            r.requestFrame();
                        }
                    },
                    else => {},
                }
                c.AInputQueue_finishEvent(q, e, handled);
            }
        }

        fn motion(r: *R, e: *c.AInputEvent) void {
            const action = c.AMotionEvent_getAction(e);
            const kind = action & c.AMOTION_EVENT_ACTION_MASK;
            const index: usize = @intCast((action & c.AMOTION_EVENT_ACTION_POINTER_INDEX_MASK) >> c.AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT);
            const t: u64 = @intCast(c.AMotionEvent_getEventTime(e));
            const k = &r.kit;
            switch (kind) {
                c.AMOTION_EVENT_ACTION_DOWN => {
                    if (!r.animating) r.hint.workComing();
                    r.pointer = c.AMotionEvent_getPointerId(e, 0);
                    r.app.touch(k, .{ .kind = .down, .x = c.AMotionEvent_getX(e, 0), .y = c.AMotionEvent_getY(e, 0), .t = t });
                },
                c.AMOTION_EVENT_ACTION_MOVE => {
                    const p = r.pointerIndex(e) orelse return;
                    const n = c.AMotionEvent_getHistorySize(e);
                    for (0..n) |h| {
                        const ht: u64 = @intCast(c.AMotionEvent_getHistoricalEventTime(e, h));
                        r.app.touch(k, .{ .kind = .move, .x = c.AMotionEvent_getHistoricalX(e, p, h), .y = c.AMotionEvent_getHistoricalY(e, p, h), .t = ht });
                    }
                    r.app.touch(k, .{ .kind = .move, .x = c.AMotionEvent_getX(e, p), .y = c.AMotionEvent_getY(e, p), .t = t });
                },
                c.AMOTION_EVENT_ACTION_UP => {
                    const p = r.pointerIndex(e) orelse 0;
                    r.app.touch(k, .{ .kind = .up, .x = c.AMotionEvent_getX(e, p), .y = c.AMotionEvent_getY(e, p), .t = t });
                    r.pointer = -1;
                },
                c.AMOTION_EVENT_ACTION_POINTER_UP => {
                    if (c.AMotionEvent_getPointerId(e, index) == r.pointer) {
                        // Android 13+ marks a rejected touch (a palm) canceled: not a tap. The NDK
                        // has no name for the flag; it's Java's MotionEvent.FLAG_CANCELED, 0x20.
                        const canceled = c.AMotionEvent_getFlags(e) & 0x20 != 0;
                        r.app.touch(k, .{ .kind = if (canceled) .cancel else .up, .x = c.AMotionEvent_getX(e, index), .y = c.AMotionEvent_getY(e, index), .t = t });
                        r.pointer = -1;
                    }
                },
                c.AMOTION_EVENT_ACTION_CANCEL => {
                    r.app.touch(k, .{ .kind = .cancel, .x = 0, .y = 0, .t = t });
                    r.pointer = -1;
                },
                else => {},
            }
            r.applyEffects();
            r.requestFrame();
        }

        fn pointerIndex(r: *R, e: *c.AInputEvent) ?usize {
            const n = c.AMotionEvent_getPointerCount(e);
            for (0..n) |i| if (c.AMotionEvent_getPointerId(e, i) == r.pointer) return i;
            return null;
        }

        fn applyEffects(r: *R) void {
            const k = &r.kit;
            if (k.want_keep_on != k.keep_on) {
                k.keep_on = k.want_keep_on;
                if (k.keep_on) c.ANativeActivity_setWindowFlags(r.glue.activity, c.AWINDOW_FLAG_KEEP_SCREEN_ON, 0) else c.ANativeActivity_setWindowFlags(r.glue.activity, 0, c.AWINDOW_FLAG_KEEP_SCREEN_ON);
            }
        }

        fn onFrame(frame_ns: i64, data: ?*anyopaque) callconv(.c) void {
            const r: *R = @ptrCast(@alignCast(data.?));
            const vsync: u64 = @intCast(@max(frame_ns, 0));
            r.arrive(vsync + r.period_ns);
        }

        fn onVsync(data: ?*const vsync_mod.Data, user: ?*anyopaque) callconv(.c) void {
            const r: *R = @ptrCast(@alignCast(user.?));
            r.arrive(r.timelines.?.times(data).present);
        }

        fn arrive(r: *R, present: u64) void {
            r.frame_pending = false;
            if (!r.visible()) return;
            r.frame(log.now(), present);
        }

        fn onRefreshRate(period_ns: i64, data: ?*anyopaque) callconv(.c) void {
            const r: *R = @ptrCast(@alignCast(data.?));
            if (period_ns > 0) r.period_ns = @intCast(period_ns);
        }

        /// Builds and draws one frame, its animations as at `present`.
        fn frame(r: *R, start: u64, present: u64) void {
            r.batch.reset();
            // No text (its atlas failed): nothing the app draws can be trusted, so a blank frame.
            const more = if (r.text_ready) r.app.draw(&r.kit, &r.batch, &r.text, present) else false;
            if (!r.gpu.render(&r.batch, r.kit.clear)) {
                r.requestFrame();
                return;
            }
            r.gpu.present(start);
            const frame_ns = log.now() - start;
            for (r.gpu.done[0..r.gpu.done_len]) |d| r.hint.ready(d.start, d.cpu_ns, d.ready_ns);
            r.hint.frame(frame_ns, r.gpu.stamps != null);
            r.applyEffects();
            r.animating = more;
            if (more) r.requestFrame();
        }

        fn run(glue: *Glue) void {
            const looper = c.ALooper_prepare(c.ALOOPER_PREPARE_ALLOW_NON_CALLBACKS) orelse return log.err("glue: no looper", .{});
            // The batch alone is 450 KiB: on the heap, not the thread's stack.
            const r = std.heap.c_allocator.create(R) catch return log.err("glue: out of memory", .{});
            defer std.heap.c_allocator.destroy(r);
            r.* = .{ .glue = glue, .looper = looper, .kit = .{ .haptics = undefined } };
            r.kit.haptics = &r.haptics;
            r.kit.dark = @atomicLoad(u8, &glue.night, .acquire) != 0;
            if (glue.activity.*.internalDataPath) |dir| r.kit.data_dir = std.mem.span(dir);
            r.choreographer = c.AChoreographer_getInstance();
            r.timelines = vsync_mod.Timelines.load();
            if (r.choreographer) |ch| c.AChoreographer_registerRefreshRateCallback(ch, onRefreshRate, r);
            defer if (r.choreographer) |ch| c.AChoreographer_unregisterRefreshRateCallback(ch, onRefreshRate, r);
            r.kit.env = jni.attach(glue.activity.*.vm) catch null;
            defer if (r.kit.env != null) jni.detach(glue.activity.*.vm);
            r.kit.activity = glue.activity.*.clazz;
            if (r.kit.env) |env| r.kit.tones = material.read(env, r.kit.activity);
            r.haptics.start(glue.activity.*.vm, glue.activity.*.clazz);
            defer r.haptics.stop();
            r.hint = .init(budget_ns);
            defer r.hint.deinit();
            r.app.init(&r.kit);
            _ = c.ALooper_addFd(looper, glue.bell.fd, id_events, c.ALOOPER_EVENT_INPUT, null, null);
            defer _ = c.ALooper_removeFd(looper, glue.bell.fd);

            while (!r.quit) {
                var timeout: c_int = -1;
                if (@hasDecl(App, "wakeNs") and r.visible()) if (r.app.wakeNs(log.now())) |ns| {
                    timeout = @intCast(@max(@divFloor(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms), 1));
                };
                switch (c.ALooper_pollOnce(timeout, null, null, null)) {
                    id_events => {
                        _ = glue.bell.take();
                        while (glue.events.pop()) |event| {
                            r.handle(event);
                            glue.handled.add();
                            if (r.quit) break;
                        }
                    },
                    id_input => r.handleInput(),
                    c.ALOOPER_POLL_TIMEOUT => r.requestFrame(),
                    else => {},
                }
            }
        }
    };
}

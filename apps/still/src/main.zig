//! still: a camera that keeps photos as the sensor saw them: no noise smoothing, no sharpening,
//! no multi-frame tricks. Fast to open and to shoot.
//!
//! Android starts it as a NativeActivity: the system's own activity, which loads this library
//! and calls ANativeActivity_onCreate. Its callbacks come on Android's main thread and are
//! handed to the app's own thread (app.zig), which owns the window, the camera and drawing.
//! The main thread waits where Android needs it to: a window or input queue going away must be
//! let go of before the callback returns.

const std = @import("std");
const c = @import("c");
const app = @import("app.zig");
const jni = @import("jni.zig");
const log = @import("log.zig");
const store = @import("store.zig");
const library = @import("library.zig");
const sync = @import("zui").os.sync;

pub const std_options: std.Options = .{ .logFn = log.stdLog };
pub const panic = std.debug.FullPanic(log.panic);

const Window = struct {
    handle: *c.ANativeWindow,
    insets: ?[2]i32,

    fn of(activity: [*c]c.ANativeActivity, window: *c.ANativeWindow) Window {
        return .{ .handle = window, .insets = @import("kit_jni").safeInsets(.{ .e = activity.*.env }, activity.*.clazz) };
    }
};

pub const Event = union(enum) {
    window_created: Window,
    window_destroyed,
    window_redraw: Window,
    config_changed: f32,
    input_created: *c.AInputQueue,
    input_destroyed,
    /// With whether the camera may be used.
    resumed: bool,
    paused,
    destroy,
};

pub const Glue = struct {
    activity: [*c]c.ANativeActivity,
    events: sync.Queue(Event, 32) = .{},
    bell: sync.Bell,
    /// Events posted (main thread only) and handled (app thread), for the waits.
    posted: u32 = 0,
    handled: sync.Counter = .{},
    thread: ?std.Thread = null,
    /// The camera permission was asked for already, this time the app is open.
    asked: bool = false,
    /// Initial screen pixels per density-independent pixel.
    density: f32 = 1,
    created_at: u64,
    /// The screen as a light: what the app's thread asks for, and what the window was last told.
    /// Only the main thread may tell it, so `screen` rings on the main thread's looper.
    bright: std.atomic.Value(bool) = .init(false),
    is_bright: bool = false,
    screen: ?sync.Bell = null,

    /// From the app's thread: full brightness while the screen is the light, or the phone's own.
    pub fn brighten(self: *Glue, on: bool) void {
        if (self.bright.swap(on, .acq_rel) == on) return;
        if (self.screen) |bell| bell.ring();
    }

    /// On the main thread.
    pub fn applyBrightness(self: *Glue) void {
        const on = self.bright.load(.acquire);
        if (on == self.is_bright) return;
        self.is_bright = on;
        jni.brightWindow(.{ .e = self.activity.*.env }, self.activity.*.clazz, on) catch log.warn("main: the window's brightness didn't change", .{});
    }

    fn post(self: *Glue, event: Event, wait: bool) void {
        if (!self.events.push(event)) {
            log.err("main: event queue full; dropped {t}", .{event});
            return;
        }
        self.posted += 1;
        self.bell.ring();
        if (wait) self.handled.waitFor(self.posted);
    }
};

export fn ANativeActivity_onCreate(activity: [*c]c.ANativeActivity, saved: ?*anyopaque, saved_size: usize) void {
    _ = saved;
    _ = saved_size;
    const created_at = log.now();
    const glue = std.heap.c_allocator.create(Glue) catch {
        c.ANativeActivity_finish(activity);
        return;
    };
    const bell = sync.Bell.open() catch {
        c.ANativeActivity_finish(activity);
        return;
    };
    glue.* = .{ .activity = activity, .bell = bell, .created_at = created_at, .density = density(activity) };
    activity.*.instance = glue;

    const cb = activity.*.callbacks;
    cb.*.onResume = onResume;
    cb.*.onPause = onPause;
    cb.*.onDestroy = onDestroy;
    cb.*.onNativeWindowCreated = onWindowCreated;
    cb.*.onNativeWindowDestroyed = onWindowDestroyed;
    cb.*.onNativeWindowRedrawNeeded = onWindowRedraw;
    cb.*.onNativeWindowResized = onWindowRedraw;
    cb.*.onConfigurationChanged = onConfigChanged;
    cb.*.onInputQueueCreated = onInputCreated;
    cb.*.onInputQueueDestroyed = onInputDestroyed;

    c.ANativeActivity_setWindowFlags(activity, c.AWINDOW_FLAG_KEEP_SCREEN_ON | c.AWINDOW_FLAG_FULLSCREEN, 0);
    if (c.ALooper_forThread()) |looper| if (sync.Bell.open()) |screen| {
        if (c.ALooper_addFd(looper, screen.fd, c.ALOOPER_POLL_CALLBACK, c.ALOOPER_EVENT_INPUT, onScreen, glue) == 1) glue.screen = screen else screen.close();
    } else |_| {};
    const env = jni.Env{ .e = activity.*.env };
    store.start(env, activity.*.vm, activity.*.clazz);
    library.start(env, activity.*.vm);
    glue.thread = std.Thread.spawn(.{}, app.run, .{glue}) catch {
        log.err("main: no app thread", .{});
        c.ANativeActivity_finish(activity);
        return;
    };
}

fn density(activity: [*c]c.ANativeActivity) f32 {
    const config = c.AConfiguration_new() orelse return 1;
    defer c.AConfiguration_delete(config);
    c.AConfiguration_fromAssetManager(config, activity.*.assetManager);
    const dpi = c.AConfiguration_getDensity(config);
    return if (dpi > 0) @as(f32, @floatFromInt(dpi)) / 160.0 else 1;
}

/// The app's thread wants the window brighter, or no longer.
fn onScreen(fd: c_int, events: c_int, data: ?*anyopaque) callconv(.c) c_int {
    _ = fd;
    _ = events;
    const glue: *Glue = @ptrCast(@alignCast(data.?));
    _ = glue.screen.?.take();
    glue.applyBrightness();
    return 1;
}

fn glueOf(activity: [*c]c.ANativeActivity) *Glue {
    return @ptrCast(@alignCast(activity.*.instance.?));
}

fn onResume(activity: [*c]c.ANativeActivity) callconv(.c) void {
    const glue = glueOf(activity);
    const env = jni.Env{ .e = activity.*.env };
    const allowed = jni.cameraAllowed(env, activity.*.clazz);
    jni.hideStatusBar(env, activity.*.clazz);
    if (!allowed and !glue.asked) {
        glue.asked = true;
        jni.askCamera(env, activity.*.clazz);
    }
    glue.post(.{ .resumed = allowed }, false);
}

fn onPause(activity: [*c]c.ANativeActivity) callconv(.c) void {
    // Waits, so the camera is free for other apps when this returns.
    const glue = glueOf(activity);
    glue.post(.paused, true);
    // The app's thread has put its lights out by now: give the brightness back without waiting
    // for the looper.
    glue.applyBrightness();
}

fn onDestroy(activity: [*c]c.ANativeActivity) callconv(.c) void {
    const glue = glueOf(activity);
    glue.post(.destroy, true);
    if (glue.thread) |t| t.join();
    if (glue.screen) |screen| {
        _ = c.ALooper_removeFd(c.ALooper_forThread(), screen.fd);
        screen.close();
    }
    glue.bell.close();
    activity.*.instance = null;
    std.heap.c_allocator.destroy(glue);
}

fn onWindowCreated(activity: [*c]c.ANativeActivity, window: ?*c.ANativeWindow) callconv(.c) void {
    glueOf(activity).post(.{ .window_created = .of(activity, window.?) }, true);
}

fn onWindowDestroyed(activity: [*c]c.ANativeActivity, window: ?*c.ANativeWindow) callconv(.c) void {
    _ = window;
    glueOf(activity).post(.window_destroyed, true);
}

fn onWindowRedraw(activity: [*c]c.ANativeActivity, window: ?*c.ANativeWindow) callconv(.c) void {
    glueOf(activity).post(.{ .window_redraw = .of(activity, window.?) }, true);
}

fn onConfigChanged(activity: [*c]c.ANativeActivity) callconv(.c) void {
    glueOf(activity).post(.{ .config_changed = density(activity) }, false);
}

fn onInputCreated(activity: [*c]c.ANativeActivity, queue: ?*c.AInputQueue) callconv(.c) void {
    glueOf(activity).post(.{ .input_created = queue.? }, true);
}

fn onInputDestroyed(activity: [*c]c.ANativeActivity, queue: ?*c.AInputQueue) callconv(.c) void {
    _ = queue;
    glueOf(activity).post(.input_destroyed, true);
}

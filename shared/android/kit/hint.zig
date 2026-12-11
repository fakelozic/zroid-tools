//! Telling Android how long frames may take (performance hints, `APerformanceHint_*`, API 33+).
//!
//! An energy-aware scheduler sees a UI thread that is busy a third of the time and keeps its
//! clocks low: on a Nothing Phone (2a) the small cores sat at 480 MHz of 2 GHz during flings, where
//! a frame that takes 3 ms at full speed takes 12. The session tells the system the frame's
//! deadline (the 6 ms budget, `kit.budget_ns`) and how long each frame took; the system then
//! picks clocks and cores to bring frames close to the target, no faster.
//!
//! The target is the real budget, not the vsync period or more: the system works towards the
//! target, so a target above what frames need tells it to slow them down.
//!
//! Where Android has it (API 36), the session is a graphics pipeline: what's timed is the whole
//! frame, from the start of its work until the GPU has finished drawing it (EGL frame timestamps,
//! see `gpu.Stamps`), so the system can raise the GPU's clock as well as the CPU's. Those times
//! arrive a few frames later, and each report carries its frame's start time. Elsewhere (API 33-35)
//! the frame thread's own time is reported each frame.
//!
//! A touch after a rest starts work the system can't see coming, so it gets a "workload increase"
//! notice (API 36) just before the first frame of it.
//!
//! The apps support Android 12 (API 31), so the functions are looked up at run time from
//! libandroid.so, and everything here does nothing where they're missing.
//! `adb shell setprop debug.<app>.nohint 1` turns it off, to compare.

const std = @import("std");
const c = @import("c");
const log = @import("log.zig");
const app_name = @import("kit_options").name;

const Manager = opaque {};
const Session = opaque {};
const Config = opaque {};
const Duration = opaque {};

/// `APerformanceHintFeature`: a session as a graphics pipeline.
const feature_graphics_pipeline: i32 = 3;

const Fns = struct {
    report: *const fn (*Session, i64) callconv(.c) c_int,
    close: *const fn (*Session) callconv(.c) void,
    notify_increase: ?*const fn (*Session, bool, bool, [*:0]const u8) callconv(.c) c_int = null,
    report2: ?*const fn (*Session, *Duration) callconv(.c) c_int = null,
    set_start: ?*const fn (*Duration, i64) callconv(.c) void = null,
    set_total: ?*const fn (*Duration, i64) callconv(.c) void = null,
    set_cpu: ?*const fn (*Duration, i64) callconv(.c) void = null,
    set_gpu: ?*const fn (*Duration, i64) callconv(.c) void = null,
    release: ?*const fn (*Duration) callconv(.c) void = null,
};

pub const Hint = struct {
    session: ?*Session = null,
    fns: ?Fns = null,
    /// A graphics-pipeline session: reports wait for the frame's ready time (`ready`).
    pipeline: bool = false,
    duration: ?*Duration = null,

    /// A session for the calling thread, with a target of `target_ns` per frame.
    pub fn init(target_ns: u64) Hint {
        var buf: [92]u8 = undefined;
        const n = c.__system_property_get("debug." ++ app_name ++ ".nohint", &buf);
        if (n > 0 and buf[0] == '1') return none("turned off (debug." ++ app_name ++ ".nohint)");
        const lib = std.c.dlopen("libandroid.so", .{ .NOW = true }) orelse return none("no libandroid.so");
        const get_manager = find(lib, *const fn () callconv(.c) ?*Manager, "APerformanceHint_getManager") orelse return none("before Android 13");
        var fns: Fns = .{
            .report = find(lib, @FieldType(Fns, "report"), "APerformanceHint_reportActualWorkDuration") orelse return none("before Android 13"),
            .close = find(lib, @FieldType(Fns, "close"), "APerformanceHint_closeSession") orelse return none("before Android 13"),
            .notify_increase = find(lib, @FieldType(Fns, "notify_increase"), "APerformanceHint_notifyWorkloadIncrease"),
        };
        // Null when the service can't be reached, and Android's create functions abort on a null
        // manager (they check it fatally), so there's no session then.
        const manager = get_manager() orelse return none("no hint manager");
        const tid: i32 = @intCast(std.os.linux.gettid());
        var h: Hint = .{};
        if (pipelineSession(lib, manager, tid, target_ns)) |s| {
            fns.report2 = find(lib, @FieldType(Fns, "report2"), "APerformanceHint_reportActualWorkDuration2");
            fns.set_start = find(lib, @FieldType(Fns, "set_start"), "AWorkDuration_setWorkPeriodStartTimestampNanos");
            fns.set_total = find(lib, @FieldType(Fns, "set_total"), "AWorkDuration_setActualTotalDurationNanos");
            fns.set_cpu = find(lib, @FieldType(Fns, "set_cpu"), "AWorkDuration_setActualCpuDurationNanos");
            fns.set_gpu = find(lib, @FieldType(Fns, "set_gpu"), "AWorkDuration_setActualGpuDurationNanos");
            fns.release = find(lib, @FieldType(Fns, "release"), "AWorkDuration_release");
            const create_duration = find(lib, *const fn () callconv(.c) ?*Duration, "AWorkDuration_create");
            h.session = s;
            if (fns.report2 != null and fns.set_start != null and fns.set_total != null and fns.set_cpu != null and fns.set_gpu != null and create_duration != null) {
                h.duration = create_duration.?();
                h.pipeline = h.duration != null;
            }
        } else {
            const create = find(lib, *const fn (*Manager, [*]const i32, usize, i64) callconv(.c) ?*Session, "APerformanceHint_createSession") orelse return none("before Android 13");
            h.session = create(manager, (&tid)[0..1].ptr, 1, @intCast(target_ns)) orelse return none("not supported on this device");
        }
        h.fns = fns;
        log.info("hint: frame thread {d}, target {d:.1} ms, {s}{s}", .{
            tid,                                                 @as(f64, @floatFromInt(target_ns)) / 1e6,
            if (h.pipeline) "graphics pipeline" else "CPU time", if (fns.notify_increase != null) ", with workload notices" else "",
        });
        return h;
    }

    /// An API 36 session that times the whole graphics pipeline, where the device has it.
    fn pipelineSession(lib: *anyopaque, manager: *Manager, tid: i32, target_ns: u64) ?*Session {
        const supported = find(lib, *const fn (i32) callconv(.c) bool, "APerformanceHint_isFeatureSupported") orelse return null;
        if (!supported(feature_graphics_pipeline)) return null;
        const config_create = find(lib, *const fn () callconv(.c) ?*Config, "ASessionCreationConfig_create") orelse return null;
        const config_release = find(lib, *const fn (*Config) callconv(.c) void, "ASessionCreationConfig_release") orelse return null;
        const set_tids = find(lib, *const fn (*Config, [*]const i32, usize) callconv(.c) void, "ASessionCreationConfig_setTids") orelse return null;
        const set_target = find(lib, *const fn (*Config, i64) callconv(.c) void, "ASessionCreationConfig_setTargetWorkDurationNanos") orelse return null;
        const set_pipeline = find(lib, *const fn (*Config, bool) callconv(.c) void, "ASessionCreationConfig_setGraphicsPipeline") orelse return null;
        const create = find(lib, *const fn (*Manager, *Config, *?*Session) callconv(.c) c_int, "APerformanceHint_createSessionUsingConfig") orelse return null;
        const config = config_create() orelse return null;
        defer config_release(config);
        set_tids(config, (&tid)[0..1].ptr, 1);
        set_target(config, @intCast(target_ns));
        set_pipeline(config, true);
        var session: ?*Session = null;
        if (create(manager, config, &session) != 0) {
            // A failure (EBUSY) can still hand back a session: closed, not leaked.
            if (session) |s| if (find(lib, *const fn (*Session) callconv(.c) void, "APerformanceHint_closeSession")) |close| close(s);
            return null;
        }
        return session;
    }

    fn find(lib: *anyopaque, comptime F: type, name: [:0]const u8) ?@typeInfo(if (@typeInfo(F) == .optional) F else ?F).optional.child {
        const p = std.c.dlsym(lib, name) orelse return null;
        return @ptrCast(@alignCast(p));
    }

    fn none(why: []const u8) Hint {
        log.info("hint: no performance hints: {s}", .{why});
        return .{};
    }

    pub fn deinit(h: *Hint) void {
        if (h.fns) |f| {
            if (h.duration) |d| if (f.release) |release| release(d);
            if (h.session) |s| f.close(s);
        }
        h.* = .{};
    }

    /// After each frame: how long the frame thread worked on it (callback to the end of the swap).
    /// `ready_known`: this frame's ready time will come through `ready`.
    pub fn frame(h: *Hint, cpu_ns: u64, ready_known: bool) void {
        const s = h.session orelse return;
        if (h.pipeline and ready_known) return;
        if (cpu_ns == 0) return;
        if (h.pipeline) {
            // No ready time here (no frame timestamps): the CPU part is all that is known.
            h.report2(s, log.now() - cpu_ns, cpu_ns, cpu_ns);
        } else _ = h.fns.?.report(s, @intCast(cpu_ns));
    }

    /// A frame's GPU work has finished: it began at `start`, its thread worked `cpu_ns`, and its
    /// buffer was finished drawing `ready_ns` after `start`.
    pub fn ready(h: *Hint, start: u64, cpu_ns: u64, ready_ns: u64) void {
        const s = h.session orelse return;
        if (!h.pipeline or cpu_ns == 0 or ready_ns == 0) return;
        h.report2(s, start, @max(ready_ns, cpu_ns), cpu_ns);
    }

    fn report2(h: *Hint, s: *Session, start: u64, total_ns: u64, cpu_ns: u64) void {
        const f = h.fns.?;
        const d = h.duration.?;
        f.set_start.?(d, @intCast(start));
        f.set_total.?(d, @intCast(total_ns));
        f.set_cpu.?(d, @intCast(cpu_ns));
        // The GPU's own time isn't measured (0 means "not measured").
        f.set_gpu.?(d, 0);
        _ = f.report2.?(s, d);
    }

    /// Before the first frame of work the system can't predict (a touch after a rest).
    pub fn workComing(h: *Hint) void {
        const s = h.session orelse return;
        const notify = h.fns.?.notify_increase orelse return;
        _ = notify(s, true, h.pipeline, "touch");
    }
};

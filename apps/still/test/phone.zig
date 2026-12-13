//! A pretend phone, so the app's own thread and camera code run on the PC without any Android:
//! the NDK functions still calls, with a camera, a lamp, a screen and a clock behind them.
//!
//! Time only passes where the app sleeps (the looper) or waits for the display, so a run is the
//! same every time. The camera works as Camera2 describes: requests reach the sensor a few frames
//! after they're sent, results come back a few later, exposure settles over several frames, and
//! flash runs, focus triggers and the lamp follow each request's own settings. Asking for a lamp
//! the lens doesn't have fails the test. Nothing here takes a picture: a "photo" is a record of which
//! light was on while it was exposed.

const std = @import("std");
const c = @import("c");
const main = @import("main.zig");

const gpa = std.testing.allocator;
const ms = std.time.ns_per_ms;
pub const frame_ns = 33_333_333;
/// How long a result takes to come back.
const result_ns = 2 * frame_ns;
const vsync_ns = 8_333_333;

// What a test sets and reads.

pub var now: u64 = 0;
/// `run` ends here.
var horizon: u64 = 0;
/// Light on the scene without any of the phone's.
pub var ambient: f32 = 1;
/// [R, B] gains that make the room's light, and the screen's, neutral.
pub var room_colour: [2]f32 = .{ 1.5, 2.6 };
pub var screen_colour: [2]f32 = .{ 2.1, 1.45 };
/// The rear camera: the lamp, and which flash modes it knows.
pub var rear: Lens = .{ .lamp = true, .auto = true, .always = true };
pub var front: Lens = .{ .external = true };
/// Requests on their way to the sensor.
pub var depth: usize = 3;
/// Things going wrong.
pub var refuse_captures: u32 = 0;
pub var refuse_repeating: bool = false;
pub var mute: bool = false;
pub var fail_photos: bool = false;
pub var silent_flash_runs: bool = false;
pub var never_settles: bool = false;

pub const Lens = struct { lamp: bool = false, auto: bool = false, always: bool = false, external: bool = false };

pub const Photo = struct {
    at: u64,
    iso: i32,
    ns: i64,
    front: bool,
    /// The lamp flashed, with the power a flash run found, or burned as a torch.
    fired: bool,
    metered: bool,
    torch: bool,
    /// All white and at full brightness from before the exposure to its end, and how long before.
    screen: bool,
    screen_for: u64,
    /// The camera's exposure had settled in this light.
    settled: bool,
    af: u8,
    gains: [2]f32,
    raw: bool,
    unprocessed: bool,
};
pub var photos: std.ArrayList(Photo) = .empty;
/// The torch is burning; the window is at full brightness; the last frame shown was all white.
pub var torch = false;
pub var bright = false;
pub var white = false;
var white_since: u64 = 0;
var bright_since: u64 = 0;
pub var flash_runs: u32 = 0;
pub var flash_runs_cancelled: u32 = 0;
/// Times round the app's loop, and frames drawn.
pub var turns: u64 = 0;
pub var swaps: u64 = 0;
pub var sensor_on = false;

pub fn reset() void {
    std.debug.assert(!session and device == null);
    now = 1000 * ms;
    ambient = 1;
    rear = .{ .lamp = true, .auto = true, .always = true };
    front = .{ .external = true };
    complaint = null;
    depth = 3;
    refuse_captures = 0;
    refuse_repeating = false;
    mute = false;
    fail_photos = false;
    silent_flash_runs = false;
    never_settles = false;
    photos.clearAndFree(gpa);
    torch = false;
    bright = false;
    white = false;
    flash_runs = 0;
    flash_runs_cancelled = 0;
    turns = 0;
    swaps = 0;
    sensor_on = false;
    fds = @splat(null);
    input.clearAndFree(gpa);
    exposure = 100;
    run_left = 0;
    af_scan = 0;
    af_locked = false;
    bound = 0;
}

// ---------------------------------------------------------------------------------------------
// Time, and the looper

/// The first thing the app did that a phone wouldn't take. Ends `run` with an error: a panic would
/// stop the other tests, and leave a crash report on the PC that looks like a bug of its own.
var complaint: ?[]const u8 = null;

fn complain(what: []const u8) void {
    if (complaint == null) complaint = what;
}

const Fd = struct { fd: c_int, id: c_int };
var fds: [8]?Fd = @splat(null);
pub var glue: ?*main.Glue = null;

/// Runs the app until `for_ns` from now, then returns.
pub fn run(app: anytype, for_ns: u64) !void {
    horizon = now + for_ns;
    var still_turns: u32 = 0;
    while (now < horizon and !app.quit) {
        const before = now;
        app.turnOnce();
        turns += 1;
        still_turns = if (now == before) still_turns + 1 else 0;
        if (still_turns > 200) complain("the app's loop spins");
        if (complaint) |what| {
            std.debug.print("phone: {s}\n", .{what});
            return error.TestPhoneComplained;
        }
    }
}

fn nextAt() u64 {
    var at: u64 = if (session) sensor_at else std.math.maxInt(u64);
    for (flying.items) |f| at = @min(at, if (f.ended) f.end + result_ns else f.end);
    return at;
}

/// Time passes up to `to`, and what happens on the phone's other threads in between happens.
fn pass(to: u64) void {
    while (true) {
        const at = nextAt();
        if (at > to) break;
        now = @max(now, at);
        var i: usize = 0;
        while (i < flying.items.len) {
            const f = flying.items[i];
            if (!f.ended and f.end <= now) {
                ended(f);
            } else if (f.ended and f.end + result_ns <= now) {
                _ = flying.orderedRemove(i);
                finished(f);
                gpa.destroy(f);
                continue;
            }
            i += 1;
        }
        if (session and sensor_at <= now) expose();
        mainThread();
    }
    now = @max(now, to);
    mainThread();
}

/// Android's main thread, as far as still uses it: the window's brightness.
fn mainThread() void {
    const g = glue orelse return;
    if (g.screen) |bell| if (bell.take()) g.applyBrightness();
}

export fn ALooper_pollOnce(timeout: c_int, out_fd: ?*c_int, out_events: ?*c_int, out_data: ?*?*anyopaque) c_int {
    _ = out_events;
    _ = out_data;
    mainThread();
    const deadline = if (timeout < 0) std.math.maxInt(u64) else now + @as(u64, @intCast(timeout)) * ms;
    while (true) {
        for (fds) |entry| if (entry) |f| {
            var p = [1]std.os.linux.pollfd{.{ .fd = f.fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
            if (std.os.linux.poll(&p, 1, 0) == 1) {
                if (out_fd) |o| o.* = f.fd;
                return f.id;
            }
        };
        if (input.items.len > 0) return @import("app.zig").id_input;
        const until = @min(deadline, horizon);
        if (now >= until) return c.ALOOPER_POLL_TIMEOUT;
        pass(@min(until, @max(nextAt(), now)));
    }
}

export fn ALooper_addFd(_: ?*anyopaque, fd: c_int, id: c_int, _: c_int, _: ?*anyopaque, _: ?*anyopaque) c_int {
    for (&fds) |*slot| if (slot.* == null) {
        slot.* = .{ .fd = fd, .id = id };
        return 1;
    };
    return -1;
}

export fn ALooper_removeFd(_: ?*anyopaque, fd: c_int) c_int {
    for (&fds) |*slot| if (slot.*) |f| if (f.fd == fd) {
        slot.* = null;
    };
    return 1;
}

// ---------------------------------------------------------------------------------------------
// Touches and keys

pub const Input = struct { key: ?i32 = null, action: i32, x: f32 = 0, y: f32 = 0, repeat: i32 = 0 };
pub var input: std.ArrayList(Input) = .empty;
var current: Input = undefined;

pub fn send(event: Input) void {
    input.append(gpa, event) catch @panic("out of memory");
}

export fn AInputQueue_getEvent(_: ?*anyopaque, out: *?*anyopaque) i32 {
    if (input.items.len == 0) return -1;
    current = input.orderedRemove(0);
    out.* = &current;
    return 0;
}
export fn AInputQueue_preDispatchEvent(_: ?*anyopaque, _: ?*anyopaque) i32 {
    return 0;
}
export fn AInputQueue_finishEvent(_: ?*anyopaque, _: ?*anyopaque, _: c_int) void {}
export fn AInputQueue_attachLooper(_: ?*anyopaque, _: ?*anyopaque, _: c_int, _: ?*anyopaque, _: ?*anyopaque) void {}
export fn AInputQueue_detachLooper(_: ?*anyopaque) void {}
export fn AInputEvent_getType(_: ?*anyopaque) i32 {
    return if (current.key != null) c.AINPUT_EVENT_TYPE_KEY else c.AINPUT_EVENT_TYPE_MOTION;
}
export fn AKeyEvent_getKeyCode(_: ?*anyopaque) i32 {
    return current.key.?;
}
export fn AKeyEvent_getAction(_: ?*anyopaque) i32 {
    return current.action;
}
export fn AKeyEvent_getRepeatCount(_: ?*anyopaque) i32 {
    return current.repeat;
}
export fn AMotionEvent_getAction(_: ?*anyopaque) i32 {
    return current.action;
}
export fn AMotionEvent_getPointerCount(_: ?*anyopaque) usize {
    return 1;
}
export fn AMotionEvent_getX(_: ?*anyopaque, _: usize) f32 {
    return current.x;
}
export fn AMotionEvent_getY(_: ?*anyopaque, _: usize) f32 {
    return current.y;
}

// ---------------------------------------------------------------------------------------------
// Camera metadata and requests

const Entry = struct {
    tag: u32,
    count: u32,
    bytes: [128]u8 align(8),
};

const Meta = struct {
    entries: [64]Entry = undefined,
    len: usize = 0,

    fn put(m: *Meta, comptime T: type, tag: anytype, values: []const T) void {
        const t: u32 = @intCast(tag);
        const entry = for (m.entries[0..m.len]) |*e| {
            if (e.tag == t) break e;
        } else blk: {
            m.len += 1;
            break :blk &m.entries[m.len - 1];
        };
        entry.tag = t;
        entry.count = @intCast(values.len);
        const raw = std.mem.sliceAsBytes(values);
        @memcpy(entry.bytes[0..raw.len], raw);
    }

    fn find(m: *const Meta, tag: anytype) ?*const Entry {
        const t: u32 = @intCast(tag);
        for (m.entries[0..m.len]) |*e| if (e.tag == t) return e;
        return null;
    }

    fn get(m: *const Meta, comptime T: type, tag: anytype) ?T {
        const e = m.find(tag) orelse return null;
        return @as(*const T, @ptrCast(@alignCast(&e.bytes))).*;
    }

    fn is(m: *const Meta, tag: anytype, value: anytype) bool {
        return (m.get(u8, tag) orelse return false) == value;
    }
};

const Request = struct {
    meta: Meta = .{},
    targets: [4]?*Target = @splat(null),

    fn at(req: *const Request, kind: Kind) ?*Reader {
        for (req.targets) |t| if (t) |x| if (x.reader.kind == kind) return x.reader;
        return null;
    }
};

const Kind = enum { preview, jpeg, raw };
const Target = struct { reader: *Reader };

fn cast(comptime T: type, p: anytype) *T {
    return @ptrCast(@alignCast(@constCast(p)));
}

fn make(value: anytype) *anyopaque {
    const p = gpa.create(@TypeOf(value)) catch @panic("out of memory");
    p.* = value;
    return p;
}

export fn ACameraMetadata_getConstEntry(meta: *const anyopaque, tag: u32, out: *c.ACameraMetadata_const_entry) c_int {
    const e = cast(Meta, meta).find(tag) orelse return c.ACAMERA_ERROR_METADATA_NOT_FOUND;
    out.tag = tag;
    out.count = e.count;
    out.data.u8 = &e.bytes;
    return c.ACAMERA_OK;
}

export fn ACaptureRequest_copy(req: *const anyopaque) ?*anyopaque {
    return make(cast(Request, req).*);
}
export fn ACaptureRequest_free(req: *anyopaque) void {
    gpa.destroy(cast(Request, req));
}
export fn ACaptureRequest_addTarget(req: *anyopaque, target: *anyopaque) c_int {
    for (&cast(Request, req).targets) |*t| if (t.* == null) {
        t.* = cast(Target, target);
        return c.ACAMERA_OK;
    };
    return c.ACAMERA_ERROR_INVALID_PARAMETER;
}
export fn ACaptureRequest_removeTarget(req: *anyopaque, target: *anyopaque) c_int {
    for (&cast(Request, req).targets) |*t| if (t.* == cast(Target, target)) {
        t.* = null;
    };
    return c.ACAMERA_OK;
}
export fn ACaptureRequest_setEntry_u8(req: *anyopaque, tag: u32, n: u32, v: [*]const u8) c_int {
    cast(Request, req).meta.put(u8, tag, v[0..n]);
    return c.ACAMERA_OK;
}
export fn ACaptureRequest_setEntry_i32(req: *anyopaque, tag: u32, n: u32, v: [*]const i32) c_int {
    cast(Request, req).meta.put(i32, tag, v[0..n]);
    return c.ACAMERA_OK;
}
export fn ACaptureRequest_setEntry_i64(req: *anyopaque, tag: u32, n: u32, v: [*]const i64) c_int {
    cast(Request, req).meta.put(i64, tag, v[0..n]);
    return c.ACAMERA_OK;
}
export fn ACaptureRequest_setEntry_float(req: *anyopaque, tag: u32, n: u32, v: [*]const f32) c_int {
    cast(Request, req).meta.put(f32, tag, v[0..n]);
    return c.ACAMERA_OK;
}
export fn ACaptureRequest_setEntry_rational(req: *anyopaque, tag: u32, n: u32, v: [*]const c.ACameraMetadata_rational) c_int {
    cast(Request, req).meta.put(c.ACameraMetadata_rational, tag, v[0..n]);
    return c.ACAMERA_OK;
}

// ---------------------------------------------------------------------------------------------
// The camera

const Callbacks = c.ACameraCaptureSession_captureCallbacks;
const Queued = struct { req: Request, cbs: ?Callbacks, seq: c_int };
const Flying = struct {
    q: Queued,
    start: u64,
    end: u64,
    ended: bool = false,
    iso: i32,
    ns: i64,
    ae: u8,
    af: u8,
    photo: ?Photo,
    rgb: [3]u8,
};

var device: ?c.ACameraDevice_StateCallbacks = null;
var is_front = false;
var session = false;
var repeating: ?Queued = null;
var captures: std.ArrayList(Queued) = .empty;
var pipeline: std.ArrayList(?Queued) = .empty;
var flying: std.ArrayList(*Flying) = .empty;
var sensor_at: u64 = 0;
var sequence: c_int = 0;
/// Automatic exposure (ISO times milliseconds), the flash run's frames left, and focus.
var exposure: f32 = 100;
var run_left: u32 = 0;
var ran = false;
var af_scan: u32 = 0;
var af_locked = false;

fn lens() Lens {
    return if (is_front) front else rear;
}

fn expose() void {
    pipeline.append(gpa, if (captures.items.len > 0) captures.orderedRemove(0) else repeating) catch @panic("out of memory");
    sensor_at += frame_ns;
    if (pipeline.items.len <= depth) return;
    const q = pipeline.orderedRemove(0) orelse return;
    const m = &q.req.meta;
    const ae_mode = m.get(u8, c.ACAMERA_CONTROL_AE_MODE).?;
    const auto = ae_mode == c.ACAMERA_CONTROL_AE_MODE_ON_AUTO_FLASH;
    const always = ae_mode == c.ACAMERA_CONTROL_AE_MODE_ON_ALWAYS_FLASH;
    const by_hand = ae_mode == c.ACAMERA_CONTROL_AE_MODE_OFF;
    const single = !auto and !always and m.is(c.ACAMERA_FLASH_MODE, c.ACAMERA_FLASH_MODE_SINGLE);
    torch = !auto and !always and m.is(c.ACAMERA_FLASH_MODE, c.ACAMERA_FLASH_MODE_TORCH);
    const l = lens();
    if ((torch or single) and !l.lamp) complain("asked a lens without a lamp for light");
    if ((auto and !l.auto) or (always and !l.always)) complain("a flash mode this lens doesn't have");
    if (ae_mode == c.ACAMERA_CONTROL_AE_MODE_ON_EXTERNAL_FLASH and !l.external) complain("no external flash mode here");

    if (m.is(c.ACAMERA_CONTROL_AE_PRECAPTURE_TRIGGER, c.ACAMERA_CONTROL_AE_PRECAPTURE_TRIGGER_START)) {
        run_left = 9;
        flash_runs += 1;
    }
    if (m.is(c.ACAMERA_CONTROL_AE_PRECAPTURE_TRIGGER, c.ACAMERA_CONTROL_AE_PRECAPTURE_TRIGGER_CANCEL)) {
        run_left = 0;
        ran = false;
        flash_runs_cancelled += 1;
    }
    const dark = ambient < 0.1;
    const pre_flash = run_left > 0 and (always or (auto and dark));

    const lit_by_screen: f32 = if (is_front and bright and white) 2 else 0;
    const scene = ambient + (if (torch) @as(f32, 4) else 0) + lit_by_screen + (if (pre_flash) @as(f32, 4) else 0);
    const locked = m.is(c.ACAMERA_CONTROL_AE_LOCK, c.ACAMERA_CONTROL_AE_LOCK_ON);
    var ae: u8 = c.ACAMERA_CONTROL_AE_STATE_INACTIVE;
    var settled = false;
    if (!by_hand) {
        const want = std.math.clamp(1000 / scene, 10, 64_000);
        settled = @abs(std.math.log2(want / exposure)) < 0.2 and !never_settles;
        if (locked) {
            ae = c.ACAMERA_CONTROL_AE_STATE_LOCKED;
        } else if (run_left > 0) {
            ae = if (silent_flash_runs) c.ACAMERA_CONTROL_AE_STATE_CONVERGED else c.ACAMERA_CONTROL_AE_STATE_PRECAPTURE;
            run_left -= 1;
            if (run_left == 0) ran = true;
        } else {
            exposure *= @sqrt(want / exposure);
            ae = if (!settled) c.ACAMERA_CONTROL_AE_STATE_SEARCHING else if (dark and (auto or always)) c.ACAMERA_CONTROL_AE_STATE_FLASH_REQUIRED else c.ACAMERA_CONTROL_AE_STATE_CONVERGED;
        }
    }
    const wanted_ns: i64 = @intFromFloat(std.math.clamp(exposure / 100, 0.1, 10) * ms);
    const ns = if (by_hand) m.get(i64, c.ACAMERA_SENSOR_EXPOSURE_TIME).? else wanted_ns;
    const iso = if (by_hand) m.get(i32, c.ACAMERA_SENSOR_SENSITIVITY).? else @as(i32, @intFromFloat(exposure * ms / @as(f32, @floatFromInt(wanted_ns))));

    const af_mode = m.get(u8, c.ACAMERA_CONTROL_AF_MODE).?;
    if (m.is(c.ACAMERA_CONTROL_AF_TRIGGER, c.ACAMERA_CONTROL_AF_TRIGGER_START)) {
        af_scan = 5;
        af_locked = true;
    }
    if (m.is(c.ACAMERA_CONTROL_AF_TRIGGER, c.ACAMERA_CONTROL_AF_TRIGGER_CANCEL)) af_locked = false;
    // A lens left to itself goes searching when the pre-flash lights the scene.
    if (af_mode == c.ACAMERA_CONTROL_AF_MODE_CONTINUOUS_PICTURE and !af_locked and pre_flash) af_scan = 3;
    const scanning = af_scan > 0;
    af_scan -|= 1;
    const af: u8 = if (af_mode == c.ACAMERA_CONTROL_AF_MODE_OFF) c.ACAMERA_CONTROL_AF_STATE_INACTIVE else if (af_locked)
        (if (scanning) c.ACAMERA_CONTROL_AF_STATE_ACTIVE_SCAN else c.ACAMERA_CONTROL_AF_STATE_FOCUSED_LOCKED)
    else if (scanning) c.ACAMERA_CONTROL_AF_STATE_PASSIVE_SCAN else c.ACAMERA_CONTROL_AF_STATE_PASSIVE_FOCUSED;

    const gains = if (m.find(c.ACAMERA_COLOR_CORRECTION_GAINS)) |e| @as(*const [4]f32, @ptrCast(&e.bytes)).* else [4]f32{ 1, 1, 1, 1 };
    const is_photo = q.req.at(.jpeg) != null;
    var photo: ?Photo = null;
    if (is_photo) {
        const still = m.is(c.ACAMERA_CONTROL_CAPTURE_INTENT, c.ACAMERA_CONTROL_CAPTURE_INTENT_STILL_CAPTURE);
        const fired = single or (still and (always or (auto and dark)));
        photo = .{
            .at = now,
            .iso = iso,
            .ns = ns,
            .front = is_front,
            .fired = fired,
            .metered = fired and ran,
            .torch = torch,
            .screen = white and bright,
            .screen_for = if (white and bright) now - @max(white_since, bright_since) else 0,
            .settled = settled,
            .af = af,
            .gains = .{ gains[0], gains[3] },
            .raw = q.req.at(.raw) != null,
            .unprocessed = m.is(c.ACAMERA_NOISE_REDUCTION_MODE, c.ACAMERA_NOISE_REDUCTION_MODE_OFF) and
                m.is(c.ACAMERA_EDGE_MODE, c.ACAMERA_EDGE_MODE_OFF) and m.is(c.ACAMERA_JPEG_QUALITY, 98),
        };
        ran = false;
    }
    // What the metering sees: 0.46 is middle grey, coloured by the light and the gains.
    const level = std.math.pow(f32, std.math.clamp(scene * @as(f32, @floatFromInt(iso)) * @as(f32, @floatFromInt(ns)) / ms / 1000 * 0.16, 0.0001, 1), 1.0 / 2.2);
    const share = lit_by_screen / scene;
    var rgb: [3]u8 = undefined;
    for (&rgb, [3]f32{
        @sqrt(gains[0] / (room_colour[0] * (1 - share) + screen_colour[0] * share)),
        1,
        @sqrt(gains[3] / (room_colour[1] * (1 - share) + screen_colour[1] * share)),
    }) |*out, k| out.* = @intFromFloat(std.math.clamp(level * k * 255, 0, 255));

    if (q.cbs) |cbs| if (is_photo) if (cbs.onCaptureStarted) |call| call(cbs.context, null, null, @intCast(now));
    const f = cast(Flying, make(Flying{ .q = q, .start = now, .end = now + @as(u64, @intCast(ns)), .iso = iso, .ns = ns, .ae = ae, .af = af, .photo = photo, .rgb = rgb }));
    flying.append(gpa, f) catch @panic("out of memory");
    sensor_at = now + @max(frame_ns, @as(u64, @intCast(ns)));
}

fn ended(f: *Flying) void {
    f.ended = true;
    if (f.photo) |*p| {
        // A light that went off before the exposure ended didn't light it.
        p.screen = p.screen and white and bright;
        p.torch = p.torch and torch;
        if (!fail_photos) photos.append(gpa, p.*) catch @panic("out of memory");
    }
}

fn finished(f: *Flying) void {
    const failed = f.photo != null and fail_photos;
    if (!failed) for (f.q.req.targets) |t| if (t) |target| target.reader.give(f);
    const cbs = f.q.cbs orelse return;
    if (mute) return;
    if (failed) {
        if (cbs.onCaptureFailed) |call| call(cbs.context, null, null, null);
    } else if (cbs.onCaptureCompleted) |call| {
        var m: Meta = .{};
        m.put(u8, c.ACAMERA_CONTROL_AE_MODE, &.{f.q.req.meta.get(u8, c.ACAMERA_CONTROL_AE_MODE).?});
        m.put(u8, c.ACAMERA_CONTROL_AE_STATE, &.{f.ae});
        if (f.q.req.meta.get(u8, c.ACAMERA_FLASH_MODE)) |mode| m.put(u8, c.ACAMERA_FLASH_MODE, &.{mode});
        m.put(u8, c.ACAMERA_CONTROL_AF_STATE, &.{f.af});
        m.put(i32, c.ACAMERA_SENSOR_SENSITIVITY, &.{f.iso});
        m.put(i64, c.ACAMERA_SENSOR_EXPOSURE_TIME, &.{f.ns});
        m.put(i64, c.ACAMERA_SENSOR_TIMESTAMP, &.{@intCast(f.start)});
        call(cbs.context, null, null, @ptrCast(&m));
    }
    if (cbs.onCaptureSequenceCompleted) |call| call(cbs.context, null, f.q.seq, 0);
}

fn dropAll() void {
    repeating = null;
    captures.clearAndFree(gpa);
    pipeline.clearAndFree(gpa);
    for (flying.items) |f| gpa.destroy(f);
    flying.clearAndFree(gpa);
    torch = false;
    sensor_on = false;
}

/// Another app takes the camera, or it breaks.
pub fn disconnect() void {
    const d = device orelse return;
    dropAll();
    d.onDisconnected.?(d.context, null);
}

export fn ACameraManager_create() ?*anyopaque {
    return @ptrFromInt(0x1000);
}
export fn ACameraManager_delete(_: ?*anyopaque) void {}

export fn ACameraManager_getCameraCharacteristics(_: ?*anyopaque, id: [*:0]const u8, out: *?*anyopaque) c_int {
    const l = if (id[0] == '1') front else rear;
    var m: Meta = .{};
    m.put(i32, c.ACAMERA_SENSOR_ORIENTATION, &.{if (id[0] == '1') 270 else 90});
    m.put(i32, c.ACAMERA_SENSOR_INFO_ACTIVE_ARRAY_SIZE, &.{ 0, 0, 4080, 3072 });
    m.put(u8, c.ACAMERA_FLASH_INFO_AVAILABLE, &.{@intFromBool(l.lamp)});
    var modes: [5]u8 = .{ c.ACAMERA_CONTROL_AE_MODE_OFF, c.ACAMERA_CONTROL_AE_MODE_ON, 0, 0, 0 };
    var n: usize = 2;
    for ([_]struct { bool, u8 }{
        .{ l.auto, c.ACAMERA_CONTROL_AE_MODE_ON_AUTO_FLASH },
        .{ l.always, c.ACAMERA_CONTROL_AE_MODE_ON_ALWAYS_FLASH },
        .{ l.external, c.ACAMERA_CONTROL_AE_MODE_ON_EXTERNAL_FLASH },
    }) |mode| if (mode[0]) {
        modes[n] = mode[1];
        n += 1;
    };
    m.put(u8, c.ACAMERA_CONTROL_AE_AVAILABLE_MODES, modes[0..n]);
    if (id[0] == '0') {
        m.put(u8, c.ACAMERA_CONTROL_AF_AVAILABLE_MODES, &.{ c.ACAMERA_CONTROL_AF_MODE_OFF, c.ACAMERA_CONTROL_AF_MODE_AUTO, c.ACAMERA_CONTROL_AF_MODE_CONTINUOUS_PICTURE });
        m.put(u8, c.ACAMERA_LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION, &.{ 0, 1 });
        m.put(i32, c.ACAMERA_SENSOR_MAX_ANALOG_SENSITIVITY, &.{1600});
    }
    m.put(u8, c.ACAMERA_NOISE_REDUCTION_AVAILABLE_NOISE_REDUCTION_MODES, &.{c.ACAMERA_NOISE_REDUCTION_MODE_OFF});
    m.put(u8, c.ACAMERA_EDGE_AVAILABLE_EDGE_MODES, &.{c.ACAMERA_EDGE_MODE_OFF});
    m.put(u8, c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES, &.{ c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR, c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES_MANUAL_POST_PROCESSING, c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES_RAW });
    m.put(i32, c.ACAMERA_SCALER_AVAILABLE_STREAM_CONFIGURATIONS, &.{ c.AIMAGE_FORMAT_JPEG, 4080, 3072, 0, c.AIMAGE_FORMAT_RAW16, 64, 48, 0 });
    m.put(i32, c.ACAMERA_SENSOR_INFO_SENSITIVITY_RANGE, &.{ 100, 6400 });
    m.put(i64, c.ACAMERA_SENSOR_INFO_EXPOSURE_TIME_RANGE, &.{ 100_000, 32 * std.time.ns_per_s });
    m.put(u8, c.ACAMERA_SENSOR_INFO_COLOR_FILTER_ARRANGEMENT, &.{0});
    m.put(u8, c.ACAMERA_SENSOR_REFERENCE_ILLUMINANT1, &.{21});
    m.put(u8, c.ACAMERA_SENSOR_REFERENCE_ILLUMINANT2, &.{17});
    const transform = diagonal(.{ 50, 100, 65 });
    const forward = diagonal(.{ 96, 100, 82 });
    for ([_]u32{ c.ACAMERA_SENSOR_COLOR_TRANSFORM1, c.ACAMERA_SENSOR_COLOR_TRANSFORM2 }) |tag| m.put(c.ACameraMetadata_rational, tag, &transform);
    for ([_]u32{ c.ACAMERA_SENSOR_FORWARD_MATRIX1, c.ACAMERA_SENSOR_FORWARD_MATRIX2 }) |tag| m.put(c.ACameraMetadata_rational, tag, &forward);
    out.* = make(m);
    return c.ACAMERA_OK;
}

fn diagonal(v: [3]i32) [9]c.ACameraMetadata_rational {
    var m: [9]c.ACameraMetadata_rational = @splat(.{ .numerator = 0, .denominator = 100 });
    for (v, 0..) |x, i| m[i * 4].numerator = x;
    return m;
}

export fn ACameraMetadata_free(m: *anyopaque) void {
    gpa.destroy(cast(Meta, m));
}
export fn ACameraManager_openCamera(_: ?*anyopaque, id: [*:0]const u8, cbs: *const c.ACameraDevice_StateCallbacks, out: *?*anyopaque) c_int {
    device = cbs.*;
    is_front = id[0] == '1';
    out.* = @ptrFromInt(0x2000);
    return c.ACAMERA_OK;
}
export fn ACameraDevice_close(_: ?*anyopaque) c_int {
    dropAll();
    device = null;
    return c.ACAMERA_OK;
}
export fn ACameraDevice_createCaptureRequest(_: ?*anyopaque, _: c_int, out: *?*anyopaque) c_int {
    out.* = make(Request{});
    return c.ACAMERA_OK;
}
export fn ACameraDevice_createCaptureSession(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, out: *?*anyopaque) c_int {
    session = true;
    sensor_at = now + frame_ns;
    out.* = @ptrFromInt(0x3000);
    return c.ACAMERA_OK;
}
export fn ACameraCaptureSession_close(_: ?*anyopaque) void {
    // As on a phone: what is under way goes on until the device closes.
    session = false;
    sensor_on = false;
}
export fn ACameraCaptureSession_stopRepeating(_: ?*anyopaque) c_int {
    repeating = null;
    sensor_on = false;
    return c.ACAMERA_OK;
}
export fn ACameraCaptureSession_setRepeatingRequest(_: ?*anyopaque, cbs: ?*const Callbacks, _: c_int, reqs: [*]const *anyopaque, out: ?*c_int) c_int {
    if (refuse_repeating) return c.ACAMERA_ERROR_CAMERA_DEVICE;
    sequence += 1;
    repeating = .{ .req = cast(Request, reqs[0]).*, .cbs = if (cbs) |x| x.* else null, .seq = sequence };
    sensor_on = true;
    if (out) |o| o.* = sequence;
    return c.ACAMERA_OK;
}
export fn ACameraCaptureSession_capture(_: ?*anyopaque, cbs: ?*const Callbacks, _: c_int, reqs: [*]const *anyopaque, out: ?*c_int) c_int {
    if (refuse_captures > 0) {
        refuse_captures -= 1;
        return c.ACAMERA_ERROR_CAMERA_DEVICE;
    }
    sequence += 1;
    captures.append(gpa, .{ .req = cast(Request, reqs[0]).*, .cbs = if (cbs) |x| x.* else null, .seq = sequence }) catch @panic("out of memory");
    if (out) |o| o.* = sequence;
    return c.ACAMERA_OK;
}

export fn ACaptureSessionOutputContainer_create(out: *?*anyopaque) c_int {
    out.* = make(@as(u32, 0));
    return c.ACAMERA_OK;
}
export fn ACaptureSessionOutputContainer_free(p: *anyopaque) void {
    gpa.destroy(cast(u32, p));
}
export fn ACaptureSessionOutputContainer_add(_: ?*anyopaque, _: ?*anyopaque) c_int {
    return c.ACAMERA_OK;
}
export fn ACaptureSessionOutput_create(_: ?*anyopaque, out: *?*anyopaque) c_int {
    out.* = make(@as(u32, 0));
    return c.ACAMERA_OK;
}
export fn ACaptureSessionOutput_free(p: *anyopaque) void {
    gpa.destroy(cast(u32, p));
}
export fn ACameraOutputTarget_create(of: *anyopaque, out: *?*anyopaque) c_int {
    out.* = make(Target{ .reader = cast(Reader, of) });
    return c.ACAMERA_OK;
}
export fn ACameraOutputTarget_free(p: *anyopaque) void {
    gpa.destroy(cast(Target, p));
}
/// The phone the app knows the low-light profile of.
export fn __system_property_get(_: [*:0]const u8, out: [*]u8) c_int {
    @memcpy(out[0..5], "A142\x00");
    return 4;
}

// ---------------------------------------------------------------------------------------------
// Image readers

const Reader = struct {
    kind: Kind,
    listener: c.AImageReader_ImageListener = undefined,
    waiting: std.ArrayList(*Image) = .empty,

    fn give(r: *Reader, f: *const Flying) void {
        if (r.kind == .preview and r.waiting.items.len == 3) return;
        r.waiting.append(gpa, cast(Image, make(Image{ .ts = @intCast(f.start), .rgb = f.rgb }))) catch @panic("out of memory");
        r.listener.onImageAvailable.?(r.listener.context, @ptrCast(r));
    }
};
const Image = struct { ts: i64, rgb: [3]u8, pixels: [64 * 48 * 2]u8 = @splat(0) };

export fn AImageReader_newWithUsage(_: i32, _: i32, _: i32, _: u64, _: i32, out: *?*anyopaque) c_int {
    out.* = make(Reader{ .kind = .preview });
    return c.AMEDIA_OK;
}
export fn AImageReader_new(_: i32, _: i32, format: i32, _: i32, out: *?*anyopaque) c_int {
    out.* = make(Reader{ .kind = if (format == c.AIMAGE_FORMAT_JPEG) .jpeg else .raw });
    return c.AMEDIA_OK;
}
export fn AImageReader_setImageListener(r: *anyopaque, listener: *const c.AImageReader_ImageListener) c_int {
    cast(Reader, r).listener = listener.*;
    return c.AMEDIA_OK;
}
export fn AImageReader_getWindow(r: *anyopaque, out: *?*anyopaque) c_int {
    out.* = r;
    return c.AMEDIA_OK;
}
export fn AImageReader_delete(p: *anyopaque) void {
    const r = cast(Reader, p);
    for (r.waiting.items) |image| gpa.destroy(image);
    r.waiting.deinit(gpa);
    gpa.destroy(r);
}
export fn AImageReader_acquireNextImage(p: *anyopaque, out: *?*anyopaque) c_int {
    const r = cast(Reader, p);
    if (r.waiting.items.len == 0) return c.AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE;
    out.* = r.waiting.orderedRemove(0);
    return c.AMEDIA_OK;
}
export fn AImageReader_acquireLatestImage(p: *anyopaque, out: *?*anyopaque) c_int {
    const r = cast(Reader, p);
    while (r.waiting.items.len > 1) gpa.destroy(r.waiting.orderedRemove(0));
    return AImageReader_acquireNextImage(p, out);
}
export fn AImage_delete(image: *anyopaque) void {
    gpa.destroy(cast(Image, image));
}
export fn AImage_getTimestamp(image: *const anyopaque, out: *i64) c_int {
    out.* = cast(Image, image).ts;
    return c.AMEDIA_OK;
}
export fn AImage_getPlaneData(image: *const anyopaque, _: c_int, data: *[*]u8, len: *c_int) c_int {
    const i = cast(Image, image);
    data.* = &i.pixels;
    len.* = i.pixels.len;
    return c.AMEDIA_OK;
}
export fn AImage_getPlaneRowStride(_: *const anyopaque, _: c_int, out: *i32) c_int {
    out.* = 128;
    return c.AMEDIA_OK;
}
/// Eight buffers in turn, as a phone reuses them.
var buffers: [8][3]u8 = @splat(@splat(0));
var buffer: usize = 0;
var bound: usize = 0;
export fn AImage_getHardwareBuffer(image: *const anyopaque, out: *?*anyopaque) c_int {
    buffer = (buffer + 1) % buffers.len;
    buffers[buffer] = cast(Image, image).rgb;
    out.* = @ptrFromInt(0x5000 + buffer * 0x100);
    return c.AMEDIA_OK;
}

// ---------------------------------------------------------------------------------------------
// The screen: EGL and OpenGL, remembering only the paper and whether anything was drawn on it

var paper: f32 = 0;
var drawn: u32 = 0;
var offscreen = false;
var names: c.GLuint = 0;
pub const window: *c.ANativeWindow = @ptrFromInt(0x4000);
pub const width = 1084;
pub const height = 2412;

const handle: *anyopaque = @ptrFromInt(0x6000);

export fn eglGetDisplay(_: ?*anyopaque) ?*anyopaque {
    return handle;
}
export fn eglInitialize(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) c_uint {
    return 1;
}
export fn eglChooseConfig(_: ?*anyopaque, _: ?*anyopaque, out: *?*anyopaque, _: c_int, n: *c_int) c_uint {
    out.* = handle;
    n.* = 1;
    return 1;
}
export fn eglCreateContext(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) ?*anyopaque {
    return handle;
}
export fn eglCreateWindowSurface(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) ?*anyopaque {
    return handle;
}
export fn eglMakeCurrent(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) c_uint {
    return 1;
}
export fn eglQuerySurface(_: ?*anyopaque, _: ?*anyopaque, what: c_int, out: *c_int) c_uint {
    out.* = if (what == c.EGL_WIDTH) width else height;
    return 1;
}
export fn eglDestroySurface(_: ?*anyopaque, _: ?*anyopaque) c_uint {
    white = false;
    return 1;
}
export fn eglDestroyContext(_: ?*anyopaque, _: ?*anyopaque) c_uint {
    return 1;
}
export fn eglTerminate(_: ?*anyopaque) c_uint {
    return 1;
}
export fn eglGetNativeClientBufferANDROID(b: ?*anyopaque) ?*anyopaque {
    return b;
}
export fn eglCreateImageKHR(_: ?*anyopaque, _: ?*anyopaque, _: c_uint, client: ?*anyopaque, _: ?*anyopaque) ?*anyopaque {
    return client;
}
export fn eglDestroyImageKHR(_: ?*anyopaque, _: ?*anyopaque) c_uint {
    return 1;
}
export fn eglSwapBuffers(_: ?*anyopaque, _: ?*anyopaque) c_uint {
    const was = white;
    white = paper > 0.5;
    if (white and !was) white_since = now;
    all_white = white and drawn == 0;
    swaps += 1;
    // Drawing is paced by the display.
    pass(now + vsync_ns);
    return 1;
}
/// Nothing but white on the last frame: no controls, no picture.
pub var all_white = false;

export fn ANativeWindow_getWidth(_: ?*anyopaque) i32 {
    return width;
}
export fn ANativeWindow_getHeight(_: ?*anyopaque) i32 {
    return height;
}
export fn glClearColor(r: f32, _: f32, _: f32, _: f32) void {
    paper = r;
}
export fn glClear(_: c_uint) void {
    drawn = 0;
}
export fn glDrawArrays(_: c_uint, _: c_int, _: c_int) void {
    if (!offscreen) drawn += 1;
}
export fn glBindFramebuffer(_: c_uint, id: c_uint) void {
    offscreen = id != 0;
}
export fn glEGLImageTargetTexture2DOES(_: c_uint, image: ?*anyopaque) void {
    bound = (@intFromPtr(image.?) - 0x5000) / 0x100;
}
export fn glReadPixels(_: c_int, _: c_int, w: c_int, h: c_int, _: c_uint, _: c_uint, out: [*]u8) void {
    for (0..@intCast(w * h)) |i| out[i * 4 ..][0..4].* = buffers[bound] ++ .{255};
}
fn name(n: c_int, out: [*]c_uint) callconv(.c) void {
    for (0..@intCast(n)) |i| {
        names += 1;
        out[i] = names;
    }
}
fn yes(_: c_uint, _: c_uint, out: *c_int) callconv(.c) void {
    out.* = 1;
}
fn one() callconv(.c) c_uint {
    return 1;
}
fn nothing() callconv(.c) void {}
fn none() callconv(.c) ?*anyopaque {
    return null;
}
fn unused() callconv(.c) noreturn {
    @panic("an Android function the tests don't expect");
}

comptime {
    for (.{ "glGenBuffers", "glGenTextures", "glGenFramebuffers" }) |n| @export(&name, .{ .name = n });
    for (.{ "glGetShaderiv", "glGetProgramiv" }) |n| @export(&yes, .{ .name = n });
    for (.{ "glCreateShader", "glCreateProgram", "glGetUniformLocation" }) |n| @export(&one, .{ .name = n });
    for (.{
        "glActiveTexture",        "glAttachShader",   "glBindBuffer",        "glBindTexture",             "glBlendFunc",
        "glBufferData",           "glCompileShader",  "glDeleteShader",      "glDeleteTextures",          "glEnable",
        "glFramebufferTexture2D", "glGenerateMipmap", "glGetProgramInfoLog", "glEnableVertexAttribArray", "glGetShaderInfoLog",
        "glLinkProgram",          "glPixelStorei",    "glShaderSource",      "glTexImage2D",              "glTexParameteri",
        "glUniform1f",            "glUniform1i",      "glUniform2f",         "glUniform4f",               "glUseProgram",
        "glVertexAttribPointer",  "glViewport",
    }) |n| @export(&nothing, .{ .name = n });
    // No accelerometer: the phone is held upright.
    @export(&none, .{ .name = "ASensorManager_getInstanceForPackage" });
    for (.{
        "ALooper_forThread",                "ALooper_prepare",                 "ANativeActivity_finish",           "ANativeActivity_setWindowFlags",
        "AConfiguration_delete",            "AConfiguration_fromAssetManager", "AConfiguration_getDensity",        "AConfiguration_new",
        "AImageDecoder_computeSampledSize", "AImageDecoder_createFromBuffer",  "AImageDecoder_createFromFd",       "AImageDecoder_decodeImage",
        "AImageDecoder_delete",             "AImageDecoder_getHeaderInfo",     "AImageDecoder_getMinimumStride",   "AImageDecoderHeaderInfo_getHeight",
        "AImageDecoderHeaderInfo_getWidth", "AImageDecoder_setTargetSize",     "ASensorEventQueue_disableSensor",  "ASensorEventQueue_getEvents",
        "ASensorEventQueue_registerSensor", "ASensorManager_createEventQueue", "ASensorManager_destroyEventQueue", "ASensorManager_getDefaultSensor",
    }) |n| @export(&unused, .{ .name = n });
}

// ---------------------------------------------------------------------------------------------
// Java, as far as the window's brightness needs it

var java: c.struct_JNINativeInterface = std.mem.zeroes(c.struct_JNINativeInterface);
pub var env: c.JNIEnv = &java;
var wishes: f32 = -1;
/// How often the window was told its brightness.
pub var brightness_calls: u32 = 0;

fn fakeId(_: [*c]c.JNIEnv, _: c.jclass, what: [*c]const u8, _: [*c]const u8) callconv(.c) c.jmethodID {
    return @ptrCast(@constCast(what));
}
fn fakeField(_: [*c]c.JNIEnv, _: c.jclass, what: [*c]const u8, _: [*c]const u8) callconv(.c) c.jfieldID {
    std.debug.assert(std.mem.eql(u8, std.mem.span(what), "screenBrightness"));
    return @ptrCast(@constCast(what));
}
fn fakeObject(_: [*c]c.JNIEnv, _: c.jobject, _: c.jmethodID, _: [*c]const c.jvalue) callconv(.c) c.jobject {
    return @ptrCast(handle);
}
fn fakeClass(_: [*c]c.JNIEnv, _: c.jobject) callconv(.c) c.jclass {
    return @ptrCast(handle);
}
fn fakeSet(_: [*c]c.JNIEnv, _: c.jobject, _: c.jfieldID, value: f32) callconv(.c) void {
    wishes = value;
}
/// `Window.setAttributes`: only now does the wish count.
fn fakeVoid(_: [*c]c.JNIEnv, _: c.jobject, method: c.jmethodID, _: [*c]const c.jvalue) callconv(.c) void {
    std.debug.assert(std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(method.?))), "setAttributes"));
    brightness_calls += 1;
    const on = wishes == 1;
    std.debug.assert(on or wishes == -1);
    if (on and !bright) bright_since = now;
    bright = on;
}
fn fakeCheck(_: [*c]c.JNIEnv) callconv(.c) c.jboolean {
    return 0;
}
fn fakePush(_: [*c]c.JNIEnv, _: c.jint) callconv(.c) c.jint {
    return 0;
}
fn fakePop(_: [*c]c.JNIEnv, _: c.jobject) callconv(.c) c.jobject {
    return null;
}

pub fn startJava() void {
    java.GetMethodID = fakeId;
    java.GetFieldID = fakeField;
    java.CallObjectMethodA = fakeObject;
    java.GetObjectClass = fakeClass;
    java.SetFloatField = fakeSet;
    java.CallVoidMethodA = fakeVoid;
    java.ExceptionCheck = fakeCheck;
    java.PushLocalFrame = fakePush;
    java.PopLocalFrame = fakePop;
}

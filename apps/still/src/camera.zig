//! The camera, through Android's native Camera2 API: the main back camera's (or the front
//! one's) live picture goes to an image reader the GPU draws from, photos come as JPEG from a
//! second reader.
//! "No processing": the phone's noise reduction and sharpening are off for photos, and no
//! multi-frame tricks (HDR, night mode) run; what's saved is one exposure.

const std = @import("std");
const c = @import("c");
const log = @import("log.zig");
const store = @import("store.zig");
const sync = @import("sync.zig");
const dng = @import("dng.zig");
const linux = std.os.linux;

/// The live picture: 4:3 like the sensor, a little sharper than the screen (for the loupe).
pub const preview_w = 1920;
pub const preview_h = 1440;
/// Photos: the sensor's whole picture, if the camera says nothing else (12.5 MP on the back
/// camera; four pixels binned into each).
const photo_default = [2]i32{ 4080, 3072 };

/// Where the camera focuses.
pub const Focus = union(enum) {
    /// It keeps the picture sharp by itself, wherever it judges best.
    auto,
    /// Focused once on a point of the picture (0..1 across and down, as on screen), then held.
    point: [2]f32,
    /// Held at a distance, in diopters (1 / metres: 0 is infinity, 20 is 5 cm).
    manual: f32,
};

/// How bright photos come out.
pub const Exposure = union(enum) {
    /// The camera chooses, shifted by this many sixths of a stop.
    auto: i32,
    /// Fixed (the app sets these itself, also for ISO or shutter priority).
    manual: struct { iso: i32, ns: i64 },
};

pub const Controls = struct {
    focus: Focus = .auto,
    /// Exposure held as it is (with focus held at a point: "AE/AF lock").
    lock: bool = false,
    exposure: Exposure = .{ .auto = 0 },
    /// The camera's white balance mode (1 automatic, or a preset).
    awb: u8 = 1,
};

/// The live picture's longest exposure: past this the photo uses what was asked, and the live
/// picture shows the same brightness by raising its ISO instead (so it keeps moving).
const preview_longest_ns: i64 = 66_000_000;
const frame_ns: i64 = 33_333_333;

/// What the camera reports with each live frame (written on its thread, read on the app's).
pub const Status = struct {
    af_state: u8 = 0,
    /// Diopters, as f32 bits.
    focus_bits: u32 = 0,
    iso: i32 = 0,
    exposure_ns: i64 = 0,

    pub fn focus(self: *const Status) f32 {
        return @bitCast(@atomicLoad(u32, &self.focus_bits, .monotonic));
    }

    pub fn afState(self: *const Status) u8 {
        return @atomicLoad(u8, &self.af_state, .monotonic);
    }
};

/// Nearest the lens focuses, in diopters (from the camera; 20 = 5 cm on this phone).
pub var nearest: f32 = 10;
/// The sensor's ISO and exposure limits.
pub var iso_range: [2]i32 = .{ 100, 3200 };
pub var exposure_range: [2]i64 = .{ 100_000, 1_000_000_000 };

const Press = struct {
    at: u64,
    boot_ns: i64,
    wall_ms: i64,
    /// Degrees the photo turns to stand upright.
    upright: i32 = 0,
};

/// A raw photo coming together: its pixels and its capture result arrive separately, matched
/// by the sensor's timestamp.
const RawPart = struct {
    ts: i64,
    press: Press,
    shot: ?dng.Shot = null,
    pixels: ?[]u16 = null,

    fn free(self: RawPart) void {
        if (self.pixels) |p| std.heap.c_allocator.free(p);
        if (self.shot) |s| if (s.shading) |m| std.heap.c_allocator.free(m);
    }
};

pub const Camera = struct {
    manager: ?*c.ACameraManager = null,
    device: ?*c.ACameraDevice = null,
    session: ?*c.ACameraCaptureSession = null,
    preview: ?*c.AImageReader = null,
    jpeg: ?*c.AImageReader = null,
    outputs: ?*c.ACaptureSessionOutputContainer = null,
    preview_out: ?*c.ACaptureSessionOutput = null,
    jpeg_out: ?*c.ACaptureSessionOutput = null,
    preview_target: ?*c.ACameraOutputTarget = null,
    jpeg_target: ?*c.ACameraOutputTarget = null,
    repeating: ?*c.ACaptureRequest = null,
    controls: Controls = .{},
    status: Status = .{},
    /// The sensor's picture area, which focus and metering regions are given in.
    active: [4]i32 = .{ 0, 0, 4080, 3072 },

    /// Rings when a new live frame is ready.
    frames: sync.Bell,
    /// Shutter presses waiting for their photo, oldest first.
    presses: sync.Queue(Press, 8) = .{},
    /// How far the sensor is turned from the phone held upright (degrees, clockwise).
    orientation: i32 = 90,
    /// The selfie camera (else the main back one). Its picture shows mirrored, like a mirror;
    /// photos aren't.
    front: bool = false,
    /// It can focus (the front camera's focus is fixed).
    has_af: bool = true,
    has_ois: bool = true,
    photo_size: [2]i32 = photo_default,
    /// Raw (DNG) photos alongside the JPEGs: asked for, and possible on this camera.
    raw_on: bool = false,
    can_raw: bool = false,
    raw_size: [2]i32 = .{ 0, 0 },
    profile: dng.Profile = .{},
    shading_size: [2]u32 = .{ 0, 0 },
    raw: ?*c.AImageReader = null,
    raw_out: ?*c.ACaptureSessionOutput = null,
    raw_target: ?*c.ACameraOutputTarget = null,
    raw_listener: c.AImageReader_ImageListener = undefined,
    raw_parts: [4]?RawPart = @splat(null),
    raw_mutex: sync.Mutex = .{},

    // What the camera calls back with; they must stay put while it's open.
    device_cb: c.ACameraDevice_StateCallbacks = undefined,
    session_cb: c.ACameraCaptureSession_stateCallbacks = undefined,
    preview_listener: c.AImageReader_ImageListener = undefined,
    jpeg_listener: c.AImageReader_ImageListener = undefined,
    shot_cb: c.ACameraCaptureSession_captureCallbacks = undefined,
    repeat_cb: c.ACameraCaptureSession_captureCallbacks = undefined,

    pub fn init() !Camera {
        return .{ .frames = try sync.Bell.open() };
    }

    pub fn isOpen(self: *const Camera) bool {
        return self.session != null;
    }

    pub fn open(self: *Camera) !void {
        const began = log.now();
        errdefer self.close();
        if (self.manager == null) self.manager = c.ACameraManager_create();
        const id: [*:0]const u8 = if (self.front) "1" else "0";
        self.readCharacteristics(id);

        try media(c.AImageReader_newWithUsage(preview_w, preview_h, c.AIMAGE_FORMAT_PRIVATE, c.AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE, 4, &self.preview));
        self.preview_listener = .{ .context = self, .onImageAvailable = onPreview };
        try media(c.AImageReader_setImageListener(self.preview, &self.preview_listener));
        try media(c.AImageReader_new(self.photo_size[0], self.photo_size[1], c.AIMAGE_FORMAT_JPEG, 3, &self.jpeg));
        self.jpeg_listener = .{ .context = self, .onImageAvailable = onJpeg };
        try media(c.AImageReader_setImageListener(self.jpeg, &self.jpeg_listener));
        var raw_window: ?*c.ANativeWindow = null;
        if (self.raw_on and self.can_raw) {
            try media(c.AImageReader_new(self.raw_size[0], self.raw_size[1], c.AIMAGE_FORMAT_RAW16, 2, &self.raw));
            self.raw_listener = .{ .context = self, .onImageAvailable = onRaw };
            try media(c.AImageReader_setImageListener(self.raw, &self.raw_listener));
            try media(c.AImageReader_getWindow(self.raw, &raw_window));
        }
        var preview_window: ?*c.ANativeWindow = null;
        var jpeg_window: ?*c.ANativeWindow = null;
        try media(c.AImageReader_getWindow(self.preview, &preview_window));
        try media(c.AImageReader_getWindow(self.jpeg, &jpeg_window));

        self.device_cb = .{ .context = self, .onDisconnected = onDisconnected, .onError = onError };
        try camera(c.ACameraManager_openCamera(self.manager, id, &self.device_cb, &self.device));
        const opened = log.now();

        try camera(c.ACaptureSessionOutputContainer_create(&self.outputs));
        try camera(c.ACaptureSessionOutput_create(preview_window, &self.preview_out));
        try camera(c.ACaptureSessionOutput_create(jpeg_window, &self.jpeg_out));
        try camera(c.ACaptureSessionOutputContainer_add(self.outputs, self.preview_out));
        try camera(c.ACaptureSessionOutputContainer_add(self.outputs, self.jpeg_out));
        if (raw_window) |w| {
            try camera(c.ACaptureSessionOutput_create(w, &self.raw_out));
            try camera(c.ACaptureSessionOutputContainer_add(self.outputs, self.raw_out));
            try camera(c.ACameraOutputTarget_create(w, &self.raw_target));
        }
        self.session_cb = .{ .context = self, .onClosed = onSessionClosed, .onReady = onSessionReady, .onActive = onSessionActive };
        try camera(c.ACameraDevice_createCaptureSession(self.device, self.outputs, &self.session_cb, &self.session));

        try camera(c.ACameraOutputTarget_create(preview_window, &self.preview_target));
        try camera(c.ACameraOutputTarget_create(jpeg_window, &self.jpeg_target));

        try camera(c.ACameraDevice_createCaptureRequest(self.device, c.TEMPLATE_PREVIEW, &self.repeating));
        try camera(c.ACaptureRequest_addTarget(self.repeating, self.preview_target));
        if (self.has_ois) try setU8(self.repeating, c.ACAMERA_LENS_OPTICAL_STABILIZATION_MODE, c.ACAMERA_LENS_OPTICAL_STABILIZATION_MODE_ON);

        self.shot_cb = std.mem.zeroes(c.ACameraCaptureSession_captureCallbacks);
        self.shot_cb.context = self;
        self.shot_cb.onCaptureStarted = onShotStarted;
        self.shot_cb.onCaptureFailed = onShotFailed;
        self.shot_cb.onCaptureCompleted = onShotDone;
        self.repeat_cb = std.mem.zeroes(c.ACameraCaptureSession_captureCallbacks);
        self.repeat_cb.context = self;
        self.repeat_cb.onCaptureCompleted = onFrameDone;

        // Focus starts automatic each time the camera opens; exposure unlocked.
        self.controls = .{};
        try self.repeat(self.repeating.?);
        log.info("camera: open in {d:.0} ms (device {d:.0} ms)", .{ log.ms(began, log.now()), log.ms(began, opened) });
    }

    /// Stops the sensor (while the gallery shows), keeping the camera open; `apply` restarts it.
    pub fn pause(self: *Camera) void {
        if (self.session) |s| _ = c.ACameraCaptureSession_stopRepeating(s);
    }

    /// Closes it all. The live frame the GPU holds must be given back first.
    pub fn close(self: *Camera) void {
        if (self.session) |s| {
            _ = c.ACameraCaptureSession_stopRepeating(s);
            c.ACameraCaptureSession_close(s);
            self.session = null;
        }
        if (self.device) |d| {
            _ = c.ACameraDevice_close(d);
            self.device = null;
        }
        if (self.repeating) |r| c.ACaptureRequest_free(r);
        if (self.preview_target) |t| c.ACameraOutputTarget_free(t);
        if (self.jpeg_target) |t| c.ACameraOutputTarget_free(t);
        if (self.preview_out) |o| c.ACaptureSessionOutput_free(o);
        if (self.jpeg_out) |o| c.ACaptureSessionOutput_free(o);
        if (self.outputs) |o| c.ACaptureSessionOutputContainer_free(o);
        if (self.preview) |r| c.AImageReader_delete(r);
        if (self.jpeg) |r| c.AImageReader_delete(r);
        if (self.raw_target) |t| c.ACameraOutputTarget_free(t);
        if (self.raw_out) |o| c.ACaptureSessionOutput_free(o);
        if (self.raw) |r| c.AImageReader_delete(r);
        self.raw_target = null;
        self.raw_out = null;
        self.raw = null;
        self.raw_mutex.lock();
        for (&self.raw_parts) |*part| if (part.*) |p| {
            p.free();
            part.* = null;
        };
        self.raw_mutex.unlock();
        self.repeating = null;
        self.preview_target = null;
        self.jpeg_target = null;
        self.preview_out = null;
        self.jpeg_out = null;
        self.outputs = null;
        self.preview = null;
        self.jpeg = null;
    }

    /// The newest live frame, if one came since the last call. The caller deletes it.
    pub fn latest(self: *Camera) ?*c.AImage {
        const reader = self.preview orelse return null;
        var image: ?*c.AImage = null;
        if (c.AImageReader_acquireLatestImage(reader, &image) != c.AMEDIA_OK) return null;
        return image;
    }

    pub const Trigger = enum { none, start, cancel };

    /// Focus and exposure from now on; `trigger` starts a one-off autofocus (at a point) or
    /// stops one.
    pub fn apply(self: *Camera, controls: Controls, trigger: Trigger) void {
        self.controls = controls;
        const req = self.repeating orelse return;
        self.repeat(req) catch return;
        if (trigger == .none or !self.has_af) return;
        const once = c.ACaptureRequest_copy(req) orelse return;
        defer c.ACaptureRequest_free(once);
        setU8(once, c.ACAMERA_CONTROL_AF_TRIGGER, if (trigger == .start) c.ACAMERA_CONTROL_AF_TRIGGER_START else c.ACAMERA_CONTROL_AF_TRIGGER_CANCEL) catch return;
        var reqs = [1]?*c.ACaptureRequest{once};
        _ = c.ACameraCaptureSession_capture(self.session, null, 1, &reqs, null);
    }

    /// Puts the controls into `req` and makes it the live picture's request.
    fn repeat(self: *Camera, req: *c.ACaptureRequest) !void {
        const none = [5]i32{ 0, 0, 0, 0, 0 };
        if (!self.has_af) {
            // Fixed focus: a tap still sets where exposure is measured.
            try setU8(req, c.ACAMERA_CONTROL_AF_MODE, c.ACAMERA_CONTROL_AF_MODE_OFF);
            const region = switch (self.controls.focus) {
                .point => |p| self.regionAt(p),
                else => none,
            };
            try setI32s(req, c.ACAMERA_CONTROL_AE_REGIONS, &region);
        } else switch (self.controls.focus) {
            .auto => {
                try setU8(req, c.ACAMERA_CONTROL_AF_MODE, c.ACAMERA_CONTROL_AF_MODE_CONTINUOUS_PICTURE);
                try setI32s(req, c.ACAMERA_CONTROL_AF_REGIONS, &none);
                try setI32s(req, c.ACAMERA_CONTROL_AE_REGIONS, &none);
            },
            .point => |p| {
                const region = self.regionAt(p);
                try setU8(req, c.ACAMERA_CONTROL_AF_MODE, c.ACAMERA_CONTROL_AF_MODE_AUTO);
                try setI32s(req, c.ACAMERA_CONTROL_AF_REGIONS, &region);
                try setI32s(req, c.ACAMERA_CONTROL_AE_REGIONS, &region);
            },
            .manual => |diopters| {
                try setU8(req, c.ACAMERA_CONTROL_AF_MODE, c.ACAMERA_CONTROL_AF_MODE_OFF);
                const v = [1]f32{diopters};
                try camera(c.ACaptureRequest_setEntry_float(req, c.ACAMERA_LENS_FOCUS_DISTANCE, 1, &v));
            },
        }
        try setU8(req, c.ACAMERA_CONTROL_AE_LOCK, if (self.controls.lock) c.ACAMERA_CONTROL_AE_LOCK_ON else c.ACAMERA_CONTROL_AE_LOCK_OFF);
        switch (self.controls.exposure) {
            .auto => |steps| {
                try setU8(req, c.ACAMERA_CONTROL_AE_MODE, c.ACAMERA_CONTROL_AE_MODE_ON);
                try setI32(req, c.ACAMERA_CONTROL_AE_EXPOSURE_COMPENSATION, steps);
            },
            .manual => |m| {
                try setU8(req, c.ACAMERA_CONTROL_AE_MODE, c.ACAMERA_CONTROL_AE_MODE_OFF);
                const ns = @min(m.ns, preview_longest_ns);
                const iso: i64 = @divTrunc(@as(i64, m.iso) * m.ns, ns);
                try setI64(req, c.ACAMERA_SENSOR_EXPOSURE_TIME, ns);
                try setI32(req, c.ACAMERA_SENSOR_SENSITIVITY, @intCast(std.math.clamp(iso, iso_range[0], iso_range[1])));
                try setI64(req, c.ACAMERA_SENSOR_FRAME_DURATION, @max(ns, frame_ns));
            },
        }
        try setU8Raw(req, c.ACAMERA_CONTROL_AWB_MODE, self.controls.awb);
        var reqs = [1]?*c.ACaptureRequest{req};
        try camera(c.ACameraCaptureSession_setRepeatingRequest(self.session, &self.repeat_cb, 1, &reqs, null));
    }

    /// A metering region around a point of the picture as on screen, in sensor coordinates.
    fn regionAt(self: *const Camera, at: [2]f32) [5]i32 {
        const p: [2]f32 = if (self.front) .{ 1 - at[0], at[1] } else at;
        const uv: [2]f32 = switch (@divFloor(@mod(self.orientation, 360), 90)) {
            1 => .{ p[1], 1 - p[0] },
            2 => .{ 1 - p[0], 1 - p[1] },
            3 => .{ 1 - p[1], p[0] },
            else => p,
        };
        const x0: f32 = @floatFromInt(self.active[0]);
        const y0: f32 = @floatFromInt(self.active[1]);
        const w: f32 = @floatFromInt(self.active[2]);
        const h: f32 = @floatFromInt(self.active[3]);
        const half = @min(w, h) * 0.08;
        const cx = x0 + std.math.clamp(uv[0], 0, 1) * w;
        const cy = y0 + std.math.clamp(uv[1], 0, 1) * h;
        return .{
            @intFromFloat(@max(x0, cx - half)),
            @intFromFloat(@max(y0, cy - half)),
            @intFromFloat(@min(x0 + w - 1, cx + half)),
            @intFromFloat(@min(y0 + h - 1, cy + half)),
            1000,
        };
    }

    /// Takes a photo, `turn` degrees clockwise being how the phone is held (0 upright). False if
    /// the camera isn't ready. It's the live picture's request (so focus and exposure are just
    /// as they look) sent to the photo output, with the phone's processing off.
    pub fn shoot(self: *Camera, turn: i32) bool {
        const session = self.session orelse return false;
        const shot = c.ACaptureRequest_copy(self.repeating orelse return false) orelse return false;
        defer c.ACaptureRequest_free(shot);
        // The front camera faces the other way, so turning the phone turns its picture back.
        const upright = if (self.front) @mod(self.orientation - turn, 360) else @mod(self.orientation + turn, 360);
        stillSettings(shot, self.preview_target, self.jpeg_target, upright) catch return false;
        if (self.raw_target) |t| {
            camera(c.ACaptureRequest_addTarget(shot, t)) catch return false;
            // For the DNG: the lens's shading, so raw editors can even out the corners.
            setU8(shot, c.ACAMERA_STATISTICS_LENS_SHADING_MAP_MODE, c.ACAMERA_STATISTICS_LENS_SHADING_MAP_MODE_ON) catch {};
        }
        // The exposure asked for, even where the live picture shortened it.
        switch (self.controls.exposure) {
            .manual => |m| {
                setI64(shot, c.ACAMERA_SENSOR_EXPOSURE_TIME, m.ns) catch return false;
                setI32(shot, c.ACAMERA_SENSOR_SENSITIVITY, m.iso) catch return false;
                setI64(shot, c.ACAMERA_SENSOR_FRAME_DURATION, @max(m.ns, frame_ns)) catch return false;
            },
            .auto => {},
        }
        if (!self.presses.push(.{ .at = log.now(), .boot_ns = bootNs(), .wall_ms = store.wallMs(), .upright = upright })) return false;
        var reqs = [1]?*c.ACaptureRequest{shot};
        var seq: c_int = 0;
        if (c.ACameraCaptureSession_capture(session, &self.shot_cb, 1, &reqs, &seq) != c.ACAMERA_OK) {
            _ = self.presses.pop();
            return false;
        }
        return true;
    }

    fn readCharacteristics(self: *Camera, id: [*:0]const u8) void {
        var chars: ?*c.ACameraMetadata = null;
        if (c.ACameraManager_getCameraCharacteristics(self.manager, id, &chars) != c.ACAMERA_OK) return;
        defer c.ACameraMetadata_free(chars);
        var entry: c.ACameraMetadata_const_entry = undefined;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_ORIENTATION, &entry) == c.ACAMERA_OK and entry.count > 0)
            self.orientation = entry.data.i32[0];
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_INFO_ACTIVE_ARRAY_SIZE, &entry) == c.ACAMERA_OK and entry.count >= 4)
            self.active = entry.data.i32[0..4].*;
        self.has_af = false;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_CONTROL_AF_AVAILABLE_MODES, &entry) == c.ACAMERA_OK)
            for (entry.data.u8[0..entry.count]) |m| if (m == c.ACAMERA_CONTROL_AF_MODE_AUTO) {
                self.has_af = true;
            };
        self.has_ois = false;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION, &entry) == c.ACAMERA_OK)
            for (entry.data.u8[0..entry.count]) |m| if (m == c.ACAMERA_LENS_OPTICAL_STABILIZATION_MODE_ON) {
                self.has_ois = true;
            };
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_LENS_INFO_MINIMUM_FOCUS_DISTANCE, &entry) == c.ACAMERA_OK and entry.count > 0 and entry.data.f[0] > 0)
            nearest = entry.data.f[0];
        // The biggest 4:3 JPEG it makes.
        self.photo_size = photo_default;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SCALER_AVAILABLE_STREAM_CONFIGURATIONS, &entry) == c.ACAMERA_OK) {
            var best: [2]i32 = .{ 0, 0 };
            var i: usize = 0;
            while (i + 4 <= entry.count) : (i += 4) {
                const cfg = entry.data.i32[i .. i + 4];
                if (cfg[0] != c.AIMAGE_FORMAT_JPEG or cfg[3] != c.ACAMERA_SCALER_AVAILABLE_STREAM_CONFIGURATIONS_OUTPUT) continue;
                if (cfg[1] * 3 != cfg[2] * 4) continue;
                if (@as(i64, cfg[1]) * cfg[2] > @as(i64, best[0]) * best[1]) best = .{ cfg[1], cfg[2] };
            }
            if (best[0] > 0) self.photo_size = best;
        }
        log.info("camera {s}: {d}x{d} photos, sensor at {d}°, autofocus {}, OIS {}", .{ id, self.photo_size[0], self.photo_size[1], self.orientation, self.has_af, self.has_ois });
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_INFO_SENSITIVITY_RANGE, &entry) == c.ACAMERA_OK and entry.count >= 2)
            iso_range = entry.data.i32[0..2].*;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_INFO_EXPOSURE_TIME_RANGE, &entry) == c.ACAMERA_OK and entry.count >= 2)
            exposure_range = entry.data.i64[0..2].*;
        readRawOf(self, chars);
    }
};

/// What a DNG needs to know about the camera, and whether it makes raw photos at all.
fn readRawOf(self: *Camera, chars: ?*c.ACameraMetadata) void {
    var entry: c.ACameraMetadata_const_entry = undefined;
    self.can_raw = false;
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES, &entry) == c.ACAMERA_OK)
        for (entry.data.u8[0..entry.count]) |cap| if (cap == c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES_RAW) {
            self.can_raw = true;
        };
    self.raw_size = .{ 0, 0 };
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SCALER_AVAILABLE_STREAM_CONFIGURATIONS, &entry) == c.ACAMERA_OK) {
        var i: usize = 0;
        while (i + 4 <= entry.count) : (i += 4) {
            const cfg = entry.data.i32[i .. i + 4];
            if (cfg[0] != c.AIMAGE_FORMAT_RAW16 or cfg[3] != c.ACAMERA_SCALER_AVAILABLE_STREAM_CONFIGURATIONS_OUTPUT) continue;
            if (@as(i64, cfg[1]) * cfg[2] > @as(i64, self.raw_size[0]) * self.raw_size[1]) self.raw_size = .{ cfg[1], cfg[2] };
        }
    }
    if (self.raw_size[0] == 0) self.can_raw = false;
    var p: dng.Profile = .{};
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_INFO_COLOR_FILTER_ARRANGEMENT, &entry) == c.ACAMERA_OK and entry.count > 0) {
        p.cfa = switch (entry.data.u8[0]) {
            0 => .{ 0, 1, 1, 2 }, // RGGB
            1 => .{ 1, 0, 2, 1 }, // GRBG
            2 => .{ 1, 2, 0, 1 }, // GBRG
            3 => .{ 2, 1, 1, 0 }, // BGGR
            else => blk: {
                self.can_raw = false; // not a Bayer sensor
                break :blk p.cfa;
            },
        };
    }
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_INFO_WHITE_LEVEL, &entry) == c.ACAMERA_OK and entry.count > 0)
        p.white = @intCast(entry.data.i32[0]);
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_BLACK_LEVEL_PATTERN, &entry) == c.ACAMERA_OK and entry.count >= 4)
        for (0..4) |i| {
            p.black[i] = @intCast(entry.data.i32[i]);
        };
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_REFERENCE_ILLUMINANT1, &entry) == c.ACAMERA_OK and entry.count > 0)
        p.illuminant[0] = entry.data.u8[0];
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_REFERENCE_ILLUMINANT2, &entry) == c.ACAMERA_OK and entry.count > 0)
        p.illuminant[1] = entry.data.u8[0];
    const matrices = [_]struct { tag: u32, out: *[9][2]i32 }{
        .{ .tag = c.ACAMERA_SENSOR_COLOR_TRANSFORM1, .out = &p.color[0] },
        .{ .tag = c.ACAMERA_SENSOR_COLOR_TRANSFORM2, .out = &p.color[1] },
        .{ .tag = c.ACAMERA_SENSOR_FORWARD_MATRIX1, .out = &p.forward[0] },
        .{ .tag = c.ACAMERA_SENSOR_FORWARD_MATRIX2, .out = &p.forward[1] },
        .{ .tag = c.ACAMERA_SENSOR_CALIBRATION_TRANSFORM1, .out = &p.calibration[0] },
        .{ .tag = c.ACAMERA_SENSOR_CALIBRATION_TRANSFORM2, .out = &p.calibration[1] },
    };
    var found: usize = 0;
    for (matrices, 0..) |m, mi| {
        if (c.ACameraMetadata_getConstEntry(chars, m.tag, &entry) != c.ACAMERA_OK or entry.count < 9) {
            if (mi < 2) self.can_raw = false; // no colour calibration: a DNG couldn't be developed
            continue;
        }
        for (0..9) |i| m.out[i] = .{ entry.data.r[i].numerator, entry.data.r[i].denominator };
        if (mi == 2 or mi == 3) found += 1;
    }
    p.has_forward = found == 2;
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_LENS_INFO_AVAILABLE_APERTURES, &entry) == c.ACAMERA_OK and entry.count > 0)
        p.aperture = entry.data.f[0];
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_LENS_INFO_AVAILABLE_FOCAL_LENGTHS, &entry) == c.ACAMERA_OK and entry.count > 0)
        p.focal_mm = entry.data.f[0];
    self.shading_size = .{ 0, 0 };
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_LENS_INFO_SHADING_MAP_SIZE, &entry) == c.ACAMERA_OK and entry.count >= 2)
        self.shading_size = .{ @intCast(entry.data.i32[0]), @intCast(entry.data.i32[1]) };
    self.profile = p;
}

fn media(status: c.media_status_t) !void {
    if (status != c.AMEDIA_OK) {
        log.err("camera: image reader error {d}", .{status});
        return error.Media;
    }
}

fn camera(status: c.camera_status_t) !void {
    if (status != c.ACAMERA_OK) {
        log.err("camera: error {d}", .{status});
        return error.Camera;
    }
}

fn stillSettings(shot: *c.ACaptureRequest, preview: ?*c.ACameraOutputTarget, jpeg: ?*c.ACameraOutputTarget, orientation: i32) !void {
    try camera(c.ACaptureRequest_removeTarget(shot, preview));
    try camera(c.ACaptureRequest_addTarget(shot, jpeg));
    try setU8(shot, c.ACAMERA_CONTROL_CAPTURE_INTENT, c.ACAMERA_CONTROL_CAPTURE_INTENT_STILL_CAPTURE);
    try setU8(shot, c.ACAMERA_NOISE_REDUCTION_MODE, c.ACAMERA_NOISE_REDUCTION_MODE_OFF);
    try setU8(shot, c.ACAMERA_EDGE_MODE, c.ACAMERA_EDGE_MODE_OFF);
    try setU8Raw(shot, c.ACAMERA_JPEG_QUALITY, 95);
    // Turns the photo's pixels, so it stands upright everywhere (EXIF rotation isn't always read).
    try setI32(shot, c.ACAMERA_JPEG_ORIENTATION, orientation);
}

fn setI64(req: ?*c.ACaptureRequest, tag: anytype, value: i64) !void {
    const v = [1]i64{value};
    try camera(c.ACaptureRequest_setEntry_i64(req, @intCast(tag), 1, &v));
}

fn setI32s(req: ?*c.ACaptureRequest, tag: anytype, values: []const i32) !void {
    try camera(c.ACaptureRequest_setEntry_i32(req, @intCast(tag), @intCast(values.len), values.ptr));
}

fn setU8Raw(req: ?*c.ACaptureRequest, tag: anytype, value: u8) !void {
    const v = [1]u8{value};
    try camera(c.ACaptureRequest_setEntry_u8(req, @intCast(tag), 1, &v));
}

fn setU8(req: ?*c.ACaptureRequest, tag: anytype, value: anytype) !void {
    try setU8Raw(req, tag, @intCast(value));
}

fn setI32(req: ?*c.ACaptureRequest, tag: anytype, value: i32) !void {
    const v = [1]i32{value};
    try camera(c.ACaptureRequest_setEntry_i32(req, @intCast(tag), 1, &v));
}

/// CLOCK_BOOTTIME, the clock the camera stamps frames with.
fn bootNs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.BOOTTIME, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + @as(i64, ts.nsec);
}

fn self_of(context: ?*anyopaque) *Camera {
    return @ptrCast(@alignCast(context.?));
}

// The callbacks below run on the camera's own threads.

fn onPreview(context: ?*anyopaque, reader: ?*c.AImageReader) callconv(.c) void {
    _ = reader;
    self_of(context).frames.ring();
}

fn onFrameDone(context: ?*anyopaque, session: ?*c.ACameraCaptureSession, request: ?*c.ACaptureRequest, result: ?*const c.ACameraMetadata) callconv(.c) void {
    _ = session;
    _ = request;
    const status = &self_of(context).status;
    var entry: c.ACameraMetadata_const_entry = undefined;
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_CONTROL_AF_STATE, &entry) == c.ACAMERA_OK and entry.count > 0)
        @atomicStore(u8, &status.af_state, entry.data.u8[0], .monotonic);
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_LENS_FOCUS_DISTANCE, &entry) == c.ACAMERA_OK and entry.count > 0)
        @atomicStore(u32, &status.focus_bits, @bitCast(entry.data.f[0]), .monotonic);
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_SENSITIVITY, &entry) == c.ACAMERA_OK and entry.count > 0)
        @atomicStore(i32, &status.iso, entry.data.i32[0], .monotonic);
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_EXPOSURE_TIME, &entry) == c.ACAMERA_OK and entry.count > 0)
        @atomicStore(i64, &status.exposure_ns, entry.data.i64[0], .monotonic);
}

fn onJpeg(context: ?*anyopaque, reader: ?*c.AImageReader) callconv(.c) void {
    const self = self_of(context);
    var image: ?*c.AImage = null;
    if (c.AImageReader_acquireNextImage(reader, &image) != c.AMEDIA_OK) return;
    defer c.AImage_delete(image);
    var data: [*c]u8 = null;
    var len: c_int = 0;
    if (c.AImage_getPlaneData(image, 0, &data, &len) != c.AMEDIA_OK or data == null or len <= 0) return;
    const press = self.presses.pop() orelse Press{ .at = log.now(), .boot_ns = bootNs(), .wall_ms = store.wallMs() };
    const jpeg = std.heap.c_allocator.alloc(u8, @intCast(len)) catch return;
    @memcpy(jpeg, data[0..@intCast(len)]);
    log.info("camera: photo ready {d:.0} ms after the press ({d} KB)", .{ log.ms(press.at, log.now()), jpeg.len / 1024 });
    if (!store.save(.{ .jpeg = jpeg, .pressed = press.at, .wall_ms = press.wall_ms })) {
        log.err("camera: the saver can't take the photo", .{});
        std.heap.c_allocator.free(jpeg);
    }
}

fn onShotStarted(context: ?*anyopaque, session: ?*c.ACameraCaptureSession, request: ?*const c.ACaptureRequest, timestamp: i64) callconv(.c) void {
    _ = session;
    _ = request;
    const self = self_of(context);
    // The exposure began this long after the press (the press is the queue's oldest).
    self.presses.mutex.lock();
    const oldest = if (self.presses.len > 0) self.presses.items[self.presses.head] else null;
    self.presses.mutex.unlock();
    if (oldest) |p| log.info("camera: exposure started {d:.0} ms after the press", .{@as(f64, @floatFromInt(timestamp - p.boot_ns)) / std.time.ns_per_ms});
    if (self.raw_target != null) {
        const press = oldest orelse Press{ .at = log.now(), .boot_ns = bootNs(), .wall_ms = store.wallMs() };
        self.raw_mutex.lock();
        defer self.raw_mutex.unlock();
        _ = rawPart(self, timestamp, press);
    }
}

/// The raw part for a shot (under raw_mutex): found by timestamp, or made.
fn rawPart(self: *Camera, ts: i64, press: ?Press) ?*RawPart {
    for (&self.raw_parts) |*part| if (part.*) |*p| if (p.ts == ts) return p;
    const pr = press orelse return null;
    // A free slot, or the oldest (a shot that never finished) given up.
    var slot: *?RawPart = &self.raw_parts[0];
    for (&self.raw_parts) |*part| {
        if (part.* == null) {
            slot = part;
            break;
        }
        if (part.*.?.ts < slot.*.?.ts) slot = part;
    }
    if (slot.*) |old| {
        log.warn("camera: a raw photo never completed", .{});
        old.free();
    }
    slot.* = .{ .ts = ts, .press = pr };
    return &slot.*.?;
}

/// Hands a raw photo to the saver once both halves are in (under raw_mutex).
fn rawDone(self: *Camera, part: *RawPart) void {
    const pixels = part.pixels orelse return;
    const shot = part.shot orelse return;
    const p = part.*;
    for (&self.raw_parts) |*slot| if (slot.*) |*s| if (s == part) {
        slot.* = null;
    };
    const ok = store.saveRaw(.{
        .pixels = pixels,
        .w = @intCast(self.raw_size[0]),
        .h = @intCast(self.raw_size[1]),
        .shot = shot,
        .profile = self.profile,
        .wall_ms = p.press.wall_ms,
        .upright = p.press.upright,
        .pressed = p.press.at,
    });
    if (!ok) {
        log.err("camera: the saver can't take the raw photo", .{});
        p.free();
    }
}

fn onRaw(context: ?*anyopaque, reader: ?*c.AImageReader) callconv(.c) void {
    const self = self_of(context);
    var image: ?*c.AImage = null;
    if (c.AImageReader_acquireNextImage(reader, &image) != c.AMEDIA_OK) return;
    defer c.AImage_delete(image);
    var ts: i64 = 0;
    _ = c.AImage_getTimestamp(image, &ts);
    var data: [*c]u8 = null;
    var len: c_int = 0;
    var stride: i32 = 0;
    if (c.AImage_getPlaneData(image, 0, &data, &len) != c.AMEDIA_OK or data == null) return;
    if (c.AImage_getPlaneRowStride(image, 0, &stride) != c.AMEDIA_OK) return;
    const w: usize = @intCast(self.raw_size[0]);
    const h: usize = @intCast(self.raw_size[1]);
    if (stride < w * 2 or @as(usize, @intCast(len)) < (h - 1) * @as(usize, @intCast(stride)) + w * 2) return;
    const pixels = std.heap.c_allocator.alloc(u16, w * h) catch return;
    const dst = std.mem.sliceAsBytes(pixels);
    for (0..h) |y| @memcpy(dst[y * w * 2 ..][0 .. w * 2], data[y * @as(usize, @intCast(stride)) ..][0 .. w * 2]);
    self.raw_mutex.lock();
    defer self.raw_mutex.unlock();
    const part = rawPart(self, ts, Press{ .at = log.now(), .boot_ns = bootNs(), .wall_ms = store.wallMs() }) orelse {
        std.heap.c_allocator.free(pixels);
        return;
    };
    part.pixels = pixels;
    rawDone(self, part);
}

fn onShotDone(context: ?*anyopaque, session: ?*c.ACameraCaptureSession, request: ?*c.ACaptureRequest, result: ?*const c.ACameraMetadata) callconv(.c) void {
    _ = session;
    _ = request;
    const self = self_of(context);
    if (self.raw_target == null) return;
    var entry: c.ACameraMetadata_const_entry = undefined;
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_TIMESTAMP, &entry) != c.ACAMERA_OK or entry.count == 0) return;
    const ts = entry.data.i64[0];
    var shot: dng.Shot = .{ .shading_size = self.shading_size };
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_NEUTRAL_COLOR_POINT, &entry) == c.ACAMERA_OK and entry.count >= 3)
        for (0..3) |i| {
            shot.neutral[i] = .{ entry.data.r[i].numerator, entry.data.r[i].denominator };
        };
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_DYNAMIC_BLACK_LEVEL, &entry) == c.ACAMERA_OK and entry.count >= 4)
        shot.black = entry.data.f[0..4].*;
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_DYNAMIC_WHITE_LEVEL, &entry) == c.ACAMERA_OK and entry.count > 0 and entry.data.i32[0] > 0)
        shot.white = @intCast(entry.data.i32[0]);
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_EXPOSURE_TIME, &entry) == c.ACAMERA_OK and entry.count > 0)
        shot.exposure_ns = entry.data.i64[0];
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_SENSITIVITY, &entry) == c.ACAMERA_OK and entry.count > 0)
        shot.iso = entry.data.i32[0];
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_NOISE_PROFILE, &entry) == c.ACAMERA_OK and entry.count >= 8) {
        var noise: [4][2]f64 = undefined;
        for (0..4) |i| noise[i] = .{ entry.data.d[i * 2], entry.data.d[i * 2 + 1] };
        shot.noise = noise;
    }
    const cells = self.shading_size[0] * self.shading_size[1] * 4;
    if (cells > 0 and c.ACameraMetadata_getConstEntry(result, c.ACAMERA_STATISTICS_LENS_SHADING_MAP, &entry) == c.ACAMERA_OK and entry.count >= cells) {
        if (std.heap.c_allocator.dupe(f32, entry.data.f[0..cells])) |map| shot.shading = map else |_| {}
    }
    self.raw_mutex.lock();
    defer self.raw_mutex.unlock();
    const part = rawPart(self, ts, Press{ .at = log.now(), .boot_ns = bootNs(), .wall_ms = store.wallMs() }) orelse {
        if (shot.shading) |m| std.heap.c_allocator.free(m);
        return;
    };
    part.shot = shot;
    rawDone(self, part);
}

fn onShotFailed(context: ?*anyopaque, session: ?*c.ACameraCaptureSession, request: ?*c.ACaptureRequest, failure: ?*c.ACameraCaptureFailure) callconv(.c) void {
    _ = session;
    _ = request;
    _ = failure;
    _ = self_of(context).presses.pop();
    log.err("camera: a photo failed", .{});
}

fn onDisconnected(context: ?*anyopaque, device: ?*c.ACameraDevice) callconv(.c) void {
    _ = context;
    _ = device;
    log.warn("camera: disconnected (another app took it?)", .{});
}

fn onError(context: ?*anyopaque, device: ?*c.ACameraDevice, err: c_int) callconv(.c) void {
    _ = context;
    _ = device;
    log.err("camera: device error {d}", .{err});
}

fn onSessionClosed(context: ?*anyopaque, session: ?*c.ACameraCaptureSession) callconv(.c) void {
    _ = context;
    _ = session;
}

fn onSessionReady(context: ?*anyopaque, session: ?*c.ACameraCaptureSession) callconv(.c) void {
    _ = context;
    _ = session;
}

fn onSessionActive(context: ?*anyopaque, session: ?*c.ACameraCaptureSession) callconv(.c) void {
    _ = context;
    _ = session;
}

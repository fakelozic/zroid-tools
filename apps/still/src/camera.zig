//! The camera, through Android's native Camera2 API: the main back camera's (or the front
//! one's) live picture goes to an image reader the GPU draws from, photos come as JPEG from a
//! second reader.
//! "No processing": the phone's noise reduction, sharpening, effects, and multi-frame tricks
//! (HDR, night mode, ZSL) are off on both the live picture and photos; what's saved is one
//! exposure, using factory sensor colour calibration when the camera provides it.

const std = @import("std");
const low_light = @import("low_light.zig");
const light = @import("light.zig");
const c = @import("c");
const log = @import("log.zig");
const store = @import("store.zig");
const sync = @import("zui").os.sync;
const dng = @import("dng.zig");
const exif = @import("exif.zig");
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
    /// Fallback Android AWB mode (used only when the camera lacks factory ForwardMatrix + TRANSFORM_MATRIX).
    awb: u8 = 1,
    /// Active RGB gains [R, B] (G = 1) when factory true-color mode is active (0 = default 4200K).
    wb_gains: [2]f32 = .{ 0, 0 },
    /// What the lamp does (light.zig decides).
    light: light.Request = .none,
};

/// How the lamp goes with one photo.
pub const Fire = enum {
    /// As the live picture has it: dark, or the torch on.
    none,
    /// The end of a flash run: the camera fires as it metered.
    metered,
    /// At its fixed power, with the exposure set by hand.
    single,
};

/// Light for a photo that waits for it, as the camera reports it (read on the app's thread).
pub const LightEvent = union(enum) {
    frame: light.Shot.Frame,
    /// A capture sequence ended.
    ended: i32,
};

comptime {
    // light.zig is tested on the PC, without the NDK: its states must be the NDK's.
    for (.{
        .{ light.Ae.searching, c.ACAMERA_CONTROL_AE_STATE_SEARCHING },
        .{ light.Ae.converged, c.ACAMERA_CONTROL_AE_STATE_CONVERGED },
        .{ light.Ae.locked, c.ACAMERA_CONTROL_AE_STATE_LOCKED },
        .{ light.Ae.flash_required, c.ACAMERA_CONTROL_AE_STATE_FLASH_REQUIRED },
        .{ light.Ae.precapture, c.ACAMERA_CONTROL_AE_STATE_PRECAPTURE },
        .{ light.Af.passive_scan, c.ACAMERA_CONTROL_AF_STATE_PASSIVE_SCAN },
        .{ light.Af.active_scan, c.ACAMERA_CONTROL_AF_STATE_ACTIVE_SCAN },
        .{ light.Af.focused_locked, c.ACAMERA_CONTROL_AF_STATE_FOCUSED_LOCKED },
        .{ light.Af.not_focused_locked, c.ACAMERA_CONTROL_AF_STATE_NOT_FOCUSED_LOCKED },
    }) |pair| std.debug.assert(pair[0] == pair[1]);
}

/// The live picture's longest exposure: past this the photo uses what was asked, and the live
/// picture shows the same brightness by raising its ISO instead (so it keeps moving).
const preview_longest_ns: i64 = 66_000_000;
const frame_ns: i64 = 33_333_333;

/// What the camera reports with each live frame (written on its thread, read on the app's).
pub const Status = struct {
    af_state: u8 = 0,
    /// ACAMERA_CONTROL_AE_STATE of the newest live frame.
    ae_state: u8 = 0,
    /// Diopters, as f32 bits.
    focus_bits: u32 = 0,
    iso: i32 = 0,
    exposure_ns: i64 = 0,
    /// ISO and shutter from the same converged, focused capture result.
    alternative: u64 = 0,
    /// Under automatic flash: 0 not judged yet, 1 bright enough, 2 too dark without the flash.
    darkness: u8 = 0,

    pub fn dark(self: *const Status) ?bool {
        return switch (@atomicLoad(u8, &self.darkness, .monotonic)) {
            1 => false,
            2 => true,
            else => null,
        };
    }

    pub fn alternativeExposure(self: *const Status) ?low_light.Exposure {
        const e: low_light.Exposure = @bitCast(@atomicLoad(u64, &self.alternative, .acquire));
        return if (e.iso == 0) null else e;
    }

    pub fn focus(self: *const Status) f32 {
        return @bitCast(@atomicLoad(u32, &self.focus_bits, .monotonic));
    }

    pub fn afState(self: *const Status) u8 {
        return @atomicLoad(u8, &self.af_state, .monotonic);
    }

    /// The camera's own auto exposure is still moving (after a tap or an EV change), so a
    /// measurement now would read a frame on its way somewhere else.
    pub fn aeSettling(self: *const Status) bool {
        const s = @atomicLoad(u8, &self.ae_state, .monotonic);
        return s == c.ACAMERA_CONTROL_AE_STATE_SEARCHING or s == c.ACAMERA_CONTROL_AE_STATE_PRECAPTURE;
    }
};

/// Nearest the lens focuses, in diopters (from the camera; 20 = 5 cm on this phone).
pub var nearest: f32 = 10;
/// The sensor's ISO, exposure, and EV compensation limits (for the open camera).
pub var iso_range: [2]i32 = .{ 100, 3200 };
pub var exposure_range: [2]i64 = .{ 100_000, 1_000_000_000 };
pub var ev_comp_range: [2]i32 = .{ -24, 24 };
pub var ev_step: f32 = 1.0 / 6.0;
pub var ev_range: [2]f32 = .{ -4, 4 };
/// Whether the open camera supports calibrated Kelvin / colour-matrix control.
pub var true_color: bool = false;

pub fn evSteps(ev: f32) i32 {
    if (ev_step < 1e-4) return 0;
    const lo: f32 = @floatFromInt(ev_comp_range[0]);
    const hi: f32 = @floatFromInt(ev_comp_range[1]);
    return @intFromFloat(std.math.clamp(@round(ev / ev_step), lo, hi));
}

extern "c" fn __system_property_get(name: [*:0]const u8, value: [*]u8) c_int;

fn isNothing2a() bool {
    var buf: [96]u8 = undefined;
    const n = __system_property_get("ro.product.model", &buf);
    return n > 0 and std.mem.eql(u8, buf[0..@intCast(n)], "A142");
}

const Press = struct {
    at: u64,
    boot_ns: i64,
    wall_ms: i64,
    /// Degrees the photo turns to stand upright.
    upright: i32 = 0,
    /// Saved flipped left to right, as a selfie shows on screen.
    mirror: bool = false,
    /// Active [R, B] gains at shot time, for DNG AsShotNeutral under TRANSFORM_MATRIX.
    wb_gains: [2]f32 = .{ 0, 0 },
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
    /// The lamp, and what stands in for it, on the open lens.
    caps: light.Caps = .{},
    /// A photo is waiting for light: live frames and sequence ends go to `events` (and ring).
    watching: bool = false,
    events: sync.Queue(LightEvent, 64) = .{},
    /// Set when the device failed or was taken away, or the lamp didn't obey: the app closes the
    /// camera, which always puts the lamp out.
    lost: bool = false,
    /// The sensor's picture area, which focus and metering regions are given in.
    active: [4]i32 = .{ 0, 0, 4080, 3072 },

    /// Rings when a new live frame is ready.
    frames: sync.Bell,
    /// Shutter presses waiting for their JPEG, oldest first.
    presses: sync.Queue(Press, 8) = .{},
    /// Shutter presses waiting for their RAW exposure start, oldest first.
    raw_presses: sync.Queue(Press, 8) = .{},
    /// How far the sensor is turned from the phone held upright (degrees, clockwise).
    orientation: i32 = 90,
    /// The selfie camera (else the main back one). Its picture shows mirrored, like a mirror;
    /// photos aren't.
    front: bool = false,
    /// The front camera's photos saved as the screen shows them, flipped left to right.
    mirror_selfies: bool = false,
    /// It can focus (the front camera's focus is fixed).
    has_af: bool = true,
    has_ois: bool = true,
    /// Zero on cameras without a tested single-exposure low-light profile.
    analogue_limit: i32 = 0,
    has_awb_lock: bool = false,
    has_nr_off: bool = false,
    has_edge_off: bool = false,
    has_ccm_matrix: bool = false,
    has_true_color: bool = false,
    has_zsl: bool = false,
    ccm_warned: bool = false,
    /// Frames of request-to-result pipeline latency reported by the HAL (used to pace metering).
    sync_latency: u8 = 4,
    /// Factory-calibrated linear sRGB CCMs derived from the daylight & tungsten ForwardMatrices,
    /// row-normalized so neutral white stays neutral.
    ccm_d65: [9]f32 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 },
    ccm_a: [9]f32 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 },
    /// Calibrated camera [R, B] gains (G = 1) at the daylight and tungsten calibration illuminants.
    wb_d65: [2]f32 = .{ 2.5, 1.3 },
    wb_a: [2]f32 = .{ 1.3, 3.8 },
    /// Reciprocal colour temperatures (1/K) of the daylight and tungsten calibration anchors.
    inv_t_d: f32 = 1.0 / 6504.0,
    inv_t_a: f32 = 1.0 / 2856.0,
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
    trigger_cb: c.ACameraCaptureSession_captureCallbacks = undefined,

    pub fn init() !Camera {
        return .{ .frames = try sync.Bell.open() };
    }

    pub fn isOpen(self: *const Camera) bool {
        return self.session != null;
    }

    /// True when this camera supports hardware TRANSFORM_MATRIX with a daylight + tungsten
    /// factory ForwardMatrix calibration pair.
    pub fn hasTrueColor(self: *const Camera) bool {
        return self.has_true_color;
    }

    /// Calibrated [R, B] gains (G = 1) for a colour temperature in Kelvin (2000..9000K).
    pub fn gainsForKelvin(self: *const Camera, kelvin: u16) [2]f32 {
        const inv_t = 1.0 / @as(f32, @floatFromInt(std.math.clamp(kelvin, 2000, 9000)));
        const u = std.math.clamp((inv_t - self.inv_t_a) / (self.inv_t_d - self.inv_t_a), -0.60, 1.25);
        return .{
            @exp(@log(self.wb_a[0]) + u * (@log(self.wb_d65[0]) - @log(self.wb_a[0]))),
            @exp(@log(self.wb_a[1]) + u * (@log(self.wb_d65[1]) - @log(self.wb_a[1]))),
        };
    }

    /// Mired interpolation weight `u` (0 = tungsten anchor, 1 = daylight anchor) from [R, B] gains.
    fn miredWeight(self: *const Camera, gains: [2]f32) f32 {
        const ratio = @max(gains[1], 0.1) / @max(gains[0], 0.1);
        const ra = self.wb_a[1] / self.wb_a[0];
        const rd = self.wb_d65[1] / self.wb_d65[0];
        const denom = @log(ra) - @log(rd);
        if (@abs(denom) < 1e-4) return 0.5;
        return (@log(ra) - @log(ratio)) / denom;
    }

    /// Estimated colour temperature in Kelvin for [R, B] gains.
    pub fn kelvinOf(self: *const Camera, gains: [2]f32) u16 {
        const u = std.math.clamp(self.miredWeight(gains), -0.60, 1.25);
        const inv_t = self.inv_t_a + u * (self.inv_t_d - self.inv_t_a);
        return @intFromFloat(std.math.clamp(@round(1.0 / @max(inv_t, 1e-5)), 2000, 9000));
    }

    /// Keeps auto-WB [R, B] gains inside a physically realistic illuminant envelope around the
    /// sensor's calibrated Planckian locus (preventing solid-colour scenes from going purple/green
    /// or over-cooling warm indoor lights into blue).
    pub fn clampWbGains(self: *const Camera, gains: [2]f32) [2]f32 {
        const u = std.math.clamp(self.miredWeight(gains), -0.05, 1.15);
        const r_ref = @exp(@log(self.wb_a[0]) + u * (@log(self.wb_d65[0]) - @log(self.wb_a[0])));
        const b_ref = @exp(@log(self.wb_a[1]) + u * (@log(self.wb_d65[1]) - @log(self.wb_a[1])));
        // Keep geometric mean (green/magenta tint) within ±16% of the calibrated Planckian locus
        // so narrow-spectrum LEDs/screens stay neutral without forcing a magenta or green cast.
        const gm_ref = std.math.sqrt(r_ref * b_ref);
        var r = std.math.clamp(gains[0], 0.90, 3.4);
        var b = std.math.clamp(gains[1], 0.90, self.wb_a[1] * 1.06);
        const gm = std.math.sqrt(r * b);
        if (gm < gm_ref * 0.84) {
            const s = (gm_ref * 0.84) / gm;
            r *= s;
            b *= s;
        } else if (gm > gm_ref * 1.16) {
            const s = (gm_ref * 1.16) / gm;
            r *= s;
            b *= s;
        }
        return .{ std.math.clamp(r, r_ref * 0.84, r_ref * 1.18), std.math.clamp(b, b_ref * 0.84, b_ref * 1.18) };
    }

    fn ccmForGains(self: *const Camera, gains: [2]f32) [9]f32 {
        const u = std.math.clamp(self.miredWeight(gains), 0.0, 1.0);
        var out: [9]f32 = undefined;
        for (0..9) |i| out[i] = self.ccm_a[i] + u * (self.ccm_d65[i] - self.ccm_a[i]);
        return out;
    }

    pub fn open(self: *Camera) !void {
        const began = log.now();
        errdefer self.close();
        if (self.manager == null) self.manager = c.ACameraManager_create();
        const id: [*:0]const u8 = if (self.front) "1" else "0";
        self.analogue_limit = 0;
        self.caps = .{ .front = self.front };
        self.watch(false);
        self.found();
        @atomicStore(u64, &self.status.alternative, 0, .release);
        self.forgetDarkness();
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
        self.applyNoProcessing(self.repeating.?);

        self.shot_cb = std.mem.zeroes(c.ACameraCaptureSession_captureCallbacks);
        self.shot_cb.context = self;
        self.shot_cb.onCaptureStarted = onShotStarted;
        self.shot_cb.onCaptureFailed = onShotFailed;
        self.shot_cb.onCaptureCompleted = onShotDone;
        self.shot_cb.onCaptureSequenceCompleted = onSequenceDone;
        self.shot_cb.onCaptureSequenceAborted = onSequenceAborted;
        self.repeat_cb = std.mem.zeroes(c.ACameraCaptureSession_captureCallbacks);
        self.repeat_cb.context = self;
        self.repeat_cb.onCaptureCompleted = onFrameDone;
        self.trigger_cb = std.mem.zeroes(c.ACameraCaptureSession_captureCallbacks);
        self.trigger_cb.context = self;
        self.trigger_cb.onCaptureSequenceCompleted = onSequenceDone;
        self.trigger_cb.onCaptureSequenceAborted = onSequenceAborted;

        // Focus starts automatic each time the camera opens; exposure unlocked, the lamp dark.
        self.controls = .{};
        try self.repeat(self.repeating.?);
        log.info("camera: open in {d:.0} ms (device {d:.0} ms)", .{ log.ms(began, log.now()), log.ms(began, opened) });
    }

    /// Stops the sensor (while the gallery shows), keeping the camera open; `apply` restarts it.
    pub fn pause(self: *Camera) void {
        self.extinguish();
        if (self.session) |s| _ = c.ACameraCaptureSession_stopRepeating(s);
    }

    /// Closes it all. The live frame the GPU holds must be given back first.
    pub fn close(self: *Camera) void {
        self.extinguish();
        self.watch(false);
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
        while (self.presses.pop() != null) {}
        while (self.raw_presses.pop() != null) {}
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
        const was_lit = self.controls.light == .torch;
        const req = self.repeating orelse {
            self.controls = controls;
            return;
        };
        if (was_lit and controls.light != .torch) self.extinguish();
        self.controls = controls;
        self.repeat(req) catch {
            if (was_lit or controls.light == .torch) self.fail();
            return;
        };
        if (trigger == .none or !self.has_af) return;
        const once = c.ACaptureRequest_copy(req) orelse return;
        defer c.ACaptureRequest_free(once);
        setU8(once, c.ACAMERA_CONTROL_AF_TRIGGER, if (trigger == .start) c.ACAMERA_CONTROL_AF_TRIGGER_START else c.ACAMERA_CONTROL_AF_TRIGGER_CANCEL) catch return;
        var reqs = [1]?*c.ACaptureRequest{once};
        _ = c.ACameraCaptureSession_capture(self.session, null, 1, &reqs, null);
    }

    /// The torch off, for certain: the live picture's request stops asking for it, and a single
    /// capture carries that to the camera too, since a repeating request can be stopped before
    /// it ever gets there. Does nothing unless the torch is on.
    fn extinguish(self: *Camera) void {
        if (self.controls.light != .torch) return;
        self.controls.light = .none;
        const req = self.repeating orelse return;
        self.repeat(req) catch return self.fail();
        var reqs = [1]?*c.ACaptureRequest{req};
        if (c.ACameraCaptureSession_capture(self.session, null, 1, &reqs, null) != c.ACAMERA_OK) self.fail();
    }

    fn fail(self: *Camera) void {
        log.err("camera: lost, closing it", .{});
        @atomicStore(bool, &self.lost, true, .release);
        self.frames.ring();
    }

    pub fn isLost(self: *const Camera) bool {
        return @atomicLoad(bool, &self.lost, .acquire);
    }

    /// The app dealt with it.
    pub fn found(self: *Camera) void {
        @atomicStore(bool, &self.lost, false, .release);
    }

    /// Starts or stops passing on live frames' states, forgetting any from before.
    pub fn watch(self: *Camera, on: bool) void {
        @atomicStore(bool, &self.watching, on, .release);
        while (self.events.pop() != null) {}
    }

    /// From the camera's threads: something a waiting photo needs to know. Dropped when the app
    /// is far behind; a deadline covers that.
    fn tell(self: *Camera, event: LightEvent) void {
        if (!@atomicLoad(bool, &self.watching, .acquire)) return;
        if (self.events.push(event)) self.frames.ring();
    }

    /// Judge again how dark it is (automatic flash was just chosen).
    pub fn forgetDarkness(self: *Camera) void {
        @atomicStore(u8, &self.status.darkness, 0, .monotonic);
    }

    /// Starts the camera's flash run: a short pre-flash it meters by. With `hold_focus` the lens
    /// is focused and held, so the pre-flash can't send it searching. The sequence whose end
    /// marks the start, or null if the camera refused.
    pub fn startFlashRun(self: *Camera, hold_focus: bool) ?i32 {
        const once = c.ACaptureRequest_copy(self.repeating orelse return null) orelse return null;
        defer c.ACaptureRequest_free(once);
        setU8(once, c.ACAMERA_CONTROL_AE_PRECAPTURE_TRIGGER, c.ACAMERA_CONTROL_AE_PRECAPTURE_TRIGGER_START) catch return null;
        if (hold_focus) setU8(once, c.ACAMERA_CONTROL_AF_TRIGGER, c.ACAMERA_CONTROL_AF_TRIGGER_START) catch return null;
        var reqs = [1]?*c.ACaptureRequest{once};
        var seq: c_int = 0;
        camera(c.ACameraCaptureSession_capture(self.session, &self.trigger_cb, 1, &reqs, &seq)) catch return null;
        return seq;
    }

    /// Gives up a flash run that hasn't led to a photo.
    pub fn cancelFlashRun(self: *Camera) void {
        const once = c.ACaptureRequest_copy(self.repeating orelse return) orelse return;
        defer c.ACaptureRequest_free(once);
        setU8(once, c.ACAMERA_CONTROL_AE_PRECAPTURE_TRIGGER, c.ACAMERA_CONTROL_AE_PRECAPTURE_TRIGGER_CANCEL) catch return;
        var reqs = [1]?*c.ACaptureRequest{once};
        _ = c.ACameraCaptureSession_capture(self.session, null, 1, &reqs, null);
    }

    /// Puts the controls into `req` and makes it the live picture's request.
    fn repeat(self: *Camera, req: *c.ACaptureRequest) !void {
        const none = [5]i32{ 0, 0, 0, 0, 0 };
        if (self.caps.lamp)
            try setU8(req, c.ACAMERA_FLASH_MODE, if (self.controls.light == .torch) c.ACAMERA_FLASH_MODE_TORCH else c.ACAMERA_FLASH_MODE_OFF);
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
        if (self.has_awb_lock)
            try setU8(req, c.ACAMERA_CONTROL_AWB_LOCK, if (self.controls.lock and self.controls.awb == 1) c.ACAMERA_CONTROL_AWB_LOCK_ON else c.ACAMERA_CONTROL_AWB_LOCK_OFF);
        switch (self.controls.exposure) {
            .auto => |steps| {
                try setU8(req, c.ACAMERA_CONTROL_AE_MODE, switch (self.controls.light) {
                    .none, .torch => c.ACAMERA_CONTROL_AE_MODE_ON,
                    .auto => c.ACAMERA_CONTROL_AE_MODE_ON_AUTO_FLASH,
                    .always => c.ACAMERA_CONTROL_AE_MODE_ON_ALWAYS_FLASH,
                    .external => c.ACAMERA_CONTROL_AE_MODE_ON_EXTERNAL_FLASH,
                });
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
        if (self.hasTrueColor()) {
            const wb = if (self.controls.wb_gains[0] > 0 and self.controls.wb_gains[1] > 0)
                self.controls.wb_gains
            else
                self.gainsForKelvin(4200);
            try setU8Raw(req, c.ACAMERA_CONTROL_AWB_MODE, c.ACAMERA_CONTROL_AWB_MODE_OFF);
            self.setGains(req, wb) catch if (!self.ccm_warned) {
                self.ccm_warned = true;
                log.warn("camera: failed to set colour-correction matrix/gains", .{});
            };
        } else {
            try setU8Raw(req, c.ACAMERA_CONTROL_AWB_MODE, self.controls.awb);
        }
        var reqs = [1]?*c.ACaptureRequest{req};
        try camera(c.ACameraCaptureSession_setRepeatingRequest(self.session, &self.repeat_cb, 1, &reqs, null));
    }

    /// The calibrated colour matrix and [R, B] gains for `wb`.
    fn setGains(self: *const Camera, req: *c.ACaptureRequest, wb: [2]f32) !void {
        const gains = [4]f32{ wb[0], 1.0, 1.0, wb[1] };
        try setU8(req, c.ACAMERA_COLOR_CORRECTION_MODE, c.ACAMERA_COLOR_CORRECTION_MODE_TRANSFORM_MATRIX);
        try camera(c.ACaptureRequest_setEntry_float(req, c.ACAMERA_COLOR_CORRECTION_GAINS, 4, &gains));
        try setCcm(req, self.ccmForGains(wb));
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

    /// One photo.
    pub const Take = struct {
        /// Degrees clockwise the phone is held (0 upright).
        turn: i32,
        /// A better exposure for a steady, dim scene (low_light.zig).
        alternative: ?low_light.Exposure = null,
        fire: Fire = .none,
        /// [R, B] gains for the photo alone, where the flash lights it and not the live picture.
        wb: ?[2]f32 = null,
    };

    /// Takes a photo; its capture sequence, or null if the camera isn't ready. It's the live
    /// picture's request (so focus and exposure are just as they look) sent to the photo output,
    /// with the phone's processing off.
    pub fn shoot(self: *Camera, take: Take) ?i32 {
        // If the device rejects the optional manual request, submit the normal
        // one. submit returns null only before the camera has accepted a shot.
        if (take.alternative != null) {
            if (self.submit(take)) |seq| return seq;
        }
        var plain = take;
        plain.alternative = null;
        return self.submit(plain);
    }

    fn submit(self: *Camera, take: Take) ?i32 {
        const session = self.session orelse return null;
        const turn = take.turn;
        const alternative = take.alternative;
        const shot = c.ACaptureRequest_copy(self.repeating orelse return null) orelse return null;
        defer c.ACaptureRequest_free(shot);
        // The front camera faces the other way, so turning the phone turns its picture back.
        const upright = if (self.front) @mod(self.orientation - turn, 360) else @mod(self.orientation + turn, 360);
        stillSettings(shot, self.preview_target, self.jpeg_target, upright) catch return null;
        self.applyNoProcessing(shot);
        if (self.raw_target) |t| {
            camera(c.ACaptureRequest_addTarget(shot, t)) catch return null;
            // For the DNG: the lens's shading, so raw editors can even out the corners.
            setU8(shot, c.ACAMERA_STATISTICS_LENS_SHADING_MAP_MODE, c.ACAMERA_STATISTICS_LENS_SHADING_MAP_MODE_ON) catch {};
        }
        // The exposure asked for, even where the live picture shortened it.
        // Manual shots use CAPTURE_INTENT_MANUAL so long exposures aren't capped to preview
        // frame duration; auto shots keep CAPTURE_INTENT_PREVIEW so the JPEG tone curve matches
        // the live viewfinder.
        const exposure: Exposure = if (alternative) |e|
            .{ .manual = .{ .iso = @intCast(e.iso), .ns = e.ns } }
        else
            self.controls.exposure;
        switch (exposure) {
            .manual => |m| {
                if (alternative != null) setU8(shot, c.ACAMERA_CONTROL_AE_MODE, c.ACAMERA_CONTROL_AE_MODE_OFF) catch return null;
                setU8(shot, c.ACAMERA_CONTROL_CAPTURE_INTENT, c.ACAMERA_CONTROL_CAPTURE_INTENT_MANUAL) catch {};
                setI64(shot, c.ACAMERA_SENSOR_EXPOSURE_TIME, m.ns) catch return null;
                setI32(shot, c.ACAMERA_SENSOR_SENSITIVITY, m.iso) catch return null;
                setI64(shot, c.ACAMERA_SENSOR_FRAME_DURATION, @max(m.ns, frame_ns)) catch return null;
            },
            .auto => {},
        }
        switch (take.fire) {
            .none => {},
            // The camera fires its metered flash only for this intent.
            .metered => setU8(shot, c.ACAMERA_CONTROL_CAPTURE_INTENT, c.ACAMERA_CONTROL_CAPTURE_INTENT_STILL_CAPTURE) catch return null,
            .single => setU8(shot, c.ACAMERA_FLASH_MODE, c.ACAMERA_FLASH_MODE_SINGLE) catch return null,
        }
        if (self.hasTrueColor()) if (take.wb) |wb| self.setGains(shot, wb) catch return null;
        const active_wb = if (self.hasTrueColor())
            take.wb orelse (if (self.controls.wb_gains[0] > 0 and self.controls.wb_gains[1] > 0) self.controls.wb_gains else self.gainsForKelvin(4200))
        else
            [2]f32{ 0, 0 };
        const press: Press = .{ .at = log.now(), .boot_ns = bootNs(), .wall_ms = store.wallMs(), .upright = upright, .mirror = self.front and self.mirror_selfies, .wb_gains = active_wb };
        if (!self.presses.push(press)) return null;
        if (self.raw_target != null and !self.raw_presses.push(press)) {
            _ = self.presses.popNewest();
            return null;
        }
        var reqs = [1]?*c.ACaptureRequest{shot};
        var seq: c_int = 0;
        if (c.ACameraCaptureSession_capture(session, &self.shot_cb, 1, &reqs, &seq) != c.ACAMERA_OK) {
            _ = self.presses.popNewest();
            if (self.raw_target != null) _ = self.raw_presses.popNewest();
            return null;
        }
        return seq;
    }

    /// Disables ISP sharpening, noise smoothing, effects, scene modes, EIS, and ZSL on both
    /// live preview and still capture so the viewfinder matches the saved JPEG, while leaving
    /// the camera's calibrated tone/shading pipeline untouched.
    fn applyNoProcessing(self: *const Camera, req: *c.ACaptureRequest) void {
        if (self.has_nr_off) setU8(req, c.ACAMERA_NOISE_REDUCTION_MODE, c.ACAMERA_NOISE_REDUCTION_MODE_OFF) catch {};
        if (self.has_edge_off) setU8(req, c.ACAMERA_EDGE_MODE, c.ACAMERA_EDGE_MODE_OFF) catch {};
        setU8(req, c.ACAMERA_CONTROL_EFFECT_MODE, c.ACAMERA_CONTROL_EFFECT_MODE_OFF) catch {};
        setU8(req, c.ACAMERA_CONTROL_SCENE_MODE, c.ACAMERA_CONTROL_SCENE_MODE_DISABLED) catch {};
        setU8(req, c.ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE, c.ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE_OFF) catch {};
        if (self.has_zsl) setU8(req, c.ACAMERA_CONTROL_ENABLE_ZSL, c.ACAMERA_CONTROL_ENABLE_ZSL_FALSE) catch {};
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
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_FLASH_INFO_AVAILABLE, &entry) == c.ACAMERA_OK and entry.count > 0)
            self.caps.lamp = entry.data.u8[0] == c.ACAMERA_FLASH_INFO_AVAILABLE_TRUE;
        self.caps.auto_flash = self.caps.lamp and hasU8(chars, c.ACAMERA_CONTROL_AE_AVAILABLE_MODES, c.ACAMERA_CONTROL_AE_MODE_ON_AUTO_FLASH);
        self.caps.always_flash = self.caps.lamp and hasU8(chars, c.ACAMERA_CONTROL_AE_AVAILABLE_MODES, c.ACAMERA_CONTROL_AE_MODE_ON_ALWAYS_FLASH);
        self.caps.external = hasU8(chars, c.ACAMERA_CONTROL_AE_AVAILABLE_MODES, c.ACAMERA_CONTROL_AE_MODE_ON_EXTERNAL_FLASH);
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
        self.has_awb_lock = false;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_CONTROL_AWB_LOCK_AVAILABLE, &entry) == c.ACAMERA_OK and entry.count > 0)
            self.has_awb_lock = entry.data.u8[0] == c.ACAMERA_CONTROL_AWB_LOCK_AVAILABLE_TRUE;
        self.has_nr_off = hasU8(chars, c.ACAMERA_NOISE_REDUCTION_AVAILABLE_NOISE_REDUCTION_MODES, c.ACAMERA_NOISE_REDUCTION_MODE_OFF);
        self.has_edge_off = hasU8(chars, c.ACAMERA_EDGE_AVAILABLE_EDGE_MODES, c.ACAMERA_EDGE_MODE_OFF);
        // ACAMERA_COLOR_CORRECTION_AVAILABLE_MODES was added in API 36; on API 31–35,
        // MANUAL_POST_PROCESSING or FULL/LEVEL_3 guarantees TRANSFORM_MATRIX support.
        self.has_ccm_matrix = hasU8(chars, c.ACAMERA_COLOR_CORRECTION_AVAILABLE_MODES, c.ACAMERA_COLOR_CORRECTION_MODE_TRANSFORM_MATRIX) or
            hasU8(chars, c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES, c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES_MANUAL_POST_PROCESSING);
        if (!self.has_ccm_matrix and c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_INFO_SUPPORTED_HARDWARE_LEVEL, &entry) == c.ACAMERA_OK and entry.count > 0) {
            const lvl = entry.data.u8[0];
            self.has_ccm_matrix = lvl == c.ACAMERA_INFO_SUPPORTED_HARDWARE_LEVEL_FULL or lvl == c.ACAMERA_INFO_SUPPORTED_HARDWARE_LEVEL_3;
        }
        self.ccm_warned = false;
        self.sync_latency = 4;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SYNC_MAX_LATENCY, &entry) == c.ACAMERA_OK and entry.count > 0 and entry.data.i32[0] >= 0) {
            self.sync_latency = @intCast(std.math.clamp(entry.data.i32[0], 2, 6));
        }
        self.has_zsl = false;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_REQUEST_AVAILABLE_REQUEST_KEYS, &entry) == c.ACAMERA_OK) {
            for (entry.data.i32[0..entry.count]) |raw_key| {
                if (@as(u32, @bitCast(raw_key)) == c.ACAMERA_CONTROL_ENABLE_ZSL) self.has_zsl = true;
            }
        }
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_LENS_INFO_MINIMUM_FOCUS_DISTANCE, &entry) == c.ACAMERA_OK and entry.count > 0 and entry.data.f[0] > 0)
            nearest = entry.data.f[0];
        // Native full-sensor 4:3 JPEG size (preferring exact active-array match when the sensor
        // is ~4:3 so there is zero crop/resample, and keeping 4:3 alignment with the viewfinder).
        self.photo_size = photo_default;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SCALER_AVAILABLE_STREAM_CONFIGURATIONS, &entry) == c.ACAMERA_OK) {
            var exact: ?[2]i32 = null;
            var best: [2]i32 = .{ 0, 0 };
            var i: usize = 0;
            while (i + 4 <= entry.count) : (i += 4) {
                const cfg = entry.data.i32[i .. i + 4];
                if (cfg[0] != c.AIMAGE_FORMAT_JPEG or cfg[3] != c.ACAMERA_SCALER_AVAILABLE_STREAM_CONFIGURATIONS_OUTPUT) continue;
                const lhs: i64 = @as(i64, cfg[1]) * 3;
                const rhs: i64 = @as(i64, cfg[2]) * 4;
                if (@abs(lhs - rhs) * 50 > rhs) continue; // keep within 2% of 4:3 viewfinder
                if (cfg[1] == self.active[2] and cfg[2] == self.active[3]) {
                    exact = .{ cfg[1], cfg[2] };
                    break;
                }
                if (@as(i64, cfg[1]) * cfg[2] > @as(i64, best[0]) * best[1]) best = .{ cfg[1], cfg[2] };
            }
            if (exact) |e| {
                self.photo_size = e;
            } else if (best[0] > 0) {
                self.photo_size = best;
            }
        }
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_INFO_SENSITIVITY_RANGE, &entry) == c.ACAMERA_OK and entry.count >= 2)
            iso_range = entry.data.i32[0..2].*;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_INFO_EXPOSURE_TIME_RANGE, &entry) == c.ACAMERA_OK and entry.count >= 2)
            exposure_range = entry.data.i64[0..2].*;
        ev_comp_range = .{ -24, 24 };
        ev_step = 1.0 / 6.0;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_CONTROL_AE_COMPENSATION_RANGE, &entry) == c.ACAMERA_OK and entry.count >= 2)
            ev_comp_range = entry.data.i32[0..2].*;
        if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_CONTROL_AE_COMPENSATION_STEP, &entry) == c.ACAMERA_OK and entry.count > 0 and entry.data.r[0].denominator > 0)
            ev_step = @as(f32, @floatFromInt(entry.data.r[0].numerator)) / @as(f32, @floatFromInt(entry.data.r[0].denominator));
        ev_range = .{ @as(f32, @floatFromInt(ev_comp_range[0])) * ev_step, @as(f32, @floatFromInt(ev_comp_range[1])) * ev_step };
        readRawOf(self, chars);
        self.has_true_color = false;
        if (self.has_ccm_matrix and self.profile.has_forward) {
            // Pair daylight and tungsten calibration matrices by their EXIF illuminant codes.
            const ill0 = illuminantInfo(self.profile.illuminant[0]);
            const ill1 = illuminantInfo(self.profile.illuminant[1]);
            var d_idx: ?usize = null;
            var a_idx: ?usize = null;
            if (ill0) |info| {
                if (info.temp >= 4500) d_idx = 0 else a_idx = 0;
            }
            if (ill1) |info| {
                if (info.temp >= 4500) {
                    if (d_idx == null) d_idx = 1;
                } else {
                    if (a_idx == null) a_idx = 1;
                }
            }
            const paired = d_idx != null and a_idx != null and
                hasMatrix(self.profile.color[d_idx.?]) and hasMatrix(self.profile.color[a_idx.?]);
            if (paired) {
                const di = d_idx.?;
                const ai = a_idx.?;
                const info_d = illuminantInfo(self.profile.illuminant[di]).?;
                const info_a = illuminantInfo(self.profile.illuminant[ai]).?;
                self.inv_t_d = 1.0 / info_d.temp;
                self.inv_t_a = 1.0 / info_a.temp;
                self.ccm_d65 = forwardToSrgbCcm(self.profile.forward[di]);
                self.ccm_a = forwardToSrgbCcm(self.profile.forward[ai]);
                const g_d = gainsFromMatrices(self.profile.calibration[di], self.profile.color[di], info_d.xyz);
                const g_a = gainsFromMatrices(self.profile.calibration[ai], self.profile.color[ai], info_a.xyz);
                self.wb_d65 = .{ std.math.clamp(g_d[0], 1.2, 4.0), std.math.clamp(g_d[1], 0.8, 2.5) };
                // Match tungsten geometric mean to daylight so warm light never drifts magenta.
                const gm_d = std.math.sqrt(self.wb_d65[0] * self.wb_d65[1]);
                const ratio_a = std.math.clamp(g_a[1] / @max(g_a[0], 0.1), 1.8, 3.6);
                self.wb_a = .{ gm_d / std.math.sqrt(ratio_a), gm_d * std.math.sqrt(ratio_a) };
                // ColorChecker-calibrated refinement for Nothing Phone (2a) main sensor JPEGs
                // (DNGs keep the sensor's unmodified factory ForwardMatrix1/2).
                if (!self.front and isNothing2a()) {
                    self.wb_d65 = .{ 2.09, 1.47 };
                    const gm2a = std.math.sqrt(self.wb_d65[0] * self.wb_d65[1]);
                    self.wb_a = .{ gm2a / std.math.sqrt(2.55), gm2a * std.math.sqrt(2.55) };
                    self.ccm_d65[6] = 0.000;
                    self.ccm_d65[7] = -0.560;
                    self.ccm_d65[8] = 1.560;
                    self.ccm_a[6] = 0.000;
                    self.ccm_a[7] = -0.560;
                    self.ccm_a[8] = 1.560;
                }
                self.has_true_color = true;
            }
        }
        // Calibrated on the stabilised rear sensor of the Phone (2a). Respect
        // the physical gain limit reported by this camera, including on updates.
        if (self.has_true_color and self.has_ois and !self.front and isNothing2a() and
            hasU8(chars, c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES, c.ACAMERA_REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR) and
            c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_MAX_ANALOG_SENSITIVITY, &entry) == c.ACAMERA_OK and entry.count > 0)
            self.analogue_limit = entry.data.i32[0];
        true_color = self.has_true_color;
        log.info("camera {s}: {d}x{d} photos (active {d}x{d}), {d}°, AF {}, OIS {}, NR-off {}, Edge-off {}, TrueColor {}", .{
            id,                  self.photo_size[0], self.photo_size[1], self.active[2],  self.active[3],
            self.orientation,    self.has_af,        self.has_ois,       self.has_nr_off, self.has_edge_off,
            self.has_true_color,
        });
        log.info("camera {s}: lamp {}, auto flash {}, always flash {}, external light {}", .{ id, self.caps.lamp, self.caps.auto_flash, self.caps.always_flash, self.caps.external });
    }
};

const Illuminant = struct { xyz: [3]f32, temp: f32 };

/// CIE XYZ white point and correlated colour temperature for standard EXIF light-source codes.
fn illuminantInfo(code: u16) ?Illuminant {
    return switch (code) {
        1, 21 => .{ .xyz = .{ 0.95047, 1.0, 1.08883 }, .temp = 6504.0 }, // Daylight / D65
        19 => .{ .xyz = .{ 0.98071, 1.0, 1.18225 }, .temp = 6774.0 }, // Standard light C
        20 => .{ .xyz = .{ 0.95682, 1.0, 0.92149 }, .temp = 5503.0 }, // D55
        22 => .{ .xyz = .{ 0.94972, 1.0, 1.22638 }, .temp = 7504.0 }, // D75
        23 => .{ .xyz = .{ 0.96422, 1.0, 0.82521 }, .temp = 5003.0 }, // D50
        3, 17 => .{ .xyz = .{ 1.09850, 1.0, 0.35585 }, .temp = 2856.0 }, // Tungsten / StdA
        else => null,
    };
}

/// A calibration matrix the camera actually gave (not the all-zero default).
fn hasMatrix(m: [9][2]i32) bool {
    for (m) |entry| if (entry[0] != 0) return true;
    return false;
}

fn matMulVec(m_rat: [9][2]i32, v: [3]f32) [3]f32 {
    var out: [3]f32 = .{ 0, 0, 0 };
    for (0..3) |r| {
        for (0..3) |col| {
            const den: f32 = @floatFromInt(if (m_rat[r * 3 + col][1] != 0) m_rat[r * 3 + col][1] else 1);
            out[r] += (@as(f32, @floatFromInt(m_rat[r * 3 + col][0])) / den) * v[col];
        }
    }
    return out;
}

fn gainsFromMatrices(cc_rat: [9][2]i32, cm_rat: [9][2]i32, xyz: [3]f32) [2]f32 {
    const cm_v = matMulVec(cm_rat, xyz);
    // Apply CameraCalibration if populated (non-zero); otherwise identity per DNG spec.
    var has_cc = false;
    for (cc_rat) |entry| if (entry[0] != 0) {
        has_cc = true;
        break;
    };
    const rgb = if (has_cc) matMulVec(cc_rat, cm_v) else cm_v;
    const g = @max(rgb[1], 1e-4);
    return .{ g / @max(rgb[0], 1e-4), g / @max(rgb[2], 1e-4) };
}

/// Converts a DNG ForwardMatrix (white-balanced camera RGB -> XYZ D50) into a row-normalized
/// linear-sRGB 3×3 Color Correction Matrix (Bradford-adapted XYZ D50 -> linear sRGB).
fn forwardToSrgbCcm(fm_rat: [9][2]i32) [9]f32 {
    const xyz_d50_to_srgb = [9]f32{
        3.1338561,  -1.6168667, -0.4906146,
        -0.9787684, 1.9161415,  0.0334540,
        0.0719453,  -0.2289914, 1.4052427,
    };
    var fm: [9]f32 = undefined;
    for (0..9) |i| {
        const den: f32 = @floatFromInt(if (fm_rat[i][1] != 0) fm_rat[i][1] else 1);
        fm[i] = @as(f32, @floatFromInt(fm_rat[i][0])) / den;
    }
    var out: [9]f32 = undefined;
    for (0..3) |r| {
        var row_sum: f32 = 0;
        for (0..3) |col| {
            var s: f32 = 0;
            for (0..3) |k| s += xyz_d50_to_srgb[r * 3 + k] * fm[k * 3 + col];
            out[r * 3 + col] = s;
            row_sum += s;
        }
        if (@abs(row_sum) > 1e-4) {
            for (0..3) |col| out[r * 3 + col] /= row_sum;
        }
    }
    return out;
}

fn setCcm(req: ?*c.ACaptureRequest, m: [9]f32) !void {
    var rats: [9]c.ACameraMetadata_rational = undefined;
    for (0..9) |i| {
        const clamped = std.math.clamp(m[i], -16.0, 16.0);
        rats[i] = .{ .numerator = @intFromFloat(@round(clamped * 1024.0)), .denominator = 1024 };
    }
    try camera(c.ACaptureRequest_setEntry_rational(req, c.ACAMERA_COLOR_CORRECTION_TRANSFORM, 9, &rats));
}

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
    if (c.ACameraMetadata_getConstEntry(chars, c.ACAMERA_SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE, &entry) == c.ACAMERA_OK and entry.count >= 4) {
        const ax = entry.data.i32;
        if (ax[0] >= 0 and ax[1] >= 0 and ax[2] > 0 and ax[3] > 0) {
            p.active_area = .{ @intCast(ax[1]), @intCast(ax[0]), @intCast(ax[1] + ax[3]), @intCast(ax[0] + ax[2]) };
        }
    } else if (self.active[0] >= 0 and self.active[1] >= 0 and self.active[2] > 0 and self.active[3] > 0) {
        p.active_area = .{ @intCast(self.active[1]), @intCast(self.active[0]), @intCast(self.active[1] + self.active[3]), @intCast(self.active[0] + self.active[2]) };
    }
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

fn hasU8(chars: ?*const c.ACameraMetadata, tag: u32, want: anytype) bool {
    var entry: c.ACameraMetadata_const_entry = undefined;
    if (c.ACameraMetadata_getConstEntry(chars, tag, &entry) != c.ACAMERA_OK) return false;
    const target: u8 = @intCast(want);
    for (entry.data.u8[0..entry.count]) |v| if (v == target) return true;
    return false;
}

fn stillSettings(shot: *c.ACaptureRequest, preview: ?*c.ACameraOutputTarget, jpeg: ?*c.ACameraOutputTarget, orientation: i32) !void {
    try camera(c.ACaptureRequest_removeTarget(shot, preview));
    try camera(c.ACaptureRequest_addTarget(shot, jpeg));
    // High quality preserves fine natural sensor grain when noise reduction is off.
    try setU8Raw(shot, c.ACAMERA_JPEG_QUALITY, 98);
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

fn onSequenceDone(context: ?*anyopaque, session: ?*c.ACameraCaptureSession, sequence: c_int, frame: i64) callconv(.c) void {
    _ = session;
    _ = frame;
    self_of(context).tell(.{ .ended = sequence });
}

fn onSequenceAborted(context: ?*anyopaque, session: ?*c.ACameraCaptureSession, sequence: c_int) callconv(.c) void {
    _ = session;
    self_of(context).tell(.{ .ended = sequence });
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
    const self = self_of(context);
    const status = &self.status;
    var entry: c.ACameraMetadata_const_entry = undefined;
    var focused = false;
    var converged = false;
    var af_state: u8 = 0;
    var ae_state: u8 = 0;
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_CONTROL_AF_STATE, &entry) == c.ACAMERA_OK and entry.count > 0) {
        const af = entry.data.u8[0];
        af_state = af;
        focused = af == c.ACAMERA_CONTROL_AF_STATE_PASSIVE_FOCUSED or af == c.ACAMERA_CONTROL_AF_STATE_FOCUSED_LOCKED;
        @atomicStore(u8, &status.af_state, af, .monotonic);
    }
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_CONTROL_AE_STATE, &entry) == c.ACAMERA_OK and entry.count > 0) {
        ae_state = entry.data.u8[0];
        converged = ae_state == c.ACAMERA_CONTROL_AE_STATE_CONVERGED;
        @atomicStore(u8, &status.ae_state, ae_state, .monotonic);
    }
    // Only automatic flash judges whether the scene needs it; other modes' states don't say.
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_CONTROL_AE_MODE, &entry) == c.ACAMERA_OK and entry.count > 0 and
        entry.data.u8[0] == c.ACAMERA_CONTROL_AE_MODE_ON_AUTO_FLASH)
    {
        if (converged) @atomicStore(u8, &status.darkness, 1, .monotonic);
        if (ae_state == c.ACAMERA_CONTROL_AE_STATE_FLASH_REQUIRED) @atomicStore(u8, &status.darkness, 2, .monotonic);
    }
    const torch = c.ACameraMetadata_getConstEntry(result, c.ACAMERA_FLASH_MODE, &entry) == c.ACAMERA_OK and entry.count > 0 and
        entry.data.u8[0] == c.ACAMERA_FLASH_MODE_TORCH;
    self.tell(.{ .frame = .{ .ae = ae_state, .af = af_state, .torch = torch } });
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_LENS_FOCUS_DISTANCE, &entry) == c.ACAMERA_OK and entry.count > 0)
        @atomicStore(u32, &status.focus_bits, @bitCast(entry.data.f[0]), .monotonic);
    var iso: i32 = 0;
    var ns: i64 = 0;
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_SENSITIVITY, &entry) == c.ACAMERA_OK and entry.count > 0) {
        iso = entry.data.i32[0];
        @atomicStore(i32, &status.iso, iso, .monotonic);
    }
    if (c.ACameraMetadata_getConstEntry(result, c.ACAMERA_SENSOR_EXPOSURE_TIME, &entry) == c.ACAMERA_OK and entry.count > 0) {
        ns = entry.data.i64[0];
        @atomicStore(i64, &status.exposure_ns, ns, .monotonic);
    }
    if (self.analogue_limit > 0) {
        const candidate: low_light.Exposure = if (focused and converged) low_light.choose(iso, ns, self.analogue_limit) else .{};
        @atomicStore(u64, &status.alternative, @bitCast(candidate), .release);
    }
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
    if (press.mirror and !exif.mirror(jpeg)) log.warn("camera: no orientation in the photo's EXIF; saved unmirrored", .{});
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
        const press = self.raw_presses.pop() orelse oldest orelse Press{ .at = log.now(), .boot_ns = bootNs(), .wall_ms = store.wallMs() };
        self.raw_mutex.lock();
        defer self.raw_mutex.unlock();
        if (rawPart(self, timestamp, press)) |part| part.press = press;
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
    var shot = part.shot orelse return;
    // When calibrated colour-matrix WB was active, write the exact shot gains to AsShotNeutral
    // so DNG white balance matches the JPEG and manual Kelvin setting.
    if (part.press.wb_gains[0] > 0 and part.press.wb_gains[1] > 0) {
        shot.neutral = .{
            .{ @intFromFloat(@round(1024.0 / part.press.wb_gains[0])), 1024 },
            .{ 1024, 1024 },
            .{ @intFromFloat(@round(1024.0 / part.press.wb_gains[1])), 1024 },
        };
    }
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
        .mirror = p.press.mirror,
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
    const self = self_of(context);
    _ = self.presses.pop();
    if (self.raw_target != null and (failure == null or !failure.?.wasImageCaptured)) {
        _ = self.raw_presses.pop();
    }
    log.err("camera: a photo failed", .{});
}

fn onDisconnected(context: ?*anyopaque, device: ?*c.ACameraDevice) callconv(.c) void {
    _ = device;
    log.warn("camera: disconnected (another app took it?)", .{});
    self_of(context).fail();
}

fn onError(context: ?*anyopaque, device: ?*c.ACameraDevice, err: c_int) callconv(.c) void {
    _ = device;
    log.err("camera: device error {d}", .{err});
    self_of(context).fail();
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

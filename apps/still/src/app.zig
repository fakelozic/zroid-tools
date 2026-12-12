//! The app's thread: it waits on one looper for Android's events (main.zig), touches and keys,
//! and new camera frames; draws when something changed; runs the camera while the app is in
//! front and lets it go the moment it isn't.

const std = @import("std");
const low_light = @import("low_light.zig");
const c = @import("c");
const main = @import("main.zig");
const log = @import("log.zig");
const camera_mod = @import("camera.zig");
const Camera = camera_mod.Camera;
const focus = @import("focus.zig");
const controls = @import("controls.zig");
const Control = controls.Control;
const jni = @import("jni.zig");
const Font = @import("text.zig").Font;
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const Rect = gpu_mod.Rect;
const overlay = @import("overlay.zig");
const Settings = @import("settings.zig").Settings;
const gallery_mod = @import("gallery.zig");
const Gallery = gallery_mod.Gallery;
const library = @import("library.zig");
const shutter = @import("shutter.zig");
const Layout = @import("layout.zig").Layout;

const id_events = 1;
const id_input = 2;
const id_frames = 3;
const id_sensor = 4;
const id_library = 5;

const white: gpu_mod.Color = .{ 1, 1, 1, 1 };
const pressed_grey: gpu_mod.Color = .{ 0.72, 0.72, 0.72, 1 };

/// How long the picture dims after a photo, so it's clear one was taken.
const flash_ns = 140 * std.time.ns_per_ms;

const package = "io.github.fakelozic.still";

/// How the phone is held, from gravity (x right, y up the screen, z out of it; m/s²): degrees
/// clockwise from upright, to the nearest 90, keeping `was` while it's lying flat or between
/// two (within 25° of halfway), so it doesn't flicker.
fn turnOf(x: f32, y: f32, z: f32, was: i32) ?i32 {
    if ((x * x + y * y) * 4 < z * z) return null;
    // Android's OrientationEventListener: 0 upright, 90 turned clockwise, 270 counterclockwise.
    const angle = std.math.atan2(y, -x) * 180.0 / std.math.pi;
    const degrees = @mod(90.0 - angle, 360.0);
    const nearest: i32 = @mod(@as(i32, @intFromFloat(@round(degrees / 90.0))) * 90, 360);
    if (nearest == was) return null;
    const off = @abs(@mod(degrees - @as(f32, @floatFromInt(nearest)) + 180.0, 360.0) - 180.0);
    return if (off < 45.0 - 25.0) nearest else null;
}

/// What a finger landed on, and what it has done since.
const Touch = struct {
    on: enum { preview, dial, other },
    x: f32,
    y: f32,
    at: u64,
    moved: bool = false,
    held: bool = false,
};

/// Where a tap or long press focused.
const Ring = struct {
    x: f32,
    y: f32,
    /// The same point, 0..1 of the picture.
    p: [2]f32,
    at: u64,
    locked: bool,
};

const long_press_ns = 450 * std.time.ns_per_ms;
const loupe_ns = 1500 * std.time.ns_per_ms;

const App = struct {
    glue: *main.Glue,
    looper: *c.ALooper,
    gpu: Gpu = .{},
    camera: Camera,
    input: ?*c.AInputQueue = null,
    layout: Layout = undefined,
    insets: ?[2]i32 = null,
    density: f32,
    resumed: bool = false,
    allowed: bool = false,
    dirty: bool = true,
    quit: bool = false,
    /// A finger is on the shutter.
    pressing: bool = false,
    timer: shutter.Timer = .{},
    /// Consume the matching Back release after cancelling on key down.
    timer_back: bool = false,
    flash_until: u64 = 0,
    first_frame_shown: bool = false,
    /// The accelerometer, for which way up the phone is held.
    sensors: ?*c.ASensorEventQueue = null,
    accelerometer: ?*const c.ASensor = null,
    /// How the phone is held: degrees clockwise from upright, in steps of 90.
    turn: i32 = 0,
    /// Gravity, smoothed (m/s²: x right, y up the screen, z out of it).
    gravity: [3]f32 = .{ 0, 9.8, 0 },
    /// Last drawn level state, to avoid redundant redraws when the phone is still.
    last_level: ?overlay.Level = null,
    settings: Settings = .{},
    font: Font = .{},
    env: ?jni.Env = null,
    touch: ?Touch = null,
    ring: ?Ring = null,
    /// Manual focus: where the dial is (0 far .. 1 near), when it last went to the camera.
    manual: bool = false,
    dial_p: f32 = 0,
    dial_sent: u64 = 0,
    /// The zoomed-in view while focusing by hand: until when, and where (0..1 of the picture).
    loupe_until: u64 = 0,
    loupe_at: [2]f32 = .{ 0.5, 0.5 },
    /// The dial showing, if one is, and the stop under its mark (fractional while dragged).
    open: ?Control = null,
    dial_pos: f32 = 0,
    /// Set by hand (null: automatic).
    iso: ?i32 = null,
    shutter_ns: ?i64 = null,
    balance: ?usize = null,
    ev: f32 = 0,
    /// The automatic half when only ISO or only shutter is set by hand (the app meters for it),
    /// and the meter's reading when both are.
    auto_iso: i32 = 100,
    auto_ns: i64 = 10_000_000,
    meter_ev: f32 = 0,
    /// Automatic spot-exposure offset (EV) when the user taps a bright/dark subject in Auto AE.
    tap_ev: f32 = 0,
    /// Closed-loop auto white balance [R, B] gains (G = 1) when factory true-color CCM is active.
    auto_wb: [2]f32 = .{ 1.8, 2.2 },
    /// Last settled auto WB per camera (0 back, 1 front), preserved across resumes and RAW toggles.
    saved_wb: [2]?[2]f32 = .{ null, null },
    wb_frames: u32 = 0,
    /// Frames to skip metering after a control update so the camera pipeline settles first.
    meter_wait: u8 = 0,
    motion: low_light.Motion = .{},
    frames_seen: u32 = 0,
    gallery: Gallery = .{},
    /// The gallery is easing or flinging something.
    gallery_busy: bool = false,
    /// A finger is on the gallery button.
    thumb_pressed: bool = false,
    haptics: jni.Haptics = .{},

    fn handleEvents(self: *App) void {
        _ = self.glue.bell.take();
        while (self.glue.events.pop()) |event| {
            self.handle(event);
            // Last: once counted, a waiting main thread may go on (and, after destroy, free glue).
            self.glue.handled.add();
            if (self.quit) return;
        }
    }

    fn relayout(self: *App) void {
        self.cancelInput();
        self.layout = Layout.of(self.gpu.width, self.gpu.height, self.density, self.insets);
        const p = self.layout.preview;
        log.info("viewfinder: {d:.0}x{d:.0}, toolbar y {d:.0}, shutter y {d:.0}", .{ p.w, p.h, self.layout.buttons_y, self.layout.shutter_y });
        if (self.ring) |*r| {
            r.x = p.x + r.p[0] * p.w;
            r.y = p.y + r.p[1] * p.h;
        }
        if (self.gallery.view != .closed) self.gallery.resize(self.layout);
    }

    fn handle(self: *App, event: main.Event) void {
        switch (event) {
            .window_created => |window| {
                self.since("window");
                self.insets = window.insets;
                self.gpu.attach(window.handle) catch |e| {
                    log.err("app: can't draw: {t}", .{e});
                    self.gpu.detach();
                    return;
                };
                self.since("drawing set up");
                if (!self.font.ready()) {
                    self.font.load() catch |e| log.err("app: no text: {t}", .{e});
                    self.since("text ready");
                }
                self.relayout();
                self.draw();
            },
            .window_destroyed => {
                self.cancelInput();
                self.gpu.dropFrames();
                self.gpu.detach();
            },
            .window_redraw => |window| {
                const resized = self.gpu.resized(window.handle);
                const changed = window.insets != null and !std.meta.eql(self.insets, window.insets);
                if (changed) self.insets = window.insets;
                if (self.gpu.ready() and (changed or resized)) self.relayout();
                self.dirty = true;
                self.draw();
            },
            .config_changed => |density| {
                if (density != self.density) {
                    self.density = density;
                    if (self.gpu.ready()) self.relayout();
                }
            },
            .input_created => |queue| {
                c.AInputQueue_attachLooper(queue, self.looper, id_input, null, null);
                self.input = queue;
            },
            .input_destroyed => {
                self.cancelInput();
                if (self.input) |q| c.AInputQueue_detachLooper(q);
                self.input = null;
            },
            .resumed => |allowed| {
                self.since("in front");
                self.resumed = true;
                self.allowed = allowed;
                self.dirty = true;
                if (self.gallery.view == .closed) self.listen(true);
                if (allowed) self.openCamera();
                // Photos may have been deleted elsewhere meanwhile.
                if (self.first_frame_shown) if (self.env) |env| self.gallery.refresh(env);
            },
            .paused => {
                self.resumed = false;
                self.timer = .{};
                self.listen(false);
                self.closeCamera();
            },
            .destroy => {
                self.closeCamera();
                if (self.sensors) |q| {
                    _ = c.ASensorEventQueue_disableSensor(q, self.accelerometer);
                    if (c.ASensorManager_getInstanceForPackage(package)) |m| _ = c.ASensorManager_destroyEventQueue(m, q);
                    self.sensors = null;
                }
                if (self.input) |q| c.AInputQueue_detachLooper(q);
                self.input = null;
                self.gallery.deinit();
                self.gpu.deinit();
                if (self.camera.manager) |manager| c.ACameraManager_delete(manager);
                if (self.env) |env| self.haptics.deinit(env);
                _ = c.ALooper_removeFd(self.looper, self.glue.bell.fd);
                _ = c.ALooper_removeFd(self.looper, self.camera.frames.fd);
                if (library.isStarted()) _ = c.ALooper_removeFd(self.looper, library.ready.fd);
                self.quit = true;
            },
        }
    }

    /// Starts or stops the accelerometer: about 15 readings a second while in front, 50 while
    /// the level shows (so it moves smoothly).
    fn listen(self: *App, on: bool) void {
        if (self.sensors == null and on) {
            const manager = c.ASensorManager_getInstanceForPackage(package) orelse return;
            self.accelerometer = c.ASensorManager_getDefaultSensor(manager, c.ASENSOR_TYPE_ACCELEROMETER) orelse return;
            self.sensors = c.ASensorManager_createEventQueue(manager, self.looper, id_sensor, null, null);
        }
        const q = self.sensors orelse return;
        if (on) {
            _ = c.ASensorEventQueue_disableSensor(q, self.accelerometer);
            _ = c.ASensorEventQueue_registerSensor(q, self.accelerometer, if (self.settings.level) 20_000 else 66_667, 0);
        } else {
            _ = c.ASensorEventQueue_disableSensor(q, self.accelerometer);
        }
    }

    fn handleSensor(self: *App) void {
        const q = self.sensors orelse return;
        var events: [8]c.ASensorEvent = undefined;
        while (true) {
            const n = c.ASensorEventQueue_getEvents(q, &events, events.len);
            if (n <= 0) break;
            for (events[0..@intCast(n)]) |e| {
                const g = e.unnamed_0.unnamed_0.data;
                for (0..3) |i| self.gravity[i] += (g[i] - self.gravity[i]) * 0.25;
                if (turnOf(g[0], g[1], g[2], self.turn)) |t| self.turn = t;
                if (self.settings.level and self.gallery.view == .closed) {
                    const lv = overlay.levelOf(self.gravity, self.turn);
                    const changed = if (lv) |now| if (self.last_level) |was|
                        now.level != was.level or @abs(now.horizon - was.horizon) > 0.005 or now.target != was.target
                    else
                        true else self.last_level != null;
                    if (changed) {
                        self.last_level = lv;
                        self.dirty = true;
                    }
                }
            }
        }
    }

    fn openCamera(self: *App) void {
        if (self.camera.isOpen()) return;
        self.camera.raw_on = self.settings.raw;
        // Focus starts automatic each time; exposure and white balance stay as they were set.
        self.manual = false;
        self.ring = null;
        self.tap_ev = 0;
        if (self.open == .focus) self.open = null;
        // A white balance set by hand is an index into the list of the camera it was set on
        // (Kelvin stops, or the few presets of a camera without factory colour calibration).
        const kelvin: ?u16 = if (self.balance) |b| controls.wbEntry(b).kelvin else null;
        const opened = self.camera.open();
        // The open camera's list from now on (set while opening, even if that then failed).
        if (kelvin) |k| self.balance = controls.nearestWb(k);
        opened catch |e| {
            log.err("app: camera didn't open: {t}", .{e});
            return;
        };
        // Settings made on the other camera may be past this one's limits.
        if (self.iso) |v| self.iso = std.math.clamp(v, camera_mod.iso_range[0], camera_mod.iso_range[1]);
        if (self.shutter_ns) |v| self.shutter_ns = std.math.clamp(v, camera_mod.exposure_range[0], camera_mod.exposure_range[1]);
        self.ev = std.math.clamp(self.ev, camera_mod.ev_range[0], camera_mod.ev_range[1]);
        self.auto_iso = std.math.clamp(self.auto_iso, camera_mod.iso_range[0], camera_mod.iso_range[1]);
        self.auto_ns = std.math.clamp(self.auto_ns, camera_mod.exposure_range[0], camera_mod.exposure_range[1]);
        if (self.camera.hasTrueColor()) {
            const slot: usize = if (self.camera.front) 1 else 0;
            self.auto_wb = self.saved_wb[slot] orelse self.camera.gainsForKelvin(4200);
            self.wb_frames = 0;
        }
        self.settle();
        self.send(.none);
        if (self.gallery.view != .closed) self.camera.pause();
        self.since("camera open");
    }

    fn closeCamera(self: *App) void {
        self.cancelInput();
        // The GPU's hold on camera buffers goes first, then the camera.
        self.gpu.dropFrames();
        self.camera.close();
    }

    /// Startup timings, until the first live picture is on screen.
    fn since(self: *App, what: []const u8) void {
        if (!self.first_frame_shown) log.info("app: {s} at {d:.0} ms", .{ what, log.ms(self.glue.created_at, log.now()) });
    }

    fn handleFrames(self: *App) void {
        _ = self.camera.frames.take();
        const image = self.camera.latest() orelse return;
        if (!self.gpu.hasFrame()) self.since("first camera frame");
        // A late preview frame must not restart metering behind the gallery.
        if (!self.gpu.ready() or self.gallery.view != .closed) {
            c.AImage_delete(image);
            return;
        }
        self.gpu.setFrame(image);
        self.dirty = true;
        self.frames_seen +%= 1;
        if (self.meter_wait > 0) {
            self.meter_wait -= 1;
            return;
        }
        const need_ae = self.iso != null or self.shutter_ns != null;
        const locked = if (self.ring) |r| r.locked else false;
        // Spot exposure steers the camera's own AE: wait for it to land before judging again.
        const need_spot = self.ring != null and !locked and !need_ae and !self.camera.status.aeSettling();
        const need_wb = self.camera.hasTrueColor() and self.balance == null and !locked;
        const period: u32 = if ((need_wb and self.wb_frames < 8) or need_spot) 2 else 4;
        if ((need_ae or need_spot or need_wb) and self.frames_seen % period == 0) self.meter(need_ae, need_spot, need_wb);
    }

    /// Runs exposure metering (manual priority or tapped spot-exposure) and closed-loop auto
    /// white balance (when factory ForwardMatrix true-color CCM is active and WB is automatic).
    fn meter(self: *App, need_ae: bool, need_spot: bool, need_wb: bool) void {
        const spot: ?[2]f32 = if (self.ring) |r| r.p else null;
        const wb_shift: [2]f32 = if (self.camera.hasTrueColor() and self.balance == null)
            .{ self.auto_wb[0] / @max(self.camera.wb_d65[0], 0.1), self.auto_wb[1] / @max(self.camera.wb_d65[1], 0.1) }
        else
            .{ 1.0, 1.0 };
        const watch = self.autoCandidate() != null;
        if (!watch) self.motion.reset();
        const m = self.gpu.measure(self.camera.orientation, self.camera.front, spot, wb_shift, if (watch) &self.motion else null) orelse return;
        var changed = false;

        if (need_ae) {
            const gamma = 2.2;
            const target = std.math.pow(f32, 0.46, gamma) * std.math.pow(f32, 2, self.ev - 0.33);
            const now = @max(std.math.pow(f32, m.luma, gamma), 1e-4);
            const off = std.math.log2(target / now);
            if (self.iso != null and self.shutter_ns != null) {
                self.meter_ev = -off;
            } else if (@abs(off) >= 0.12) {
                const k = std.math.pow(f32, 2, std.math.clamp(off, -2, 2) * 0.6);
                if (self.iso != null) {
                    // Handheld, automatic shutter stays at 1/4 s or faster.
                    const ns = @as(f32, @floatFromInt(self.auto_ns)) * k;
                    self.auto_ns = @intFromFloat(std.math.clamp(ns, @as(f32, @floatFromInt(camera_mod.exposure_range[0])), @min(@as(f32, @floatFromInt(camera_mod.exposure_range[1])), 250e6)));
                } else {
                    const iso = @as(f32, @floatFromInt(self.auto_iso)) * k;
                    self.auto_iso = @intFromFloat(std.math.clamp(iso, @as(f32, @floatFromInt(camera_mod.iso_range[0])), @as(f32, @floatFromInt(camera_mod.iso_range[1]))));
                }
                changed = true;
            }
        } else if (need_spot) {
            // Spot-meter inside the yellow tap ring: pulls down freely for bright screens/lights,
            // but caps upward lift (and blocks it when highlights are already clipping) so tapping
            // a dark object in a lit room never blows out bright lights or white surfaces.
            const gamma = 2.2;
            const target = std.math.pow(f32, 0.46, gamma) * std.math.pow(f32, 2, self.ev);
            const now = @max(std.math.pow(f32, m.spot_luma, gamma), 1e-4);
            const off = std.math.log2(target / now);
            const max_up: f32 = if (m.highlight_pct > 0.02) 0.0 else 0.5;
            if (@abs(off) >= 0.18) {
                const hi = @min(max_up, camera_mod.ev_range[1] - self.ev);
                const lo = camera_mod.ev_range[0] - self.ev;
                const next_ev = std.math.clamp(self.tap_ev + std.math.clamp(off, -1.5, 1.0) * 0.25, lo, hi);
                if (@abs(next_ev - self.tap_ev) >= 0.12) {
                    self.tap_ev = next_ev;
                    changed = true;
                }
            }
        }

        if (need_wb and m.wb_weight > 0.05 and m.r > 1e-4 and m.g > 1e-4 and m.b > 1e-4) {
            self.wb_frames +|= 1;
            // Compute target WB in daylight-referenced space (immune to feedback runaway on
            // coloured walls) with partial warm adaptation below D65 so yellow walls and warm
            // indoor lamps stay natural while cool 6500K monitors stay neutral.
            const d65 = self.camera.wb_d65;
            const raw_r = d65[0] * (m.g / m.r);
            const raw_b = d65[1] * (m.g / m.b);
            const log_r = std.math.clamp(@log(raw_r / d65[0]), -1.2, 1.2);
            const log_b = std.math.clamp(@log(raw_b / d65[1]), -1.2, 1.2);
            const tint = (log_r + log_b) * 0.5;
            const temp = (log_r - log_b) * 0.5; // < 0 means scene is warmer than D65
            var adapt_temp: f32 = temp * 0.92;
            var adapt_tint: f32 = tint * 0.92;
            if (temp < 0) {
                const cool_damp = std.math.clamp(1.0 - m.blue_cast * 3.0, 0.25, 1.0);
                adapt_temp = temp * 0.56 * cool_damp;
                adapt_tint = tint * 0.85;
            }
            const tgt = self.camera.clampWbGains(.{
                d65[0] * @exp(adapt_tint + adapt_temp),
                d65[1] * @exp(adapt_tint - adapt_temp),
            });
            const step: f32 = if (self.wb_frames <= 8) 0.28 else 0.20;
            const next = .{
                self.auto_wb[0] * std.math.pow(f32, tgt[0] / @max(self.auto_wb[0], 0.1), step),
                self.auto_wb[1] * std.math.pow(f32, tgt[1] / @max(self.auto_wb[1], 0.1), step),
            };
            if (@abs(next[0] - self.auto_wb[0]) > 0.008 or @abs(next[1] - self.auto_wb[1]) > 0.008) {
                self.auto_wb = next;
                self.saved_wb[if (self.camera.front) 1 else 0] = next;
                changed = true;
            }
        }

        if (changed) {
            self.settle();
            self.send(.none);
        }
    }

    /// Skips metering until frames made with the controls just sent come back: the HAL's
    /// request-to-result latency plus two, so a loop never corrects for a change twice.
    fn settle(self: *App) void {
        self.motion.reset();
        self.meter_wait = self.camera.sync_latency + 2;
    }

    /// Everything the camera should do now, from what's set.
    fn controlsNow(self: *const App) camera_mod.Controls {
        var out: camera_mod.Controls = .{};
        if (self.manual) {
            out.focus = .{ .manual = focus.diopters(self.dial_p) };
        } else if (self.ring) |r| {
            out.focus = .{ .point = r.p };
            out.lock = r.locked;
        }
        // Subtle -1/3 EV headroom in Auto AE keeps bright lamps/LEDs from clipping to flat white.
        out.exposure = if (self.iso == null and self.shutter_ns == null)
            .{ .auto = camera_mod.evSteps(self.ev + self.tap_ev - 0.33) }
        else
            .{ .manual = .{ .iso = self.iso orelse self.auto_iso, .ns = self.shutter_ns orelse self.auto_ns } };
        out.awb = if (self.balance) |b| controls.wbEntry(b).mode else controls.awb_auto;
        if (self.camera.hasTrueColor()) {
            out.wb_gains = if (self.balance) |b| self.camera.gainsForKelvin(controls.wbEntry(b).kelvin) else self.auto_wb;
        }
        return out;
    }

    fn send(self: *App, trigger: Camera.Trigger) void {
        self.camera.apply(self.controlsNow(), trigger);
        self.dirty = true;
    }

    /// A button in the row: opens its dial, or closes it if it's open.
    fn tapChip(self: *App, control: Control) void {
        if (self.open == control) {
            self.open = null;
            self.dirty = true;
            return;
        }
        if (control == .focus and !self.camera.has_af) return;
        // With ISO and shutter both set, exposure compensation has nothing to shift.
        if (control == .ev and self.iso != null and self.shutter_ns != null) return;
        self.open = control;
        const exposure = self.displayedExposure();
        const range = controls.bounds(control);
        const raw_pos: usize = switch (control) {
            .iso => controls.nearestIso(exposure.iso),
            .shutter => controls.nearestShutter(exposure.ns),
            .wb => self.balance orelse if (self.camera.hasTrueColor()) controls.nearestWb(self.camera.kelvinOf(self.auto_wb)) else controls.nearestWb(5000),
            .ev => controls.nearestEv(self.ev),
            .focus => 0,
        };
        self.dial_pos = @floatFromInt(std.math.clamp(raw_pos, range[0], range[1]));
        if (control == .focus and !self.manual) self.setManual(true);
        self.dirty = true;
    }

    /// The dial's "A": that control back to automatic.
    fn setAuto(self: *App, control: Control) void {
        switch (control) {
            .iso => self.iso = null,
            .shutter => self.shutter_ns = null,
            .wb => self.balance = null,
            .ev => {
                self.ev = 0;
                self.dial_pos = @floatFromInt(controls.nearestEv(0));
            },
            .focus => {
                self.open = null;
                self.setManual(false);
                return;
            },
        }
        self.settle();
        self.send(.none);
    }

    fn isAuto(self: *const App, control: Control) bool {
        return switch (control) {
            .iso => self.iso == null,
            .shutter => self.shutter_ns == null,
            .wb => self.balance == null,
            .ev => self.ev == 0,
            .focus => !self.manual,
        };
    }

    /// The dial for `control` came to stop `i`.
    fn setStop(self: *App, control: Control, i: usize) void {
        // Start the other dial at the exposure shown to the user.
        if (self.iso == null and self.shutter_ns == null) {
            const exposure = self.displayedExposure();
            self.auto_iso = @max(exposure.iso, camera_mod.iso_range[0]);
            self.auto_ns = @max(exposure.ns, camera_mod.exposure_range[0]);
        }
        switch (control) {
            .iso => self.iso = std.math.clamp(controls.isos[i], camera_mod.iso_range[0], camera_mod.iso_range[1]),
            .shutter => self.shutter_ns = std.math.clamp(controls.shutterNs(i), camera_mod.exposure_range[0], camera_mod.exposure_range[1]),
            .wb => self.balance = i,
            .ev => self.ev = controls.evAt(i),
            .focus => {},
        }
        self.settle();
        self.send(.none);
    }

    fn handleInput(self: *App) void {
        const queue = self.input orelse return;
        var event: ?*c.AInputEvent = null;
        while (c.AInputQueue_getEvent(queue, &event) >= 0) {
            if (c.AInputQueue_preDispatchEvent(queue, event) != 0) continue;
            const handled = self.onInput(event.?);
            c.AInputQueue_finishEvent(queue, event, @intFromBool(handled));
        }
    }

    fn onInput(self: *App, event: *c.AInputEvent) bool {
        switch (c.AInputEvent_getType(event)) {
            c.AINPUT_EVENT_TYPE_KEY => {
                const code = c.AKeyEvent_getKeyCode(event);
                if (code == c.AKEYCODE_BACK) {
                    if (self.timer_back) {
                        if (c.AKeyEvent_getAction(event) == c.AKEY_EVENT_ACTION_UP) self.timer_back = false;
                        return true;
                    }
                    if (self.timer.remaining != 0) {
                        self.timer_back = c.AKeyEvent_getAction(event) == c.AKEY_EVENT_ACTION_DOWN;
                        self.timer.cancel();
                        log.info("timer: cancelled", .{});
                        self.dirty = true;
                        return true;
                    }
                    if (self.gallery.view == .closed) return false;
                    if (c.AKeyEvent_getAction(event) == c.AKEY_EVENT_ACTION_UP) self.galleryBack();
                    return true;
                }
                if (self.gallery.view != .closed) return false;
                if (code != c.AKEYCODE_VOLUME_UP and code != c.AKEYCODE_VOLUME_DOWN and code != c.AKEYCODE_CAMERA) return false;
                // Volume keys are a shutter, the way they are in most camera apps.
                if (c.AKeyEvent_getAction(event) == c.AKEY_EVENT_ACTION_DOWN and c.AKeyEvent_getRepeatCount(event) == 0) self.pressShutter();
                return true;
            },
            c.AINPUT_EVENT_TYPE_MOTION => {
                if (!self.resumed or !self.gpu.ready()) return false;
                if (self.gallery.view != .closed) {
                    if (self.env) |env| self.gallery.onMotion(event, env, self.glue.activity.*.clazz, &self.gpu);
                    if (self.gallery.view == .closed) self.leftGallery();
                    self.dirty = true;
                    return true;
                }
                const action = c.AMotionEvent_getAction(event) & c.AMOTION_EVENT_ACTION_MASK;
                const x = c.AMotionEvent_getX(event, 0);
                const y = c.AMotionEvent_getY(event, 0);
                const l = self.layout;
                const on = l.onShutter(x, y);
                if (action == c.AMOTION_EVENT_ACTION_MOVE) self.touchMoved(x, y);
                if (action == c.AMOTION_EVENT_ACTION_UP) self.touchUp();
                if (action == c.AMOTION_EVENT_ACTION_UP or action == c.AMOTION_EVENT_ACTION_CANCEL) self.touch = null;
                if (action == c.AMOTION_EVENT_ACTION_UP and self.thumb_pressed and Layout.near(x, y, l.thumb_x, l.shutter_y, l.thumb_r + 14 * l.dp)) self.openGallery();
                if (action != c.AMOTION_EVENT_ACTION_DOWN and action != c.AMOTION_EVENT_ACTION_MOVE) self.thumb_pressed = false;
                switch (action) {
                    // With the timer off, submit the shot as the finger lands.
                    c.AMOTION_EVENT_ACTION_DOWN => if (on) {
                        self.pressing = true;
                        self.pressShutter();
                    } else if (Layout.near(x, y, l.switch_x, l.shutter_y, l.thumb_r + 14 * l.dp)) {
                        self.flipCamera();
                    } else if (Layout.near(x, y, l.thumb_x, l.shutter_y, l.thumb_r + 14 * l.dp)) {
                        self.thumb_pressed = true;
                    } else if (l.chipAt(x, y)) |slot| {
                        self.tapChip(@fromBackingInt(@intCast(slot)));
                    } else if (self.open != null and l.dial.contains(x, y)) {
                        const a = controls.autoButton(l.dial, l.dp);
                        if (Layout.near(x, y, a[0], a[1], a[2] + 8 * l.dp)) {
                            self.setAuto(self.open.?);
                        } else {
                            self.touch = .{ .on = .dial, .x = x, .y = y, .at = log.now() };
                            if (self.open == .focus) self.loupe_until = log.now() + loupe_ns;
                        }
                    } else if (l.inPreview(x, y) != null) {
                        self.touch = .{ .on = .preview, .x = x, .y = y, .at = log.now() };
                    } else if (Layout.near(x, y, l.timer_x, l.buttons_y, l.button_r)) {
                        self.timer.cycle();
                        log.info("timer: {t}", .{self.timer.delay});
                        self.feel(jni.Haptics.tick);
                    } else if (Layout.near(x, y, l.grid_x, l.buttons_y, l.button_r)) {
                        self.settings.grid = !self.settings.grid;
                        self.saveSettings();
                    } else if (self.camera.can_raw and Layout.near(x, y, l.raw_x, l.buttons_y, l.button_r)) {
                        self.toggleRaw();
                    } else if (Layout.near(x, y, l.level_x, l.buttons_y, l.button_r)) {
                        self.settings.level = !self.settings.level;
                        self.saveSettings();
                        if (self.resumed) self.listen(true);
                    },
                    c.AMOTION_EVENT_ACTION_UP, c.AMOTION_EVENT_ACTION_CANCEL => self.pressing = false,
                    c.AMOTION_EVENT_ACTION_MOVE => if (self.pressing and !on) {
                        self.pressing = false;
                    },
                    else => {},
                }
                self.dirty = true;
                return true;
            },
            else => return false,
        }
    }

    fn touchMoved(self: *App, x: f32, y: f32) void {
        if (self.touch == null) return;
        const touch = &self.touch.?;
        switch (touch.on) {
            .dial => {
                const control = self.open orelse return;
                const dx = x - touch.x;
                touch.x = x;
                self.dirty = true;
                if (control == .focus) {
                    // The ruler follows the finger: dragging it left brings nearer distances
                    // under the mark.
                    const travel = self.layout.dial.w * 1.6;
                    self.dial_p = std.math.clamp(self.dial_p - dx / travel, 0, 1);
                    self.loupe_until = log.now() + loupe_ns;
                    const now = log.now();
                    if (now - self.dial_sent > 25 * std.time.ns_per_ms) self.sendManual();
                    return;
                }
                const range = controls.bounds(control);
                const first: f32 = @floatFromInt(range[0]);
                const last: f32 = @floatFromInt(range[1]);
                const before = @round(self.dial_pos);
                self.dial_pos = std.math.clamp(self.dial_pos - dx / (controls.step_dp * self.layout.dp), first, last);
                const after = @round(self.dial_pos);
                if (after != before) {
                    self.setStop(control, @intFromFloat(after));
                    self.feel(jni.Haptics.tick);
                }
            },
            .preview => {
                const dx = x - touch.x;
                const dy = y - touch.y;
                const slop = 10 * self.layout.dp;
                if (dx * dx + dy * dy > slop * slop) touch.moved = true;
            },
            .other => {},
        }
    }

    fn touchUp(self: *App) void {
        const touch = self.touch orelse return;
        switch (touch.on) {
            .dial => if (self.open == .focus) self.sendManual() else {
                self.dial_pos = @round(self.dial_pos);
            },
            .preview => if (!touch.moved and !touch.held) self.tap(touch.x, touch.y),
            .other => {},
        }
    }

    /// A finger held still on the picture: focus and exposure locked there.
    fn checkLongPress(self: *App) void {
        if (self.touch == null) return;
        const t = &self.touch.?;
        if (t.on != .preview or t.moved or t.held or self.open == .focus) return;
        if (log.now() - t.at < long_press_ns) return;
        t.held = true;
        const p = self.layout.inPreview(t.x, t.y) orelse return;
        self.manual = false;
        self.tap_ev = 0;
        self.ring = .{ .x = t.x, .y = t.y, .p = p, .at = log.now(), .locked = true };
        self.settle();
        self.send(.start);
    }

    /// A tap on the picture: focus there (and expose for it); a tap on the ring again goes
    /// back to automatic. With the focus dial open, it moves the loupe there instead.
    fn tap(self: *App, x: f32, y: f32) void {
        const p = self.layout.inPreview(x, y) orelse return;
        if (self.open == .focus) {
            self.loupe_at = p;
            self.loupe_until = log.now() + loupe_ns;
            self.dirty = true;
            return;
        }
        if (self.ring) |r| if (Layout.near(x, y, r.x, r.y, 40 * self.layout.dp)) {
            self.ring = null;
            self.tap_ev = 0;
            self.settle();
            self.send(.cancel);
            return;
        };
        self.manual = false;
        self.tap_ev = 0;
        self.ring = .{ .x = x, .y = y, .p = p, .at = log.now(), .locked = false };
        self.settle();
        self.send(.start);
    }

    /// Manual focus on or off. On, the dial starts where the autofocus had the lens.
    fn setManual(self: *App, on: bool) void {
        self.manual = on;
        self.ring = null;
        self.tap_ev = 0;
        if (on) {
            self.dial_p = focus.position(self.camera.status.focus());
            self.sendManual();
            self.loupe_until = log.now() + loupe_ns;
        } else {
            self.send(.cancel);
        }
        self.dirty = true;
    }

    fn sendManual(self: *App) void {
        self.send(.none);
        self.dial_sent = log.now();
    }

    fn feel(self: *App, kind: i32) void {
        if (self.env) |env| self.haptics.feel(env, self.glue.activity.*.clazz, kind);
    }

    /// Raw (DNG) photos on or off: the camera opens again with or without its raw output.
    fn toggleRaw(self: *App) void {
        self.settings.raw = !self.settings.raw;
        self.saveSettings();
        if (self.resumed and self.allowed) {
            self.closeCamera();
            self.openCamera();
        }
        self.feel(jni.Haptics.tick);
        self.dirty = true;
    }

    /// Front camera to back, or back to front.
    fn flipCamera(self: *App) void {
        if (!self.resumed or !self.allowed) return;
        self.closeCamera();
        self.camera.front = !self.camera.front;
        self.open = null;
        self.openCamera();
        self.feel(jni.Haptics.click);
        self.dirty = true;
    }

    /// No pending shutter or focus gesture may survive a change of camera,
    /// preview surface or input queue, or a trip to the gallery.
    fn cancelInput(self: *App) void {
        self.motion.reset();
        self.timer.cancel();
        self.timer_back = false;
        self.flash_until = 0;
        self.loupe_until = 0;
        self.thumb_pressed = false;
        self.pressing = false;
        self.touch = null;
        self.dirty = true;
    }

    fn openGallery(self: *App) void {
        const env = self.env orelse return;
        self.cancelInput();
        self.listen(false);
        self.camera.pause();
        self.gallery.open(env, self.layout);
        self.dirty = true;
    }

    fn galleryBack(self: *App) void {
        _ = self.gallery.back(&self.gpu);
        if (self.gallery.view == .closed) self.leftGallery();
        self.dirty = true;
    }

    /// Back to the camera: the live picture starts again.
    fn leftGallery(self: *App) void {
        if (self.resumed) self.listen(true);
        if (self.camera.isOpen()) self.send(.none);
        self.dirty = true;
    }

    fn handleLibrary(self: *App) void {
        if (!self.gpu.ready()) {
            // Nowhere to put them: let them go (they're asked for again when needed).
            _ = library.ready.take();
            while (library.take()) |d| std.heap.c_allocator.free(d.pixels);
            self.gallery.asked.clearRetainingCapacity();
            return;
        }
        if (self.gallery.receive(&self.gpu)) self.dirty = true;
    }

    fn saveSettings(self: *App) void {
        if (self.glue.activity.*.internalDataPath) |dir| self.settings.save(dir);
    }

    fn pressShutter(self: *App) void {
        if (!self.resumed or !self.gpu.ready() or !self.camera.isOpen()) return;
        switch (self.timer.press(log.now())) {
            .capture => self.shoot(false),
            .started, .cancelled => |action| {
                log.info("timer: {t}", .{action});
                self.loupe_until = 0;
                self.feel(jni.Haptics.tick);
                self.dirty = true;
            },
        }
    }

    /// Keep user-set controls, exposure lock and RAW pairs exactly as requested.
    fn autoCandidate(self: *const App) ?low_light.Exposure {
        if (self.camera.analogue_limit == 0 or self.camera.raw_target != null or
            self.manual or self.iso != null or self.shutter_ns != null or self.balance != null or
            self.ev != 0 or self.camera.controls.lock or self.meter_wait != 0) return null;
        const e = self.camera.status.alternativeExposure() orelse return null;
        if (e.iso < camera_mod.iso_range[0] or e.iso > camera_mod.iso_range[1] or
            e.ns < camera_mod.exposure_range[0] or e.ns > camera_mod.exposure_range[1]) return null;
        return e;
    }

    fn plannedExposure(self: *const App) ?low_light.Exposure {
        const e = self.autoCandidate() orelse return null;
        return if (self.motion.steady(log.now())) e else null;
    }

    fn displayedExposure(self: *const App) struct { iso: i32, ns: i64 } {
        if (self.plannedExposure()) |e| return .{ .iso = @intCast(e.iso), .ns = e.ns };
        const s = &self.camera.status;
        return .{
            .iso = self.iso orelse (if (self.shutter_ns != null) self.auto_iso else @atomicLoad(i32, &s.iso, .monotonic)),
            .ns = self.shutter_ns orelse (if (self.iso != null) self.auto_ns else @atomicLoad(i64, &s.exposure_ns, .monotonic)),
        };
    }

    fn shoot(self: *App, timed: bool) void {
        self.dirty = true;
        if (!self.camera.shoot(self.turn, self.plannedExposure())) return;
        // A timer shot should be free of vibration at the moment of exposure.
        if (!timed) self.feel(jni.Haptics.click);
        self.flash_until = log.now() + flash_ns;
    }

    /// A static loupe, a held finger, a countdown or an Undo message only needs
    /// one wake-up at its next change. Camera frames still wake us as they arrive.
    fn waitMs(self: *const App) c_int {
        if (!self.resumed or !self.gpu.ready()) return -1;
        if (self.gallery_busy or self.flash_until != 0) return 0;
        const now = log.now();
        if (self.gallery.view != .closed) {
            return shutter.waitMs(now, if (self.gallery.toast) |t| t.until else null);
        }
        var next = self.timer.next();
        if (self.open == .focus and self.loupe_until != 0)
            next = @min(next orelse self.loupe_until, self.loupe_until);
        if (self.touch) |t| {
            if (t.on == .preview and !t.moved and !t.held and self.open != .focus) {
                const at = t.at + long_press_ns;
                next = @min(next orelse at, at);
            }
        }
        return shutter.waitMs(now, next);
    }

    fn tick(self: *App) void {
        if (!self.resumed or !self.gpu.ready()) return;
        if (self.gallery.view != .closed) {
            const moving = self.gallery.tick();
            if (self.gallery_busy or moving) self.dirty = true;
            self.gallery_busy = moving;
            return;
        }
        self.gallery_busy = false;
        self.checkLongPress();
        const now = log.now();
        if (self.loupe_until != 0 and now >= self.loupe_until) {
            self.loupe_until = 0;
            self.dirty = true;
        }
        switch (self.timer.tick(now)) {
            .idle => {},
            .redraw => self.dirty = true,
            .capture => self.shoot(true),
        }
        if (self.flash_until != 0) {
            if (now >= self.flash_until) self.flash_until = 0;
            self.dirty = true;
        }
    }

    fn draw(self: *App) void {
        if (!self.gpu.ready() or !self.dirty) return;
        self.dirty = false;
        const l = self.layout;
        self.gpu.begin();
        if (self.gallery.view != .closed) {
            self.gallery.draw(&self.gpu, &self.font);
            self.gpu.end();
            return;
        }
        const texel = [2]f32{ 1.0 / @as(f32, camera_mod.preview_w), 1.0 / @as(f32, camera_mod.preview_h) };
        self.gpu.drawFrame(l.preview, self.camera.orientation, texel, .{ .peaking = self.open == .focus, .mirror = self.camera.front });
        const now = log.now();
        const flash = @as(f32, @floatFromInt(self.flash_until -| now)) / flash_ns;
        if (flash > 0) self.gpu.shape(l.preview, 0, 0, .{ 0, 0, 0, 0.75 * flash });
        if (self.settings.grid) overlay.grid(&self.gpu, l.preview, l.dp);
        if (self.settings.level) if (overlay.levelOf(self.gravity, self.turn)) |lv| overlay.level(&self.gpu, l.preview, l.dp, lv);
        overlay.levelIcon(&self.gpu, l.level_x, l.buttons_y, l.dp, self.settings.level);
        overlay.gridIcon(&self.gpu, l.grid_x, l.buttons_y, l.dp, self.settings.grid);
        if (self.camera.can_raw) self.drawRawButton();
        self.drawTimerButton();
        if (self.ring) |r| focus.ring(&self.gpu, &self.font, r.x, r.y, l.dp, @floatCast(log.ms(r.at, now)), self.camera.status.afState(), r.locked);
        if (self.open) |control| {
            if (control == .focus) {
                focus.dial(&self.gpu, &self.font, l.dial, self.dial_p, l.dp);
                controls.drawAuto(&self.gpu, &self.font, l.dial, false, l.dp);
                if (now < self.loupe_until) self.drawLoupe(texel);
            } else {
                controls.stopDial(&self.gpu, &self.font, l.dial, control, self.dial_pos, self.isAuto(control), l.dp);
            }
        }
        self.drawChips();
        self.drawThumb();
        self.gpu.circle(l.switch_x, l.shutter_y, l.thumb_r, 0, .{ 1, 1, 1, 0.14 });
        overlay.switchIcon(&self.gpu, l.switch_x, l.shutter_y, l.dp, white);
        self.drawShutter(flash);
        self.gpu.end();
        if (!self.first_frame_shown and self.gpu.hasFrame()) {
            self.first_frame_shown = true;
            log.info("app: first live picture on screen {d:.0} ms after start", .{log.ms(self.glue.created_at, log.now())});
            if (self.env) |env| self.gallery.refresh(env);
        }
    }

    fn drawTimerButton(self: *App) void {
        const l = self.layout;
        const dp = l.dp;
        const x = l.timer_x;
        const y = l.buttons_y;
        if (self.timer.delay == .off) {
            overlay.timerIcon(&self.gpu, x, y, dp, white);
            return;
        }
        const ink: gpu_mod.Color = .{ 0, 0, 0, 1 };
        const box: Rect = .{ .x = x - 26 * dp, .y = y - 13 * dp, .w = 52 * dp, .h = 26 * dp };
        self.gpu.shape(box, 13 * dp, 0, overlay.yellow);
        overlay.timerIcon(&self.gpu, x - 13 * dp, y, 0.72 * dp, ink);
        self.font.center(&self.gpu, self.timer.delay.label(), x + 9 * dp, y + 4.5 * dp, 12 * dp, ink);
    }

    fn drawShutter(self: *App, flash: f32) void {
        const l = self.layout;
        const dp = l.dp;
        const x = l.shutter_x;
        const y = l.shutter_y;
        self.gpu.circle(x, y, l.shutter_r, 4 * dp, if (self.timer.delay == .off) white else overlay.yellow);
        if (self.timer.remaining == 0) {
            // Contract on capture, then ease out over the existing preview flash.
            const inset = @max(if (self.pressing) @as(f32, 3) else 0, 6 * flash * flash);
            self.gpu.circle(x, y, l.shutter_r - (7 + inset) * dp, 0, if (self.pressing) pressed_grey else white);
            return;
        }
        // A stop button replaces the shutter for the duration of the countdown.
        const stop: Rect = .{ .x = x - 14 * dp, .y = y - 14 * dp, .w = 28 * dp, .h = 28 * dp };
        self.gpu.shape(stop, 6 * dp, 0, overlay.yellow);
        const show_glass = self.open == .focus and self.loupe_until != 0;
        const cy = l.preview.y + if (show_glass) l.preview.h * 0.62 else @min(74 * dp, l.preview.h / 3);
        self.gpu.circle(x, cy, 42 * dp, 0, .{ 0, 0, 0, 0.72 });
        self.font.countdown(&self.gpu, self.timer.remaining, x, cy, dp, white);
    }

    /// "RAW" in a small box: filled yellow when DNGs are being saved too.
    fn drawRawButton(self: *App) void {
        const l = self.layout;
        const box: Rect = .{ .x = l.raw_x - 21 * l.dp, .y = l.buttons_y - 12 * l.dp, .w = 42 * l.dp, .h = 24 * l.dp };
        if (self.settings.raw) {
            self.gpu.shape(box, 6 * l.dp, 0, overlay.yellow);
            self.font.center(&self.gpu, "RAW", l.raw_x, l.buttons_y + 4.5 * l.dp, 12 * l.dp, .{ 0, 0, 0, 1 });
        } else {
            self.gpu.shape(box, 6 * l.dp, 1.5 * l.dp, white);
            self.font.center(&self.gpu, "RAW", l.raw_x, l.buttons_y + 4.5 * l.dp, 12 * l.dp, white);
        }
    }

    /// The gallery button: the newest photo, in a rounded square.
    fn drawThumb(self: *App) void {
        const l = self.layout;
        const r = l.thumb_r * (if (self.thumb_pressed) @as(f32, 0.92) else 1);
        const box: Rect = .{ .x = l.thumb_x - r, .y = l.shutter_y - r, .w = r * 2, .h = r * 2 };
        if (self.gallery.newest()) |t| {
            self.gpu.photo(t.tex, box, gallery_mod.squareUv(t), 12 * l.dp, 1, 0);
        } else {
            self.gpu.shape(box, 12 * l.dp, 0, .{ 0.14, 0.14, 0.14, 1 });
            overlay.galleryIcon(&self.gpu, l.thumb_x, l.shutter_y, l.dp);
        }
        self.gpu.shape(box, 12 * l.dp, 1.5 * l.dp, .{ 1, 1, 1, 0.85 });
    }

    /// The row of controls: each shows its value, yellow when set by hand.
    fn drawChips(self: *App) void {
        const l = self.layout;
        const both = self.iso != null and self.shutter_ns != null;
        const w = l.width / 5 - 6 * l.dp;
        var buf: [5][24]u8 = undefined;
        const exposure = self.displayedExposure();
        const chips = [5]controls.Chip{
            .{ .caption = "ISO", .value = std.fmt.bufPrint(&buf[0], "{d}", .{exposure.iso}) catch "", .manual = self.iso != null, .open = self.open == .iso },
            .{ .caption = "SHUTTER", .value = controls.shutterLabel(&buf[1], @as(f64, @floatFromInt(@max(exposure.ns, 1))) / 1e9), .manual = self.shutter_ns != null, .open = self.open == .shutter },
            .{ .caption = "FOCUS", .value = if (!self.camera.has_af) "FIXED" else if (self.manual) "MF" else "AF", .manual = self.manual, .open = self.open == .focus, .dim = !self.camera.has_af },
            .{ .caption = "WB", .value = if (self.balance) |b|
                (if (self.camera.hasTrueColor()) std.fmt.bufPrint(&buf[3], "{d}K", .{controls.wbEntry(b).kelvin}) catch "" else controls.wbEntry(b).name)
            else
                "AUTO", .manual = self.balance != null, .open = self.open == .wb },
            if (both)
                .{ .caption = "METER", .value = controls.evLabel(&buf[4], self.meter_ev), .manual = false, .open = false }
            else
                .{ .caption = "EV", .value = controls.evLabel(&buf[4], self.ev), .manual = self.ev != 0, .open = self.open == .ev },
        };
        for (chips, 0..) |chip, i| controls.chip(&self.gpu, &self.font, l.chipX(i), l.bar_y, w, l.dp, chip);
    }

    /// A square of the picture around `loupe_at`, about four times bigger, near the top.
    fn drawLoupe(self: *App, texel: [2]f32) void {
        const l = self.layout;
        const glass = l.loupe(self.loupe_at);
        self.gpu.drawFrame(glass.box, self.camera.orientation, texel, .{
            .crop = glass.crop,
            .peaking = true,
            .mirror = self.camera.front,
            .radius = 14 * l.dp,
        });
        self.gpu.shape(glass.box, 14 * l.dp, 1.5 * l.dp, .{ 1, 1, 1, 0.9 });
    }
};

pub fn run(glue: *main.Glue) void {
    const looper = c.ALooper_prepare(c.ALOOPER_PREPARE_ALLOW_NON_CALLBACKS) orelse {
        log.err("app: no looper", .{});
        return;
    };
    var self = App{
        .glue = glue,
        .density = glue.density,
        .looper = looper,
        .camera = Camera.init() catch {
            log.err("app: no camera bell", .{});
            return;
        },
    };
    defer self.camera.frames.close();
    self.env = jni.attach(glue.activity.*.vm) catch null;
    defer if (self.env != null) jni.detach(glue.activity.*.vm);
    if (glue.activity.*.internalDataPath) |dir| self.settings = Settings.load(dir);
    _ = c.ALooper_addFd(looper, glue.bell.fd, id_events, c.ALOOPER_EVENT_INPUT, null, null);
    _ = c.ALooper_addFd(looper, self.camera.frames.fd, id_frames, c.ALOOPER_EVENT_INPUT, null, null);
    if (library.isStarted()) _ = c.ALooper_addFd(looper, library.ready.fd, id_library, c.ALOOPER_EVENT_INPUT, null, null);

    while (!self.quit) {
        // Drain input and lifecycle events before any timer can fire.
        var timeout = self.waitMs();
        while (!self.quit) {
            var fd: c_int = 0;
            var events: c_int = 0;
            var data: ?*anyopaque = null;
            const id = c.ALooper_pollOnce(timeout, &fd, &events, &data);
            timeout = 0;
            if (id < 0) break;
            switch (id) {
                id_events => self.handleEvents(),
                id_input => self.handleInput(),
                id_frames => self.handleFrames(),
                id_sensor => self.handleSensor(),
                id_library => self.handleLibrary(),
                else => {},
            }
        }
        if (!self.quit) {
            self.tick();
            self.draw();
        }
    }
}

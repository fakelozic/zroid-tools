//! Extra light for a photo: the lens's own lamp where it has one, the screen for a front camera
//! without. What each lens offers, what a press does, and when the light has reached the subject
//! so the exposure may start. No Android here, so all of it is tested on the PC.
//!
//! Nothing in here waits: the app's looper sleeps until `Shot.next`, and every wait ends at a
//! deadline even if the camera never answers.

const std = @import("std");
const ms = std.time.ns_per_ms;

pub const Mode = enum {
    off,
    /// The lamp fires when the camera finds the scene too dark.
    auto,
    /// Light for the photo only: the lamp fires, or the screen turns white.
    flash,
    /// Light that stays on while framing: the torch, or a bright border round the picture.
    steady,
};

/// What the open lens can do, from its characteristics.
pub const Caps = struct {
    /// It has a lamp of its own.
    lamp: bool = false,
    /// The camera meters and fires the lamp itself: when it's dark, or for every photo.
    auto_flash: bool = false,
    always_flash: bool = false,
    /// Its metering can be told that a light it doesn't control came on.
    external: bool = false,
    /// It faces the same way as the screen.
    front: bool = false,

    /// The screen stands in for a missing lamp, where it faces the subject.
    pub fn screen(c: Caps) bool {
        return c.front and !c.lamp;
    }

    pub fn any(c: Caps) bool {
        return c.lamp or c.front;
    }

    pub fn offers(c: Caps, mode: Mode) bool {
        return switch (mode) {
            .off => true,
            .auto => c.lamp and c.auto_flash,
            .flash, .steady => c.any(),
        };
    }
};

/// Who sets the exposure.
pub const Metering = enum {
    /// The camera.
    camera,
    /// The app: ISO or shutter was set by hand, and it finds the other one.
    app,
    /// The person: both were set by hand.
    fixed,
};

/// The button's next mode. Auto is passed over while ISO or shutter is set by hand, because the
/// camera then no longer judges how dark it is.
pub fn cycle(mode: Mode, caps: Caps, metering: Metering) Mode {
    var next = mode;
    while (true) {
        next = switch (next) {
            .off => .auto,
            .auto => .flash,
            .flash => .steady,
            .steady => .off,
        };
        if (next == .auto and metering != .camera) continue;
        if (caps.offers(next)) return next;
    }
}

/// What stays chosen when the live picture goes away (the gallery, RAW on or off, a lost
/// window): never a light that is on by itself.
pub fn afterPreview(mode: Mode) Mode {
    return if (mode == .steady) .off else mode;
}

/// What a press does.
pub const Plan = enum {
    /// Take the photo at once, as it looks.
    plain,
    /// At once, the lamp firing at its fixed power: the exposure was set by hand.
    single,
    /// The camera's own flash run: it meters a short pre-flash, then fires with the photo.
    precapture,
    /// The torch comes on, metering settles in its light, the photo is taken, the torch goes off.
    torch,
    /// The same, with the whole screen white.
    screen,

    pub fn waits(p: Plan) bool {
        return switch (p) {
            .plain, .single => false,
            .precapture, .torch, .screen => true,
        };
    }
};

/// `dark` is what the camera last said of the scene under automatic flash (null: nothing yet).
pub fn plan(mode: Mode, caps: Caps, metering: Metering, dark: ?bool) Plan {
    if (!caps.offers(mode)) return .plain;
    return switch (mode) {
        .off, .steady => .plain,
        // Only a camera that knows it's bright enough keeps the shutter instant.
        .auto => if (metering != .camera or dark == false) .plain else .precapture,
        .flash => if (caps.screen()) .screen else switch (metering) {
            .camera => if (caps.always_flash) .precapture else .torch,
            // The app can only meter a light it can see beforehand.
            .app => .torch,
            .fixed => .single,
        },
    };
}

/// What the live picture's request asks of the lamp. `auto` and `always` don't light it: the
/// camera fires only in a flash run and its photo.
pub const Request = enum { none, auto, always, torch, external };

/// `taking` is the plan of the photo under way, if any.
pub fn request(mode: Mode, caps: Caps, metering: Metering, taking: ?Plan) Request {
    if (taking) |p| switch (p) {
        .torch => return .torch,
        .screen => return if (metering == .camera and caps.external) .external else .none,
        .plain, .single, .precapture => {},
    };
    if (!caps.lamp or !caps.offers(mode)) return .none;
    return switch (mode) {
        .off => .none,
        .steady => .torch,
        .auto => if (metering == .camera) .auto else .none,
        .flash => if (metering == .camera and caps.always_flash) .always else .none,
    };
}

/// The word beside the bolt.
pub fn label(mode: Mode, caps: Caps) []const u8 {
    return switch (mode) {
        .off => "",
        .auto => "AUTO",
        .flash => "ON",
        .steady => if (caps.screen()) "LIGHT" else "TORCH",
    };
}

/// What a change of mode says for a moment.
pub fn hint(mode: Mode, caps: Caps, metering: Metering) []const u8 {
    return switch (mode) {
        .off => if (caps.screen()) "Screen light off" else "Flash off",
        .auto => "Auto flash · fires when it's dark",
        .flash => if (caps.screen())
            "Screen flash · white for the photo"
        else if (metering == .fixed)
            "Flash on · your exposure is kept"
        else
            "Flash on · fires with each photo",
        .steady => if (caps.screen()) "Screen light on" else "Torch on",
    };
}

/// ACAMERA_CONTROL_AE_STATE and AF_STATE, as the camera reports them (camera.zig checks them
/// against the NDK's).
pub const Ae = struct {
    pub const searching = 1;
    pub const converged = 2;
    pub const locked = 3;
    pub const flash_required = 4;
    pub const precapture = 5;
};
pub const Af = struct {
    pub const passive_scan = 1;
    pub const active_scan = 3;
    pub const focused_locked = 4;
    pub const not_focused_locked = 5;
};

/// A photo that needs light first: waiting for the light and the metering, then for the exposure
/// to end. One at a time.
pub const Shot = struct {
    phase: enum { idle, waiting, exposing } = .idle,
    plan: Plan = .plain,
    metering: Metering = .camera,
    /// Focus is being held still for this photo.
    holds_focus: bool = false,
    /// The app's white balance still has to find this light's colour.
    unbalanced: bool = false,
    /// When the light came on (null: not on screen yet).
    lit: ?u64 = null,
    /// When waiting or exposing ends, whatever the camera says.
    deadline: u64 = 0,
    /// The capture sequence that must finish first: the flash run's trigger, then the photo.
    sequence: ?i32 = null,
    finished: bool = false,
    metered_before: bool = false,
    settled: u8 = 0,
    /// The newest exposure state.
    ae: u8 = 0,

    /// A flash run on a slow phone takes about a second.
    const longest_run = 2500 * ms;
    const longest_light = 2000 * ms;
    /// The display takes a few frames to show white and to brighten; the torch comes up in the
    /// requests still in the camera's pipeline.
    const screen_lead = 400 * ms;
    const torch_lead = 300 * ms;
    /// Readings in a row before a metering counts as settled, and for a flash run that never
    /// reported itself: past the results that were already in the pipeline.
    const steady_readings = 3;
    const silent_readings = 8;
    /// Beyond the exposure itself, before the light goes off even with no word of the photo.
    const longest_photo = 2000 * ms;

    pub const Start = struct { plan: Plan, metering: Metering, holds_focus: bool = false, balances: bool = false };

    pub fn begin(s: *Shot, start: Start, now: u64) void {
        std.debug.assert(start.plan.waits());
        s.* = .{
            .phase = .waiting,
            .plan = start.plan,
            .metering = start.metering,
            .holds_focus = start.holds_focus,
            // A flash run lights the photo alone: there is nothing to measure beforehand.
            .unbalanced = start.balances and start.plan != .precapture,
            .lit = if (start.plan == .torch) now else null,
            .deadline = now + @as(u64, if (start.plan == .precapture) longest_run else longest_light),
        };
    }

    pub fn active(s: Shot) bool {
        return s.phase != .idle;
    }

    /// The whole screen is the light.
    pub fn fillsScreen(s: Shot) bool {
        return s.active() and s.plan == .screen;
    }

    /// White is on its way to the glass.
    pub fn shown(s: *Shot, now: u64) void {
        if (s.phase == .waiting and s.plan == .screen and s.lit == null) s.lit = now;
    }

    fn lead(s: Shot) u64 {
        return if (s.plan == .screen) screen_lead else torch_lead;
    }

    /// The light has been up long enough to judge by.
    fn reached(s: Shot, now: u64) bool {
        return now >= (s.lit orelse return false) + s.lead();
    }

    /// What the camera reported with one live frame: its exposure and focus states, and whether
    /// the torch was asked for.
    pub const Frame = struct { ae: u8, af: u8, torch: bool = false };

    pub fn observe(s: *Shot, frame: Frame, now: u64) void {
        if (s.phase != .waiting) return;
        // Frames from before the torch can come in for a while after it was asked for.
        if (s.plan == .torch and !frame.torch) return;
        const ae = frame.ae;
        const af = frame.af;
        s.ae = ae;
        const done = ae == Ae.converged or ae == Ae.locked or ae == Ae.flash_required;
        const scanning = af == Af.passive_scan or af == Af.active_scan;
        if (s.plan == .precapture) {
            // Readings from before the trigger say nothing about the flash run.
            if (!s.finished) return;
            if (ae == Ae.precapture) s.metered_before = true;
            const still = if (s.holds_focus) af == Af.focused_locked or af == Af.not_focused_locked else !scanning;
            s.settled = if (done and still) s.settled +| 1 else 0;
        } else if (s.metering == .camera) {
            s.settled = if (done and !scanning and s.reached(now)) s.settled +| 1 else 0;
        }
    }

    /// The app's own metering measured a frame; `ok` if the exposure is right for it.
    pub fn metered(s: *Shot, ok: bool, now: u64) void {
        if (s.phase != .waiting or s.metering != .app or !s.reached(now)) return;
        s.settled = if (ok) steady_readings else 0;
    }

    /// The light is up and the exposure right for it: the next measurement shows its colour.
    pub fn wantsBalance(s: Shot, now: u64) bool {
        return s.phase == .waiting and s.unbalanced and s.exposed(now);
    }

    /// The white balance was measured in this light.
    pub fn balanced(s: *Shot) void {
        s.unbalanced = false;
    }

    /// A capture sequence ended, well or not.
    pub fn ended(s: *Shot, sequence: i32) void {
        if (s.active() and s.sequence == sequence) s.finished = true;
    }

    /// The photo was handed to the camera.
    pub fn taken(s: *Shot, sequence: i32, exposure_ns: i64, now: u64) void {
        s.phase = .exposing;
        s.sequence = sequence;
        s.finished = false;
        s.deadline = now + @as(u64, @intCast(@max(exposure_ns, 0))) + longest_photo;
    }

    /// What to do now. `take` comes once: the caller then calls `taken`, or `stop` if the camera
    /// refused.
    pub fn step(s: Shot, now: u64) enum { wait, take, release } {
        return switch (s.phase) {
            .idle => .wait,
            .waiting => if (now >= s.deadline or s.ready(now)) .take else .wait,
            .exposing => if (now >= s.deadline or s.finished) .release else .wait,
        };
    }

    fn ready(s: Shot, now: u64) bool {
        return s.exposed(now) and !s.unbalanced;
    }

    fn exposed(s: Shot, now: u64) bool {
        if (s.plan == .precapture) return s.settled >= @as(u8, if (s.metered_before) 1 else silent_readings);
        return switch (s.metering) {
            .fixed => s.reached(now),
            .camera, .app => s.settled >= steady_readings,
        };
    }

    /// The next moment that needs a wake-up of its own (camera frames bring the rest).
    pub fn next(s: Shot) ?u64 {
        return switch (s.phase) {
            .idle => null,
            .exposing => s.deadline,
            .waiting => if (s.plan != .precapture and s.metering == .fixed and !s.unbalanced and s.lit != null)
                @min(s.lit.? + s.lead(), s.deadline)
            else
                s.deadline,
        };
    }

    /// The flash fires with this photo, as far as can be known beforehand: it decides the white
    /// balance. Automatic flash leaves the last word to the camera.
    pub fn fires(s: Shot, mode: Mode) bool {
        return s.plan == .precapture and (mode == .flash or s.ae == Ae.flash_required);
    }

    pub fn stop(s: *Shot) void {
        s.* = .{};
    }
};

const testing = std.testing;
/// The Nothing Phone (2a), as its camera service lists them.
const rear: Caps = .{ .lamp = true, .auto_flash = true, .always_flash = true };
const selfie: Caps = .{ .front = true, .external = true };

test "each lens cycles through what it really has, and back to off" {
    const cases = [_]struct { caps: Caps, metering: Metering, modes: []const Mode }{
        .{ .caps = rear, .metering = .camera, .modes = &.{ .auto, .flash, .steady, .off } },
        .{ .caps = rear, .metering = .app, .modes = &.{ .flash, .steady, .off } },
        .{ .caps = rear, .metering = .fixed, .modes = &.{ .flash, .steady, .off } },
        .{ .caps = selfie, .metering = .camera, .modes = &.{ .flash, .steady, .off } },
        // A front camera with a real lamp uses it like the rear one.
        .{ .caps = .{ .lamp = true, .front = true, .auto_flash = true, .always_flash = true }, .metering = .camera, .modes = &.{ .auto, .flash, .steady, .off } },
        // A lamp the camera can't fire by itself still works, without the automatic mode.
        .{ .caps = .{ .lamp = true }, .metering = .camera, .modes = &.{ .flash, .steady, .off } },
        // A rear camera without a lamp offers nothing.
        .{ .caps = .{}, .metering = .camera, .modes = &.{ .off, .off } },
    };
    for (cases) |case| {
        var mode: Mode = .off;
        for (case.modes) |want| {
            mode = cycle(mode, case.caps, case.metering);
            try testing.expectEqual(want, mode);
        }
    }
    try testing.expect(!(Caps{}).any());
    try testing.expect(selfie.screen() and !rear.screen());
    // Never "flash" or "torch" where there is no lamp.
    try testing.expectEqualStrings("LIGHT", label(.steady, selfie));
    for (std.enums.values(Mode)) |m| if (selfie.offers(m)) {
        const text = hint(m, selfie, .camera);
        try testing.expect(std.mem.startsWith(u8, text, "Screen"));
    };
}

test "a press only waits when light has to come first" {
    for ([_]Metering{ .camera, .app, .fixed }) |m| for ([_]?bool{ null, false, true }) |dark| {
        for ([_]Caps{ rear, selfie, .{} }) |caps| {
            try testing.expectEqual(Plan.plain, plan(.off, caps, m, dark));
            try testing.expectEqual(Plan.plain, plan(.steady, caps, m, dark));
            try testing.expect(!plan(.off, caps, m, dark).waits());
        }
        // Without a lamp the rear camera takes plain photos whatever is asked.
        for (std.enums.values(Mode)) |mode| try testing.expectEqual(Plan.plain, plan(mode, .{}, m, dark));
        try testing.expectEqual(Plan.screen, plan(.flash, selfie, m, dark));
    };
    try testing.expectEqual(Plan.plain, plan(.auto, rear, .camera, false));
    try testing.expectEqual(Plan.precapture, plan(.auto, rear, .camera, true));
    try testing.expectEqual(Plan.precapture, plan(.auto, rear, .camera, null));
    // Exposure set by hand: automatic flash would override it, so it stays out.
    try testing.expectEqual(Plan.plain, plan(.auto, rear, .app, true));
    try testing.expectEqual(Plan.plain, plan(.auto, rear, .fixed, true));
    try testing.expectEqual(Plan.precapture, plan(.flash, rear, .camera, false));
    try testing.expectEqual(Plan.torch, plan(.flash, rear, .app, null));
    try testing.expectEqual(Plan.single, plan(.flash, rear, .fixed, null));
    try testing.expectEqual(Plan.torch, plan(.flash, .{ .lamp = true }, .camera, null));
}

test "the live request lights the torch for the torch and nothing else" {
    for (std.enums.values(Mode)) |mode| for (std.enums.values(Metering)) |m| {
        for ([_]Caps{ rear, selfie, .{}, .{ .lamp = true } }) |caps| {
            const r = request(mode, caps, m, null);
            try testing.expectEqual(mode == .steady and caps.lamp, r == .torch);
            // The camera's flash modes need automatic exposure, and a lamp.
            if (r == .auto or r == .always) try testing.expect(caps.lamp and m == .camera);
            if (!caps.lamp) try testing.expectEqual(Request.none, r);
        }
    };
    try testing.expectEqual(Request.torch, request(.flash, rear, .app, .torch));
    try testing.expectEqual(Request.always, request(.flash, rear, .camera, .precapture));
    try testing.expectEqual(Request.auto, request(.auto, rear, .camera, .precapture));
    try testing.expectEqual(Request.external, request(.flash, selfie, .camera, .screen));
    try testing.expectEqual(Request.none, request(.flash, selfie, .fixed, .screen));
    try testing.expectEqual(Request.none, request(.flash, .{ .front = true }, .camera, .screen));
}

test "no light survives leaving the live picture" {
    try testing.expectEqual(Mode.off, afterPreview(.steady));
    for (std.enums.values(Mode)) |m| for ([_]Caps{ rear, selfie }) |caps| {
        const r = request(afterPreview(m), caps, .camera, null);
        try testing.expect(r != .torch and r != .external);
    };
}

test "a flash run waits for its own metering, and for focus, then fires once" {
    var s: Shot = .{};
    s.begin(.{ .plan = .precapture, .metering = .camera, .holds_focus = true }, 0);
    s.sequence = 7;
    // Converged readings from before the trigger don't count, however many.
    for (0..20) |i| s.observe(.{ .ae = Ae.converged, .af = 2 }, i * ms);
    try testing.expect(s.step(20 * ms) == .wait);
    s.ended(6);
    s.observe(.{ .ae = Ae.converged, .af = 4 }, 30 * ms);
    try testing.expect(s.step(30 * ms) == .wait);
    s.ended(7);
    s.observe(.{ .ae = Ae.converged, .af = 4 }, 60 * ms);
    s.observe(.{ .ae = Ae.precapture, .af = Af.active_scan }, 90 * ms);
    try testing.expect(s.step(90 * ms) == .wait);
    // Metered, but the lens still moves.
    s.observe(.{ .ae = Ae.flash_required, .af = Af.active_scan }, 400 * ms);
    try testing.expect(s.step(400 * ms) == .wait);
    s.observe(.{ .ae = Ae.flash_required, .af = Af.focused_locked }, 433 * ms);
    try testing.expect(s.step(433 * ms) == .take);
    try testing.expect(s.fires(.auto) and s.fires(.flash));
    s.taken(8, 10 * ms, 434 * ms);
    try testing.expect(s.step(434 * ms) == .wait);
    // The trigger's end, late or repeated, isn't the photo's.
    s.ended(7);
    s.observe(.{ .ae = Ae.converged, .af = Af.focused_locked }, 440 * ms);
    try testing.expect(s.step(440 * ms) == .wait);
    s.ended(8);
    try testing.expect(s.step(600 * ms) == .release);
    s.stop();
    try testing.expect(s.step(600 * ms) == .wait and s.next() == null and !s.active());
}

test "automatic flash that finds enough light keeps the scene's own white balance" {
    var s: Shot = .{};
    s.begin(.{ .plan = .precapture, .metering = .camera }, 0);
    s.sequence = 1;
    s.ended(1);
    s.observe(.{ .ae = Ae.precapture, .af = 2 }, 30 * ms);
    // A tap's focus is still under way.
    s.observe(.{ .ae = Ae.converged, .af = Af.active_scan }, 45 * ms);
    try testing.expect(s.step(45 * ms) == .wait);
    s.observe(.{ .ae = Ae.converged, .af = 2 }, 60 * ms);
    try testing.expect(s.step(60 * ms) == .take);
    try testing.expect(!s.fires(.auto));
    try testing.expect(s.fires(.flash));
}

test "a camera that never reports the flash run, or anything, still takes the photo in time" {
    var s: Shot = .{};
    s.begin(.{ .plan = .precapture, .metering = .camera }, 0);
    s.sequence = 1;
    s.ended(1);
    for (1..8) |i| s.observe(.{ .ae = Ae.converged, .af = 2 }, i * 33 * ms);
    try testing.expect(s.step(8 * 33 * ms) == .wait);
    s.observe(.{ .ae = Ae.converged, .af = 2 }, 8 * 33 * ms);
    try testing.expect(s.step(8 * 33 * ms) == .take);

    for ([_]Plan{ .precapture, .torch, .screen }) |p| for ([_]Metering{ .camera, .app }) |m| {
        s.begin(.{ .plan = p, .metering = m }, 5 * ms);
        try testing.expect(s.step(s.next().? - 1) == .wait);
        try testing.expect(s.next().? <= 5 * ms + 2500 * ms);
        try testing.expect(s.step(s.next().?) == .take);
        s.taken(3, 32 * std.time.ns_per_s, 3000 * ms);
        // The light stays for a long exposure, but not for ever.
        try testing.expect(s.step(36_999 * ms) == .wait);
        try testing.expect(s.step(37_000 * ms) == .release);
        s.stop();
    };
}

test "the screen's light counts from when it is shown, not from the press" {
    var s: Shot = .{};
    s.begin(.{ .plan = .screen, .metering = .camera }, 0);
    try testing.expect(s.fillsScreen());
    // Settled in the old light: worthless.
    for (0..15) |i| s.observe(.{ .ae = Ae.converged, .af = 0 }, i * 33 * ms);
    try testing.expect(s.step(500 * ms) == .wait);
    s.shown(500 * ms);
    s.shown(800 * ms);
    for (0..12) |i| s.observe(.{ .ae = Ae.converged, .af = 0 }, (500 + i * 33) * ms);
    try testing.expect(s.step(899 * ms) == .wait);
    s.observe(.{ .ae = Ae.searching, .af = 0 }, 905 * ms);
    for (0..2) |i| s.observe(.{ .ae = Ae.converged, .af = 0 }, (940 + i * 33) * ms);
    try testing.expect(s.step(980 * ms) == .wait);
    s.observe(.{ .ae = Ae.converged, .af = 0 }, 1006 * ms);
    try testing.expect(s.step(1006 * ms) == .take);
    // White until the exposure has ended.
    s.taken(4, 100 * ms, 1007 * ms);
    try testing.expect(s.fillsScreen());
    s.ended(4);
    try testing.expect(s.step(1200 * ms) == .release);
    s.stop();
    try testing.expect(!s.fillsScreen());
}

test "exposures set by hand wait for the light alone, and the app's metering for its own answer" {
    var s: Shot = .{};
    s.begin(.{ .plan = .screen, .metering = .fixed }, 0);
    try testing.expect(s.step(100 * ms) == .wait);
    s.shown(20 * ms);
    try testing.expectEqual(420 * ms, s.next().?);
    try testing.expect(s.step(419 * ms) == .wait);
    try testing.expect(s.step(420 * ms) == .take);

    s.begin(.{ .plan = .torch, .metering = .app }, 0);
    // The camera's own states mean nothing with its automatic exposure off.
    for (0..30) |i| s.observe(.{ .ae = Ae.converged, .af = 2 }, i * 33 * ms);
    s.metered(true, 200 * ms);
    try testing.expect(s.step(1000 * ms) == .wait);
    s.metered(false, 1000 * ms);
    try testing.expect(s.step(1000 * ms) == .wait);
    s.metered(true, 1100 * ms);
    try testing.expect(s.step(1100 * ms) == .take);
}

test "frames still on their way from before the torch don't count" {
    var s: Shot = .{};
    s.begin(.{ .plan = .torch, .metering = .camera }, 0);
    for (0..9) |i| s.observe(.{ .ae = Ae.converged, .af = 2 }, (310 + i * 33) * ms);
    try testing.expect(s.step(600 * ms) == .wait);
    for (0..3) |i| s.observe(.{ .ae = Ae.converged, .af = 2, .torch = true }, (610 + i * 33) * ms);
    try testing.expect(s.step(680 * ms) == .take);
}

test "a measured light also gets its white balance first, without a busy wait for it" {
    for ([_]Metering{ .camera, .app, .fixed }) |m| {
        var s: Shot = .{};
        s.begin(.{ .plan = .screen, .metering = m, .balances = true }, 0);
        s.shown(0);
        try testing.expect(!s.wantsBalance(100 * ms));
        for (0..3) |i| s.observe(.{ .ae = Ae.converged, .af = 0 }, (410 + i) * ms);
        s.metered(true, 415 * ms);
        try testing.expect(s.wantsBalance(420 * ms));
        try testing.expect(s.step(420 * ms) == .wait);
        // Only a live frame can answer, so nothing is due before the deadline.
        try testing.expectEqual(2000 * ms, s.next().?);
        s.balanced();
        try testing.expect(s.step(420 * ms) == .take);
        s.begin(.{ .plan = .torch, .metering = m, .balances = true }, 0);
        try testing.expect(s.step(2000 * ms) == .take);
    }
    var s: Shot = .{};
    s.begin(.{ .plan = .precapture, .metering = .camera, .balances = true }, 0);
    try testing.expect(!s.unbalanced);
}

test "whatever the camera sends, a photo ends, fires once and leaves nothing lit" {
    var prng: std.Random.DefaultPrng = .init(0x57111);
    const random = prng.random();
    for (0..20_000) |_| {
        var s: Shot = .{};
        const plans = [_]Plan{ .precapture, .torch, .screen };
        var now: u64 = random.uintLessThan(u64, 1 << 40);
        const start = now;
        s.begin(.{
            .plan = plans[random.uintLessThan(usize, plans.len)],
            .metering = random.enumValue(Metering),
            .holds_focus = random.boolean(),
            .balances = random.boolean(),
        }, now);
        s.sequence = 1;
        var taken: u32 = 0;
        while (s.active()) {
            switch (random.uintLessThan(u8, 6)) {
                0 => s.ended(random.intRangeAtMost(i32, 0, 3)),
                1 => s.shown(now),
                2 => s.metered(random.boolean(), now),
                3 => if (s.wantsBalance(now)) s.balanced(),
                else => s.observe(.{ .ae = random.uintLessThan(u8, 8), .af = random.uintLessThan(u8, 8), .torch = random.boolean() }, now),
            }
            switch (s.step(now)) {
                .wait => try testing.expect(s.next().? > now),
                .take => {
                    taken += 1;
                    if (s.plan != .precapture and now < start + 2000 * ms) try testing.expect(now >= s.lit.? + s.lead());
                    s.taken(2, 10 * ms, now);
                },
                .release => s.stop(),
            }
            now += random.uintLessThan(u64, 60 * ms);
        }
        try testing.expectEqual(1, taken);
        // Both deadlines, plus this loop's own overshoot of up to three of its steps.
        try testing.expect(now - start <= (2500 + 2010 + 3 * 60) * ms);
        try testing.expect(!s.fillsScreen());
    }
}

//! The app with its camera, driven by touches, keys and Android's lifecycle on a pretend phone
//! (phone.zig): what each light does to a photo, and that none stays on.

const std = @import("std");
const c = @import("c");
const phone = @import("phone.zig");
const main = @import("main.zig");
const light = @import("light.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const sync = @import("zui").os.sync;
const testing = std.testing;
const ms = std.time.ns_per_ms;

var app: App = undefined;
var glue: main.Glue = undefined;
var activity: c.ANativeActivity = undefined;

fn post(event: main.Event) void {
    std.debug.assert(glue.events.push(event));
    glue.bell.ring();
}

fn run(for_ms: u64) !void {
    try phone.run(&app, for_ms * ms);
}

fn start() !void {
    phone.reset();
    phone.startJava();
    activity = std.mem.zeroes(c.ANativeActivity);
    activity.env = &phone.env;
    activity.clazz = @ptrFromInt(0x7000);
    glue = .{ .activity = &activity, .bell = try .open(), .created_at = phone.now, .density = 375.0 / 160.0, .screen = try .open() };
    phone.glue = &glue;
    const looper: *c.ALooper = @ptrFromInt(0x8000);
    app = .{
        .glue = &glue,
        .looper = looper,
        .density = glue.density,
        .camera = try .init(),
        .env = .{ .e = &phone.env },
        .haptics = .{ .broken = true },
    };
    _ = c.ALooper_addFd(looper, glue.bell.fd, app_mod.id_events, c.ALOOPER_EVENT_INPUT, null, null);
    _ = c.ALooper_addFd(looper, app.camera.frames.fd, app_mod.id_frames, c.ALOOPER_EVENT_INPUT, null, null);
    toFront();
    try run(900);
    try testing.expect(app.camera.isOpen() and app.gpu.hasFrame());
    try expectDark();
}

fn toFront() void {
    post(.{ .resumed = true });
    post(.{ .input_created = @ptrFromInt(0x9000) });
    post(.{ .window_created = .{ .handle = phone.window, .insets = null } });
}

fn toBack() void {
    post(.paused);
    post(.window_destroyed);
    post(.input_destroyed);
}

fn stop() void {
    toBack();
    post(.destroy);
    // Also after a failure, so that one doesn't bring others.
    while (!app.quit) run(50) catch {};
    phone.glue = null;
    app.camera.frames.close();
    glue.screen.?.close();
    glue.bell.close();
    phone.photos.clearAndFree(testing.allocator);
    phone.input.clearAndFree(testing.allocator);
}

fn down(x: f32, y: f32) void {
    phone.send(.{ .action = c.AMOTION_EVENT_ACTION_DOWN, .x = x, .y = y });
}

fn tap(x: f32, y: f32) !void {
    down(x, y);
    try run(40);
    phone.send(.{ .action = c.AMOTION_EVENT_ACTION_UP, .x = x, .y = y });
    try run(10);
}

fn key(code: i32) !void {
    phone.send(.{ .key = code, .action = c.AKEY_EVENT_ACTION_DOWN });
    phone.send(.{ .key = code, .action = c.AKEY_EVENT_ACTION_DOWN, .repeat = 1 });
    phone.send(.{ .key = code, .action = c.AKEY_EVENT_ACTION_UP });
    try run(5);
}

fn press() !void {
    try tap(app.layout.shutter_x, app.layout.shutter_y);
}

fn tapLight() !void {
    try tap(app.layout.light_x, app.layout.buttons_y);
}

fn choose(mode: light.Mode) !void {
    for (0..4) |_| {
        if (app.light == mode) break;
        try tapLight();
    }
    try testing.expectEqual(mode, app.light);
}

fn flip() !void {
    try tap(app.layout.switch_x, app.layout.shutter_y);
    try run(900);
    try testing.expect(app.camera.isOpen());
}

/// Sets a control by hand: its button, then a drag on its dial.
fn dial(slot: usize, dx: f32) !void {
    try tap(app.layout.chipX(slot), app.layout.bar_y);
    const d = app.layout.dial;
    down(d.x + d.w / 2, d.y + d.h / 2);
    try run(20);
    phone.send(.{ .action = c.AMOTION_EVENT_ACTION_MOVE, .x = d.x + d.w / 2 + dx, .y = d.y + d.h / 2 });
    try run(20);
    phone.send(.{ .action = c.AMOTION_EVENT_ACTION_UP, .x = d.x + d.w / 2 + dx, .y = d.y + d.h / 2 });
    try run(20);
    try tap(app.layout.chipX(slot), app.layout.bar_y);
}

/// No light of any kind, and nothing under way that would bring one.
fn expectDark() !void {
    try testing.expect(!phone.torch);
    try testing.expect(!phone.bright);
    try testing.expect(!phone.white);
    try testing.expect(!app.shot.active());
    try testing.expect(app.unlit == null);
}

fn only() !phone.Photo {
    try testing.expectEqual(1, phone.photos.items.len);
    return phone.photos.items[0];
}

test "no light unless asked: the shutter is as fast as before and the photo unprocessed" {
    try start();
    defer stop();
    try testing.expectEqual(.off, app.light);
    const pressed = phone.now;
    try press();
    try run(1000);
    const p = try only();
    // The request's own way to the sensor, and nothing more.
    try testing.expect(p.at - pressed <= 5 * phone.frame_ns);
    try testing.expect(!p.fired and !p.torch and !p.screen and p.unprocessed);
    try testing.expectEqual(0, phone.flash_runs);
    try testing.expectEqual(0, phone.brightness_calls);
    try expectDark();
}

test "automatic flash fires in the dark after metering, and stays out of a bright room" {
    try start();
    defer stop();
    try choose(.auto);
    try run(600);
    const pressed = phone.now;
    try press();
    try run(1500);
    var p = try only();
    try testing.expect(p.at - pressed <= 5 * phone.frame_ns and !p.fired);
    try testing.expectEqual(0, phone.flash_runs);

    phone.ambient = 0.02;
    try run(1500);
    try press();
    try run(1500);
    try testing.expectEqual(2, phone.photos.items.len);
    p = phone.photos.items[1];
    try testing.expect(p.fired and p.metered and !p.torch);
    try testing.expectEqual(1, phone.flash_runs);
    try testing.expectEqual(.auto, app.light);
    try expectDark();
}

test "flash fires with every photo, once metered, with focus held and daylight colours" {
    try start();
    defer stop();
    try choose(.flash);
    for (0..3) |i| {
        phone.ambient = ([_]f32{ 1, 0.02, 0.3 })[i];
        try run(800);
        const before = app.auto_wb;
        try press();
        try run(1500);
        try testing.expectEqual(i + 1, phone.photos.items.len);
        const p = phone.photos.items[i];
        try testing.expect(p.fired and p.metered and p.unprocessed);
        try testing.expectEqual(c.ACAMERA_CONTROL_AF_STATE_FOCUSED_LOCKED, p.af);
        const daylight = app.camera.gainsForKelvin(5500);
        try testing.expectApproxEqAbs(daylight[0], p.gains[0], 1e-3);
        try testing.expectApproxEqAbs(daylight[1], p.gains[1], 1e-3);
        // The live picture keeps its own, and its focus is let go again.
        try testing.expectApproxEqAbs(before[0], app.auto_wb[0], 0.05);
        try testing.expectEqual(c.ACAMERA_CONTROL_AF_STATE_PASSIVE_FOCUSED, app.camera.status.afState());
        try expectDark();
    }
    try testing.expectEqual(0, phone.flash_runs_cancelled);
}

test "a lamp the camera can't flash by itself lights the photo as a torch" {
    // Also on a phone whose requests take long to reach the sensor.
    for ([_]usize{ 3, 14 }) |depth| {
        try start();
        defer stop();
        phone.rear = .{ .lamp = true };
        phone.depth = depth;
        phone.ambient = 0.02;
        // Opening the lens again reads what it can do.
        toBack();
        try run(100);
        toFront();
        try run(1500);
        try tapLight();
        try testing.expectEqual(.flash, app.light);
        try press();
        try run(3000);
        const p = try only();
        try testing.expect(p.torch and p.settled and !p.fired);
        try testing.expectEqual(0, phone.flash_runs);
        try expectDark();
    }
}

test "the torch burns while framing, photos don't wait for it, and every way out puts it out" {
    for (0..7) |way| {
        try start();
        defer stop();
        phone.ambient = 0.02;
        try choose(.steady);
        try run(1000);
        try testing.expect(phone.torch and !phone.bright);
        const pressed = phone.now;
        try press();
        try run(500);
        const p = try only();
        try testing.expect(p.torch and !p.fired and p.settled);
        try testing.expect(p.at - pressed <= 5 * phone.frame_ns);
        try testing.expect(phone.torch);
        switch (way) {
            0 => try tapLight(),
            1 => toBack(),
            2 => try tap(app.layout.thumb_x, app.layout.shutter_y),
            3 => try tap(app.layout.switch_x, app.layout.shutter_y),
            4 => post(.window_destroyed),
            5 => try tap(app.layout.raw_x, app.layout.buttons_y),
            else => phone.disconnect(),
        }
        try run(300);
        try testing.expectEqual(.off, app.light);
        if (way == 2) try testing.expectEqual(.grid, app.gallery.view);
        try expectDark();
        // And it doesn't come back by itself.
        switch (way) {
            1 => toFront(),
            2 => try key(c.AKEYCODE_BACK),
            4 => post(.{ .window_created = .{ .handle = phone.window, .insets = null } }),
            else => {},
        }
        try run(1500);
        try testing.expectEqual(way != 6, app.camera.isOpen());
        try testing.expectEqual(way != 6, phone.sensor_on);
        try expectDark();
    }
}

test "with exposure set by hand the flash keeps it, and is metered by torch when half is automatic" {
    try start();
    defer stop();
    phone.ambient = 0.05;
    // ISO alone.
    try dial(0, -60);
    try testing.expect(app.iso != null and app.shutter_ns == null);
    try run(1500);
    const unlit_ns = app.auto_ns;
    try choose(.flash);
    try press();
    // The live picture is slow in the dark, and so is the request on its way.
    try run(300);
    try testing.expect(phone.torch and phone.photos.items.len == 0);
    try run(2500);
    var p = try only();
    try testing.expect(p.torch and !p.fired);
    try testing.expectEqual(app.iso.?, p.iso);
    // The app found a shorter exposure in that light, then went back to the one for the dark.
    try testing.expect(p.ns < unlit_ns);
    try testing.expectApproxEqRel(@as(f64, @floatFromInt(unlit_ns)), @as(f64, @floatFromInt(app.auto_ns)), 0.3);
    try expectDark();

    // Both: the flash at its fixed power, at once.
    try dial(1, -60);
    try testing.expect(app.iso != null and app.shutter_ns != null);
    try run(300);
    const pressed = phone.now;
    try press();
    try run(1000 + @as(u64, @intCast(@divTrunc(app.shutter_ns.?, ms))));
    try testing.expectEqual(2, phone.photos.items.len);
    p = phone.photos.items[1];
    try testing.expect(p.fired and !p.metered and !p.torch);
    try testing.expectEqual(app.iso.?, p.iso);
    try testing.expectEqual(app.shutter_ns.?, p.ns);
    try testing.expect(p.at - pressed <= 8 * phone.frame_ns);
    try testing.expectEqual(0, phone.flash_runs);
    try expectDark();
}

test "the screen lights a selfie before it is taken, until it is, and no longer" {
    for ([_]light.Caps{ .{ .external = true }, .{} }) |caps| {
        try start();
        defer stop();
        phone.front = .{ .external = caps.external };
        phone.ambient = 0.02;
        try flip();
        try testing.expectEqual(.off, app.light);
        try tapLight();
        // No lamp here, so no automatic flash either.
        try testing.expectEqual(.flash, app.light);
        try run(600);
        try testing.expect(!phone.bright);
        const room = app.auto_wb;
        const calls = phone.brightness_calls;
        try press();
        try run(60);
        try testing.expect(phone.bright and phone.all_white and phone.photos.items.len == 0);
        try run(2500);
        const p = try only();
        try testing.expect(p.front and p.screen and p.settled and !p.fired and !p.torch);
        try testing.expect(p.screen_for >= 400 * ms and p.screen_for < 2000 * ms);
        // It has the screen's colour, not the room's.
        const red = @abs(@log(p.gains[0] / phone.screen_colour[0]));
        const blue = @abs(@log(p.gains[1] / phone.screen_colour[1]));
        try testing.expect(red < @abs(@log(room[0] / phone.screen_colour[0])) and red < 0.08);
        try testing.expect(blue < @abs(@log(room[1] / phone.screen_colour[1])) and blue < 0.08);
        try testing.expectApproxEqAbs(room[0], app.auto_wb[0], 0.1);
        // Told twice: bright, and back.
        try testing.expectEqual(calls + 2, phone.brightness_calls);
        try expectDark();
    }
}

test "the screen as a steady light frames the picture in white, and lets go of the brightness" {
    for (0..5) |way| {
        try start();
        defer stop();
        phone.ambient = 0.02;
        try flip();
        const whole = app.layout.preview;
        try choose(.steady);
        try run(1000);
        try testing.expect(phone.bright and phone.white and !phone.all_white and !phone.torch);
        try testing.expect(app.layout.preview.w < whole.w);
        const pressed = phone.now;
        try press();
        try run(600);
        const p = try only();
        try testing.expect(p.screen and p.settled and p.at - pressed <= 5 * phone.frame_ns);
        try testing.expect(phone.bright);
        switch (way) {
            0 => try tapLight(),
            1 => toBack(),
            2 => try tap(app.layout.thumb_x, app.layout.shutter_y),
            3 => try tap(app.layout.switch_x, app.layout.shutter_y),
            else => phone.disconnect(),
        }
        try run(300);
        if (way != 1) try testing.expectEqual(whole, app.layout.preview);
        try testing.expectEqual(.off, app.light);
        try expectDark();
    }
}

test "volume keys, the timer and a nervous finger take one photo each time" {
    try start();
    defer stop();
    phone.ambient = 0.02;
    try choose(.flash);
    try run(600);
    try key(c.AKEYCODE_VOLUME_UP);
    for (0..8) |_| {
        try key(c.AKEYCODE_VOLUME_DOWN);
        try press();
    }
    try run(1500);
    try testing.expect((try only()).fired);

    // The three second timer, by volume key: the flash run starts when it ends.
    try tap(app.layout.timer_x, app.layout.buttons_y);
    try key(c.AKEYCODE_VOLUME_UP);
    try run(2900);
    try testing.expectEqual(1, phone.flash_runs);
    try testing.expectEqual(1, phone.photos.items.len);
    try run(2000);
    try testing.expectEqual(2, phone.photos.items.len);
    try testing.expect(phone.photos.items[1].fired);
    // Called off while it counts: no photo, no light.
    try key(c.AKEYCODE_VOLUME_UP);
    try run(1000);
    try key(c.AKEYCODE_VOLUME_UP);
    try run(4000);
    try testing.expectEqual(2, phone.photos.items.len);

    try flip();
    try tapLight();
    try key(c.AKEYCODE_VOLUME_UP);
    try run(2900);
    try testing.expect(!phone.bright);
    try run(2500);
    try testing.expectEqual(3, phone.photos.items.len);
    try testing.expect(phone.photos.items[2].screen);
    try expectDark();
}

test "a photo waiting for its light can be called off, and takes nothing" {
    for (0..3) |lens| for ([_]u64{ 1, 30, 120, 250 }) |after| for (0..5) |way| {
        try start();
        defer stop();
        phone.ambient = 0.02;
        if (lens == 1) try flip();
        if (lens == 2) try dial(0, -60);
        try choose(.flash);
        try run(500);
        down(app.layout.shutter_x, app.layout.shutter_y);
        try run(after);
        try testing.expect(app.shot.active());
        switch (way) {
            0 => try key(c.AKEYCODE_BACK),
            1 => toBack(),
            2 => post(.window_destroyed),
            3 => phone.disconnect(),
            // The light button, where it shows.
            else => if (lens == 1) try key(c.AKEYCODE_BACK) else try tapLight(),
        }
        try run(1200);
        try testing.expectEqual(0, phone.photos.items.len);
        if (lens == 0 and way == 0) try testing.expectEqual(1, phone.flash_runs_cancelled);
        try expectDark();
    };
}

test "a camera that never settles, says nothing or refuses still leaves nothing lit" {
    for (0..2) |lens| for (0..6) |fault| {
        try start();
        defer stop();
        phone.ambient = 0.02;
        if (lens == 1) try flip();
        try choose(.flash);
        try run(500);
        var want: usize = 1;
        switch (fault) {
            0 => phone.mute = true,
            1 => phone.never_settles = true,
            2 => phone.silent_flash_runs = true,
            3 => {
                phone.refuse_captures = 1000;
                want = 0;
            },
            4 => {
                phone.fail_photos = true;
                want = 0;
            },
            else => {
                phone.refuse_repeating = true;
                want = 1;
            },
        }
        const pressed = phone.now;
        try press();
        try run(6000);
        try testing.expectEqual(want, phone.photos.items.len);
        // The longest waits: 2.5 s for a flash run, 2 s for a light.
        if (want == 1) try testing.expect(phone.photos.items[0].at - pressed < 2800 * ms);
        try expectDark();
    };
}

test "a torch the camera won't put out closes the camera, which does" {
    try start();
    defer stop();
    try choose(.steady);
    try run(500);
    try testing.expect(phone.torch);
    phone.refuse_repeating = true;
    try tapLight();
    try run(300);
    try testing.expect(!app.camera.isOpen());
    try expectDark();
}

test "a torch the camera won't light isn't shown as lit" {
    try start();
    defer stop();
    try choose(.flash);
    phone.refuse_repeating = true;
    try tapLight();
    try run(300);
    try testing.expectEqual(.off, app.light);
    try expectDark();
}

test "an exposure lock lets go for the flash and comes back" {
    try start();
    defer stop();
    phone.ambient = 0.02;
    const r = app.layout.preview;
    down(r.x + r.w / 2, r.y + r.h / 2);
    try run(700);
    phone.send(.{ .action = c.AMOTION_EVENT_ACTION_UP, .x = r.x + r.w / 2, .y = r.y + r.h / 2 });
    try run(500);
    try testing.expect(app.ring.?.locked and app.camera.controls.lock);
    try choose(.flash);
    try press();
    try run(200);
    try testing.expect(!app.camera.controls.lock);
    try run(3000);
    const p = try only();
    try testing.expect(p.fired and p.metered);
    // Focus stayed where it was locked.
    try testing.expectEqual(c.ACAMERA_CONTROL_AF_STATE_FOCUSED_LOCKED, p.af);
    try testing.expect(app.ring.?.locked and app.camera.controls.lock);
    try expectDark();
}

test "RAW comes with a flash photo and a selfie lit by the screen" {
    try start();
    defer stop();
    phone.ambient = 0.02;
    try tap(app.layout.raw_x, app.layout.buttons_y);
    try run(800);
    try testing.expect(app.settings.raw and app.camera.raw_target != null);
    try choose(.flash);
    try press();
    try run(2000);
    try testing.expect((try only()).raw and phone.photos.items[0].fired);
    try flip();
    try tapLight();
    try press();
    try run(2500);
    try testing.expectEqual(2, phone.photos.items.len);
    try testing.expect(phone.photos.items[1].raw and phone.photos.items[1].screen);
    // Every half of a raw photo found the other.
    for (app.camera.raw_parts) |part| try testing.expect(part == null);
}

test "a dim, steady scene still gets its lower ISO without light, and not with flash" {
    try start();
    defer stop();
    phone.ambient = 0.04;
    try run(2500);
    const normal = app.camera.status.iso;
    try press();
    try run(500);
    try testing.expectEqual(@divTrunc(normal + 1, 2), phone.photos.items[0].iso);
    try choose(.flash);
    try run(1500);
    try press();
    try run(1500);
    try testing.expect(phone.photos.items[1].fired);
    try testing.expect(phone.photos.items[1].iso >= normal - 1);
}

test "a flip blurs the picture first, changes camera under the blur, then sharpens the new one" {
    try start();
    defer stop();
    try tap(app.layout.switch_x, app.layout.shutter_y);
    // The old camera still runs while its picture blurs: no photo from it now.
    try testing.expect(!app.camera.front and app.camera.isOpen());
    try testing.expect(app.switching == .flip and app.cover != null);
    const f = app.cover.?;
    try testing.expect(f.from == 0 and f.switched == null);
    const photos = phone.photos.items.len;
    try press();
    try run(300);
    try testing.expectEqual(photos, phone.photos.items.len);
    // Blurred: the other camera, its picture on its way.
    try testing.expect(app.camera.front and app.switching == null);
    try testing.expect(app.cover.?.switched != null);
    try run(900);
    try testing.expect(app.camera.isOpen() and app.cover == null);
    try testing.expect(!phone.all_white);
    // A second tap while the first waits for its blur does nothing more.
    try tap(app.layout.switch_x, app.layout.shutter_y);
    try tap(app.layout.switch_x, app.layout.shutter_y);
    try run(1200);
    try testing.expect(!app.camera.front and app.cover == null);
    // RAW waiting, then a flip: one change, with both.
    const raw = app.settings.raw;
    try tap(app.layout.raw_x, app.layout.buttons_y);
    try tap(app.layout.switch_x, app.layout.shutter_y);
    try run(1200);
    try testing.expect(app.camera.front and app.settings.raw != raw and app.camera.raw_on == app.settings.raw);
    // A camera that sends nothing is given up on, so the controls are never left behind a blur.
    phone.refuse_repeating = true;
    try tap(app.layout.switch_x, app.layout.shutter_y);
    try testing.expect(app.cover != null);
    try run(3500);
    try testing.expect(app.cover == null);
    phone.refuse_repeating = false;
    // Leaving while the change waits: it is made, and the other camera opens when back.
    const front = app.camera.front;
    try tap(app.layout.switch_x, app.layout.shutter_y);
    toBack();
    try run(100);
    try testing.expect(app.cover == null and app.switching == null and app.camera.front != front);
    toFront();
    try run(900);
    try testing.expect(app.camera.isOpen() and app.camera.front != front);
    // Into the gallery the same; a tap that spans the switch still counts.
    try tap(app.layout.switch_x, app.layout.shutter_y);
    try tap(app.layout.thumb_x, app.layout.shutter_y);
    try testing.expect(app.gallery.view != .closed);
    try testing.expect(app.cover == null and app.switching == null and app.camera.front == front);
    try key(c.AKEYCODE_BACK);
    try run(900);
}

test "the selfie camera has a mirror button; its photos are saved flipped while it is on" {
    try start();
    defer stop();
    // The back camera has none.
    try testing.expect(app.layout.mirror_x == null and !app.settings.mirror);
    try tap(app.layout.switch_x, app.layout.shutter_y);
    try run(1200);
    try testing.expect(app.camera.front and app.cover == null);
    const x = app.layout.mirror_x.?;
    try tap(x, app.layout.buttons_y);
    try testing.expect(app.settings.mirror and app.camera.mirror_selfies);
    try testing.expect(app.hint_of == .mirror and app.hint_until > 0);
    // The press carries the choice to the saver.
    down(app.layout.shutter_x, app.layout.shutter_y);
    try run(5);
    const shot = app.camera.presses.popNewest().?;
    try testing.expect(shot.mirror);
    try testing.expect(app.camera.presses.push(shot));
    phone.send(.{ .action = c.AMOTION_EVENT_ACTION_UP, .x = app.layout.shutter_x, .y = app.layout.shutter_y });
    try run(1000);
    // Off again: photos as the camera sees them.
    try tap(x, app.layout.buttons_y);
    try testing.expect(!app.settings.mirror and !app.camera.mirror_selfies);
    down(app.layout.shutter_x, app.layout.shutter_y);
    try run(5);
    const plain = app.camera.presses.popNewest().?;
    try testing.expect(!plain.mirror);
    try testing.expect(app.camera.presses.push(plain));
    phone.send(.{ .action = c.AMOTION_EVENT_ACTION_UP, .x = app.layout.shutter_x, .y = app.layout.shutter_y });
    try run(1000);
    // On, then back to the back camera: its photos are never flipped, and the button goes.
    try tap(x, app.layout.buttons_y);
    try tap(app.layout.switch_x, app.layout.shutter_y);
    try run(1200);
    try testing.expect(!app.camera.front and app.layout.mirror_x == null and app.settings.mirror);
    down(app.layout.shutter_x, app.layout.shutter_y);
    try run(5);
    const back = app.camera.presses.popNewest().?;
    try testing.expect(!back.mirror);
    try testing.expect(app.camera.presses.push(back));
    phone.send(.{ .action = c.AMOTION_EVENT_ACTION_UP, .x = app.layout.shutter_x, .y = app.layout.shutter_y });
    try run(1000);
    // Where the button was on the selfie camera, nothing answers now.
    const raw = app.settings.raw;
    try tap(x, app.layout.buttons_y);
    try testing.expect(app.settings.mirror and app.settings.raw == raw);
}

test "an idle light costs the looper nothing" {
    try start();
    defer stop();
    for (0..2) |_| {
        for ([_]light.Mode{ .off, .flash, .steady }) |mode| {
            try choose(mode);
            try run(2500);
            const turns = phone.turns;
            const swaps = phone.swaps;
            try run(10_000);
            // A frame may wake the loop twice: its picture and its result.
            try testing.expect(phone.turns - turns <= 10 * 70);
            try testing.expect(phone.swaps - swaps <= 10 * 31);
        }
        try flip();
    }
    // Behind the gallery, and in the background, the loop sleeps.
    try tap(app.layout.thumb_x, app.layout.shutter_y);
    try run(500);
    var turns = phone.turns;
    try run(60_000);
    try testing.expect(phone.turns - turns <= 2);
    try key(c.AKEYCODE_BACK);
    try run(500);
    toBack();
    try run(500);
    turns = phone.turns;
    try run(60_000);
    try testing.expect(phone.turns - turns <= 2);
}

/// More finds rarer orders; 12 take a few seconds.
const seeds = 12;

test "whatever a person and the phone do, in any order, no light stays on" {
    for (0..seeds) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        try start();
        defer stop();
        errdefer std.debug.print("seed {d}\n", .{seed});
        var presses: usize = 0;
        for (0..250) |_| {
            const l = app.layout;
            switch (random.uintLessThan(u8, 24)) {
                0...4 => {
                    try press();
                    presses += 1;
                },
                5 => {
                    try key(c.AKEYCODE_VOLUME_UP);
                    presses += 1;
                },
                6...9 => try tapLight(),
                10 => try tap(l.switch_x, l.shutter_y),
                11 => try tap(l.raw_x, l.buttons_y),
                12 => try tap(l.timer_x, l.buttons_y),
                13 => try tap(l.thumb_x, l.shutter_y),
                14, 15 => try key(c.AKEYCODE_BACK),
                16 => try tap(l.preview.x + random.float(f32) * l.preview.w, l.preview.y + random.float(f32) * l.preview.h),
                17 => {
                    down(l.preview.x + l.preview.w * 0.4, l.preview.y + l.preview.h * 0.6);
                    try run(600);
                    phone.send(.{ .action = c.AMOTION_EVENT_ACTION_UP, .x = l.preview.x + l.preview.w * 0.4, .y = l.preview.y + l.preview.h * 0.6 });
                },
                18 => if (app.gallery.view == .closed) try dial(random.uintLessThan(usize, 5), random.float(f32) * 200 - 100),
                19 => {
                    toBack();
                    try run(random.uintLessThan(u64, 400));
                    try testing.expect(!phone.torch and !phone.bright);
                    toFront();
                },
                20 => {
                    phone.disconnect();
                    try run(50);
                    try testing.expect(!phone.torch and !phone.bright);
                    toBack();
                    toFront();
                },
                21 => phone.refuse_captures = 1,
                22 => phone.ambient = ([_]f32{ 0.02, 0.05, 0.5, 2 })[random.uintLessThan(usize, 4)],
                else => phone.never_settles = !phone.never_settles,
            }
            try run(random.uintLessThan(u64, 900));
            const closed = app.gallery.view != .closed or !app.camera.isOpen();
            if (closed) {
                try run(250);
                try testing.expect(!phone.torch and !phone.bright);
            }
            if (app.light != .steady) {
                // Nothing lit beyond the longest photo: countdown, wait, exposure (up to 32 s by
                // hand), margin.
                if (app.timer.remaining > 0) try run(10_000);
                if (app.shot.active()) try run(5000 + @as(u64, @intCast(@divTrunc(app.shutter_ns orelse 0, ms))));
                try run(250);
                try testing.expect(!app.shot.active() and !phone.torch and !phone.bright);
            }
        }
        // One photo a press at most: a timer's second press calls it off, a refusal takes none.
        try testing.expect(phone.photos.items.len <= presses);
        try testing.expect(phone.photos.items.len > 0);
    }
}

test {
    _ = main;
}

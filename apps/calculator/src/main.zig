//! The calculator on Android: zui.android runs `screen.view` behind zui's `ZuiActivity`.
//! Its history, sum and look are read when it starts and kept whenever it goes to the
//! background (and at once after =, Clear and a change of look).

const std = @import("std");
const zui = @import("zui");
const screen = @import("screen.zig");
const fonts = @import("fonts.zig");

var app: screen.App = .init(std.heap.c_allocator);

comptime {
    zui.android.exportActivity(screen.App, &app, .{
        .view = view,
        .fonts = fonts.make,
        .start = start,
        .pause = pause,
        .back = back,
    });
}

fn env() screen.Env {
    const h = zui.android.host();
    return .{ .insets = h.insets, .gestures = h.gestures, .night = h.night, .host = h };
}

fn view(ui: *zui.Ui, a: *screen.App) void {
    screen.view(ui, a, env());
}

fn start(a: *screen.App, h: *zui.android.Host) void {
    a.load(h.data_dir);
}

fn pause(a: *screen.App, _: *zui.android.Host) void {
    a.save();
}

fn back(a: *screen.App, _: *zui.android.Host) void {
    screen.back(a);
}

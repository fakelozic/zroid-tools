//! The system's Material You colours: Android 12 (API 31) and later make five tonal palettes
//! from the wallpaper (or the user's chosen theme) and publish them as colour resources,
//! `android.R.color.system_{accent1,accent2,accent3,neutral1,neutral2}_{0,10,50,100,…,900,1000}`.
//! Shade 0 is white and 1000 black; shade N is about tone 100 − N/10 (500 is tone 50, 10 is 99).
//! Read once on the app's thread (Resources are safe to read from any thread) and again when the
//! configuration changes. `scheme` maps them to Material 3's colour roles, as Android's own
//! dynamic theme does.

const std = @import("std");
const c = @import("c");
const jni = @import("jni.zig");
const log = @import("log.zig");
const Color = @import("color.zig").Color;

pub const shades = [_]u16{ 0, 10, 50, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000 };

pub const Palette = enum { accent1, accent2, accent3, neutral1, neutral2 };

pub const Tones = struct {
    rgb: [5][shades.len]Color,

    /// Palette `p` at `shade` (one of `shades`).
    pub fn at(t: *const Tones, p: Palette, comptime shade: u16) Color {
        const i = comptime std.mem.indexOfScalar(u16, &shades, shade) orelse @compileError("no such shade");
        return t.rgb[@backingInt(p)][i];
    }
};

/// The system's palettes, or null where they can't be read.
pub fn read(env: jni.Env, activity: c.jobject) ?Tones {
    return readTones(env, activity) catch |e| {
        log.warn("material: no system colours ({t})", .{e});
        return null;
    };
}

fn readTones(env: jni.Env, activity: c.jobject) jni.Error!Tones {
    try env.push(16);
    defer env.pop();
    const r_color = try env.class("android/R$color");
    const get_color = try env.method(env.classOf(activity), "getColor", "(I)I");
    var t: Tones = undefined;
    // 65 names built at compile time.
    @setEvalBranchQuota(100_000);
    inline for (@typeInfo(Palette).@"enum".field_names, 0..) |pname, pi| {
        inline for (shades, 0..) |shade, i| {
            const name = std.fmt.comptimePrint("system_{s}_{d}", .{ pname, shade });
            const fid = env.t().GetStaticFieldID.?(env.e, r_color, name, "I");
            try env.check();
            const id = env.t().GetStaticIntField.?(env.e, r_color, fid);
            try env.check();
            const argb: u32 = @bitCast(try env.callInt(activity, get_color, &.{jni.int(id)}));
            t.rgb[pi][i] = .{
                @as(f32, @floatFromInt((argb >> 16) & 0xff)) / 255.0,
                @as(f32, @floatFromInt((argb >> 8) & 0xff)) / 255.0,
                @as(f32, @floatFromInt(argb & 0xff)) / 255.0,
                1,
            };
        }
    }
    return t;
}

/// Whether the system's dark theme is on, from the activity's current configuration. (Inside
/// onConfigurationChanged, AConfiguration read from the AssetManager still holds the old
/// configuration: measured on Android 17, it reported light mode after a switch to dark.)
pub fn night(env: jni.Env, activity: c.jobject) ?bool {
    return nightMode(env, activity) catch null;
}

fn nightMode(env: jni.Env, activity: c.jobject) jni.Error!bool {
    try env.push(8);
    defer env.pop();
    const res = try env.callObject(activity, try env.method(env.classOf(activity), "getResources", "()Landroid/content/res/Resources;"), &.{}) orelse return error.Java;
    const config = try env.callObject(res, try env.method(env.classOf(res), "getConfiguration", "()Landroid/content/res/Configuration;"), &.{}) orelse return error.Java;
    const fid = env.t().GetFieldID.?(env.e, env.classOf(config), "uiMode", "I");
    try env.check();
    const mode = env.t().GetIntField.?(env.e, config, fid);
    // UI_MODE_NIGHT_MASK 0x30, UI_MODE_NIGHT_YES 0x20.
    return mode & 0x30 == 0x20;
}

/// Material 3's colour roles.
pub const Scheme = struct {
    primary: Color,
    on_primary: Color,
    primary_container: Color,
    on_primary_container: Color,
    secondary_container: Color,
    on_secondary_container: Color,
    tertiary_container: Color,
    on_tertiary_container: Color,
    surface: Color,
    surface_container: Color,
    surface_container_high: Color,
    on_surface: Color,
    on_surface_variant: Color,
    outline: Color,
    outline_variant: Color,
    error_: Color,
};

/// The roles from the system's palettes, as Android's dynamic light and dark themes map them.
pub fn scheme(t: *const Tones, dark: bool) Scheme {
    return if (!dark) .{
        .primary = t.at(.accent1, 600),
        .on_primary = t.at(.accent1, 0),
        .primary_container = t.at(.accent1, 100),
        .on_primary_container = t.at(.accent1, 900),
        .secondary_container = t.at(.accent2, 100),
        .on_secondary_container = t.at(.accent2, 900),
        .tertiary_container = t.at(.accent3, 100),
        .on_tertiary_container = t.at(.accent3, 900),
        .surface = t.at(.neutral1, 10),
        .surface_container = t.at(.neutral2, 50),
        .surface_container_high = t.at(.neutral2, 100),
        .on_surface = t.at(.neutral1, 900),
        .on_surface_variant = t.at(.neutral2, 700),
        .outline = t.at(.neutral2, 500),
        .outline_variant = t.at(.neutral2, 200),
        .error_ = rgb(0xB3261E),
    } else .{
        .primary = t.at(.accent1, 200),
        .on_primary = t.at(.accent1, 800),
        .primary_container = t.at(.accent1, 700),
        .on_primary_container = t.at(.accent1, 100),
        .secondary_container = t.at(.accent2, 700),
        .on_secondary_container = t.at(.accent2, 100),
        .tertiary_container = t.at(.accent3, 700),
        .on_tertiary_container = t.at(.accent3, 100),
        .surface = t.at(.neutral1, 900),
        .surface_container = t.at(.neutral2, 800),
        .surface_container_high = t.at(.neutral2, 700),
        .on_surface = t.at(.neutral1, 100),
        .on_surface_variant = t.at(.neutral2, 200),
        .outline = t.at(.neutral2, 400),
        .outline_variant = t.at(.neutral2, 700),
        .error_ = rgb(0xF2B8B5),
    };
}

fn rgb(comptime v: u24) Color {
    return @import("color.zig").hex(v);
}

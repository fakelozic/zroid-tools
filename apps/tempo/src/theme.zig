//! Tempo's colours. Light and dark are plain and quiet, with one warm run of colour (red to pink,
//! coral to amber) for what matters. Glass is a dark room lit in the session's colours, and panes
//! of clear glass standing in it. All three name the same things; the app mixes them in OKLab
//! while the theme changes. The tests hold every pair to WCAG AA.

const std = @import("std");
const color = @import("color.zig");
const Color = color.Color;
const hex = color.hex;
const Room = @import("shaders.zig").Room;

pub const Palette = struct {
    /// The page, a card on it, a well cut into it, and what floats above (menu, sheet, thumb).
    /// In Glass the last three let the room through.
    bg: Color,
    surface: Color,
    sunken: Color,
    raised: Color,
    ink: Color,
    muted: Color,
    /// Hairlines: cards and separators, then the stronger one round what floats or can be ticked.
    faint: Color,
    outline: Color,
    /// The unfilled part of a ring or a bar, and the handle on it.
    track: Color,
    knob: Color,
    shadow: Color,
    /// Dims the page behind a sheet or a menu.
    scrim: Color,
    inverse: Color,
    inverse_ink: Color,
    danger: Color,
    amber: Color,
    blue: Color,
    violet: Color,
    /// Per session kind (focus, break): the accent, the colour it runs into, and text on both.
    accent: [2]Color,
    accent2: [2]Color,
    on_accent: Color,
};

pub const Theme = enum(u8) { light, dark, glass };

pub fn palette(t: Theme) *const Palette {
    return switch (t) {
        .light => &light,
        .dark => &dark,
        .glass => &glass,
    };
}

pub const light: Palette = .{
    .bg = hex(0xF6F5F2),
    .surface = hex(0xFFFFFF),
    .sunken = hex(0xEAE9E5),
    .raised = hex(0xFFFFFF),
    .ink = hex(0x14120F),
    .muted = hex(0x5E5B56),
    .faint = hex(0xDEDCD7),
    .outline = hex(0xB9B6B0),
    .track = hex(0xE2E0DB),
    .knob = hex(0xFFFFFF),
    .shadow = .{ 0, 0, 0, 1 },
    .scrim = .{ 0, 0, 0, 0.38 },
    .inverse = hex(0x1A1815),
    .inverse_ink = hex(0xFFFFFF),
    .danger = hex(0xB3261E),
    .amber = hex(0x9A5B00),
    .blue = hex(0x2F5FB8),
    .violet = hex(0x7A3EB8),
    .accent = .{ hex(0xD3271C), hex(0x1A7A4E) },
    .accent2 = .{ hex(0xC81E6A), hex(0x0E7490) },
    .on_accent = hex(0xFFFFFF),
};

pub const dark: Palette = .{
    .bg = hex(0x000000),
    .surface = hex(0x131313),
    .sunken = hex(0x1C1C1C),
    .raised = hex(0x2A2A2A),
    .ink = hex(0xF6F4F2),
    .muted = hex(0xA6A3A0),
    .faint = hex(0x2B2B2B),
    .outline = hex(0x4A4A4A),
    .track = hex(0x242424),
    .knob = hex(0xFFFFFF),
    .shadow = .{ 0, 0, 0, 1 },
    .scrim = .{ 0, 0, 0, 0.62 },
    .inverse = hex(0xF4F4F4),
    .inverse_ink = hex(0x111111),
    .danger = hex(0xFF7A70),
    .amber = hex(0xF0B44C),
    .blue = hex(0x6FA0FF),
    .violet = hex(0xB58CFF),
    .accent = .{ hex(0xFF6A4D), hex(0x45D68F) },
    .accent2 = .{ hex(0xFFB03A), hex(0x46C4F0) },
    .on_accent = hex(0x1A0B06),
};

pub const glass: Palette = .{
    .bg = hex(0x0B0D16),
    .surface = .{ 1, 1, 1, 0.075 },
    .sunken = .{ 0.02, 0.02, 0.06, 0.26 },
    .raised = .{ 0.30, 0.32, 0.44, 0.46 },
    .ink = hex(0xFAFAFD),
    .muted = hex(0xCBD0DD),
    .faint = .{ 1, 1, 1, 0.15 },
    .outline = .{ 1, 1, 1, 0.30 },
    .track = .{ 1, 1, 1, 0.13 },
    .knob = hex(0xFFFFFF),
    .shadow = .{ 0, 0, 0, 1 },
    .scrim = .{ 0.03, 0.03, 0.07, 0.40 },
    .inverse = hex(0xF4F5FA),
    .inverse_ink = hex(0x111320),
    .danger = hex(0xFFB0A8),
    .amber = hex(0xFFC56B),
    .blue = hex(0x8FB8FF),
    .violet = hex(0xCBAAFF),
    .accent = .{ hex(0xFF7F5C), hex(0x5AE0A2) },
    .accent2 = .{ hex(0xFF8FC0), hex(0x6CCBFF) },
    .on_accent = hex(0x1C0A10),
};

// ---------------------------------------------------------------------------------------------
// Glass: the room.

const room_top = [3]f32{ 0.040, 0.040, 0.075 };
const room_bottom = [3]f32{ 0.050, 0.050, 0.095 };
/// Centre and radius (screen widths) of the three lights: behind the ring, right, bottom left.
const lights = [3][3]f32{ .{ 0.20, 0.27, 0.72 }, .{ 0.98, 0.55, 0.66 }, .{ 0.16, 0.95, 0.62 } };
/// What each light adds, per session kind: ember, violet and amber; teal, blue and green.
const lit = [2][3][3]f32{
    .{ .{ 0.360, 0.085, 0.080 }, .{ 0.170, 0.070, 0.300 }, .{ 0.230, 0.090, 0.050 } },
    .{ .{ 0.015, 0.170, 0.145 }, .{ 0.040, 0.090, 0.300 }, .{ 0.040, 0.125, 0.090 } },
};

/// The room: `mode` 0 focus to 1 break, `tab` 0 Focus to 1 Tasks (the lights drift as the page
/// changes), `run` 1 while a session runs (the light by the ring comes up).
pub fn room(mode: f32, tab: f32, run: f32, ratio: f32) Room {
    var r: Room = .{ .top = room_top, .bottom = room_bottom, .pool = undefined, .pool_col = undefined, .ratio = ratio };
    const drift = [3][2]f32{ .{ 0.55, -0.12 }, .{ -0.70, 0.06 }, .{ 0.45, -0.06 } };
    for (&r.pool, &r.pool_col, lights, drift, 0..) |*p, *k, l, dr, i| {
        const rad = l[2] * (if (i == 0) 1 + 0.12 * run else 1);
        p.* = .{ l[0] + dr[0] * tab, l[1] + dr[1] * tab, 1 / (rad * rad) };
        for (k, lit[0][i], lit[1][i]) |*o, a, b| o.* = a + (b - a) * mode;
    }
    return r;
}

/// `a` to `b` by `t`, every colour through OKLab.
pub fn mix(a: *const Palette, b: *const Palette, t: f32) Palette {
    if (t <= 0) return a.*;
    if (t >= 1) return b.*;
    var out: Palette = undefined;
    inline for (@typeInfo(Palette).@"struct".field_names) |name| {
        const FT = @FieldType(Palette, name);
        if (FT == Color) {
            @field(out, name) = color.mix(@field(a, name), @field(b, name), t);
        } else {
            for (&@field(out, name), @field(a, name), @field(b, name)) |*o, x, y| o.* = color.mix(x, y, t);
        }
    }
    return out;
}

/// The brightest and the darkest the room gets, under anything.
fn roomExtremes(mode: f32) [2]Color {
    var lo: Color = .{ 1, 1, 1, 1 };
    var hi: Color = .{ 0, 0, 0, 1 };
    for ([_]f32{ 0, 1 }) |tab| for ([_]f32{ 0, 1 }) |run| {
        const r = room(mode, tab, run, 2.2);
        for (0..21) |i| for (0..41) |j| {
            const at = r.at(@as(f32, @floatFromInt(i)) / 20, @as(f32, @floatFromInt(j)) / 40);
            const k: Color = .{ at[0], at[1], at[2], 1 };
            if (color.contrast(k, .{ 0, 0, 0, 1 }) > color.contrast(hi, .{ 0, 0, 0, 1 })) hi = k;
            if (color.contrast(k, .{ 0, 0, 0, 1 }) < color.contrast(lo, .{ 0, 0, 0, 1 })) lo = k;
        };
    };
    return .{ lo, hi };
}

fn expectReadable(p: *const Palette, page: Color) !void {
    const card = color.over(p.surface, page);
    // A raised pane stands on a dimmed page, or in a well.
    const pane = color.over(p.raised, color.over(p.scrim, page));
    for ([_]Color{ page, card, color.over(p.sunken, page), color.over(p.sunken, card), pane, color.over(p.raised, color.over(p.sunken, page)) }) |under| {
        try std.testing.expect(color.contrast(p.ink, under) >= 7);
        try std.testing.expect(color.contrast(p.muted, under) >= 4.5);
    }
    try std.testing.expect(color.contrast(p.inverse_ink, p.inverse) >= 7);
    try std.testing.expect(color.contrast(p.danger, pane) >= 4.5);
    try std.testing.expect(color.contrast(p.amber, card) >= 4.5);
    for ([_]Color{ p.blue, p.violet }) |k| try std.testing.expect(color.contrast(k, card) >= 3);
    for (p.accent, p.accent2) |a, a2| {
        // Button labels anywhere on the accent's run; the accent as a control on the page.
        for ([_]f32{ 0, 0.25, 0.5, 0.75, 1 }) |t| try std.testing.expect(color.contrast(p.on_accent, color.mix(a, a2, t)) >= 4.5);
        for ([_]Color{ a, a2 }) |k| {
            try std.testing.expect(color.contrast(k, page) >= 3);
            try std.testing.expect(color.contrast(k, card) >= 3);
        }
    }
}

test "every text pair meets WCAG AA in all three themes" {
    try expectReadable(&light, light.bg);
    try expectReadable(&dark, dark.bg);
    for ([_]f32{ 0, 0.5, 1 }) |mode| for (roomExtremes(mode)) |page| try expectReadable(&glass, page);
}

test "lines are there, and never shout" {
    for ([_]*const Palette{ &light, &dark, &glass }) |p| {
        const card = color.over(p.surface, p.bg);
        const thin = color.contrast(color.over(p.faint, p.bg), p.bg);
        try std.testing.expect(thin >= 1.2 and thin <= 1.75);
        const strong = color.contrast(color.over(p.outline, card), card);
        try std.testing.expect(strong > color.contrast(color.over(p.faint, card), card) and strong <= 2.8);
    }
}

test "palettes mix" {
    const m = mix(&light, &dark, 0.5);
    try std.testing.expect(m.bg[0] < light.bg[0] and m.bg[0] > dark.bg[0]);
}

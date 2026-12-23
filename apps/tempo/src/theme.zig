//! Tempo's colours: a quiet page, one red for what matters, and thin lines that are there without
//! asking to be seen. Light and dark name the same things; the app mixes them in OKLab while the
//! theme changes. The tests hold every pair to WCAG AA.

const std = @import("std");
const color = @import("color.zig");
const Color = color.Color;
const hex = color.hex;

pub const Palette = struct {
    /// The page, a card on it, a well cut into it, and what floats above (menu, sheet, thumb).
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
    /// Per session kind (focus, break): the accent, and text on it.
    accent: [2]Color,
    on_accent: Color,
};

pub const light: Palette = .{
    .bg = hex(0xF5F5F3),
    .surface = hex(0xFFFFFF),
    .sunken = hex(0xE9E9E6),
    .raised = hex(0xFFFFFF),
    .ink = hex(0x111111),
    .muted = hex(0x5C5C5A),
    .faint = hex(0xDDDDDA),
    .outline = hex(0xB9B9B5),
    .track = hex(0xDFDFDC),
    .knob = hex(0xFFFFFF),
    .shadow = .{ 0, 0, 0, 1 },
    .scrim = .{ 0, 0, 0, 0.38 },
    .inverse = hex(0x161616),
    .inverse_ink = hex(0xFFFFFF),
    .danger = hex(0xB3261E),
    .amber = hex(0x9A5B00),
    .blue = hex(0x2F5FB8),
    .accent = .{ hex(0xC8161D), hex(0x1F7A52) },
    .on_accent = hex(0xFFFFFF),
};

pub const dark: Palette = .{
    .bg = hex(0x000000),
    .surface = hex(0x131313),
    .sunken = hex(0x1C1C1C),
    .raised = hex(0x2A2A2A),
    .ink = hex(0xF4F4F4),
    .muted = hex(0xA2A2A2),
    .faint = hex(0x2B2B2B),
    .outline = hex(0x4A4A4A),
    .track = hex(0x262626),
    .knob = hex(0xFFFFFF),
    .shadow = .{ 0, 0, 0, 1 },
    .scrim = .{ 0, 0, 0, 0.62 },
    .inverse = hex(0xF4F4F4),
    .inverse_ink = hex(0x111111),
    .danger = hex(0xFF6B60),
    .amber = hex(0xF0B44C),
    .blue = hex(0x4C82E0),
    .accent = .{ hex(0xD9262C), hex(0x1F7F55) },
    .on_accent = hex(0xFFFFFF),
};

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

test "every text pair meets WCAG AA in both themes" {
    for ([_]*const Palette{ &light, &dark }) |p| {
        for ([_]Color{ p.bg, p.surface, p.sunken, p.raised }) |under| {
            try std.testing.expect(color.contrast(p.ink, under) >= 7);
            try std.testing.expect(color.contrast(p.muted, under) >= 4.5);
        }
        try std.testing.expect(color.contrast(p.inverse_ink, p.inverse) >= 7);
        try std.testing.expect(color.contrast(p.danger, p.raised) >= 4.5);
        try std.testing.expect(color.contrast(p.amber, p.surface) >= 4.5);
        try std.testing.expect(color.contrast(p.blue, p.surface) >= 3);
        for (p.accent) |a| {
            // Button labels on the accent; the accent as a control on the page.
            try std.testing.expect(color.contrast(p.on_accent, a) >= 4.5);
            try std.testing.expect(color.contrast(a, p.bg) >= 3);
            try std.testing.expect(color.contrast(a, p.surface) >= 3);
        }
    }
}

test "lines are there, and never shout" {
    for ([_]*const Palette{ &light, &dark }) |p| {
        const thin = color.contrast(p.faint, p.bg);
        try std.testing.expect(thin >= 1.2 and thin <= 1.7);
        const strong = color.contrast(p.outline, p.surface);
        try std.testing.expect(strong > color.contrast(p.faint, p.surface) and strong <= 2.6);
    }
}

test "palettes mix" {
    const m = mix(&light, &dark, 0.5);
    try std.testing.expect(m.bg[0] < light.bg[0] and m.bg[0] > dark.bg[0]);
}

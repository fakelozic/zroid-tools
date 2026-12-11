//! The calculator's colour roles, and the fixed light and dark ones used where the system has
//! no Material You colours. Pure, so the PC checks their contrast.

const std = @import("std");

pub const Color = [4]f32;

fn hex(comptime v: u24) Color {
    return .{
        @as(f32, @floatFromInt((v >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((v >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(v & 0xff)) / 255.0,
        1,
    };
}

/// The calculator's looks. Each has a light and a dark palette (the system's theme picks) and
/// a shape: Material follows the system's Material You colours (app.zig maps them; these fixed
/// ones stand in without them), Brutal is ink on paper with hard shadows, Pop is candy
/// colours, outlined bubbly keys and a thought-bubble display.
pub const Look = enum(u8) {
    material,
    brutal,
    pop,

    pub fn name(l: Look) []const u8 {
        return switch (l) {
            .material => "Material",
            .brutal => "Brutal",
            .pop => "Anime Pop",
        };
    }

    pub fn blurb(l: Look) []const u8 {
        return switch (l) {
            .material => "Your wallpaper's colours, soft shapes",
            .brutal => "Ink on paper, hard shadows, loud keys",
            .pop => "Candy colours, bubbly keys, sparkles",
        };
    }
};

/// The roles the screen uses.
pub const Palette = struct {
    bg: Color,
    ink: Color,
    muted: Color,
    faint: Color,
    /// Digit keys.
    digit: Color,
    /// ( ) % ⌫ keys.
    func: Color,
    func_ink: Color,
    /// AC.
    clr: Color,
    clr_ink: Color,
    /// + − × ÷ keys.
    op: Color,
    op_ink: Color,
    /// The "=" key.
    eq: Color,
    eq_ink: Color,
    err: Color,
    /// Borders and hard shadows (looks that have them).
    line: Color,
    /// The display's panel (looks that have one).
    panel: Color,
};

pub const Shape = struct {
    /// Key corner radius as a share of the key's height (0.5: a pill), at rest and pressed.
    radius: f32,
    press_radius: f32,
    squircle: bool,
    /// Border width and hard shadow offset, dp (0: none). A pressed key sinks into its shadow.
    border: f32 = 0,
    shadow: f32 = 0,
    /// Heavier type.
    bold: bool = false,
    /// The display sits in a bordered panel.
    panel: bool = false,
    /// Sparkles on "=" and halftone dots.
    sparkle: bool = false,
};

pub fn shape(l: Look) Shape {
    return switch (l) {
        .material => .{ .radius = 0.5, .press_radius = 0.28, .squircle = true },
        .brutal => .{ .radius = 0.07, .press_radius = 0.07, .squircle = false, .border = 2.5, .shadow = 5, .bold = true, .panel = true },
        .pop => .{ .radius = 0.5, .press_radius = 0.4, .squircle = true, .border = 2.5, .shadow = 4, .bold = true, .panel = true, .sparkle = true },
    };
}

pub fn palette(l: Look, dark: bool) Palette {
    return switch (l) {
        .material => if (dark) material_dark else material_light,
        .brutal => if (dark) brutal_dark else brutal_light,
        .pop => if (dark) pop_dark else pop_light,
    };
}

// Material's stand-in: a warm neutral with a vermilion accent, in Material 3's tone steps.
pub const material_light: Palette = .{
    .bg = hex(0xFBF8F6),
    .ink = hex(0x1D1B1A),
    .muted = hex(0x534341),
    .faint = hex(0x857371),
    .digit = hex(0xF1EBE8),
    .func = hex(0xF4DDD7),
    .func_ink = hex(0x2C1511),
    .clr = hex(0xF1E2B9),
    .clr_ink = hex(0x251A00),
    .op = hex(0xFFDAD3),
    .op_ink = hex(0x3D0600),
    .eq = hex(0xA43B22),
    .eq_ink = hex(0xFFFFFF),
    .err = hex(0xB3261E),
    .line = hex(0x857371),
    .panel = hex(0xF1EBE8),
};

pub const material_dark: Palette = .{
    .bg = hex(0x151312),
    .ink = hex(0xE8E1DF),
    .muted = hex(0xD8C2BE),
    .faint = hex(0xA08C89),
    .digit = hex(0x2B2827),
    .func = hex(0x5D3F39),
    .func_ink = hex(0xFFDAD3),
    .clr = hex(0x564419),
    .clr_ink = hex(0xFADFA6),
    .op = hex(0x84250F),
    .op_ink = hex(0xFFDAD3),
    .eq = hex(0xFFB4A4),
    .eq_ink = hex(0x631200),
    .err = hex(0xF2B8B5),
    .line = hex(0xA08C89),
    .panel = hex(0x2B2827),
};

pub const brutal_light: Palette = .{
    .bg = hex(0xF2EDE4),
    .ink = hex(0x111111),
    .muted = hex(0x3D3A35),
    .faint = hex(0x6F695F),
    .digit = hex(0xFFFFFF),
    .func = hex(0xE0D8C9),
    .func_ink = hex(0x111111),
    .clr = hex(0x8FD3FF),
    .clr_ink = hex(0x111111),
    .op = hex(0xFFD23F),
    .op_ink = hex(0x111111),
    .eq = hex(0xFF5C39),
    .eq_ink = hex(0x111111),
    .err = hex(0xB0001A),
    .line = hex(0x111111),
    .panel = hex(0xFFFFFF),
};

pub const brutal_dark: Palette = .{
    .bg = hex(0x151515),
    .ink = hex(0xF2EDE4),
    .muted = hex(0xD2CBBF),
    .faint = hex(0x8D877D),
    .digit = hex(0x262626),
    .func = hex(0x3A362F),
    .func_ink = hex(0xF2EDE4),
    .clr = hex(0x8FD3FF),
    .clr_ink = hex(0x111111),
    .op = hex(0xFFD23F),
    .op_ink = hex(0x111111),
    .eq = hex(0xFF5C39),
    .eq_ink = hex(0x111111),
    .err = hex(0xFF7A7A),
    .line = hex(0xF2EDE4),
    .panel = hex(0x1F1F1F),
};

pub const pop_light: Palette = .{
    .bg = hex(0xFFE9F4),
    .ink = hex(0x2B1645),
    .muted = hex(0x5A4078),
    .faint = hex(0x8C72A8),
    .digit = hex(0xFFFFFF),
    .func = hex(0xE6D7FF),
    .func_ink = hex(0x2B1645),
    .clr = hex(0xFFF07A),
    .clr_ink = hex(0x2B1645),
    .op = hex(0xFF6FB0),
    .op_ink = hex(0x2B1645),
    .eq = hex(0x4FE3E3),
    .eq_ink = hex(0x2B1645),
    .err = hex(0xB0004A),
    .line = hex(0x2B1645),
    .panel = hex(0xFFFFFF),
};

pub const pop_dark: Palette = .{
    .bg = hex(0x1A1033),
    .ink = hex(0xFFF0FA),
    .muted = hex(0xDCC8F2),
    .faint = hex(0x9884BA),
    .digit = hex(0x2C1D52),
    .func = hex(0x41306E),
    .func_ink = hex(0xFFF0FA),
    .clr = hex(0xFFF07A),
    .clr_ink = hex(0x1A1033),
    .op = hex(0xFF6FB0),
    .op_ink = hex(0x1A1033),
    .eq = hex(0x4FE3E3),
    .eq_ink = hex(0x1A1033),
    .err = hex(0xFF9CC0),
    .line = hex(0xFF8AC8),
    .panel = hex(0x241747),
};

/// A key's colour `v` of the way pressed: Material's pressed state layer, its ink at 12% over it.
pub fn pressed(fill: Color, ink: Color, v: f32) Color {
    var out = fill;
    for (0..3) |i| out[i] = fill[i] + (ink[i] - fill[i]) * 0.12 * v;
    return out;
}

fn luminance(k: Color) f64 {
    var sum: f64 = 0;
    const w = [3]f64{ 0.2126, 0.7152, 0.0722 };
    for (0..3) |i| {
        const v: f64 = k[i];
        sum += w[i] * (if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4));
    }
    return sum;
}

/// WCAG 2 contrast ratio.
pub fn contrast(a: Color, b: Color) f64 {
    const la = luminance(a);
    const lb = luminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

test "every look, light and dark, meets WCAG AA for the text it draws, pressed too" {
    for (std.enums.values(Look)) |l| for ([_]bool{ false, true }) |d| {
        const p = palette(l, d);
        try std.testing.expect(contrast(p.ink, p.bg) >= 7);
        try std.testing.expect(contrast(p.ink, p.panel) >= 7);
        try std.testing.expect(contrast(p.muted, p.bg) >= 4.5);
        try std.testing.expect(contrast(p.muted, p.panel) >= 4.5);
        try std.testing.expect(contrast(p.err, p.panel) >= 4.5);
        const pairs = [_][2]Color{ .{ p.ink, p.digit }, .{ p.func_ink, p.func }, .{ p.clr_ink, p.clr }, .{ p.op_ink, p.op }, .{ p.eq_ink, p.eq } };
        for (pairs) |pair| {
            try std.testing.expect(contrast(pair[0], pair[1]) >= 4.5);
            try std.testing.expect(contrast(pair[0], pressed(pair[1], pair[0], 1)) >= 4.5);
        }
        // The empty-state hint and the placeholder "0" are quieter, but still legible.
        try std.testing.expect(contrast(p.faint, p.bg) >= 3);
        // Borders and shadows must read against the page (non-text, WCAG 1.4.11).
        if (shape(l).border > 0) try std.testing.expect(contrast(p.line, p.bg) >= 3);
    };
}

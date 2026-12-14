//! The calculator's two looks, each light and dark: the colours of the design prototype
//! (ryos/apps/tally/design/prototypes.html, `.look-quiet` and `.look-dot`).
//!
//! - **Quiet**: no key faces, only labels, light (300) Inter; a solid round "=" in McLaren's papaya
//!   (#FF8000), the one thing that stands out. A press lights the label and gathers dots round it.
//! - **Dot**: tiles with continuous corners, JetBrains Mono digits, a red "=". A press runs light
//!   out from the finger inside the tile.

const zui = @import("zui");
const Color = zui.draw.Color;

pub const Look = enum { quiet, dot };

pub const Palette = struct {
    bg: Color,
    ink: Color,
    muted: Color,
    faint: Color,
    /// Key faces (clear in Quiet) and their labels.
    key: Color,
    key_ink: Color,
    fn_face: Color,
    fn_ink: Color,
    op: Color,
    op_ink: Color,
    eq: Color,
    eq_ink: Color,
    err: Color,
    /// The look sheet's background.
    sheet: Color,
    /// The sheet's own accent (Left column on, Clear): the same light and dark.
    accent: Color,
};

fn hex(v: u24) Color {
    return .hex(v);
}

pub const quiet_dark: Palette = .{
    .bg = hex(0x050505),
    .ink = hex(0xf4f4f4),
    .muted = hex(0x8c8c8c),
    .faint = hex(0x222222),
    .key = .transparent,
    .key_ink = hex(0xf4f4f4),
    .fn_face = .transparent,
    .fn_ink = hex(0xa6a6a6),
    .op = .transparent,
    .op_ink = hex(0xff8000),
    .eq = hex(0xff8000),
    .eq_ink = hex(0x1a0d00),
    .err = hex(0xff8000),
    .sheet = hex(0x1a1a1a),
    .accent = hex(0xff8000),
};

/// Light Quiet: the operators darken to #B35900 to read on white (4.67:1); "=" keeps papaya.
pub const quiet_light: Palette = .{
    .bg = hex(0xfbfbfb),
    .ink = hex(0x141414),
    .muted = hex(0x666666),
    .faint = hex(0xe4e4e4),
    .key = .transparent,
    .key_ink = hex(0x141414),
    .fn_face = .transparent,
    .fn_ink = hex(0x5a5a5a),
    .op = .transparent,
    .op_ink = hex(0xb35900),
    .eq = hex(0xff8000),
    .eq_ink = hex(0x1a0d00),
    .err = hex(0xb35900),
    .sheet = hex(0xf4f4f4),
    .accent = hex(0xff8000),
};

pub const dot_dark: Palette = .{
    .bg = hex(0x000000),
    .ink = hex(0xffffff),
    .muted = hex(0x8e8e8e),
    .faint = hex(0x262626),
    .key = hex(0x1c1c1c),
    .key_ink = hex(0xffffff),
    .fn_face = hex(0x2e2e2e),
    .fn_ink = hex(0xffffff),
    .op = hex(0xf1f1f1),
    .op_ink = hex(0x000000),
    .eq = hex(0xd71921),
    .eq_ink = hex(0xffffff),
    .err = hex(0xff4b52),
    .sheet = hex(0x121212),
    .accent = hex(0xd71921),
};

pub const dot_light: Palette = .{
    .bg = hex(0xececec),
    .ink = hex(0x000000),
    .muted = hex(0x606060),
    .faint = hex(0xd4d4d4),
    .key = hex(0xffffff),
    .key_ink = hex(0x000000),
    .fn_face = hex(0xd6d6d6),
    .fn_ink = hex(0x000000),
    .op = hex(0x111111),
    .op_ink = hex(0xffffff),
    .eq = hex(0xd71921),
    .eq_ink = hex(0xffffff),
    .err = hex(0xc4141c),
    .sheet = hex(0xf4f4f4),
    .accent = hex(0xd71921),
};

pub fn palette(look: Look, dark: bool) *const Palette {
    return switch (look) {
        .quiet => if (dark) &quiet_dark else &quiet_light,
        .dot => if (dark) &dot_dark else &dot_light,
    };
}

/// Every colour of two palettes mixed: `t` 0 is `a`, 1 is `b`. For fading from one look or mode
/// to the other.
pub fn mixed(a: *const Palette, b: *const Palette, t: f32) Palette {
    var out: Palette = undefined;
    inline for (@typeInfo(Palette).@"struct".field_names) |name| @field(out, name) = @field(a, name).mix(@field(b, name), t);
    return out;
}

/// The mode switch: a square, sky-coloured for the mode it is in, with the sun or the moon.
pub const ModeTile = struct { top: Color, bottom: Color, ink: Color };
pub const mode_light: ModeTile = .{ .top = hex(0xffe7b3), .bottom = hex(0xffd27a), .ink = hex(0xb4560a) };
pub const mode_dark: ModeTile = .{ .top = hex(0x23264a), .bottom = hex(0x11132a), .ink = hex(0xe8e6ff) };

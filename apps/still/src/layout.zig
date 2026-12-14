//! Geometry shared by the viewfinder and its touch targets, in surface pixels.

const std = @import("std");

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(r: Rect, x: f32, y: f32) bool {
        return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
    }
};

/// The top bar's buttons.
pub const Button = enum { grid, level, light, mirror, raw, timer };

/// How wide the light button is at its widest: a bolt and "TORCH" between its neighbours.
pub const light_pill_dp = 60;

pub const Layout = struct {
    width: f32,
    height: f32,
    bottom_inset: f32,
    preview: Rect,
    shutter_x: f32,
    shutter_y: f32,
    shutter_r: f32,
    /// The top bar's buttons: centres, and how near a touch must be.
    level_x: f32,
    grid_x: f32,
    light_x: f32,
    raw_x: f32,
    timer_x: f32,
    /// The selfie camera's mirror button, between the light and RAW; null on the back camera,
    /// and on screens too narrow for a sixth button.
    mirror_x: ?f32 = null,
    buttons_y: f32,
    button_r: f32,
    /// The row of controls beneath the picture and the dial at its lower edge.
    bar_y: f32,
    dial: Rect,
    /// The gallery button, left of the shutter: its middle and half its size.
    thumb_x: f32,
    thumb_r: f32,
    /// The front/back camera button, right of the shutter.
    switch_x: f32,
    dp: f32,

    /// Leave room for both rows of controls, even on short displays. Centre the
    /// whole 4:3 frame between the rails without stretching or cropping it.
    pub fn of(w: f32, h: f32, density: f32, insets: ?[2]i32) Layout {
        // Even when hidden, the transient status bar can intercept the first tap.
        // Bound stale insets during a resize before scaling down very small windows.
        const above = @min(h / 5, if (insets) |i| @as(f32, @floatFromInt(@max(0, i[0]))) else 28 * density);
        const below = @min(h / 5, if (insets) |i| @as(f32, @floatFromInt(@max(0, i[1]))) else 0);
        const dp = @min(density, w / 300, (h - above - below) / 392);
        const bottom_inset = @max(24 * dp, below);
        const min_bottom = 160 * dp + bottom_inset;
        const top = above + 52 * dp;
        const preview_h = @min(w * 4 / 3, h - top - min_bottom);
        const preview_w = preview_h * 0.75;
        const bottom = top + preview_h;
        const spacing = @min(120 * dp, w / 2 - 48 * dp);
        return .{
            .width = w,
            .height = h,
            .bottom_inset = bottom_inset,
            .preview = .{ .x = (w - preview_w) / 2, .y = top, .w = preview_w, .h = preview_h },
            .shutter_x = w / 2,
            .shutter_y = bottom + 116 * dp + (h - bottom - min_bottom) * 0.38,
            .shutter_r = 38 * dp,
            .grid_x = 36 * dp,
            .level_x = 92 * dp,
            // In the middle, or a little left of it where the narrowest screens need the room.
            .light_x = @min(w / 2, w - 154 * dp),
            .raw_x = w - 102 * dp,
            .timer_x = w - 40 * dp,
            .buttons_y = top - 26 * dp,
            .button_r = 26 * dp,
            .bar_y = bottom + 32 * dp,
            .dial = .{ .x = 0, .y = bottom - 64 * dp, .w = w, .h = 64 * dp },
            .thumb_x = w / 2 - spacing,
            .thumb_r = 26 * dp,
            .switch_x = w / 2 + spacing,
            .dp = dp,
        };
    }

    pub fn onShutter(l: Layout, x: f32, y: f32) bool {
        return near(x, y, l.shutter_x, l.shutter_y, l.shutter_r + 16 * l.dp);
    }

    /// The top bar's button under (x, y), if any.
    pub fn buttonAt(l: Layout, x: f32, y: f32) ?Button {
        inline for (.{ "grid", "level", "light", "raw", "timer" }) |name| {
            if (near(x, y, @field(l, name ++ "_x"), l.buttons_y, l.button_r)) return @field(Button, name);
        }
        if (l.mirror_x) |mx| if (near(x, y, mx, l.buttons_y, l.button_r)) return .mirror;
        return null;
    }

    /// With the selfie camera: a mirror button between the light and RAW, the light moved left
    /// where the screen needs the room. Screens under 350 dp keep five buttons.
    pub fn selfie(l: Layout) Layout {
        const dp = l.dp;
        var out = l;
        // Centred between the light's pill at its widest and the RAW box, a touch apart from both.
        const light_x = @min(l.light_x, l.raw_x - 113 * dp);
        if (light_x - light_pill_dp * dp / 2 < l.level_x + 13 * dp) return out;
        out.light_x = light_x;
        out.mirror_x = (light_x + light_pill_dp * dp / 2 + l.raw_x - 21 * dp) / 2;
        return out;
    }

    /// With the screen as a light: the picture smaller in its place, the rest left for white.
    /// Every other control stays where it was.
    pub fn framed(l: Layout) Layout {
        const scale = 0.68;
        var out = l;
        const p = l.preview;
        out.preview = .{
            .x = p.x + p.w * (1 - scale) / 2,
            .y = p.y + p.h * (1 - scale) / 2,
            .w = p.w * scale,
            .h = p.h * scale,
        };
        return out;
    }

    /// The row's button under (x, y), if any.
    pub fn chipAt(l: Layout, x: f32, y: f32) ?usize {
        if (@abs(y - l.bar_y) > 26 * l.dp or x < 0 or x >= l.width) return null;
        const slot: usize = @intFromFloat(x / (l.width / 5));
        return @min(slot, 4);
    }

    pub fn chipX(l: Layout, slot: usize) f32 {
        return l.width / 5 * (@as(f32, @floatFromInt(slot)) + 0.5);
    }

    /// Where (x, y) is in the picture, 0..1 across and down; null if outside it.
    pub fn inPreview(l: Layout, x: f32, y: f32) ?[2]f32 {
        if (!l.preview.contains(x, y)) return null;
        return .{ (x - l.preview.x) / l.preview.w, (y - l.preview.y) / l.preview.h };
    }

    /// The loupe samples in screen coordinates. Mirroring happens after the crop in the shader.
    pub fn loupe(l: Layout, at: [2]f32) struct { box: Rect, crop: [4]f32 } {
        const p = l.preview;
        const side = @min(170 * l.dp, p.w - 12 * l.dp, p.h - l.dial.h - 50 * l.dp);
        const cw = side / p.w / 4;
        const ch = side / p.h / 4;
        return .{
            .box = .{ .x = (l.width - side) / 2, .y = p.y + 20 * l.dp, .w = side, .h = side },
            .crop = .{ std.math.clamp(at[0], cw / 2, 1 - cw / 2), std.math.clamp(at[1], ch / 2, 1 - ch / 2), cw, ch },
        };
    }

    pub fn near(x: f32, y: f32, cx: f32, cy: f32, reach: f32) bool {
        const dx = x - cx;
        const dy = y - cy;
        return dx * dx + dy * dy <= reach * reach;
    }
};

test "short, tall and wide screens keep the photo and every touch target separate" {
    for ([_][3]f32{
        .{ 720, 1280, 2 }, .{ 1080, 2340, 2.75 }, .{ 1080, 2400, 2.625 },
        .{ 320, 568, 1 },  .{ 300, 420, 1 },      .{ 2560, 1600, 2 },
        .{ 540, 680, 3 },
    }) |screen| {
        const w, const h, const density = screen;
        const l = Layout.of(w, h, density, null);
        const p = l.preview;
        const dp = l.dp;
        try std.testing.expectApproxEqAbs(p.w * 4, p.h * 3, 0.001);
        try std.testing.expect(p.x >= -0.001 and p.x + p.w <= w + 0.001);
        try std.testing.expect(l.buttons_y - 13 * dp >= 40 * dp - 0.001);
        try std.testing.expect(l.buttons_y + l.button_r <= p.y + 0.001);
        // No top button reaches into another's touch area, and each answers at its middle.
        const tops = [_]struct { f32, Button }{ .{ l.grid_x, .grid }, .{ l.level_x, .level }, .{ l.light_x, .light }, .{ l.raw_x, .raw }, .{ l.timer_x, .timer } };
        for (tops, 0..) |top, i| {
            try std.testing.expectEqual(top[1], l.buttonAt(top[0], l.buttons_y).?);
            if (i > 0) try std.testing.expect(top[0] - tops[i - 1][0] >= l.button_r * 2 - 0.001);
            // Clear of the picture: a tap there focuses.
            try std.testing.expect(l.inPreview(top[0], l.buttons_y + l.button_r - 0.01 * dp) == null);
        }
        // The light's pill clears the level's icon and the RAW box at its widest.
        try std.testing.expect(l.light_x - light_pill_dp * dp / 2 >= l.level_x + 13 * dp);
        try std.testing.expect(l.light_x + light_pill_dp * dp / 2 <= l.raw_x - 21 * dp + 0.001);
        try std.testing.expect(l.bar_y - 26 * dp >= p.y + p.h);
        try std.testing.expect(l.shutter_y - 54 * dp > l.bar_y + 26 * dp);
        try std.testing.expect(l.shutter_y + l.shutter_r + 24 * dp <= h);
        try std.testing.expect(l.thumb_x >= 40 * dp and w - l.switch_x >= 40 * dp);
        try std.testing.expect(!l.onShutter(l.switch_x - 40 * dp, l.shutter_y));
        try std.testing.expect(!l.onShutter(l.thumb_x + 40 * dp, l.shutter_y));
        for (0..5) |i| {
            const x = l.chipX(i);
            try std.testing.expectEqual(i, l.chipAt(x, l.bar_y).?);
            try std.testing.expect(!l.onShutter(x, l.bar_y));
        }
        try std.testing.expect(l.chipAt(w, l.bar_y) == null);
    }
}

test "tap to focus uses the image, not the margins, and the dial spans the screen" {
    const l = Layout.of(720, 1280, 2, null);
    const p = l.preview;
    try std.testing.expect(p.x > 0);
    try std.testing.expect(l.inPreview(p.x - 1, p.y) == null);
    try std.testing.expect(l.inPreview(p.x + p.w, p.y) == null);
    try std.testing.expectEqual([2]f32{ 0.25, 0.75 }, l.inPreview(p.x + 0.25 * p.w, p.y + 0.75 * p.h).?);
    try std.testing.expect(l.dial.contains(2, p.y + p.h - 2));
    try std.testing.expectEqual(0, l.chipAt(2, l.bar_y).?);
    try std.testing.expectEqual(4, l.chipAt(718, l.bar_y).?);
}

test "the loupe magnifies the tapped point fourfold and stays inside the picture" {
    const l = Layout.of(1080, 2340, 2.75, null);
    const glass = l.loupe(.{ 0.22, 0.67 });
    try std.testing.expectEqual(@as(f32, 0.22), glass.crop[0]);
    try std.testing.expectEqual(@as(f32, 0.67), glass.crop[1]);
    try std.testing.expectApproxEqAbs(glass.box.w, glass.crop[2] * l.preview.w * 4, 0.001);
    try std.testing.expectApproxEqAbs(glass.box.h, glass.crop[3] * l.preview.h * 4, 0.001);
    const edge = l.loupe(.{ 1, 0 }).crop;
    try std.testing.expectApproxEqAbs(@as(f32, 1), edge[0] + edge[2] / 2, 0.0001);
    try std.testing.expectEqual(@as(f32, 0), edge[1] - edge[3] / 2);
}

test "system bars and cutouts stay outside the toolbar and shutter" {
    for ([_][2]i32{ .{ 0, 0 }, .{ 48, 48 }, .{ 112, 0 }, .{ 126, 96 } }) |insets| {
        const l = Layout.of(720, 1280, 2, insets);
        try std.testing.expect(l.buttons_y - l.button_r >= @as(f32, @floatFromInt(insets[0])));
        try std.testing.expect(l.shutter_y + l.shutter_r <= 1280 - @as(f32, @floatFromInt(insets[1])));
        try std.testing.expect(l.preview.w > 0);
    }
    const tall = Layout.of(1084, 2412, 375.0 / 160.0, .{ 126, 0 });
    try std.testing.expectEqual(@as(f32, 1084), tall.preview.w);
    try std.testing.expect(tall.buttons_y - tall.button_r >= 126);
}

test "the screen's light leaves a whole picture, and white on most of the screen" {
    for ([_][3]f32{ .{ 1084, 2412, 375.0 / 160.0 }, .{ 720, 1280, 2 }, .{ 300, 420, 1 }, .{ 2560, 1600, 2 } }) |screen| {
        const l = Layout.of(screen[0], screen[1], screen[2], null);
        const lit = l.framed();
        const p = lit.preview;
        try std.testing.expectApproxEqAbs(p.w * 4, p.h * 3, 0.01);
        try std.testing.expectApproxEqAbs(l.preview.x + l.preview.w / 2, p.x + p.w / 2, 0.01);
        try std.testing.expect(p.y > l.preview.y and p.y + p.h < l.preview.y + l.preview.h);
        // At least 70% of the screen lights the face.
        try std.testing.expect(p.w * p.h <= 0.3 * l.width * l.height);
        // Focus and exposure still land where the finger does, and the buttons haven't moved.
        const at = lit.inPreview(p.x + 0.25 * p.w, p.y + 0.75 * p.h).?;
        try std.testing.expectApproxEqAbs(@as(f32, 0.25), at[0], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 0.75), at[1], 1e-5);
        try std.testing.expect(lit.inPreview(l.preview.x + 1, l.preview.y + 1) == null);
        try std.testing.expectEqual(Button.light, lit.buttonAt(l.light_x, l.buttons_y).?);
        try std.testing.expect(lit.onShutter(l.shutter_x, l.shutter_y));
        const glass = lit.loupe(.{ 0.5, 0.5 }).box;
        try std.testing.expect(glass.x >= p.x and glass.y + glass.h <= p.y + p.h);
    }
}

test "the selfie camera's mirror button fits between the light and RAW" {
    for ([_][3]f32{
        .{ 720, 1280, 2 }, .{ 1080, 2340, 2.75 }, .{ 1084, 2412, 375.0 / 160.0 },
        .{ 350, 700, 1 },  .{ 2560, 1600, 2 },    .{ 540, 680, 3 },
    }) |screen| {
        const back = Layout.of(screen[0], screen[1], screen[2], null);
        try std.testing.expect(back.mirror_x == null);
        for ([_]Layout{ back.selfie(), back.selfie().framed() }) |l| {
            const dp = l.dp;
            const mx = l.mirror_x.?;
            try std.testing.expectEqual(Button.mirror, l.buttonAt(mx, l.buttons_y).?);
            // Touch areas apart from the light's and RAW's; the icon clear of the pill and the box.
            try std.testing.expect(mx - l.light_x >= l.button_r * 2 - 0.001);
            try std.testing.expect(l.raw_x - mx >= l.button_r * 2 - 0.001);
            try std.testing.expect(mx - 10 * dp >= l.light_x + light_pill_dp * dp / 2 + 8 * dp);
            try std.testing.expect(mx + 10 * dp <= l.raw_x - 21 * dp - 8 * dp);
            // The light, where it moved to, still clears the level and answers at its middle.
            try std.testing.expect(l.light_x - light_pill_dp * dp / 2 >= l.level_x + 13 * dp - 0.001);
            try std.testing.expectEqual(Button.light, l.buttonAt(l.light_x, l.buttons_y).?);
            try std.testing.expectEqual(Button.raw, l.buttonAt(l.raw_x, l.buttons_y).?);
        }
    }
    // On this phone the light stays in the middle.
    const phone = Layout.of(1084, 2412, 375.0 / 160.0, .{ 126, 0 });
    try std.testing.expectEqual(phone.light_x, phone.selfie().light_x);
    // Too narrow for six: five as on the back camera.
    const narrow = Layout.of(320, 568, 1, null);
    try std.testing.expect(narrow.selfie().mirror_x == null);
    try std.testing.expectEqual(narrow.light_x, narrow.selfie().light_x);
}

test "the light button stays below a status bar or cutout" {
    const l = Layout.of(1084, 2412, 375.0 / 160.0, .{ 126, 0 });
    try std.testing.expectEqual(@as(f32, 542), l.light_x);
    try std.testing.expect(l.buttonAt(l.light_x, l.buttons_y - l.button_r + 1) == .light);
    try std.testing.expect(l.buttonAt(l.light_x, 120) == null);
}

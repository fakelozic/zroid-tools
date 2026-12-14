//! A key's label (its text, or the ⌫ icon), and the soft copy of it that Quiet's press light
//! gathers round: the label drawn white at the size it shows, blurred (σ = 0.1 of the key's short
//! side, as the prototype's canvas `blur()`), one byte per device pixel of the key's cell. Each is
//! made on the key's first press and kept until the key's size or look changes.

const std = @import("std");
const zui = @import("zui");
const draw = zui.draw;
const text = zui.text;

pub const Label = union(enum) {
    text: struct { words: []const u8, style: text.Style },
    /// The ⌫ icon, this big (its 24-unit view box drawn into a square this wide).
    back: f32,
};

/// The ⌫ outline (a tag with rounded corners) in a 24-unit box: the prototype's SVG path
/// `M9 5h10a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H9l-6-7z`, its arcs as short chords.
const tag = blk: {
    var pts: [3 + 2 * 5]([2]f32) = undefined;
    var n = 0;
    pts[n] = .{ 9, 5 };
    n += 1;
    // The top right corner, centre (19, 7), from straight up round to the right.
    for (0..5) |i| {
        const a = -std.math.pi / 2.0 + std.math.pi / 2.0 * @as(f32, @floatFromInt(i)) / 4.0;
        pts[n] = .{ 19 + 2 * @cos(a), 7 + 2 * @sin(a) };
        n += 1;
    }
    // The bottom right corner, centre (19, 17).
    for (0..5) |i| {
        const a = std.math.pi / 2.0 * @as(f32, @floatFromInt(i)) / 4.0;
        pts[n] = .{ 19 + 2 * @cos(a), 17 + 2 * @sin(a) };
        n += 1;
    }
    pts[n] = .{ 9, 19 };
    n += 1;
    pts[n] = .{ 3, 12 };
    n += 1;
    break :blk pts;
};
const cross_a = [_][2]f32{ .{ 11.5, 9.5 }, .{ 16.5, 14.5 } };
const cross_b = [_][2]f32{ .{ 16.5, 9.5 }, .{ 11.5, 14.5 } };

/// Adds `label` to `list`, centred in `cell`: text as a line box of its own size (CSS
/// `line-height: 1`, so its ascent and descent are centred), the icon as a square.
pub fn add(list: *draw.List, fonts: *const text.Fonts, label: Label, cell: draw.Rect, color: draw.Color) error{OutOfMemory}!void {
    const cx = cell.x + cell.w / 2;
    const cy = cell.y + cell.h / 2;
    switch (label) {
        .text => |t| {
            const face = fonts.get(t.style.face);
            const w = text.measure(fonts, t.style, t.words);
            // Digits and letters are centred by their line box, as the font aligns them. A
            // symbol is centred by its ink: "=", "+" and "×" sit on the maths axis, a tenth of
            // their size below the line box's middle.
            var top = cy - face.lineHeight(t.style.size) / 2;
            if (symbolic(t.words)) {
                if (text.ink(fonts, t.style, t.words)) |ink| top = cy - (ink.top + ink.bottom) / 2 - face.ascent(t.style.size);
            }
            _ = try text.render.addMeasured(list, fonts, t.style, cx - w / 2, top, color, t.words, w, null);
        },
        .back => |size| {
            const box: draw.Rect = .{ .x = cx - size / 2, .y = cy - size / 2, .w = size, .h = size };
            const style: draw.list.PathStyle = .{ .stroke = color, .stroke_width = 1.6 * size / 24, .closed = true };
            try list.path(box, .{ 24, 24 }, &.{&tag}, style);
            var open = style;
            open.closed = false;
            try list.path(box, .{ 24, 24 }, &.{ &cross_a, &cross_b }, open);
        },
    }
}

/// No letters or digits in it.
fn symbolic(words: []const u8) bool {
    for (words) |b| if (std.ascii.isAlphanumeric(b)) return false;
    return true;
}

/// A blurred label: `near` for `draw.List.glow`, over `rect` (the key's cell, its top-left on a
/// device pixel).
pub const Mask = struct {
    rect: draw.Rect = .{},
    w: u32 = 0,
    h: u32 = 0,
    near: []u8 = &.{},
    /// What it was made for: the label, the cell's size and the scale.
    made_for: u64 = 0,
};

/// One mask per key.
pub fn Masks(comptime count: usize) type {
    return struct {
        const Self = @This();

        masks: [count]Mask = @splat(.{}),
        cache: ?text.GlyphCache = null,

        pub fn deinit(m: *Self, gpa: std.mem.Allocator) void {
            for (&m.masks) |*k| gpa.free(k.near);
            if (m.cache) |*c| c.deinit();
        }

        /// Key `i`'s mask for `label` in `cell`, made now if it isn't there yet; null if it can't be.
        pub fn get(m: *Self, gpa: std.mem.Allocator, fonts: *const text.Fonts, scale: draw.Scale, i: usize, label: Label, cell: draw.Rect) ?*const Mask {
            const k = scale.factor();
            const x0 = @round(cell.x * k);
            const y0 = @round(cell.y * k);
            const wf = @round(cell.w * k);
            const hf = @round(cell.h * k);
            if (!(wf >= 2 and hf >= 2 and wf * hf <= 1 << 22)) return null;
            const w: u32 = @intFromFloat(wf);
            const h: u32 = @intFromFloat(hf);
            const sig = signature(label, w, h, scale);
            const mask = &m.masks[i];
            const rect: draw.Rect = .{ .x = x0 / k, .y = y0 / k, .w = wf / k, .h = hf / k };
            if (mask.made_for == sig and mask.near.len != 0) {
                // Same label and size: only where it is may have changed (the column sliding in).
                mask.rect = rect;
                return mask;
            }
            make(gpa, fonts, scale, &m.cache, mask, label, cell, rect, w, h) catch return null;
            mask.made_for = sig;
            return mask;
        }
    };
}

fn signature(label: Label, w: u32, h: u32, scale: draw.Scale) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(std.mem.asBytes(&w));
    hash.update(std.mem.asBytes(&h));
    hash.update(std.mem.asBytes(&scale.per120));
    switch (label) {
        .text => |t| {
            hash.update(t.words);
            hash.update(std.mem.asBytes(&t.style.face));
            hash.update(std.mem.asBytes(&t.style.size));
        },
        .back => |size| hash.update(std.mem.asBytes(&size)),
    }
    return hash.final() | 1;
}

fn make(gpa: std.mem.Allocator, fonts: *const text.Fonts, scale: draw.Scale, cache: *?text.GlyphCache, mask: *Mask, label: Label, cell: draw.Rect, rect: draw.Rect, w: u32, h: u32) !void {
    const n = @as(usize, w) * h;
    const pixels = try gpa.alloc(u32, n);
    defer gpa.free(pixels);
    @memset(pixels, 0);
    const scratch = try gpa.alloc(u8, n);
    defer gpa.free(scratch);
    const near = try gpa.alloc(u8, n);
    errdefer gpa.free(near);

    if (cache.* == null) cache.* = try text.GlyphCache.init(gpa, .{});
    var renderer: text.Renderer = .{ .fonts = fonts, .cache = &cache.*.? };
    var list: draw.List = .init(gpa);
    defer list.deinit();
    // Drawn from the mask's own corner.
    try add(&list, fonts, label, cell.offset(-rect.x, -rect.y), .white);
    var canvas: draw.Canvas = .init(pixels, w, h, .argb8888, scale);
    draw.replayAll(&canvas, &list, .{ .text = renderer.textRenderer() });
    const u = @min(cell.w, cell.h);
    draw.dither.blurAlpha(pixels, w, h, 0.1 * u * scale.factor(), near, scratch);

    gpa.free(mask.near);
    mask.* = .{ .rect = rect, .w = w, .h = h, .near = near };
}

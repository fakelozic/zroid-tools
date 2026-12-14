//! The text atlas, made on the CPU: every letter still writes, rasterised by zui's font reader at
//! one exact pixel size and packed into one coverage bitmap (a byte a pixel). text.zig uploads it
//! as a texture. No GL and no Android here, so it is tested on the PC (src/pure_tests.zig).
//!
//! Each size gets its own atlas, so a letter is drawn 1:1, never scaled. The letters are Inter
//! SemiBold (SIL OFL, fonts/LICENSE-Inter.txt), subset to what still shows: printable ASCII and
//! ∞ ≈ ± · − ° …, with its kerning (18 KB). SemiBold, not Medium: white letters over a live
//! picture need the weight, and it matches the Roboto Medium Android drew before (Android thickens
//! light text on dark; zui draws coverage as it is).

const std = @import("std");
const ztext = @import("zui").text;
const light = @import("light.zig");
const layout = @import("layout.zig");
const settings = @import("settings.zig");

/// The font: Inter 4.001 SemiBold, subset with `pyftsubset --unicodes=U+0020-007E,U+221E,U+2248,
/// U+00B1,U+00B7,U+2212,U+00B0,U+2026 --layout-features=kern --no-hinting --desubroutinize`.
pub const inter_semibold = @embedFile("fonts/Inter-SemiBold.ttf");

/// Beyond plain ASCII: what the readouts use.
const extras = [_]u21{ '∞', '≈', '±', '·', '−', '°', '…' };
const first_ascii = 32;
const last_ascii = 126;
/// How many letters an atlas holds.
pub const count = last_ascii - first_ascii + 1 + extras.len;

/// Where letter `cp` is in an atlas, or null for one still never writes (it is skipped).
pub fn index(cp: u21) ?usize {
    if (cp >= first_ascii and cp <= last_ascii) return cp - first_ascii;
    for (extras, 0..) |e, i| if (e == cp) return last_ascii - first_ascii + 1 + i;
    return null;
}

/// The letter at `i`.
pub fn codepoint(i: usize) u21 {
    const ascii = last_ascii - first_ascii + 1;
    return if (i < ascii) @intCast(first_ascii + i) else extras[i - ascii];
}

/// One letter's ink in the atlas: `w` × `h` pixels at (`x`, `y`), to be drawn with its top-left
/// (`left`, `top`) pixels from the pen's whole-pixel spot on the baseline. Spaces have no ink.
pub const Glyph = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,
    left: i16 = 0,
    top: i16 = 0,
};

/// Every letter at one pixel size.
pub const Atlas = struct {
    px: f32,
    width: u32,
    height: u32,
    /// `width` × `height` coverage bytes, row by row.
    pixels: []u8,
    glyphs: [count]Glyph,

    pub fn deinit(a: *Atlas, gpa: std.mem.Allocator) void {
        gpa.free(a.pixels);
        a.* = undefined;
    }
};

/// Letters are packed in rows this wide (wider only for huge sizes), with a clear pixel between
/// them, so filtering never picks up a neighbour.
const min_width = 512;
const gap = 1;

/// Rasterises every letter of face 0 of `fonts` at `px` device pixels and packs them.
pub fn bake(gpa: std.mem.Allocator, fonts: *const ztext.Fonts, px: f32) !Atlas {
    return bakeSet(gpa, fonts, px, false);
}

/// The large countdown needs only ten glyphs. Avoid rasterising a complete
/// oversized alphabet on the first timer shot.
pub fn bakeSet(gpa: std.mem.Allocator, fonts: *const ztext.Fonts, px: f32, digits_only: bool) !Atlas {
    if (!(px >= 1 and px <= 512)) return error.BadSize;
    const face = fonts.get(0);
    // Big enough that nothing is evicted while the atlas is packed: a letter's box is under
    // 1.6 × 2 em, so 101 letters at 512 px fit in 64 MB; the arena only grows to what is drawn.
    var cache = try ztext.GlyphCache.init(gpa, .{ .slots = 256, .bytes = 64 << 20, .max_side = 2048 });
    defer cache.deinit();

    // First the sizes, to lay the rows out.
    var boxes: [count]ztext.cache.Glyph = @splat(.{ .left = 0, .top = 0, .w = 0, .h = 0, .coverage = &.{} });
    var widest: u32 = 0;
    for (0..count) |i| {
        const cp = codepoint(i);
        if (digits_only and (cp < '0' or cp > '9')) continue;
        const id = face.font.glyphIndex(cp);
        boxes[i] = cache.get(0, face, px, id, 0) orelse continue;
        widest = @max(widest, boxes[i].w);
    }
    const width: u32 = @max(min_width, std.math.ceilPowerOfTwoAssert(u32, widest + 2 * gap));
    var glyphs: [count]Glyph = @splat(.{});
    var x: u32 = gap;
    var y: u32 = gap;
    var row_h: u32 = 0;
    for (boxes, &glyphs) |b, *g| {
        if (b.w == 0 or b.h == 0) continue;
        if (x + b.w + gap > width) {
            x = gap;
            y += row_h + gap;
            row_h = 0;
        }
        g.* = .{ .x = @intCast(x), .y = @intCast(y), .w = @intCast(b.w), .h = @intCast(b.h), .left = @intCast(b.left), .top = @intCast(b.top) };
        x += b.w + gap;
        row_h = @max(row_h, b.h);
    }
    const height = y + row_h + gap;
    const pixels = try gpa.alloc(u8, @as(usize, width) * height);
    errdefer gpa.free(pixels);
    @memset(pixels, 0);
    // Then the ink. The cache has every letter, so each `get` finds it again, untouched.
    for (0..count) |i| {
        const g = glyphs[i];
        if (g.w == 0) continue;
        const b = cache.get(0, face, px, face.font.glyphIndex(codepoint(i)), 0) orelse return error.Evicted;
        for (0..g.h) |row| {
            const to = (@as(usize, g.y) + row) * width + g.x;
            @memcpy(pixels[to..][0..g.w], b.coverage[row * g.w ..][0..g.w]);
        }
    }
    return .{ .px = px, .width = width, .height = height, .pixels = pixels, .glyphs = glyphs };
}

/// The style still writes in at `px` pixels: digits all one width, so readouts don't jiggle as
/// their numbers change.
pub fn style(px: f32) ztext.Style {
    return .{ .face = 0, .size = px, .tabular = true };
}

fn testFonts() !ztext.Fonts {
    var fonts: ztext.Fonts = .{};
    _ = try fonts.add(inter_semibold);
    return fonts;
}

test "the subset has every letter still writes" {
    const fonts = try testFonts();
    const f = &fonts.get(0).font;
    for (0..count) |i| {
        const cp = codepoint(i);
        if (cp == ' ') continue;
        if (f.glyphIndex(cp) == 0) {
            std.debug.print("missing U+{X:0>4}\n", .{cp});
            return error.MissingGlyph;
        }
    }
    // And its kerning: "AV" pulls together.
    try std.testing.expect(fonts.get(0).kerning != null);
    try std.testing.expect(ztext.measure(&fonts, style(40), "AV") < ztext.measure(&fonts, style(40), "A") + ztext.measure(&fonts, style(40), "V"));
}

test "an atlas holds every letter's ink, apart and within its bounds, at every size still draws" {
    const gpa = std.testing.allocator;
    const fonts = try testFonts();
    // still's sizes (9.5 to 20 dp) at the densities Android ships (dp 0.75 to 5.2), and extremes.
    const dps = [_]f32{ 9.5, 10, 11, 12, 13, 14, 15, 16, 20 };
    const densities = [_]f32{ 0.75, 1, 1.5, 2, 2.375, 2.625, 3, 3.5, 4, 5.2 };
    for (densities) |density| for (dps) |dp| {
        var atlas = try bake(gpa, &fonts, dp * density);
        defer atlas.deinit(gpa);
        var ink: usize = 0;
        for (atlas.glyphs, 0..) |g, i| {
            const blank = codepoint(i) == ' ';
            try std.testing.expectEqual(blank, g.w == 0);
            if (blank) continue;
            try std.testing.expect(@as(u32, g.x) + g.w + gap <= atlas.width);
            try std.testing.expect(@as(u32, g.y) + g.h + gap <= atlas.height);
            // Ink inside its box: a letter that rasterised to nothing would show as a gap.
            var sum: usize = 0;
            for (0..g.h) |row| for (atlas.pixels[(@as(usize, g.y) + row) * atlas.width + g.x ..][0..g.w]) |p| {
                sum += p;
            };
            try std.testing.expect(sum > 0);
            ink += sum;
            // The border around it is clear, so no neighbour bleeds in.
            const x0 = @as(usize, g.x) - 1;
            const y0 = @as(usize, g.y) - 1;
            for (0..g.w + 2) |dx| {
                try std.testing.expectEqual(@as(u8, 0), atlas.pixels[y0 * atlas.width + x0 + dx]);
                try std.testing.expectEqual(@as(u8, 0), atlas.pixels[(y0 + g.h + 1) * atlas.width + x0 + dx]);
            }
            for (0..g.h + 2) |dy| {
                try std.testing.expectEqual(@as(u8, 0), atlas.pixels[(y0 + dy) * atlas.width + x0]);
                try std.testing.expectEqual(@as(u8, 0), atlas.pixels[(y0 + dy) * atlas.width + x0 + g.w + 1]);
            }
        }
        try std.testing.expect(ink > 0);
        // Packed tightly enough to stay small: under 1 MB even at the biggest.
        try std.testing.expect(atlas.pixels.len < 1 << 20);
    };
}

test "a letter in the atlas is the coverage zui draws for it" {
    const gpa = std.testing.allocator;
    const fonts = try testFonts();
    var atlas = try bake(gpa, &fonts, 38);
    defer atlas.deinit(gpa);
    var cache = try ztext.GlyphCache.init(gpa, .{});
    defer cache.deinit();
    const face = fonts.get(0);
    var it = (try std.unicode.Utf8View.init("Ag9∞±")).iterator();
    while (it.nextCodepoint()) |cp| {
        const g = atlas.glyphs[index(cp).?];
        const want = cache.get(0, face, 38, face.font.glyphIndex(cp), 0).?;
        try std.testing.expectEqual(want.w, g.w);
        try std.testing.expectEqual(want.h, g.h);
        try std.testing.expectEqual(want.left, g.left);
        try std.testing.expectEqual(want.top, g.top);
        for (0..g.h) |row| {
            try std.testing.expectEqualSlices(u8, want.coverage[row * g.w ..][0..g.w], atlas.pixels[(@as(usize, g.y) + row) * atlas.width + g.x ..][0..g.w]);
        }
    }
}

test "index and codepoint are each other's inverse, and other letters are skipped" {
    for (0..count) |i| try std.testing.expectEqual(@as(?usize, i), index(codepoint(i)));
    try std.testing.expectEqual(@as(?usize, null), index('é'));
    try std.testing.expectEqual(@as(?usize, null), index(0x1F600));
}

test "the large countdown only bakes digits, even at high density" {
    const fonts = try testFonts();
    for ([_]f32{ 1, 1.875, 2.75, 4, 5.2 }) |density| {
        var atlas = try bakeSet(std.testing.allocator, &fonts, 48 * density, true);
        defer atlas.deinit(std.testing.allocator);
        try std.testing.expect(atlas.pixels.len < 512 * 1024);
        for (atlas.glyphs, 0..) |glyph, i| {
            const cp = codepoint(i);
            try std.testing.expectEqual(cp >= '0' and cp <= '9', glyph.w > 0);
        }
    }
}

test "the light button's labels fit its pill, its hints fit the narrowest screen, all in the font" {
    var fonts: ztext.Fonts = .{};
    _ = try fonts.add(inter_semibold);
    const lenses = [_]light.Caps{ .{ .lamp = true, .auto_flash = true, .always_flash = true }, .{ .front = true } };
    for (lenses) |caps| for (std.enums.values(light.Mode)) |mode| {
        if (!caps.offers(mode)) continue;
        const word = light.label(mode, caps);
        // As App.drawLightButton lays it out, in dp: bolt, gap, word, and 6 dp at each end.
        try std.testing.expect(9 + 3 + ztext.measure(&fonts, style(10), word) + 2 * 6 <= layout.light_pill_dp);
        for (std.enums.values(light.Metering)) |metering| {
            const text = light.hint(mode, caps, metering);
            try std.testing.expect(ztext.measure(&fonts, style(12), text) + 24 <= 300 - 16);
            var it = (try std.unicode.Utf8View.init(text)).iterator();
            while (it.nextCodepoint()) |cp| try std.testing.expect(index(cp) != null);
        }
    };
}

test "the mirror button's hints fit the narrowest screen, in the font" {
    var fonts: ztext.Fonts = .{};
    _ = try fonts.add(inter_semibold);
    for ([_]bool{ false, true }) |on| {
        const text = settings.mirrorHint(on);
        try std.testing.expect(ztext.measure(&fonts, style(12), text) + 24 <= 350 - 16);
        var it = (try std.unicode.Utf8View.init(text)).iterator();
        while (it.nextCodepoint()) |cp| try std.testing.expect(index(cp) != null);
    }
}

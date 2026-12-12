//! Text, from zui (github.com/fakelozic/zui): its font reader lays words out (kerning, tabular
//! digits) and its rasteriser draws each letter. text_bake.zig packs every letter at one pixel size
//! into a coverage bitmap; here it becomes a texture, made the first time that size is drawn. A
//! letter is drawn 1:1 at a whole pixel, so text is sharp at every size and density.
//!
//! Until 2026-12-11 Android drew the letters (its Java Canvas, over JNI) once at 16 dp, and every
//! other size was that bitmap scaled by the GPU: soft above 16 dp, and without kerning.

const std = @import("std");
const c = @import("c");
const ztext = @import("zui").text;
const bake = @import("text_bake.zig");
const log = @import("log.zig");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const Color = gpu_mod.Color;

/// The most sizes kept at once. still draws nine plus the countdown. A density change brings new ones,
/// and the oldest then makes way.
const max_sizes = 16;

const Size = struct {
    px: f32,
    digits_only: bool,
    texture: c.GLuint,
    width: f32,
    height: f32,
    glyphs: [bake.count]bake.Glyph,
};

pub const Font = struct {
    fonts: ztext.Fonts = .{},
    sizes: [max_sizes]?Size = @splat(null),
    /// The slot the next new size takes when all are full.
    next: usize = 0,
    loaded: bool = false,

    pub fn ready(self: *const Font) bool {
        return self.loaded;
    }

    /// Reads the font. Textures are made later, as each size is first drawn.
    pub fn load(self: *Font) !void {
        _ = try self.fonts.add(bake.inter_semibold);
        self.loaded = true;
    }

    /// How wide `s` is at `size` pixels.
    pub fn width(self: *const Font, s: []const u8, size: f32) f32 {
        if (!self.loaded) return 0;
        return ztext.measure(&self.fonts, bake.style(size), s);
    }

    /// Draws `s` with its baseline starting at (x, y). Needs the GL context current.
    pub fn draw(self: *Font, g: *Gpu, s: []const u8, x: f32, y: f32, size: f32, color: Color) void {
        self.drawRun(g, s, x, y, size, color, false);
    }

    /// Centred countdown with a digit-only atlas for this larger size.
    pub fn countdown(self: *Font, g: *Gpu, seconds: u8, cx: f32, cy: f32, dp: f32, color: Color) void {
        var buf: [3]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{seconds}) catch return;
        const size = 48 * dp;
        self.drawRun(g, s, cx - self.width(s, size) / 2, cy + 0.36 * size, size, color, true);
    }

    fn drawRun(self: *Font, g: *Gpu, s: []const u8, x: f32, y: f32, size: f32, color: Color, digits_only: bool) void {
        if (!self.loaded) return;
        const at = self.sizeFor(g, size, digits_only) orelse return;
        const baseline = @round(y);
        var pen = ztext.Pen.init(&self.fonts, bake.style(size), s);
        while (pen.next()) |p| {
            const i = bake.index(p.char.code) orelse continue;
            const glyph = at.glyphs[i];
            if (glyph.w == 0) continue;
            const left = @round(x + p.x) + @as(f32, @floatFromInt(glyph.left));
            const top = baseline + @as(f32, @floatFromInt(glyph.top));
            const gx: f32 = @floatFromInt(glyph.x);
            const gy: f32 = @floatFromInt(glyph.y);
            const gw: f32 = @floatFromInt(glyph.w);
            const gh: f32 = @floatFromInt(glyph.h);
            g.glyph(at.texture, .{ .x = left, .y = top, .w = gw, .h = gh }, .{
                gx / at.width,
                gy / at.height,
                (gx + gw) / at.width,
                (gy + gh) / at.height,
            }, color);
        }
    }

    /// Draws `s` centred on x.
    pub fn center(self: *Font, g: *Gpu, s: []const u8, x: f32, y: f32, size: f32, color: Color) void {
        self.draw(g, s, x - self.width(s, size) / 2, y, size, color);
    }

    /// The letters at `px` pixels, baked and uploaded the first time.
    fn sizeFor(self: *Font, g: *Gpu, px: f32, digits_only: bool) ?*const Size {
        for (&self.sizes) |*slot| if (slot.*) |*s| if (s.px == px and s.digits_only == digits_only) return s;
        const began = log.now();
        const gpa = std.heap.c_allocator;
        var atlas = bake.bakeSet(gpa, &self.fonts, px, digits_only) catch |e| {
            log.err("text: no letters at {d:.1} px: {t}", .{ px, e });
            return null;
        };
        defer atlas.deinit(gpa);
        const slot = for (&self.sizes) |*s| {
            if (s.* == null) break s;
        } else blk: {
            const s = &self.sizes[self.next];
            self.next = (self.next + 1) % max_sizes;
            c.glDeleteTextures(1, &s.*.?.texture);
            break :blk s;
        };
        slot.* = .{
            .px = px,
            .digits_only = digits_only,
            .texture = g.uploadCoverage(@intCast(atlas.width), @intCast(atlas.height), @intCast(atlas.width), atlas.pixels.ptr),
            .width = @floatFromInt(atlas.width),
            .height = @floatFromInt(atlas.height),
            .glyphs = atlas.glyphs,
        };
        log.info("text: {d} letters at {d:.1} px in {d:.1} ms ({d}x{d})", .{ if (digits_only) @as(usize, 10) else bake.count, px, log.ms(began, log.now()), atlas.width, atlas.height });
        return &slot.*.?;
    }
};

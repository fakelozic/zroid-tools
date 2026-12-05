//! Text, in the phone's own font: Android draws each letter once into a bitmap (through its
//! Java Canvas, over JNI), which becomes a texture; words are drawn from it letter by letter.

const std = @import("std");
const c = @import("c");
const jni = @import("jni.zig");
const log = @import("log.zig");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const Color = gpu_mod.Color;

/// Beyond plain ASCII: what the readouts use.
const extras = [_]u21{ '∞', '≈', '±', '·', '−', '°' };
const first_ascii = 32;
const last_ascii = 126;
const count = last_ascii - first_ascii + 1 + extras.len;
const columns = 16;

const Glyph = struct {
    /// Where its cell is in the texture (0..1).
    uv: [4]f32,
    /// How far the pen moves after it, at the size it was drawn.
    advance: f32,
};

pub const Font = struct {
    texture: c.GLuint = 0,
    glyphs: [count]Glyph = undefined,
    /// The size the letters were drawn at, in pixels, and their cells.
    size: f32 = 0,
    cell_w: f32 = 0,
    cell_h: f32 = 0,
    /// From a cell's top to the baseline, and the padding around each letter.
    baseline: f32 = 0,
    pad: f32 = 0,

    pub fn ready(self: *const Font) bool {
        return self.texture != 0;
    }

    /// Draws the letters at `size` pixels with Android's medium sans-serif. Needs the GL context
    /// current and a JNI environment for this thread.
    pub fn make(self: *Font, env: jni.Env, g: *Gpu, size: f32) !void {
        try env.push(64);
        defer env.pop();
        const paint_class = try env.class("android/graphics/Paint");
        const paint = try env.new(paint_class, try env.method(paint_class, "<init>", "(I)V"), &.{jni.int(1)}); // ANTI_ALIAS_FLAG
        try env.callVoid(paint, try env.method(paint_class, "setTextSize", "(F)V"), &.{jni.float(size)});
        try env.callVoid(paint, try env.method(paint_class, "setColor", "(I)V"), &.{jni.int(-1)});
        const typeface_class = try env.class("android/graphics/Typeface");
        const create = try env.staticMethod(typeface_class, "create", "(Ljava/lang/String;I)Landroid/graphics/Typeface;");
        const typeface = try env.callStaticObject(typeface_class, create, &.{ jni.ref(try env.string("sans-serif-medium")), jni.int(0) });
        _ = try env.callObject(paint, try env.method(paint_class, "setTypeface", "(Landroid/graphics/Typeface;)Landroid/graphics/Typeface;"), &.{jni.ref(typeface)});
        const ascent = try env.callFloat(paint, try env.method(paint_class, "ascent", "()F"), &.{});
        const descent = try env.callFloat(paint, try env.method(paint_class, "descent", "()F"), &.{});
        const measure = try env.method(paint_class, "measureText", "(Ljava/lang/String;)F");

        var strings: [count]c.jstring = undefined;
        var widest: f32 = 0;
        for (0..count) |i| {
            var buf: [8]u8 = undefined;
            const n = std.unicode.utf8Encode(codepoint(i), &buf) catch unreachable;
            buf[n] = 0;
            strings[i] = try env.string(buf[0..n :0]);
            self.glyphs[i].advance = try env.callFloat(paint, measure, &.{jni.ref(strings[i])});
            widest = @max(widest, self.glyphs[i].advance);
        }
        self.size = size;
        self.pad = @ceil(size * 0.15);
        self.cell_w = @ceil(widest) + 2 * self.pad;
        self.cell_h = @ceil(descent - ascent) + 2 * self.pad;
        self.baseline = self.pad - ascent;
        const rows = (count + columns - 1) / columns;
        const w: i32 = @intFromFloat(self.cell_w * columns);
        const h: i32 = @intFromFloat(self.cell_h * rows);

        const bitmap_class = try env.class("android/graphics/Bitmap");
        const config_class = try env.class("android/graphics/Bitmap$Config");
        const alpha8 = try env.staticObjectField(config_class, "ALPHA_8", "Landroid/graphics/Bitmap$Config;");
        const create_bitmap = try env.staticMethod(bitmap_class, "createBitmap", "(IILandroid/graphics/Bitmap$Config;)Landroid/graphics/Bitmap;");
        const bitmap = try env.callStaticObject(bitmap_class, create_bitmap, &.{ jni.int(w), jni.int(h), jni.ref(alpha8) }) orelse return error.Java;
        const canvas_class = try env.class("android/graphics/Canvas");
        const canvas = try env.new(canvas_class, try env.method(canvas_class, "<init>", "(Landroid/graphics/Bitmap;)V"), &.{jni.ref(bitmap)});
        const draw_text = try env.method(canvas_class, "drawText", "(Ljava/lang/String;FFLandroid/graphics/Paint;)V");
        for (0..count) |i| {
            const col: f32 = @floatFromInt(i % columns);
            const row: f32 = @floatFromInt(i / columns);
            const x = col * self.cell_w;
            const y = row * self.cell_h;
            try env.callVoid(canvas, draw_text, &.{ jni.ref(strings[i]), jni.float(x + self.pad), jni.float(y + self.baseline), jni.ref(paint) });
            const fw: f32 = @floatFromInt(w);
            const fh: f32 = @floatFromInt(h);
            self.glyphs[i].uv = .{ x / fw, y / fh, (x + self.cell_w) / fw, (y + self.cell_h) / fh };
        }

        var info: c.AndroidBitmapInfo = undefined;
        if (c.AndroidBitmap_getInfo(env.e, bitmap, &info) != 0) return error.Bitmap;
        var pixels: ?*anyopaque = null;
        if (c.AndroidBitmap_lockPixels(env.e, bitmap, &pixels) != 0 or pixels == null) return error.Bitmap;
        defer _ = c.AndroidBitmap_unlockPixels(env.e, bitmap);
        self.texture = g.uploadCoverage(@intCast(info.width), @intCast(info.height), @intCast(info.stride), @ptrCast(pixels.?));
        log.info("text: {d} letters at {d:.0} px", .{ count, size });
    }

    fn index(cp: u21) ?usize {
        if (cp >= first_ascii and cp <= last_ascii) return cp - first_ascii;
        for (extras, 0..) |e, i| if (e == cp) return last_ascii - first_ascii + 1 + i;
        return null;
    }

    fn codepoint(i: usize) u21 {
        const ascii = last_ascii - first_ascii + 1;
        return if (i < ascii) @intCast(first_ascii + i) else extras[i - ascii];
    }

    /// How wide `s` is at `size` pixels.
    pub fn width(self: *const Font, s: []const u8, size: f32) f32 {
        var w: f32 = 0;
        var it = (std.unicode.Utf8View.init(s) catch return 0).iterator();
        while (it.nextCodepoint()) |cp| {
            if (index(cp)) |i| w += self.glyphs[i].advance;
        }
        return w * size / self.size;
    }

    /// Draws `s` with its baseline starting at (x, y).
    pub fn draw(self: *const Font, g: *Gpu, s: []const u8, x: f32, y: f32, size: f32, color: Color) void {
        if (!self.ready()) return;
        const k = size / self.size;
        var pen = x;
        var it = (std.unicode.Utf8View.init(s) catch return).iterator();
        while (it.nextCodepoint()) |cp| {
            const i = index(cp) orelse continue;
            const glyph = self.glyphs[i];
            if (cp != ' ') g.glyph(self.texture, .{
                .x = pen - self.pad * k,
                .y = y - self.baseline * k,
                .w = self.cell_w * k,
                .h = self.cell_h * k,
            }, glyph.uv, color);
            pen += glyph.advance * k;
        }
    }

    /// Draws `s` centred on x.
    pub fn center(self: *const Font, g: *Gpu, s: []const u8, x: f32, y: f32, size: f32, color: Color) void {
        self.draw(g, s, x - self.width(s, size) / 2, y, size, color);
    }
};

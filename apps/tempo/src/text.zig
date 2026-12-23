//! Text: every style baked once at startup into one R8 atlas, with fonts read and rasterised by
//! zui (github.com/fakelozic/zui, the version build.zig.zon pins). Drawing a string afterwards is
//! table lookups and glyph instances: no allocation, no font parsing, no rasterising.
//!
//! From zui:
//! - the TrueType reader (`zui.text.Font`): character map, advances, ascender and descender, and
//!   the glyph outlines the atlas is drawn from;
//! - GPOS pair kerning (`zui.text.Face.kern`), over every lookup of the `kern` feature, and the
//!   widest digit for tabular figures (`Face.digit_advance`);
//! - the pen's rules (`zui.text.Pen`): kerning, letter spacing, tabular digits centred in the
//!   widest digit's width and never kerned; and the "…" cut (`zui.text.fit`): the "…" kerned
//!   against the text before it, and nothing at all when not even "…" fits;
//! - UTF-8 decoding, each bad byte read as U+FFFD (`zui.text.layout.Chars`; ASCII is read
//!   straight from the byte first);
//! - the coverage rasteriser (`zui.draw.Raster`, from font-rs), here and in icons.zig.
//!
//! Tempo's own: the styles; the GPU atlas (one R8 texture shared with the icons, each glyph drawn
//! 1:1 at whole device pixels, four quarter-pixel phases for UI sizes); finer curves than zui's
//! default (`shaders.quad_tolerance`); cap heights; the fixed character set, with "?" for
//! anything outside it; tracking between letters (zui's spacing also follows the last one);
//! and a cut that drops spaces before its "…".
//!
//! zui's `text.measure` walks the font tables for every character: measuring 12 list titles
//! and 20 labels took it 42 µs, these tables 1 µs (host, ReleaseSafe). So `load` reads each
//! face once through zui into per-character tables (glyph, advance, kerning), and `Pen` repeats
//! zui's `Pen` arithmetic over them, operation for operation: the tests check the widths, glyph
//! positions and cuts against `zui.text.measure`, `zui.text.Pen` and `zui.text.fit` bit for bit.
//!
//! Fonts (subset to Latin, SIL OFL, see fonts/LICENSE-*): Inter for the interface, Inter Display
//! Light for the big numbers.

const std = @import("std");
const zui = @import("zui");
const ztext = zui.text;
const Raster = zui.draw.Raster;
const gpu = @import("gpu.zig");
const Color = @import("color.zig").Color;
const log = @import("log.zig");
const icons = @import("icons.zig");
const shaders = @import("shaders.zig");
pub const IconId = icons.Id;

/// The faces, in the order they are added to zui's `Fonts` (the enum's value is the face id).
pub const FaceId = enum(u8) { regular, medium, semibold, display };

const font_files = [_][]const u8{
    @embedFile("fonts/Inter-Regular.ttf"),
    @embedFile("fonts/Inter-Medium.ttf"),
    @embedFile("fonts/Inter-SemiBold.ttf"),
    @embedFile("fonts/InterDisplay-Light.ttf"),
};

/// Beyond ASCII 32..126.
const extras = [_]u21{ 0xB7, 0x2013, 0x2014, 0x2026, 0x2022, 0xD7, 0x2192, 0x2019, 0x201C, 0x201D, 0xB0 };
const ascii_count = 95;
pub const glyph_count = ascii_count + extras.len;
/// What a character outside the set is drawn and measured as.
const fallback = '?' - 32;
const ellipsis_index = ascii_count + std.mem.findScalar(u21, &extras, 0x2026).?;

pub const Style = enum {
    title,
    headline,
    timer,
    body,
    body_med,
    label,
    small,
    button,
    tiny,
};

const Spec = struct { face: FaceId, size: f32, tracking: f32 = 0, tabular: bool = false, digits_only: bool = false, subpixel: bool = false };

const specs = std.enums.EnumArray(Style, Spec).init(.{
    .title = .{ .face = .semibold, .size = 28, .tracking = -0.02 },
    .headline = .{ .face = .semibold, .size = 23, .tracking = -0.014 },
    .timer = .{ .face = .display, .size = 84, .tabular = true, .digits_only = true, .tracking = -0.02 },
    .body = .{ .face = .regular, .size = 16, .subpixel = true },
    .body_med = .{ .face = .medium, .size = 16, .subpixel = true },
    .label = .{ .face = .medium, .size = 14, .tabular = true, .subpixel = true },
    .small = .{ .face = .regular, .size = 13.5, .tabular = true, .subpixel = true },
    .button = .{ .face = .semibold, .size = 17, .subpixel = true },
    .tiny = .{ .face = .medium, .size = 11.5, .tabular = true, .subpixel = true },
});

const subpixel_phases = 4;

/// The atlas is one R8 texture this wide; its height is what the bake uses.
const atlas_w: u32 = 2048;
/// The most rows the atlas may take, if the GPU allows that many. GLES 3 promises only 2048.
const atlas_cap_h: u32 = 8192;
/// The biggest glyph box rasterised, a side, in device pixels: an 84 dp timer digit at dp 6 needs
/// about 830. (The fixed 640 before dropped the timer from dp 5 up without a word.)
const most_side: usize = 1536;

/// Where a glyph's ink is in the atlas. Its advance and kerning are in the face's tables.
const Glyph = struct {
    /// Atlas box in texels (with a 1-texel clear gutter).
    uv: [4]f32 = @splat(0),
    w: f32 = 0,
    h: f32 = 0,
    /// From the pen on the baseline to the box's top-left, pixels.
    left: f32 = 0,
    top: f32 = 0,
};

const Baked = struct {
    face: FaceId,
    px: f32,
    /// Font units to device pixels: zui's `Face.perUnit(px)`.
    per_unit: f32,
    ascent: f32,
    descent: f32,
    cap: f32,
    /// Tracking in device pixels: zui's `Style.spacing`.
    spacing: f32,
    tabular: bool,
    subpixel: bool,
    glyphs: [subpixel_phases][glyph_count]Glyph,
};

const BakedIcon = struct {
    uv: [4]f32 = @splat(0),
    w: f32 = 0,
    h: f32 = 0,
};

/// One face's characters, read once through zui.
const Face = struct {
    /// zui's glyph for each character of the set.
    ids: [glyph_count]u16,
    /// Advances, font units (zui's `Font.advance`).
    advance: [glyph_count]f32,
    /// Kerning between any two characters of the set, font units (zui's `Face.kern`).
    kern: [glyph_count][glyph_count]i16,
    /// zui's widest digit, font units.
    digit_advance: f32,
    cap_units: f32,
};

pub const Text = struct {
    /// zui's faces, in `FaceId` order.
    fonts: ztext.Fonts = .{},
    faces: [font_files.len]Face = undefined,
    baked: std.enums.EnumArray(Style, Baked) = undefined,
    icons_baked: [icons.count]BakedIcon = @splat(.{}),
    /// Glyphs and icons left out of the last bake because the atlas was full (drawn as nothing).
    dropped: u32 = 0,

    /// Reads the fonts, rasterises every style (with 4× horizontal subpixel phases for UI sizes)
    /// and every vector icon at `dp` pixels per dp, and uploads the single shared R8 atlas.
    pub fn init(t: *Text, gpa: std.mem.Allocator, g: *gpu.Gpu, dp: f32) !void {
        const start = log.now();
        // The atlas grows down to the GPU's limit: a 2048-row cap overflowed on dense screens
        // (a Galaxy S24 Ultra drew no text or icons at all).
        const max_h = @min(g.maxTextureSize(), atlas_cap_h);
        // Straight from the kernel: zeroed already, only the rows used take memory, and all of it
        // goes back afterwards. (The heap kept the freed 16 MB resident for as long as Tempo ran.)
        const atlas = try std.posix.mmap(null, atlas_w * max_h, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        defer std.posix.munmap(atlas);
        const used_h = try t.bake(gpa, dp, atlas);
        g.uploadAtlas(atlas[0 .. atlas_w * used_h], atlas_w, used_h);
        log.info("text: atlas {d}x{d} for {d} styles (4x subpixel) + {d} vector icons, fonts by zui, in {d:.1} ms", .{ atlas_w, used_h, specs.values.len, icons.count, log.ms(start, log.now()) });
        if (t.dropped > 0) log.warn("text: atlas full at {d} rows: {d} glyphs and icons left out", .{ max_h, t.dropped });
    }

    /// Reads the fonts with zui and builds the per-character tables. `bake` calls it.
    fn load(t: *Text) !void {
        t.fonts = .{};
        for (font_files, &t.faces) |data, *f| {
            const id = try t.fonts.add(data);
            const face = t.fonts.get(id);
            // The tables hold whole font units: a variable instance's kerning isn't.
            std.debug.assert(face.font.variation == null);
            for (0..glyph_count) |i| {
                f.ids[i] = face.font.glyphIndex(codepoint(i));
                f.advance[i] = face.font.advance(f.ids[i]);
            }
            for (0..glyph_count) |a| for (0..glyph_count) |b| {
                f.kern[a][b] = @intFromFloat(face.kern(f.ids[a], f.ids[b]));
            };
            f.digit_advance = face.digit_advance;
            f.cap_units = capHeight(data) orelse face.font.units_per_em * 0.7;
        }
    }

    /// Rasterises every style and icon at `dp` into `atlas` (`atlas_w` wide, as many rows as
    /// fit; all zero to start with) and returns the rows used. What doesn't fit is left out and counted in `dropped`.
    /// Needs no GPU, so the PC tests it.
    pub fn bake(t: *Text, gpa: std.mem.Allocator, dp: f32, atlas: []u8) !u32 {
        try t.load();
        t.dropped = 0;
        const atlas_max_h: u32 = @intCast(atlas.len / atlas_w);

        // One scratch for every glyph, as big as the biggest box (icons need at most 130 x 128).
        var side_w: usize = 130;
        var side_h: usize = 128;
        for (std.enums.values(Style)) |style| {
            const spec = specs.get(style);
            const face = t.fonts.get(@backingInt(spec.face));
            const px = spec.size * dp;
            const per_unit = face.perUnit(px);
            for (0..glyph_count) |i| {
                if (!bakes(spec, codepoint(i))) continue;
                const box = glyphBox(&face.font, px, per_unit, t.faces[@backingInt(spec.face)].advance[i] * per_unit);
                side_w = @max(side_w, @min(box.w, most_side));
                side_h = @max(side_h, @min(box.above + box.below, most_side));
            }
        }
        const acc = try gpa.alloc(f32, (side_w + 2) * side_h);
        defer gpa.free(acc);
        const mask = try gpa.alloc(f32, side_w * side_h);
        defer gpa.free(mask);

        var pack: Pack = .{ .atlas = atlas, .max_h = atlas_max_h };
        for (std.enums.values(Style)) |style| {
            const spec = specs.get(style);
            const face = t.fonts.get(@backingInt(spec.face));
            const tables = &t.faces[@backingInt(spec.face)];
            const f = &face.font;
            const px = spec.size * dp;
            const per_unit = face.perUnit(px);
            var b: Baked = .{
                .face = spec.face,
                .px = px,
                .per_unit = per_unit,
                .ascent = face.ascent(px),
                .descent = -f.descender * per_unit,
                .cap = tables.cap_units * per_unit,
                .spacing = spec.tracking * px,
                .tabular = spec.tabular,
                .subpixel = spec.subpixel,
                .glyphs = @splat(@splat(.{})),
            };
            const phases: usize = if (spec.subpixel) subpixel_phases else 1;
            for (0..glyph_count) |i| {
                if (!bakes(spec, codepoint(i))) continue;
                const id = tables.ids[i];
                const box = glyphBox(f, px, per_unit, tables.advance[i] * per_unit);
                const box_h = box.above + box.below;
                if (box.w > side_w or box_h > side_h) {
                    t.dropped += 1;
                    continue;
                }
                for (0..phases) |ph| {
                    const m = mask[0 .. box.w * box_h];
                    @memset(m, 0);
                    const lead = box.w / 4;
                    var r: Raster = .init(acc, box.w, box_h);
                    r.fineness = shaders.quad_tolerance;
                    r.scale = per_unit;
                    r.origin_x = @as(f32, @floatFromInt(lead)) + @as(f32, @floatFromInt(ph)) * 0.25;
                    r.origin_y = @floatFromInt(box.above);
                    f.outline(id, &r, .identity) catch {};
                    r.finish(m);
                    var x0 = box.w;
                    var x1: usize = 0;
                    var y0 = box_h;
                    var y1: usize = 0;
                    for (0..box_h) |y| for (0..box.w) |x| if (m[y * box.w + x] >= 0.5 / 255.0) {
                        x0 = @min(x0, x);
                        x1 = @max(x1, x + 1);
                        y0 = @min(y0, y);
                        y1 = @max(y1, y + 1);
                    };
                    if (x1 <= x0) continue;
                    const uv = pack.put(m, box.w, x0, y0, x1 - x0, y1 - y0) orelse {
                        t.dropped += 1;
                        continue;
                    };
                    b.glyphs[ph][i] = .{
                        .uv = uv,
                        .w = uv[2] - uv[0],
                        .h = uv[3] - uv[1],
                        .left = @as(f32, @floatFromInt(x0)) - @as(f32, @floatFromInt(lead)) - 1,
                        .top = @as(f32, @floatFromInt(y0)) - @as(f32, @floatFromInt(box.above)) - 1,
                    };
                }
            }
            t.baked.set(style, b);
        }

        // Bake all optically centered vector icons at exact device pixels into the same R8 atlas.
        t.icons_baked = @splat(.{});
        for (std.enums.values(IconId)) |icon_id| {
            const sz: usize = @intFromFloat(@round(icons.defaultDp(icon_id) * dp));
            const clamped = std.math.clamp(sz, 16, 128);
            icons.rasterize(icon_id, clamped, acc, mask);
            const uv = pack.put(mask, clamped, 0, 0, clamped, clamped) orelse {
                t.dropped += 1;
                continue;
            };
            t.icons_baked[@backingInt(icon_id)] = .{ .uv = uv, .w = uv[2] - uv[0], .h = uv[3] - uv[1] };
        }

        return pack.rows();
    }

    pub fn metrics(t: *const Text, style: Style) struct { ascent: f32, descent: f32, cap: f32, px: f32 } {
        const b = t.baked.getPtrConst(style);
        return .{ .ascent = b.ascent, .descent = b.descent, .cap = b.cap, .px = b.px };
    }

    /// Draws an optically centered vector icon from the shared R8 atlas at (`cx`, `cy`).
    /// Keeps `batch.text_gamma` (linear-light sRGB AA on dark themes) when the icon is bright.
    pub fn drawIcon(t: *const Text, batch: *gpu.Batch, id: IconId, cx: f32, cy: f32, k: Color) void {
        const ic = &t.icons_baked[@backingInt(id)];
        if (ic.w <= 0) return;
        const saved = batch.text_gamma;
        const fg = 0.2126 * k[0] + 0.7152 * k[1] + 0.0722 * k[2];
        batch.text_gamma = if (fg > 0.45) @min(saved, 0.68) else 1.45;
        batch.glyph(.{ @round(cx - ic.w * 0.5), @round(cy - ic.h * 0.5), ic.w, ic.h }, ic.uv, k);
        batch.text_gamma = saved;
    }

    /// Draws an optically centered vector icon scaled by `s` about (`cx`, `cy`).
    pub fn drawIconScaled(t: *const Text, batch: *gpu.Batch, id: IconId, cx: f32, cy: f32, s: f32, k: Color) void {
        const ic = &t.icons_baked[@backingInt(id)];
        if (ic.w <= 0 or s <= 0.01) return;
        const saved = batch.text_gamma;
        const fg = 0.2126 * k[0] + 0.7152 * k[1] + 0.0722 * k[2];
        batch.text_gamma = if (fg > 0.45) @min(saved, 0.68) else 1.45;
        const w = ic.w * s;
        const h = ic.h * s;
        batch.glyph(.{ cx - w * 0.5, cy - h * 0.5, w, h }, ic.uv, k);
        batch.text_gamma = saved;
    }

    /// A pen for `style`, at the start of a line.
    fn pen(t: *const Text, style: Style) Pen {
        const b = t.baked.getPtrConst(style);
        return .{ .face = &t.faces[@backingInt(b.face)], .per_unit = b.per_unit, .spacing = b.spacing, .tabular = b.tabular };
    }

    /// How wide `s` is set in `style`, pixels: exactly what `draw` returns for it.
    pub fn width(t: *const Text, style: Style, s: []const u8) f32 {
        var p = t.pen(style);
        var chars: Chars = .init(s);
        while (chars.next()) |c| _ = p.step(indexOf(c.code));
        return p.width();
    }

    /// Draws `s` with its baseline at `y` starting at `x`; returns the width drawn.
    /// Uses 4× horizontal subpixel glyph phases on UI styles to eliminate letter-spacing jitter.
    pub fn draw(t: *const Text, batch: *gpu.Batch, style: Style, x: f32, y: f32, k: Color, s: []const u8) f32 {
        return t.drawParts(batch, style, x, y, k, &.{s});
    }

    /// Draws the parts as one run: kerned and tracked across each join, as `width` of them joined.
    fn drawParts(t: *const Text, batch: *gpu.Batch, style: Style, x: f32, y: f32, k: Color, parts: []const []const u8) f32 {
        const b = t.baked.getPtrConst(style);
        const fg = 0.2126 * k[0] + 0.7152 * k[1] + 0.0722 * k[2];
        const saved_gamma = batch.text_gamma;
        // True linear-light sRGB edge compensation: light-on-dark lifts (0.58), dark-on-bright softens (1.45).
        batch.text_gamma = if (fg > 0.45) @min(saved_gamma, 0.58) else 1.45;
        defer batch.text_gamma = saved_gamma;
        var p = t.pen(style);
        const base = @round(y);
        for (parts) |part| {
            var chars: Chars = .init(part);
            while (chars.next()) |c| {
                const i = indexOf(c.code);
                const at = x + p.step(i);
                const whole = @floor(at);
                // As zui's renderer picks a quarter: clamped, so rounding can't reach a fifth.
                const phase: usize = if (b.subpixel) @intFromFloat(std.math.clamp(@floor((at - whole) * subpixel_phases), 0, subpixel_phases - 1)) else 0;
                const gl = &b.glyphs[phase][i];
                const gx = if (b.subpixel) whole else @round(at);
                if (gl.w > 0) batch.glyph(.{ gx + gl.left, base + gl.top, gl.w, gl.h }, gl.uv, k);
            }
        }
        return p.width();
    }

    /// `s` cut on a character boundary so that it and a "…" fit in `most` pixels, or whole if it
    /// fits: zui's `text.fit`, with Tempo's tracking and its rule that a cut never ends in a space
    /// ("Buy milk…", not "Buy milk …"). The "…" is measured kerned against the character before
    /// it, as it is drawn. When not even "…" fits, nothing does: `text` is empty, `cut` true and
    /// `dots` false. One pass over `s` (the cut used to measure every shorter prefix again).
    pub fn fit(t: *const Text, style: Style, s: []const u8, most: f32) Fit {
        var dots = t.pen(style);
        _ = dots.step(ellipsis_index);
        const dots_fit = dots.width() <= most;
        var p = t.pen(style);
        var end: usize = 0;
        var total = dots.width();
        var fits = dots_fit;
        var chars: Chars = .init(s);
        while (chars.next()) |c| {
            _ = p.step(indexOf(c.code));
            if (!fits or c.code == ' ') continue;
            // The pen with the "…" after this character: one kerning pair more, as drawn.
            var with = p;
            _ = with.step(ellipsis_index);
            if (with.width() <= most) {
                end = c.end;
                total = with.width();
            } else fits = false;
        }
        if (p.width() <= most) return .{ .text = s, .cut = false, .dots = false, .width = p.width() };
        if (!dots_fit) return .{ .text = s[0..0], .cut = true, .dots = false, .width = 0 };
        return .{ .text = s[0..end], .cut = true, .dots = true, .width = total };
    }

    /// Like `draw`, but cut with "…" to fit `most` pixels (`fit`). Returns the width drawn, never
    /// more than `most`: 0 when not even "…" fits.
    pub fn drawFit(t: *const Text, batch: *gpu.Batch, style: Style, x: f32, y: f32, k: Color, s: []const u8, most: f32) f32 {
        const shown = t.fit(style, s, most);
        if (!shown.cut) return t.draw(batch, style, x, y, k, s);
        if (!shown.dots) return 0;
        return t.drawParts(batch, style, x, y, k, &.{ shown.text, ztext.ellipsis });
    }

    /// Draws `s` centred on `cx`.
    pub fn drawCentered(t: *const Text, batch: *gpu.Batch, style: Style, cx: f32, y: f32, k: Color, s: []const u8) void {
        _ = t.draw(batch, style, cx - t.width(style, s) / 2, y, k, s);
    }

    /// The baseline that centres capital letters vertically on `cy`.
    pub fn baselineFor(t: *const Text, style: Style, cy: f32) f32 {
        return cy + t.baked.getPtrConst(style).cap / 2;
    }
};

/// zui's UTF-8 walk (`text.layout.Chars`: each bad byte is U+FFFD), with ASCII read straight
/// from the byte. The same characters come out; Tempo's labels are almost all ASCII, and going
/// through `std.unicode` for each one cost more than the rest of the layout (20 labels: 7.2 µs
/// drawn this way through zui alone, 2.1 µs with this; host, ReleaseSafe).
const Chars = struct {
    zui: ztext.layout.Chars,

    fn init(bytes: []const u8) Chars {
        return .{ .zui = .{ .bytes = bytes } };
    }

    inline fn next(c: *Chars) ?ztext.layout.Char {
        const at = c.zui.at;
        if (at < c.zui.bytes.len and c.zui.bytes[at] < 0x80) {
            c.zui.at = at + 1;
            return .{ .code = c.zui.bytes[at], .start = at, .end = at + 1 };
        }
        return c.zui.next();
    }
};

/// Text cut to fit (`Text.fit`): draw `text`, then "…" when `dots`, as one run. `width` is how
/// wide that is, exactly what `Text.width` gives for `text` ++ "…" (or for `text` when not cut).
pub const Fit = struct { text: []const u8, cut: bool, dots: bool, width: f32 };

/// zui's `text.Pen` over a face's tables: kerning, spacing and tabular digits, in the same
/// operations and order, so its positions are zui's to the bit. Tempo's tracking goes between
/// letters, so `width` leaves out the spacing zui puts after the last one.
const Pen = struct {
    face: *const Face,
    per_unit: f32,
    spacing: f32,
    tabular: bool,
    /// How far the pen has moved, pixels (zui's `Pen.x`).
    x: f32 = 0,
    prev: ?usize = null,
    prev_tabular: bool = false,

    /// Moves the pen past character `i` of the set and returns where its glyph's origin goes.
    fn step(p: *Pen, i: usize) f32 {
        const tab = p.tabular and i >= '0' - 32 and i <= '9' - 32;
        // Tabular digits aren't kerned, on either side of the pair.
        if (p.prev) |before| if (!tab and !p.prev_tabular) {
            p.x += @as(f32, @floatFromInt(p.face.kern[before][i])) * p.per_unit;
        };
        const own = p.face.advance[i];
        const advance = if (tab) p.face.digit_advance else own;
        const at = p.x + (advance - own) / 2 * p.per_unit;
        p.x += advance * p.per_unit + p.spacing;
        p.prev = i;
        p.prev_tabular = tab;
        return at;
    }

    fn width(p: *const Pen) f32 {
        return if (p.prev == null) 0 else p.x - p.spacing;
    }
};

/// Packs glyph boxes into the atlas in rows, each with a 1-texel clear gutter.
const Pack = struct {
    atlas: []u8,
    max_h: u32,
    x: u32 = 0,
    y: u32 = 0,
    row_h: u32 = 0,

    /// Copies the `w` × `h` coverage at (`x0`, `y0`) of `m` (`m_w` wide) into the atlas and
    /// returns its box in texels, gutter included. Null when it doesn't fit.
    fn put(p: *Pack, m: []const f32, m_w: usize, x0: usize, y0: usize, w: usize, h: usize) ?[4]f32 {
        const bw: u32 = @intCast(w + 2);
        const bh: u32 = @intCast(h + 2);
        var x = p.x;
        var y = p.y;
        var row_h = p.row_h;
        if (x + bw > atlas_w) {
            x = 0;
            y += row_h;
            row_h = 0;
        }
        if (y + bh > p.max_h) return null;
        p.x = x + bw;
        p.y = y;
        p.row_h = @max(row_h, bh);
        for (0..h) |yy| for (0..w) |xx| {
            const cov = @min(m[(y0 + yy) * m_w + x0 + xx], 1);
            p.atlas[(y + 1 + yy) * atlas_w + x + 1 + xx] = @intFromFloat(@round(cov * 255));
        };
        const fx: f32 = @floatFromInt(x);
        const fy: f32 = @floatFromInt(y);
        return .{ fx, fy, fx + @as(f32, @floatFromInt(bw)), fy + @as(f32, @floatFromInt(bh)) };
    }

    fn rows(p: *const Pack) u32 {
        return p.y + p.row_h;
    }
};

/// The box a glyph is rasterised in, from the font's height (zui's glyph cache sizes it alike).
fn glyphBox(f: *const ztext.Font, px: f32, per_unit: f32, advance_px: f32) struct { w: usize, above: usize, below: usize } {
    return .{
        .w = @intFromFloat(std.math.clamp(@ceil(advance_px * 1.6 + px * 0.5) + 5, 4, 1 << 16)),
        .above = @intFromFloat(std.math.clamp(@ceil(f.ascender * per_unit * 1.3) + 2, 2, 1 << 16)),
        .below = @intFromFloat(std.math.clamp(@ceil(-f.descender * per_unit * 1.3) + 2, 2, 1 << 16)),
    };
}

/// Whether a style has ink for `ch` in the atlas: not spaces, and only the clock's characters
/// for the timer.
fn bakes(spec: Spec, ch: u21) bool {
    if (ch == ' ') return false;
    return !spec.digits_only or (ch >= '0' and ch <= '9') or ch == ':';
}

fn codepoint(i: usize) u21 {
    return if (i < ascii_count) @intCast(i + 32) else extras[i - ascii_count];
}

/// Where `ch` is in the set; anything else is "?" (bad UTF-8 arrives as U+FFFD, so it is too).
fn indexOf(ch: u21) usize {
    if (ch >= 32 and ch <= 126) return ch - 32;
    for (extras, 0..) |e, i| if (e == ch) return ascii_count + i;
    return fallback;
}

/// OS/2 sCapHeight (version 2 and later), font units. zui has no cap height.
fn capHeight(data: []const u8) ?f32 {
    const num = std.mem.readInt(u16, data[4..6], .big);
    for (0..num) |i| {
        const rec = 12 + i * 16;
        if (rec + 16 > data.len) return null;
        if (!std.mem.eql(u8, data[rec..][0..4], "OS/2")) continue;
        const off = std.mem.readInt(u32, data[rec + 8 ..][0..4], .big);
        if (off + 90 > data.len) return null;
        const version = std.mem.readInt(u16, data[off..][0..2], .big);
        if (version < 2) return null;
        return @floatFromInt(std.mem.readInt(i16, data[off + 88 ..][0..2], .big));
    }
    return null;
}

const testing = std.testing;
/// Every density Android ships, ldpi to xxxhdpi, plus the user's largest display size on a QHD+
/// phone (640 dpi × 1.3).
const test_dps = [_]f32{ 0.75, 1, 1.5, 2, 2.625, 2.75, 2.8125, 3, 3.5, 3.75, 4, 5.2 };

fn bakeForTest(dp: f32) !*Text {
    const t = try testing.allocator.create(Text);
    errdefer testing.allocator.destroy(t);
    t.* = .{};
    const atlas = try testing.allocator.alloc(u8, atlas_w * atlas_cap_h);
    defer testing.allocator.free(atlas);
    @memset(atlas, 0);
    _ = try t.bake(testing.allocator, dp, atlas);
    return t;
}

test "the atlas holds every glyph and icon at every screen density Android ships" {
    const gpa = testing.allocator;
    const atlas = try gpa.alloc(u8, atlas_w * atlas_cap_h);
    defer gpa.free(atlas);
    @memset(atlas, 0);
    const t = try gpa.create(Text);
    defer gpa.destroy(t);
    for (test_dps) |dp| {
        t.* = .{};
        @memset(atlas, 0);
        const h = try t.bake(gpa, dp, atlas);
        try testing.expect(h > 0 and h <= atlas_cap_h);
        try testing.expectEqual(@as(u32, 0), t.dropped);
        // The timer's digits have ink at every density: a fixed 640 px scratch dropped them at 5.2.
        for ("0123456789:") |ch| try testing.expect(t.baked.get(.timer).glyphs[0][ch - 32].w > 0);
        for (t.icons_baked) |ic| try testing.expect(ic.w > 0);
    }
}

test "a full atlas leaves glyphs out instead of all text" {
    const gpa = testing.allocator;
    const atlas = try gpa.alloc(u8, atlas_w * 600);
    defer gpa.free(atlas);
    @memset(atlas, 0);
    const t = try gpa.create(Text);
    defer gpa.destroy(t);
    t.* = .{};
    const h = try t.bake(gpa, 3, atlas);
    try testing.expect(h <= 600);
    try testing.expect(t.dropped > 0);
    // What was kept is inside the atlas, and the first styles are there.
    for (std.enums.values(Style)) |style| for (t.baked.get(style).glyphs) |phase| for (phase) |g| {
        try testing.expect(g.uv[3] <= 600 and g.uv[2] <= atlas_w);
    };
    try testing.expect(t.baked.get(.title).glyphs[0]['T' - 32].w > 0);
}

/// Strings of the set only (zui measures other characters as themselves; Tempo as "?").
const corpus = [_][]const u8{
    "",                                                                      "Tempo",
    "AVATAR To WA Ty Yo LT",                                                 "0123456789",
    "11:11",                                                                 "00:00 12:34",
    "NOW FOCUSING ON",                                                       "Buy milk, eggs & bread",
    "Hold for options \u{00B7} swipe to finish or delete",                   "\u{201C}Quoted\u{201D} \u{2014} it\u{2019}s 5\u{00B0} \u{00B7} 3\u{00D7}4 \u{2192} done\u{2026}",
    "a \u{2013} b \u{2022} c",                                               "2h 15m, 1,234 min",
    "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~",                                    "Call the dentist about the appointment next Tuesday afternoon",
    "T\u{2026} 7\u{2026} V\u{2026} r\u{2026} y\u{2026} .\u{2026} 1\u{2026}",
};

fn zuiStyle(t: *const Text, style: Style) ztext.Style {
    const b = t.baked.getPtrConst(style);
    return .{ .face = @backingInt(b.face), .size = b.px, .spacing = b.spacing, .tabular = b.tabular };
}

test "widths and glyph positions are zui's, bit for bit" {
    for ([_]f32{ 1, 2.625, 5.2 }) |dp| {
        const t = try bakeForTest(dp);
        defer testing.allocator.destroy(t);
        for (std.enums.values(Style)) |style| for (corpus) |s| {
            const zs = zuiStyle(t, style);
            // zui's spacing also follows the last character; Tempo's tracking goes between them.
            const zui_width = ztext.measure(&t.fonts, zs, s) - (if (s.len > 0) zs.spacing else 0);
            try testing.expectEqual(zui_width, t.width(style, s));
            var zp: ztext.Pen = .init(&t.fonts, zs, s);
            var p = t.pen(style);
            var chars: ztext.layout.Chars = .{ .bytes = s };
            while (chars.next()) |c| {
                const i = indexOf(c.code);
                const z = zp.next().?;
                try testing.expectEqual(z.glyph, t.faces[@backingInt(t.baked.get(style).face)].ids[i]);
                try testing.expectEqual(z.x, p.step(i));
            }
            try testing.expectEqual(@as(?ztext.layout.Placed, null), zp.next());
        };
    }
}

test "fit cuts where zui's fit does, and keeps text and its dots within the room" {
    const t = try bakeForTest(2.625);
    defer testing.allocator.destroy(t);
    var joined: [256]u8 = undefined;
    for (std.enums.values(Style)) |style| for (corpus) |s| {
        const full = t.width(style, s);
        var most: f32 = -1;
        while (most < full + 10) : (most += 0.73) {
            const got = t.fit(style, s, most);
            if (!got.cut) {
                try testing.expectEqualStrings(s, got.text);
                try testing.expectEqual(full, got.width);
            } else if (got.dots) {
                // What is drawn is measured as one run, and fits.
                @memcpy(joined[0..got.text.len], got.text);
                @memcpy(joined[got.text.len..][0..ztext.ellipsis.len], ztext.ellipsis);
                try testing.expectEqual(t.width(style, joined[0 .. got.text.len + ztext.ellipsis.len]), got.width);
                try testing.expect(got.text.len == 0 or got.text[got.text.len - 1] != ' ');
            } else try testing.expectEqualStrings("", got.text);
            try testing.expect(got.width <= most or got.width == 0);
            // With no tracking and no spaces to drop, it is zui's own cut.
            if (t.baked.get(style).spacing == 0 and std.mem.findScalar(u8, s, ' ') == null) {
                const z = ztext.fit(&t.fonts, zuiStyle(t, style), s, most);
                try testing.expectEqualStrings(z.text, got.text);
                try testing.expectEqual(z.dots, got.dots);
                try testing.expectEqual(z.total, got.width);
            }
        }
    };
}

test "Chars reads what zui's Chars reads" {
    const texts = [_][]const u8{ "", "plain ASCII", "Caf\u{00E9} \u{2026}\u{1F600}", "bad \xff\xfe byte, cut \xe2\x80", "\xc0\x80 overlong", "\xed\xa0\x80 surrogate" };
    for (texts) |s| {
        var ours: Chars = .init(s);
        var theirs: ztext.layout.Chars = .{ .bytes = s };
        while (theirs.next()) |want| try testing.expectEqual(want, ours.next().?);
        try testing.expectEqual(@as(?ztext.layout.Char, null), ours.next());
    }
}

test "characters outside the set, and bad UTF-8, measure as the \"?\" they are drawn as" {
    const t = try bakeForTest(2);
    defer testing.allocator.destroy(t);
    const pairs = [_][2][]const u8{
        .{ "Caf\u{00E9}", "Caf?" },
        .{ "\u{65E5}\u{672C} \u{1F600}", "?? ?" },
        .{ "bad \xff byte", "bad ? byte" },
        .{ "cut \xe2\x80", "cut ??" },
    };
    for (std.enums.values(Style)) |style| for (pairs) |pair| {
        try testing.expectEqual(t.width(style, pair[1]), t.width(style, pair[0]));
        try testing.expectEqual(t.width(style, pair[1]), ztext.measure(&t.fonts, zuiStyle(t, style), pair[1]) - zuiStyle(t, style).spacing);
    };
}

test "the timer keeps one width, and its colon stays put, for every mm:ss" {
    for ([_]f32{ 1, 2.625, 5.2 }) |dp| {
        const t = try bakeForTest(dp);
        defer testing.allocator.destroy(t);
        const want = t.width(.timer, "00:00");
        var colon: ?f32 = null;
        for (0..100) |mm| for (0..60) |ss| {
            var buf: [8]u8 = undefined;
            const s = try std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}", .{ mm, ss });
            try testing.expectEqual(want, t.width(.timer, s));
            var p = t.pen(.timer);
            for (s[0..2]) |ch| _ = p.step(indexOf(ch));
            const at = p.step(indexOf(':'));
            if (colon) |c| try testing.expectEqual(c, at) else colon = at;
        };
    }
}

test "a glyph is drawn where its pen puts it, and a cut row ends inside its room" {
    const t = try bakeForTest(2.625);
    defer testing.allocator.destroy(t);
    const batch = try testing.allocator.create(gpu.Batch);
    defer testing.allocator.destroy(batch);
    batch.* = .{};
    const k: Color = .{ 1, 1, 1, 1 };
    for (std.enums.values(Style)) |style| for (corpus) |s| {
        batch.reset();
        try testing.expectEqual(t.width(style, s), t.draw(batch, style, 10.3, 100.6, k, s));
        for ([_]f32{ 0, 5, 40, 120 }) |most| {
            batch.reset();
            const w = t.drawFit(batch, style, 10.3, 100.6, k, s, most);
            try testing.expect(w <= most);
            try testing.expectEqual(t.fit(style, s, most).width, w);
            // Ink may overhang the last advance a little, never by a whole glyph.
            for (batch.items[0..batch.len]) |it| try testing.expect(it.rect[0] <= 10.3 + most + 2);
        }
    };
}

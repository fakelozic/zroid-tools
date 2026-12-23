//! Drawing with EGL and OpenGL ES 3.2: the whole UI is one instanced draw call, or a few when there
//! are shadows. Each instance is a 112-byte box that a shader turns into pixels by its kind: a
//! rounded or continuous-corner rectangle with fill and border; an analytic Gaussian shadow (Evan
//! Wallace's erf integral, no blur passes); a glyph from the R8 text atlas; a dial arc with round
//! caps; a capsule line. Quads are clipped in the vertex shader (nothing outside the clip is ever
//! shaded). The shaders are in shaders.zig.

const std = @import("std");
const c = @import("c");
const log = @import("log.zig");
const color = @import("color.zig");
const Color = color.Color;
const shaders = @import("shaders.zig");
const Blur = @import("blur.zig").Blur;
pub const Room = shaders.Room;

/// `fill` is the flat inside of a big `rect` (see `Batch.pushRect`): its colour, with no edge.
pub const Kind = enum(u8) { rect = 0, shadow = 1, glyph = 2, arc = 3, line = 4, fill = 5 };

const flag_squircle = shaders.flag_squircle;
const flag_fade = shaders.flag_fade;
const flag_gradient = shaders.flag_gradient;
const flag_veil = shaders.flag_veil;

pub const Instance = extern struct {
    /// x, y, w, h in device pixels.
    rect: [4]f32,
    /// Corner radii: top-left, top-right, bottom-right, bottom-left.
    radii: [4]f32,
    /// Premultiplied.
    fill: [4]f32,
    border: [4]f32,
    /// Border width, kind, sigma / half width / text gamma, flags.
    params: [4]f32,
    /// Glyph atlas box, arc (start, end, radius, width), line ends.
    extra: [4]f32,
    /// x0, y0, x1, y1.
    clip: [4]f32,
};

const blur_views = @import("blur.zig").veils;
/// A blurred view of the shapes before `from`, over `area` (x0, y0, x1, y1).
const Veil = struct { from: usize, area: [4]f32, steps: usize };

pub const max_instances = 2048;
/// The instance buffer is a ring of this many frames' parts, each fenced: a frame writes its
/// part straight into the buffer (unsynchronised map) once the GPU is done with it.
const ring_parts = 3;

/// Experiments for measuring (`adb shell setprop debug.tempo.exp N`, then restart): 1 no
/// shadows, 13 no nine-patches, 14 the instance ring mapped per frame. 0 normally.
pub var exp: i32 = 0;
/// `debug.tempo.spin` = 1: redraw every vsync (to measure a still screen) and log the
/// biggest instances.
pub var spin = false;

pub fn readExperiment() void {
    var buf: [92]u8 = undefined;
    const n = c.__system_property_get("debug.tempo.exp", &buf);
    if (n > 0) exp = std.fmt.parseInt(i32, buf[0..@intCast(n)], 10) catch 0;
    if (exp != 0) log.warn("gpu: experiment {d}", .{exp});
    const m = c.__system_property_get("debug.tempo.spin", &buf);
    spin = m > 0 and buf[0] == '1';
    if (spin) log.warn("gpu: redrawing every vsync (debug.tempo.spin)", .{});
}

/// What is drawn this frame: filled by the app, uploaded and drawn in one call.
pub const Batch = struct {
    items: [max_instances]Instance = undefined,
    len: usize = 0,
    clip: [4]f32 = .{ -1e6, -1e6, 1e6, 1e6 },
    /// Instances added now fade near the scroll viewport's ends.
    fade: bool = false,
    /// The Glass look's backdrop, `room_alpha` of it over the clear colour.
    room: ?Room = null,
    room_alpha: f32 = 0,
    /// The blurred views the panes after them show (see `veil`).
    veils: [blur_views]Veil = undefined,
    veil_len: usize = 0,
    /// Multiplies every colour's alpha.
    opacity: f32 = 1,
    /// Scale about a point, then move (for press feedback and sliding sheets).
    sx: f32 = 1,
    px: f32 = 0,
    py: f32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    /// Text gamma (coverage exponent): below 1 thickens dark text on light paper.
    text_gamma: f32 = 1,

    pub fn reset(b: *Batch) void {
        b.len = 0;
        b.clip = .{ -1e6, -1e6, 1e6, 1e6 };
        b.fade = false;
        b.room = null;
        b.veil_len = 0;
        b.opacity = 1;
        b.resetTransform();
    }

    /// Pixels the screen pass shades for instances [from, to), per kind (as the vertex shader
    /// pads and clips them): where the GPU's time goes.
    pub fn shaded(b: *const Batch, from: usize, to: usize) [6]f64 {
        var out: [6]f64 = @splat(0);
        for (b.items[from..@min(to, b.len)]) |it| {
            const kind: usize = @intFromFloat(it.params[1] + 0.5);
            const pad: f32 = if (kind == 1) it.params[2] * 2.5 + 1 else if (kind == 2 or kind == 5) 0 else 1;
            const x0 = @max(it.rect[0] - pad, it.clip[0]);
            const y0 = @max(it.rect[1] - pad, it.clip[1]);
            const x1 = @min(it.rect[0] + it.rect[2] + pad, it.clip[2]);
            const y1 = @min(it.rect[1] + it.rect[3] + pad, it.clip[3]);
            if (x1 > x0 and y1 > y0) out[@min(kind, 5)] += (x1 - x0) * (y1 - y0);
        }
        return out;
    }

    /// Everything drawn so far, blurred: over `area` (x, y, w, h), `alpha` of it, tinted. It
    /// comes in over the pane's first `ramp` pixels. `deep`: blurred past recognition.
    pub fn veil(b: *Batch, area: [4]f32, tint: Color, alpha: f32, ramp: f32, deep: bool) void {
        if (b.veil_len == b.veils.len or alpha < 0.004) return;
        // The blur reaches a little past what is shown.
        const reach = 64;
        b.veils[b.veil_len] = .{
            .from = b.len,
            .area = .{ area[0] - reach, area[1] - reach, area[0] + area[2] + reach, area[1] + area[3] + reach },
            .steps = if (deep) 3 else 2,
        };
        b.veil_len += 1;
        b.push(.{
            .rect = area,
            .radii = @splat(0),
            .fill = color.premul(tint),
            .border = @splat(0),
            .params = .{ ramp, @floatFromInt(@intFromEnum(Kind.fill)), std.math.clamp(alpha, 0, 1), flag_veil },
            .extra = @splat(0),
            .clip = .{ -1e6, -1e6, 1e6, 1e6 },
        });
    }

    /// How many instances, from the first, a veil hides completely on a `w` x `h` screen.
    fn hidden(b: *const Batch, w: f32, h: f32) usize {
        var n: usize = 0;
        for (b.veils[0..b.veil_len]) |v| {
            const it = &b.items[@min(v.from, max_instances - 1)];
            const r = it.rect;
            if (it.params[0] == 0 and it.params[2] >= 0.999 and r[0] <= 0 and r[1] <= 0 and r[2] >= w and r[3] >= h) n = v.from;
        }
        return n;
    }

    pub fn resetTransform(b: *Batch) void {
        b.sx = 1;
        b.px = 0;
        b.py = 0;
        b.dx = 0;
        b.dy = 0;
    }

    pub fn scaleAbout(b: *Batch, s: f32, x: f32, y: f32) void {
        b.sx = s;
        b.px = x;
        b.py = y;
    }

    fn tx(b: *const Batch, x: f32) f32 {
        return (x - b.px) * b.sx + b.px + b.dx;
    }

    fn ty(b: *const Batch, y: f32) f32 {
        return (y - b.py) * b.sx + b.py + b.dy;
    }

    fn mapRect(b: *const Batch, r: [4]f32) [4]f32 {
        return .{ b.tx(r[0]), b.ty(r[1]), r[2] * b.sx, r[3] * b.sx };
    }

    fn col(b: *const Batch, k: Color) [4]f32 {
        return color.premul(color.alpha(k, b.opacity));
    }

    fn push(b: *Batch, inst: Instance) void {
        if (b.len == max_instances) return;
        b.items[b.len] = inst;
        b.len += 1;
    }

    /// Pushes a `rect` instance. A big one is drawn as a nine-patch: its flat cross (`fill`:
    /// every pixel fully inside the shape and off its border, so no distance maths) and,
    /// with the maths, only the four corner squares and the thin strips along the straight edges. Past a corner's reach (1.53 r for continuous
    /// corners) the edge is exactly straight, so the split is exact. Cards are mostly cross.
    fn pushRect(b: *Batch, inst: Instance) void {
        const r = inst.rect;
        const hs_min = @min(r[2], r[3]) / 2;
        const rmax = @max(@max(inst.radii[0], inst.radii[1]), @max(inst.radii[2], inst.radii[3]));
        const reach = @min(rmax * 1.5287, hs_min) + 1;
        const edge = inst.params[0] + 2;
        // A hollow box (a border, no fill): its middle shades nothing, so only the edge pieces
        // are drawn.
        const hollow = inst.fill[3] < 0.5 / 255.0;
        const x0 = r[0];
        const y0 = r[1];
        const x1 = r[0] + r[2];
        const y1 = r[1] + r[3];
        if (exp != 13 and @abs(r[2] - r[3]) < 1 and rmax >= hs_min - 0.5 and hs_min > 48) {
            // A disc: a flat inner disc and the ring around it, in slabs.
            const c0 = .{ x0 + r[2] / 2, y0 + r[3] / 2 };
            var fill = inst;
            fill.params[1] = @floatFromInt(@intFromEnum(Kind.fill));
            return b.slabs(inst, c0, hs_min + 2, c0, hs_min - edge, if (hollow) null else fill);
        }
        const cross_area = (r[2] - 2 * reach) * (r[3] - 2 * edge) + 2 * (reach - edge) * (r[3] - 2 * reach);
        if (exp == 13 or r[2] - 2 * reach < 16 or r[3] - 2 * reach < 0 or cross_area < 12000 or b.len + 11 > max_instances)
            return b.push(inst);
        // Columns and rows of the nine-patch: outer (shader pad), edge strip, corner reach.
        const xs = [6]f32{ x0 - 2, x0 + edge, x0 + reach, x1 - reach, x1 - edge, x1 + 2 };
        const ys = [6]f32{ y0 - 2, y0 + edge, y0 + reach, y1 - reach, y1 - edge, y1 + 2 };
        var fill = inst;
        fill.params[1] = @floatFromInt(@intFromEnum(Kind.fill));
        const fills = [3][4]f32{
            .{ xs[2], ys[1], xs[3], ys[4] },
            .{ xs[1], ys[2], xs[2], ys[3] },
            .{ xs[3], ys[2], xs[4], ys[3] },
        };
        if (!hollow) for (fills) |f| b.pushClipped(fill, f);
        const edges = [8][4]f32{
            .{ xs[0], ys[0], xs[2], ys[2] }, // corners
            .{ xs[3], ys[0], xs[5], ys[2] },
            .{ xs[0], ys[3], xs[2], ys[5] },
            .{ xs[3], ys[3], xs[5], ys[5] },
            .{ xs[2], ys[0], xs[3], ys[1] }, // top, bottom, left, right strips
            .{ xs[2], ys[4], xs[3], ys[5] },
            .{ xs[0], ys[2], xs[1], ys[3] },
            .{ xs[4], ys[2], xs[5], ys[3] },
        };
        for (edges) |e| b.pushClipped(inst, e);
    }

    /// Draws `inst` only over the ring between the circle (`co`, `ro`) and the hole (`ci`, `ri`)
    /// in device pixels, as horizontal slabs: each slab's widest chord of the outer circle less
    /// the narrowest chord of the hole. With `fill`, the hole is drawn by it (same chords, so
    /// the two tile exactly). The hole must lie inside the outer circle.
    fn slabs(b: *Batch, inst: Instance, co: [2]f32, ro: f32, ci: [2]f32, ri: f32, fill: ?Instance) void {
        const n: usize = @intFromFloat(std.math.clamp(@ceil(2 * ro / 26), 4, 48));
        if (b.len + 3 * n > max_instances) return b.push(inst);
        const top = co[1] - ro;
        const step = 2 * ro / @as(f32, @floatFromInt(n));
        // Edges first, then the fill: the same program runs on, so few draw calls.
        for (0..2) |pass| for (0..n) |i| {
            const ya = top + step * @as(f32, @floatFromInt(i));
            const yb = ya + step;
            // The outer circle's widest chord within the slab.
            const oa = ya - co[1];
            const ob = yb - co[1];
            const onear = if (oa < 0 and ob > 0) 0 else @min(@abs(oa), @abs(ob));
            const xo = @sqrt(@max(ro * ro - onear * onear, 0));
            // The hole's narrowest chord within the slab (none when the slab leaves the hole).
            const ia = ya - ci[1];
            const ib = yb - ci[1];
            const ifar = @max(@abs(ia), @abs(ib));
            const xi = if (ri > ifar) @sqrt(ri * ri - ifar * ifar) else 0;
            if (xi > 1) {
                const l = @max(ci[0] - xi, co[0] - xo);
                const r = @min(ci[0] + xi, co[0] + xo);
                if (pass == 0) {
                    b.pushClipped(inst, .{ co[0] - xo, ya, l, yb });
                    b.pushClipped(inst, .{ r, ya, co[0] + xo, yb });
                } else if (fill) |f| b.pushClipped(f, .{ l, ya, r, yb });
            } else if (pass == 0) b.pushClipped(inst, .{ co[0] - xo, ya, co[0] + xo, yb });
        };
    }

    /// `inst` with its clip narrowed to `area` (nothing when that leaves nothing).
    fn pushClipped(b: *Batch, inst: Instance, area: [4]f32) void {
        var e = inst;
        const cl = inst.clip;
        e.clip = .{ @max(area[0], cl[0]), @max(area[1], cl[1]), @min(area[2], cl[2]), @min(area[3], cl[3]) };
        if (e.clip[2] <= e.clip[0] or e.clip[3] <= e.clip[1]) return;
        b.push(e);
    }

    fn flags(b: *const Batch, extra: f32) f32 {
        return extra + (if (b.fade) flag_fade else 0);
    }

    /// A rounded rectangle; `squircle` gives Apple-style continuous corners.
    pub fn rect(b: *Batch, r: [4]f32, radius: f32, fill: Color, squircle: bool) void {
        b.box(r, @splat(radius), fill, .{ 0, 0, 0, 0 }, 0, squircle);
    }

    pub fn box(b: *Batch, r: [4]f32, radii: [4]f32, fill: Color, border: Color, border_w: f32, squircle: bool) void {
        b.pushRect(.{
            .rect = b.mapRect(r),
            .radii = .{ radii[0] * b.sx, radii[1] * b.sx, radii[2] * b.sx, radii[3] * b.sx },
            .fill = b.col(fill),
            .border = b.col(border),
            .params = .{ border_w * b.sx, @floatFromInt(@intFromEnum(Kind.rect)), 0, b.flags(if (squircle) flag_squircle else 0) },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// A rounded box from colour `k` at its left edge to `k2` at its right.
    pub fn gradient(b: *Batch, r: [4]f32, radius: f32, k: Color, k2: Color) void {
        b.pushRect(.{
            .rect = b.mapRect(r),
            .radii = @splat(radius * b.sx),
            .fill = b.col(k),
            .border = b.col(k2),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.rect)), 0, b.flags(flag_squircle + flag_gradient) },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// The soft shadow a box `r` with corner `radius` casts, blurred by `sigma` pixels.
    pub fn shadow(b: *Batch, r: [4]f32, radius: f32, sigma: f32, k: Color) void {
        if (exp == 1) return;
        b.push(.{
            .rect = b.mapRect(r),
            .radii = @splat(radius * b.sx),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.shadow)), sigma * b.sx, b.flags(0) },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// The shadow of an opaque shape `cover` (corner `cover_radius`) that will be drawn on top
    /// of it: only the bands around it are rasterised, never the interior it hides (band
    /// splitting, as rune does). Falls back to the whole shadow while things are translucent.
    pub fn shadowUnder(b: *Batch, r: [4]f32, radius: f32, sigma: f32, k: Color, cover: [4]f32, cover_radius: f32) void {
        if (b.opacity < 0.99) return b.shadow(r, radius, sigma, k);
        if (exp == 1) return;
        // A round shadow under a round cover: slabs of the ring between them.
        if (@abs(cover[2] - cover[3]) < 1 and cover_radius >= cover[2] / 2 - 0.5 and @abs(r[2] - r[3]) < 1 and radius >= r[2] / 2 - 0.5 and cover_radius * b.sx > 40) {
            b.shadow(r, radius, sigma, k);
            if (b.len == 0) return;
            const inst = b.items[b.len - 1];
            b.len -= 1;
            const pad = sigma * b.sx * 2.5 + 1;
            b.slabs(inst, .{ b.tx(r[0] + r[2] / 2), b.ty(r[1] + r[3] / 2) }, radius * b.sx + pad, .{ b.tx(cover[0] + cover[2] / 2), b.ty(cover[1] + cover[3] / 2) }, cover_radius * b.sx - 1, null);
            return;
        }
        // The largest box inside a rounded (or continuous) corner of radius r: in by ~0.36 r.
        const inset = cover_radius * 0.36 + 1;
        const hid = b.mapRect(.{ cover[0] + inset, cover[1] + inset, cover[2] - 2 * inset, cover[3] - 2 * inset });
        if (hid[2] <= 0 or hid[3] <= 0) return b.shadow(r, radius, sigma, k);
        const m = b.mapRect(r);
        const pad = sigma * b.sx * 2.5 + 1;
        const o: [4]f32 = .{ m[0] - pad, m[1] - pad, m[0] + m[2] + pad, m[1] + m[3] + pad };
        const h: [4]f32 = .{ hid[0], hid[1], hid[0] + hid[2], hid[1] + hid[3] };
        const bands = [4][4]f32{
            .{ o[0], o[1], o[2], h[1] },
            .{ o[0], h[3], o[2], o[3] },
            .{ o[0], h[1], h[0], h[3] },
            .{ h[2], h[1], o[2], h[3] },
        };
        const saved = b.clip;
        for (bands) |band| {
            const cl: [4]f32 = .{ @max(band[0], saved[0]), @max(band[1], saved[1]), @min(band[2], saved[2]), @min(band[3], saved[3]) };
            if (cl[2] <= cl[0] or cl[3] <= cl[1]) continue;
            b.clip = cl;
            b.shadow(r, radius, sigma, k);
        }
        b.clip = saved;
    }

    /// A glyph: atlas box `uv` (texels) drawn at `r`, snapped to whole pixels at scale 1 so
    /// fractional scroll or tab-slide offsets never smear atlas texels across pixels.
    pub fn glyph(b: *Batch, r: [4]f32, uv: [4]f32, k: Color) void {
        b.push(.{
            .rect = shaders.snapGlyphRect(b.mapRect(r), b.sx),
            .radii = @splat(0),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.glyph)), b.text_gamma, b.flags(0) },
            .extra = uv,
            .clip = b.clip,
        });
    }

    /// An arc around (`cx`, `cy`) of `radius` (its centre line), `width` wide, from `a0` to `a1`
    /// radians clockwise from twelve o'clock, with round ends, and from colour `k` to `k2`.
    pub fn arc(b: *Batch, cx: f32, cy: f32, radius: f32, width: f32, a0: f32, a1: f32, k: Color, k2: Color) void {
        const reach = radius + width / 2 + 1;
        b.arcOne(cx, cy, radius, width, a0, a1, k, k2, reach);
        // A big ring's quad is mostly its empty middle and corners: shade only slabs that
        // hold the ring itself.
        const hole = radius - width / 2 - 1;
        if (hole * b.sx > 40 and b.len > 0) {
            const inst = b.items[b.len - 1];
            b.len -= 1;
            const c0 = .{ b.tx(cx), b.ty(cy) };
            b.slabs(inst, c0, reach * b.sx + 1, c0, hole * b.sx, null);
        }
    }

    fn arcOne(b: *Batch, cx: f32, cy: f32, radius: f32, width: f32, a0: f32, a1: f32, k: Color, k2: Color, reach: f32) void {
        b.push(.{
            .rect = b.mapRect(.{ cx - reach, cy - reach, reach * 2, reach * 2 }),
            .radii = @splat(0),
            .fill = b.col(k),
            .border = b.col(k2),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.arc)), 0, b.flags(if (std.meta.eql(k, k2)) 0 else flag_gradient) },
            .extra = .{ a0, a1, radius * b.sx, width * b.sx },
            .clip = b.clip,
        });
    }

    /// A line from (x0, y0) to (x1, y1), `width` wide, with round ends.
    /// Axis-aligned strokes at scale 1 snap to crisp pixel centers/widths so small icons stay sharp.
    pub fn line(b: *Batch, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, k: Color) void {
        var ax0 = b.tx(x0);
        var ay0 = b.ty(y0);
        var ax1 = b.tx(x1);
        var ay1 = b.ty(y1);
        var w = width * b.sx;
        if (b.sx == 1) {
            const horiz = @abs(ay0 - ay1) < 0.01;
            const vert = @abs(ax0 - ax1) < 0.01;
            if (horiz or vert) {
                w = @max(1.0, @round(w));
                const odd = @mod(@as(i32, @intFromFloat(w)), 2) != 0;
                const half: f32 = if (odd) 0.5 else 0.0;
                if (horiz) {
                    const sy = @round(ay0 - half) + half;
                    ay0 = sy;
                    ay1 = sy;
                }
                if (vert) {
                    const sx = @round(ax0 - half) + half;
                    ax0 = sx;
                    ax1 = sx;
                }
            }
        }
        const hw = w / 2;
        const lo_x = @min(ax0, ax1) - hw - 1;
        const lo_y = @min(ay0, ay1) - hw - 1;
        b.push(.{
            .rect = .{ lo_x, lo_y, @abs(ax1 - ax0) + w + 2, @abs(ay1 - ay0) + w + 2 },
            .radii = @splat(0),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.line)), hw, b.flags(0) },
            .extra = .{ ax0, ay0, ax1, ay1 },
            .clip = b.clip,
        });
    }

};

const TIME_ELAPSED = 0x88BF;
const MAP_PERSISTENT = 0x0040;
const MAP_COHERENT = 0x0080;
const GPU_DISJOINT = 0x8FBB;
const queries = 4;

pub const Gpu = struct {
    display: c.EGLDisplay = null,
    config: c.EGLConfig = null,
    context: c.EGLContext = null,
    surface: c.EGLSurface = null,
    width: f32 = 0,
    height: f32 = 0,

    prog: c.GLuint = 0,
    vao: c.GLuint = 0,
    quad_vbo: c.GLuint = 0,
    inst_vbo: c.GLuint = 0,
    u_screen: c.GLint = 0,
    u_fade: c.GLint = 0,
    u_atlas: c.GLint = 0,
    u_bg_luma: c.GLint = 0,
    u_fc: c.GLint = 0,
    u_veil: c.GLint = 0,
    blur: Blur = .{},
    /// Veils made anew by the last frame.
    veils_made: u32 = 0,
    atlas: c.GLuint = 0,
    atlas_w: u32 = 0,
    atlas_h: u32 = 0,

    /// The lean shadow-only program and its uniforms (see `shaders.shadow_fs`).
    sh_prog: c.GLuint = 0,
    sh_screen: c.GLint = 0,
    sh_fade: c.GLint = 0,
    sh_fc: c.GLint = 0,
    /// Submission time split since the last report: timer read, upload, draw, swap.
    t_sum: [4]u64 = @splat(0),
    ring_i: usize = 0,
    fences: [ring_parts]c.GLsync = @splat(null),
    /// The instance ring mapped once for good (EXT_buffer_storage), when the driver has it:
    /// a frame's upload is then a plain copy, with no map, unmap or driver-side copy.
    mapped: ?[*]u8 = null,
    /// When each frame was ready (EGL_ANDROID_get_frame_timestamps); preferred over the timer.
    stamps: ?Stamps = null,
    /// Frames whose ready time arrived at the start of this frame's render, oldest first.
    done: [Stamps.depth]Stamps.Done = undefined,
    done_len: usize = 0,
    /// GPU time per frame, through EXT_disjoint_timer_query when the driver has it and there
    /// are no frame timestamps.
    timer: bool = false,
    query: [queries]c.GLuint = @splat(0),
    query_used: [queries]bool = @splat(false),
    query_next: usize = 0,
    /// The last GPU time read back, in nanoseconds (0 until one arrives): from `stamps`, when the
    /// GPU finished the frame counted from the frame's start; from the timer, the GPU's own time.
    gpu_ns: u64 = 0,
    gpu_fresh: bool = false,
    draw_calls: u32 = 0,
    wait_ns: u64 = 0,

    pub fn ready(g: *const Gpu) bool {
        return g.surface != null;
    }

    /// GL_MAX_TEXTURE_SIZE of the current context (at least 2048 on any GLES 3 GPU).
    pub fn maxTextureSize(g: *const Gpu) u32 {
        _ = g;
        var n: c.GLint = 0;
        c.glGetIntegerv(c.GL_MAX_TEXTURE_SIZE, &n);
        return @intCast(@max(n, 2048));
    }

    pub fn attach(g: *Gpu, window: *c.ANativeWindow) !void {
        if (g.display == null) try g.start();
        g.surface = c.eglCreateWindowSurface(g.display, g.config, window, null);
        if (g.surface == null) return error.Surface;
        if (c.eglMakeCurrent(g.display, g.surface, g.surface, g.context) == 0) return error.MakeCurrent;
        _ = c.eglSwapInterval(g.display, 1);
        g.stamps = Stamps.init(g.display, g.surface);
        if (g.prog == 0) try g.build();
        var w: c.EGLint = 0;
        var h: c.EGLint = 0;
        _ = c.eglQuerySurface(g.display, g.surface, c.EGL_WIDTH, &w);
        _ = c.eglQuerySurface(g.display, g.surface, c.EGL_HEIGHT, &h);
        g.width = @floatFromInt(w);
        g.height = @floatFromInt(h);
    }

    pub fn detach(g: *Gpu) void {
        if (g.surface == null) return;
        _ = c.eglMakeCurrent(g.display, null, null, null);
        _ = c.eglDestroySurface(g.display, g.surface);
        g.surface = null;
        g.stamps = null;
    }

    /// Full teardown on activity destroy: releases GL objects, EGL context, and display.
    pub fn deinit(g: *Gpu) void {
        if (g.display == null) return;
        if (g.context != null) {
            if (g.surface != null) {
                _ = c.eglMakeCurrent(g.display, g.surface, g.surface, g.context);
            } else {
                _ = c.eglMakeCurrent(g.display, null, null, g.context);
            }
            if (g.timer) c.glDeleteQueries(queries, &g.query);
            if (g.atlas != 0) c.glDeleteTextures(1, &g.atlas);
            if (g.inst_vbo != 0) {
                if (g.mapped != null) {
                    c.glBindBuffer(c.GL_ARRAY_BUFFER, g.inst_vbo);
                    _ = c.glUnmapBuffer(c.GL_ARRAY_BUFFER);
                    g.mapped = null;
                }
                c.glDeleteBuffers(1, &g.inst_vbo);
            }
            for (&g.fences) |*f| if (f.*) |sync| {
                c.glDeleteSync(sync);
                f.* = null;
            };
            if (g.quad_vbo != 0) c.glDeleteBuffers(1, &g.quad_vbo);
            if (g.vao != 0) c.glDeleteVertexArrays(1, &g.vao);
            if (g.prog != 0) c.glDeleteProgram(g.prog);
            g.blur.deinit();
            if (g.sh_prog != 0) c.glDeleteProgram(g.sh_prog);
            g.prog = 0;
            g.sh_prog = 0;
            g.vao = 0;
            g.quad_vbo = 0;
            g.inst_vbo = 0;
            g.atlas = 0;
            g.query = @splat(0);
            g.query_used = @splat(false);
            g.timer = false;
        }
        _ = c.eglMakeCurrent(g.display, null, null, null);
        if (g.surface != null) {
            _ = c.eglDestroySurface(g.display, g.surface);
            g.surface = null;
        }
        if (g.context != null) {
            _ = c.eglDestroyContext(g.display, g.context);
            g.context = null;
        }
        _ = c.eglTerminate(g.display);
        g.display = null;
    }

    fn start(g: *Gpu) !void {
        g.display = c.eglGetDisplay(null);
        if (g.display == null or c.eglInitialize(g.display, null, null) == 0) return error.Egl;
        const attribs = [_]c.EGLint{
            c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_ES3_BIT_KHR,
            c.EGL_SURFACE_TYPE,    c.EGL_WINDOW_BIT,
            c.EGL_RED_SIZE,        8,
            c.EGL_GREEN_SIZE,      8,
            c.EGL_BLUE_SIZE,       8,
            c.EGL_ALPHA_SIZE,      0,
            c.EGL_DEPTH_SIZE,      0,
            c.EGL_NONE,
        };
        var n: c.EGLint = 0;
        if (c.eglChooseConfig(g.display, &attribs, &g.config, 1, &n) == 0 or n == 0) return error.Egl;
        const context_attribs = [_]c.EGLint{ c.EGL_CONTEXT_MAJOR_VERSION, 3, c.EGL_CONTEXT_MINOR_VERSION, 2, c.EGL_NONE };
        g.context = c.eglCreateContext(g.display, g.config, null, &context_attribs);
        if (g.context == null) return error.Egl;
    }

    fn build(g: *Gpu) !void {
        readExperiment();
        g.prog = try program(shaders.vertex_src, shaders.fragment_src);
        g.u_screen = c.glGetUniformLocation(g.prog, "u_screen");
        g.u_fade = c.glGetUniformLocation(g.prog, "u_fade");
        g.u_atlas = c.glGetUniformLocation(g.prog, "u_atlas");
        g.u_fc = c.glGetUniformLocation(g.prog, "u_fc");
        g.u_veil = c.glGetUniformLocation(g.prog, "u_veil");
        g.u_bg_luma = c.glGetUniformLocation(g.prog, "u_bg_luma");
        g.sh_prog = try program(shaders.vertex_src, shaders.shadow_fs);
        g.sh_screen = c.glGetUniformLocation(g.sh_prog, "u_screen");
        g.sh_fade = c.glGetUniformLocation(g.sh_prog, "u_fade");
        g.sh_fc = c.glGetUniformLocation(g.sh_prog, "u_fc");
        try g.blur.build(program);

        c.glGenVertexArrays(1, &g.vao);
        c.glBindVertexArray(g.vao);
        const quad = [_]f32{ 0, 0, 1, 0, 0, 1, 1, 1 };
        c.glGenBuffers(1, &g.quad_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, g.quad_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(quad)), &quad, c.GL_STATIC_DRAW);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, null);

        c.glGenBuffers(1, &g.inst_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, g.inst_vbo);
        const ring_bytes = @sizeOf(Instance) * max_instances * ring_parts;
        g.mapped = null;
        const storage: c.PFNGLBUFFERSTORAGEEXTPROC = @ptrCast(c.eglGetProcAddress("glBufferStorageEXT"));
        if (storage != null and exp != 14) {
            const flags = c.GL_MAP_WRITE_BIT | MAP_PERSISTENT | MAP_COHERENT;
            storage.?(c.GL_ARRAY_BUFFER, ring_bytes, null, flags);
            if (c.glMapBufferRange(c.GL_ARRAY_BUFFER, 0, ring_bytes, flags)) |p| g.mapped = @ptrCast(p);
        }
        if (g.mapped == null) c.glBufferData(c.GL_ARRAY_BUFFER, ring_bytes, null, c.GL_DYNAMIC_DRAW);
        log.info("gpu: instance ring {d} KiB, {s}", .{ ring_bytes / 1024, if (g.mapped != null) "persistently mapped" else "mapped per frame" });
        // The instance attributes share binding 1 (GLES 3.1 separate attribute format), so a
        // draw of a slice moves all seven with one glBindVertexBuffer.
        for (0..7) |i| {
            const loc: c.GLuint = @intCast(i + 1);
            c.glEnableVertexAttribArray(loc);
            c.glVertexAttribFormat(loc, 4, c.GL_FLOAT, c.GL_FALSE, @intCast(i * 16));
            c.glVertexAttribBinding(loc, 1);
        }
        c.glVertexBindingDivisor(1, 1);
        c.glBindVertexBuffer(1, g.inst_vbo, 0, @sizeOf(Instance));

        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glDisable(c.GL_DEPTH_TEST);
        c.glDisable(c.GL_DITHER);

        const ext_raw = c.glGetString(c.GL_EXTENSIONS);
        const ext: [*:0]const u8 = if (ext_raw != null) @ptrCast(ext_raw) else "";
        g.timer = std.mem.indexOf(u8, std.mem.span(ext), "GL_EXT_disjoint_timer_query") != null;
        if (g.timer) c.glGenQueries(queries, &g.query);
        const r_raw = c.glGetString(c.GL_RENDERER);
        const v_raw = c.glGetString(c.GL_VERSION);
        const renderer: [*:0]const u8 = if (r_raw != null) @ptrCast(r_raw) else "?";
        const version: [*:0]const u8 = if (v_raw != null) @ptrCast(v_raw) else "?";
        log.info("gpu: {s}, {s}, GPU timer {s}", .{ renderer, version, if (g.timer) "on" else "unavailable" });
    }

    /// The text atlas: one R8 texture, `w` × `h`.
    pub fn uploadAtlas(g: *Gpu, pixels: []const u8, w: u32, h: u32) void {
        if (g.atlas == 0) c.glGenTextures(1, &g.atlas);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, g.atlas);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_R8, @intCast(w), @intCast(h), 0, c.GL_RED, c.GL_UNSIGNED_BYTE, pixels.ptr);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        g.atlas_w = w;
        g.atlas_h = h;
    }

    fn bindInstSlice(g: *Gpu, first: usize) void {
        c.glBindVertexArray(g.vao);
        c.glBindVertexBuffer(1, g.inst_vbo, @intCast((g.ring_i * max_instances + first) * @sizeOf(Instance)), @sizeOf(Instance));
    }

    fn bindUniforms(g: *Gpu, fade: [4]f32, bg_luma: f32, fc: f32) void {
        c.glUseProgram(g.sh_prog);
        // The vertex stage's u_screen too: it is the same shader, linked twice.
        c.glUniform2f(g.sh_screen, g.width, g.height);
        c.glUniform4f(g.sh_fade, fade[0], fade[1], fade[2], fade[3]);
        c.glUniform1f(g.sh_fc, fc);
        c.glUseProgram(g.prog);
        c.glUniform1f(g.u_fc, fc);
        c.glUniform1i(g.u_veil, 1);
        c.glUniform2f(g.u_screen, g.width, g.height);
        c.glUniform4f(g.u_fade, fade[0], fade[1], fade[2], fade[3]);
        c.glUniform1f(g.u_bg_luma, bg_luma);
        c.glUniform1i(g.u_atlas, 0);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, g.atlas);
    }

    fn programFor(g: *const Gpu, it: *const Instance) c.GLuint {
        return if (it.params[1] == @as(f32, @floatFromInt(@intFromEnum(Kind.shadow)))) g.sh_prog else g.prog;
    }

    /// Draws instances [`from`, `to`) in order, switching to the shadow program for each run of
    /// shadows (painter's order is kept: runs are drawn one after another), and to the next veil
    /// where one begins. Returns the draw calls made.
    fn drawItems(g: *Gpu, batch: *const Batch, from: usize, to: usize) u32 {
        const items = batch.items[0..to];
        var calls: u32 = 0;
        var i = from;
        var bound: c.GLuint = g.prog;
        var next_veil: usize = 0;
        while (i < to) {
            const p = g.programFor(&items[i]);
            while (next_veil < batch.veil_len and batch.veils[next_veil].from <= i) : (next_veil += 1) g.blur.bind(next_veil);
            const until = if (next_veil < batch.veil_len) @min(batch.veils[next_veil].from, to) else to;
            var j = i + 1;
            while (j < until and g.programFor(&items[j]) == p) j += 1;
            if (p != bound) c.glUseProgram(p);
            bound = p;
            g.bindInstSlice(i);
            c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, 4, @intCast(j - i));
            calls += 1;
            i = j;
        }
        return calls;
    }

    /// Makes veil `k` if anything it shows has changed since it was last made.
    fn makeVeil(g: *Gpu, batch: *const Batch, k: usize, clear: Color, fade: [4]f32, luma: f32) void {
        const v = &batch.veils[k];
        var hash = std.hash.Wyhash.init(k);
        hash.update(std.mem.asBytes(&.{ v.area, clear, fade, [4]f32{ batch.room_alpha, g.width, g.height, @floatFromInt(v.steps) } }));
        if (batch.room) |*r| hash.update(std.mem.asBytes(r));
        if (k > 0) hash.update(std.mem.asBytes(&g.blur.made[k - 1]));
        for (batch.items[0..v.from]) |*it| {
            const box = shadedBox(it);
            if (box[0] < v.area[2] and box[2] > v.area[0] and box[1] < v.area[3] and box[3] > v.area[1] and box[0] < box[2] and box[1] < box[3])
                hash.update(std.mem.asBytes(it));
        }
        const now = hash.final() | 1;
        if (g.blur.made[k] == now) return;
        g.blur.begin(@intFromFloat(g.width), @intFromFloat(g.height), v.area);
        g.blur.made[k] = now;
        g.background(batch, clear);
        g.bindUniforms(fade, luma, 4);
        g.draw_calls += g.drawItems(batch, 0, v.from);
        g.blur.finish(k, v.area, v.steps);
        g.veils_made += 1;
    }

    fn background(g: *Gpu, batch: *const Batch, clear: Color) void {
        c.glClearColor(clear[0], clear[1], clear[2], 1);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        if (batch.room != null) g.blur.drawRoom(batch.room_alpha);
    }

    /// The box (x0, y0, x1, y1) shaded for an instance, as the vertex shader pads and clips it.
    fn shadedBox(it: *const Instance) [4]f32 {
        const kind: u8 = @intFromFloat(it.params[1] + 0.5);
        const pad: f32 = if (kind == 1) it.params[2] * 2.5 + 1 else if (kind == 2 or kind == 5) 0 else 1;
        return .{
            @max(it.rect[0] - pad, it.clip[0]),
            @max(it.rect[1] - pad, it.clip[1]),
            @min(it.rect[0] + it.rect[2] + pad, it.clip[2]),
            @min(it.rect[1] + it.rect[3] + pad, it.clip[3]),
        };
    }

    /// Draws the batch: first the veils that need it, small and off screen, then the screen, in one
    /// pass. `g.wait_ns` is how long the window took to hand over a buffer.
    pub fn render(g: *Gpu, batch: *const Batch, clear: Color, fade: [4]f32) void {
        const t0 = log.now();
        g.readTimer();
        const t1 = log.now();
        const timing = g.timer and g.stamps == null and !g.query_used[g.query_next];
        if (timing) c.glBeginQuery(TIME_ELAPSED, g.query[g.query_next]);

        // Upload the frame's instances once, into the ring part the GPU finished with.
        c.glBindVertexArray(g.vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, g.inst_vbo);
        g.ring_i = (g.ring_i + 1) % ring_parts;
        if (g.fences[g.ring_i]) |sync| {
            // Three frames back: done long ago, unless the GPU is far behind.
            _ = c.glClientWaitSync(sync, 0, 100 * std.time.ns_per_ms);
            c.glDeleteSync(sync);
            g.fences[g.ring_i] = null;
        }
        const bytes = @sizeOf(Instance) * batch.len;
        const part: c.GLintptr = @intCast(g.ring_i * max_instances * @sizeOf(Instance));
        if (g.mapped) |m| {
            const at: usize = @intCast(part);
            @memcpy(m[at..][0..bytes], std.mem.sliceAsBytes(batch.items[0..batch.len]));
        } else if (bytes > 0) {
            const access = c.GL_MAP_WRITE_BIT | c.GL_MAP_INVALIDATE_RANGE_BIT | c.GL_MAP_UNSYNCHRONIZED_BIT;
            if (c.glMapBufferRange(c.GL_ARRAY_BUFFER, part, @intCast(bytes), access)) |p| {
                @memcpy(@as([*]u8, @ptrCast(p))[0..bytes], std.mem.sliceAsBytes(batch.items[0..batch.len]));
                _ = c.glUnmapBuffer(c.GL_ARRAY_BUFFER);
            } else c.glBufferSubData(c.GL_ARRAY_BUFFER, part, @intCast(bytes), &batch.items);
        }
        const t2 = log.now();

        g.draw_calls = 0;
        g.veils_made = 0;
        const luma = 0.2126 * clear[0] + 0.7152 * clear[1] + 0.0722 * clear[2];
        const w: i32 = @intFromFloat(g.width);
        const h: i32 = @intFromFloat(g.height);
        if (batch.room) |*r| g.blur.light_room(r, w, h);
        for (0..batch.veil_len) |k| g.makeVeil(batch, k, clear, fade, luma);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        c.glViewport(0, 0, w, h);
        const t_wait = log.now();
        // Under a veil that hides the whole screen nothing needs drawing.
        const first = batch.hidden(g.width, g.height);
        if (first == 0) g.background(batch, clear) else {
            c.glClearColor(clear[0], clear[1], clear[2], 1);
            c.glClear(c.GL_COLOR_BUFFER_BIT);
        }
        g.bindUniforms(fade, luma, 1);
        g.draw_calls += g.drawItems(batch, first, batch.len);
        g.wait_ns = log.now() - t_wait;
        if (g.fences[g.ring_i]) |old| c.glDeleteSync(old);
        g.fences[g.ring_i] = c.glFenceSync(c.GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
        const t3 = log.now();
        g.t_sum[0] += t1 - t0;
        g.t_sum[1] += t2 - t1;
        g.t_sum[2] += t3 - t2;

        if (timing) {
            c.glEndQuery(TIME_ELAPSED);
            g.query_used[g.query_next] = true;
            g.query_next = (g.query_next + 1) % queries;
        }
    }

    /// Shows the frame. `began`: when the frame's work began, for its ready time.
    pub fn present(g: *Gpu, began: u64) void {
        const t = log.now();
        if (g.stamps) |*st| st.next(g.display, g.surface, began);
        _ = c.eglSwapBuffers(g.display, g.surface);
        const end = log.now();
        g.t_sum[3] += end - t;
        if (g.stamps) |*st| st.cost(end - began);
    }

    /// Collects finished GPU timings (a few frames behind, never waiting).
    fn readTimer(g: *Gpu) void {
        g.done_len = 0;
        if (g.stamps) |*st| {
            g.done_len = st.collect(g.display, g.surface, &g.done);
            if (g.done_len > 0) {
                g.gpu_ns = g.done[g.done_len - 1].ready_ns;
                g.gpu_fresh = true;
            }
            return;
        }
        if (!g.timer) return;
        var disjoint: c.GLint = 0;
        c.glGetIntegerv(GPU_DISJOINT, &disjoint);
        for (0..queries) |k| {
            const i = (g.query_next + k) % queries;
            if (!g.query_used[i]) continue;
            var available: c.GLuint = 0;
            c.glGetQueryObjectuiv(g.query[i], c.GL_QUERY_RESULT_AVAILABLE, &available);
            if (available == 0) continue;
            var ns: c.GLuint = 0;
            c.glGetQueryObjectuiv(g.query[i], c.GL_QUERY_RESULT, &ns);
            g.query_used[i] = false;
            if (disjoint == 0) {
                g.gpu_ns = ns;
                g.gpu_fresh = true;
            }
        }
    }

    pub fn glErrors(g: *Gpu) u32 {
        _ = g;
        var n: u32 = 0;
        while (c.glGetError() != c.GL_NO_ERROR) : (n += 1) if (n > 16) break;
        return n;
    }
};

fn compile(kind: c.GLenum, src: [*:0]const u8) !c.GLuint {
    const s = c.glCreateShader(kind);
    const srcs = [_][*c]const u8{src};
    c.glShaderSource(s, 1, &srcs, null);
    c.glCompileShader(s);
    return s;
}

fn program(vs_src: [*:0]const u8, fs_src: [*:0]const u8) !c.GLuint {
    const vs = try compile(c.GL_VERTEX_SHADER, vs_src);
    const fs = try compile(c.GL_FRAGMENT_SHADER, fs_src);
    const p = c.glCreateProgram();
    c.glAttachShader(p, vs);
    c.glAttachShader(p, fs);
    c.glLinkProgram(p);
    // Checked once, at link (not after each compile, which would stall the pipeline).
    var ok: c.GLint = 0;
    c.glGetProgramiv(p, c.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        var buf: [2048]u8 = undefined;
        var len: c.GLsizei = 0;
        for ([_]c.GLuint{ vs, fs }) |s| {
            c.glGetShaderInfoLog(s, buf.len, &len, &buf);
            if (len > 0) log.err("gpu: shader: {s}", .{buf[0..@intCast(len)]});
        }
        c.glGetProgramInfoLog(p, buf.len, &len, &buf);
        log.err("gpu: link: {s}", .{buf[0..@intCast(len)]});
        return error.Shader;
    }
    c.glDeleteShader(vs);
    c.glDeleteShader(fs);
    return p;
}

/// When the GPU finished each frame, from Android's frame timestamps
/// (EGL_ANDROID_get_frame_timestamps), counted from the frame's start: the time until the frame's
/// pixels were ready, CPU submission and GPU work together. It bounds the GPU's own time from
/// above. Preferred over GL timer queries: on a Mali-G610 nearly every query comes back flagged
/// disjoint (the GPU's clock changes), so their results can't be used, and the frame timestamps
/// mean the same thing on every Android GPU.
const Stamps = struct {
    get_id: *const fn (c.EGLDisplay, c.EGLSurface, *c.EGLuint64KHR) callconv(.c) c.EGLBoolean,
    get_times: *const fn (c.EGLDisplay, c.EGLSurface, c.EGLuint64KHR, c.EGLint, [*]const c.EGLint, [*]c.EGLnsecsANDROID) callconv(.c) c.EGLBoolean,
    frames: [depth]Frame = @splat(.{}),
    head: usize = 0,

    const depth = 8;
    const Frame = struct { id: u64 = 0, start: u64 = 0, cpu_ns: u64 = 0, live: bool = false };
    /// A frame whose GPU work finished: it began at `start`, its thread worked `cpu_ns` (callback
    /// to the end of the swap), and it was finished drawing `ready_ns` after `start`.
    pub const Done = struct { start: u64, cpu_ns: u64, ready_ns: u64 };
    const pending: c.EGLnsecsANDROID = -2;

    fn init(display: c.EGLDisplay, surface: c.EGLSurface) ?Stamps {
        const ext: [*:0]const u8 = c.eglQueryString(display, c.EGL_EXTENSIONS) orelse return null;
        if (std.mem.indexOf(u8, std.mem.span(ext), "EGL_ANDROID_get_frame_timestamps") == null) return none();
        const id_fn = c.eglGetProcAddress("eglGetNextFrameIdANDROID") orelse return none();
        const times_fn = c.eglGetProcAddress("eglGetFrameTimestampsANDROID") orelse return none();
        const supported_fn = c.eglGetProcAddress("eglGetFrameTimestampSupportedANDROID") orelse return none();
        const supported: *const fn (c.EGLDisplay, c.EGLSurface, c.EGLint) callconv(.c) c.EGLBoolean = @ptrCast(supported_fn);
        if (c.eglSurfaceAttrib(display, surface, c.EGL_TIMESTAMPS_ANDROID, c.EGL_TRUE) == 0) return none();
        if (supported(display, surface, c.EGL_RENDERING_COMPLETE_TIME_ANDROID) == 0) return none();
        log.info("gpu: frame times from EGL frame timestamps (when each frame was ready)", .{});
        return .{ .get_id = @ptrCast(id_fn), .get_times = @ptrCast(times_fn) };
    }

    fn none() ?Stamps {
        log.info("gpu: no EGL frame timestamps", .{});
        return null;
    }

    /// Before a swap: the frame about to be shown began at `start`.
    fn next(st: *Stamps, display: c.EGLDisplay, surface: c.EGLSurface, start: u64) void {
        var id: c.EGLuint64KHR = 0;
        if (st.get_id(display, surface, &id) == 0) return;
        st.frames[st.head] = .{ .id = id, .start = start, .live = true };
        st.head = (st.head + 1) % st.frames.len;
    }

    /// After the swap: the frame just shown cost its thread `ns`.
    fn cost(st: *Stamps, ns: u64) void {
        const last = &st.frames[(st.head + st.frames.len - 1) % st.frames.len];
        if (last.live) last.cpu_ns = ns;
    }

    /// The frames whose GPU work has finished since the last call, oldest first, into `out`.
    fn collect(st: *Stamps, display: c.EGLDisplay, surface: c.EGLSurface, out: *[depth]Done) usize {
        const names = [_]c.EGLint{c.EGL_RENDERING_COMPLETE_TIME_ANDROID};
        var n: usize = 0;
        // Oldest first, so the newest finished frame is the one kept.
        for (0..st.frames.len) |k| {
            const f = &st.frames[(st.head + k) % st.frames.len];
            if (!f.live) continue;
            var done: [1]c.EGLnsecsANDROID = .{0};
            if (st.get_times(display, surface, f.id, 1, &names, &done) == 0) {
                f.live = false; // too old for the queue's history
                continue;
            }
            if (done[0] == pending) continue;
            f.live = false;
            if (done[0] <= 0) continue;
            const at: u64 = @intCast(done[0]);
            if (at <= f.start) continue;
            out[n] = .{ .start = f.start, .cpu_ns = f.cpu_ns, .ready_ns = at - f.start };
            n += 1;
        }
        return n;
    }
};

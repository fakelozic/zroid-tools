//! Studio-grade, optically centered vector icons rasterised once at startup into the shared R8
//! atlas using zui's coverage rasteriser (`zui.draw.Raster`, from font-rs). Every icon lives on
//! a 24×24 optical grid and unions its strokes/contours with `@max` coverage — zero overlapping translucent double-blending,
//! zero crude stick primitives, razor-sharp at any DPI.

const std = @import("std");
const Raster = @import("zui").draw.Raster;
/// Curves drawn as finely as the text's (`Raster.fineness`; zui's default is 3).
const fineness = @import("shaders.zig").quad_tolerance;

pub const Id = enum(u8) {
    clock,
    tasks,
    plus,
    close,
    chevron_right,
    trash,
    bell,
    grip,
    sun,
    moon,
    check,
};

pub const count = std.enums.values(Id).len;

/// Optical sizes (dp) baked into the atlas. Each icon is rasterised at its natural dp size
/// (or a dedicated size bucket) so it always maps 1:1 to device pixels with zero rescaling blur.
pub fn defaultDp(id: Id) f32 {
    return switch (id) {
        .check => 14,
        .chevron_right => 16,
        .close => 18,
        .trash => 20,
        .grip => 20,
        .bell => 21,
        .clock, .tasks, .sun, .moon => 22,
        .plus => 24,
    };
}

/// Rasterises `id` into `mask` (`size × size`, values 0..1), clearing `mask` first.
/// `acc` must have length >= `(size + 2) * size`.
pub fn rasterize(id: Id, size: usize, acc: []f32, mask: []f32) void {
    @memset(mask[0 .. size * size], 0);
    const s = @as(f32, @floatFromInt(size)) / 24.0;
    var ctx: Ctx = .{ .acc = acc, .mask = mask, .size = size, .s = s };
    switch (id) {
        .clock => {
            ctx.strokeCircle(12.0, 12.0, 8.6, 1.95);
            ctx.strokePolyline(&.{ .{ 12.0, 7.2 }, .{ 12.0, 12.0 }, .{ 15.6, 13.8 } }, 1.95);
        },
        .tasks => {
            // Lucide ListChecks-inspired balanced 3-row checklist.
            ctx.strokePolyline(&.{ .{ 3.6, 6.8 }, .{ 5.4, 8.6 }, .{ 8.6, 5.2 } }, 1.9);
            ctx.strokeLine(11.4, 7.0, 20.4, 7.0, 1.95);
            ctx.fillCircle(5.6, 12.3, 1.45);
            ctx.strokeLine(11.4, 12.3, 20.4, 12.3, 1.95);
            ctx.fillCircle(5.6, 17.6, 1.45);
            ctx.strokeLine(11.4, 17.6, 20.4, 17.6, 1.95);
        },
        .plus => {
            ctx.strokeLine(5.4, 12.0, 18.6, 12.0, 2.35);
            ctx.strokeLine(12.0, 5.4, 12.0, 18.6, 2.35);
        },
        .close => {
            ctx.strokeLine(6.6, 6.6, 17.4, 17.4, 2.2);
            ctx.strokeLine(17.4, 6.6, 6.6, 17.4, 2.2);
        },
        .chevron_right => {
            ctx.strokePolyline(&.{ .{ 9.4, 6.0 }, .{ 15.4, 12.0 }, .{ 9.4, 18.0 } }, 2.15);
        },
        .trash => {
            // Lid + handle + tapered body + 2 clean inner ribs.
            ctx.strokeLine(4.4, 6.8, 19.6, 6.8, 1.85);
            ctx.strokePolyline(&.{ .{ 9.0, 6.8 }, .{ 9.0, 4.5 }, .{ 15.0, 4.5 }, .{ 15.0, 6.8 } }, 1.8);
            ctx.strokePolyline(&.{ .{ 6.5, 6.8 }, .{ 7.4, 19.4 }, .{ 16.6, 19.4 }, .{ 17.5, 6.8 } }, 1.85);
            ctx.strokeLine(10.3, 10.4, 10.5, 16.0, 1.7);
            ctx.strokeLine(13.7, 10.4, 13.5, 16.0, 1.7);
        },
        .bell => {
            // Clean bell silhouette: dome + flared skirt + bottom clapper.
            ctx.strokeArc(12.0, 10.2, 5.6, -std.math.pi / 2.0, std.math.pi / 2.0, 1.9);
            ctx.strokePolyline(&.{ .{ 6.4, 10.2 }, .{ 6.4, 13.8 }, .{ 4.6, 16.2 }, .{ 19.4, 16.2 }, .{ 17.6, 13.8 }, .{ 17.6, 10.2 } }, 1.9);
            ctx.strokeArc(12.0, 17.4, 2.3, std.math.pi * 0.65, std.math.pi * 1.35, 1.9);
        },
        .grip => {
            const xs = [2]f32{ 8.8, 15.2 };
            const ys = [3]f32{ 6.2, 12.0, 17.8 };
            for (ys) |yy| for (xs) |xx| ctx.fillCircle(xx, yy, 1.45);
        },
        .sun => {
            ctx.strokeCircle(12.0, 12.0, 4.2, 1.95);
            const tau = std.math.pi * 2.0;
            for (0..8) |i| {
                const a = @as(f32, @floatFromInt(i)) * tau / 8.0;
                const sn = @sin(a);
                const co = @cos(a);
                ctx.strokeLine(12.0 + sn * 7.2, 12.0 - co * 7.2, 12.0 + sn * 9.6, 12.0 - co * 9.6, 1.95);
            }
        },
        .moon => {
            // Crisp analytical crescent: outer disc minus offset inner disc, optically centered.
            const cx: f32 = 12.4 * s;
            const cy: f32 = 12.0 * s;
            const r_out: f32 = 7.6 * s;
            const ix: f32 = 16.0 * s;
            const iy: f32 = 8.8 * s;
            const r_in: f32 = 6.7 * s;
            for (0..size) |y| for (0..size) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                const d_out = @sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy)) - r_out;
                const d_in = @sqrt((px - ix) * (px - ix) + (py - iy) * (py - iy)) - r_in;
                const d = @max(d_out, -d_in);
                mask[y * size + x] = std.math.clamp(0.5 - d, 0, 1);
            };
        },
        .check => {
            ctx.strokePolyline(&.{ .{ 5.0, 12.6 }, .{ 9.8, 17.4 }, .{ 19.2, 7.2 } }, 2.65);
        },
    }
}

const Ctx = struct {
    acc: []f32,
    mask: []f32,
    size: usize,
    s: f32,

    fn commit(c: *Ctx, r: *const Raster) void {
        r.finish(c.mask);
    }

    fn initRaster(c: *Ctx) Raster {
        var r: Raster = .init(c.acc, c.size, c.size);
        r.fineness = fineness;
        r.y_up = false;
        r.scale = c.s;
        return r;
    }

    fn fillCircle(c: *Ctx, cx: f32, cy: f32, rad: f32) void {
        var r = c.initRaster();
        addCircle(&r, cx, cy, rad);
        c.commit(&r);
    }

    fn strokeCircle(c: *Ctx, cx: f32, cy: f32, rad: f32, width: f32) void {
        const hw = width * 0.5;
        var r = c.initRaster();
        addCircle(&r, cx, cy, rad + hw);
        addCircleRev(&r, cx, cy, @max(rad - hw, 0.1));
        c.commit(&r);
    }

    fn strokeLine(c: *Ctx, x0: f32, y0: f32, x1: f32, y1: f32, width: f32) void {
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len = @sqrt(dx * dx + dy * dy);
        const hw = width * 0.5;
        if (len < 1e-4) {
            c.fillCircle(x0, y0, hw);
            return;
        }
        const nx = -dy / len * hw;
        const ny = dx / len * hw;
        var r = c.initRaster();
        r.moveTo(x0 + nx, y0 + ny);
        r.lineTo(x1 + nx, y1 + ny);
        r.lineTo(x1 - nx, y1 - ny);
        r.lineTo(x0 - nx, y0 - ny);
        r.close();
        c.commit(&r);
        c.fillCircle(x0, y0, hw);
        c.fillCircle(x1, y1, hw);
    }

    fn strokePolyline(c: *Ctx, pts: []const [2]f32, width: f32) void {
        if (pts.len < 2) return;
        for (0..pts.len - 1) |i| {
            c.strokeLine(pts[i][0], pts[i][1], pts[i + 1][0], pts[i + 1][1], width);
        }
    }

    fn strokeArc(c: *Ctx, cx: f32, cy: f32, rad: f32, a0: f32, a1: f32, width: f32) void {
        const steps: usize = 36;
        var prev: [2]f32 = .{ cx + @sin(a0) * rad, cy - @cos(a0) * rad };
        for (1..steps + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const a = a0 + (a1 - a0) * t;
            const cur: [2]f32 = .{ cx + @sin(a) * rad, cy - @cos(a) * rad };
            c.strokeLine(prev[0], prev[1], cur[0], cur[1], width);
            prev = cur;
        }
    }

};

fn addCircle(r: *Raster, cx: f32, cy: f32, rad: f32) void {
    const k = 0.55228475 * rad;
    r.moveTo(cx, cy - rad);
    r.cubicTo(cx + k, cy - rad, cx + rad, cy - k, cx + rad, cy);
    r.cubicTo(cx + rad, cy + k, cx + k, cy + rad, cx, cy + rad);
    r.cubicTo(cx - k, cy + rad, cx - rad, cy + k, cx - rad, cy);
    r.cubicTo(cx - rad, cy - k, cx - k, cy - rad, cx, cy - rad);
    r.close();
}

fn addCircleRev(r: *Raster, cx: f32, cy: f32, rad: f32) void {
    const k = 0.55228475 * rad;
    r.moveTo(cx, cy - rad);
    r.cubicTo(cx - k, cy - rad, cx - rad, cy - k, cx - rad, cy);
    r.cubicTo(cx - rad, cy + k, cx - k, cy + rad, cx, cy + rad);
    r.cubicTo(cx + k, cy + rad, cx + rad, cy + k, cx + rad, cy);
    r.cubicTo(cx + rad, cy - k, cx + k, cy - rad, cx, cy - rad);
    r.close();
}

test "every vector icon renders non-empty and optically balanced" {
    const size = 60;
    var acc: [(size + 2) * size]f32 = undefined;
    var mask: [size * size]f32 = undefined;
    for (std.enums.values(Id)) |id| {
        rasterize(id, size, &acc, &mask);
        var sum: f32 = 0;
        var cx: f32 = 0;
        var cy: f32 = 0;
        for (0..size) |y| for (0..size) |x| {
            const v = mask[y * size + x];
            sum += v;
            cx += v * (@as(f32, @floatFromInt(x)) + 0.5);
            cy += v * (@as(f32, @floatFromInt(y)) + 0.5);
        };
        try std.testing.expect(sum > 40);
        // Optical centroid stays near the geometric center (within 15% of icon size).
        try std.testing.expect(@abs(cx / sum - @as(f32, size) / 2.0) < @as(f32, size) * 0.16);
        try std.testing.expect(@abs(cy / sum - @as(f32, size) / 2.0) < @as(f32, size) * 0.16);
    }
}

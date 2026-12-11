//! Drawing vector icons into a coverage mask, once at startup (text.zig bakes them into the
//! atlas). An app's icons are drawn on a 24 × 24 grid with these strokes and fills; each shape is
//! unioned with `@max` coverage, so overlaps never double up. (From Tempo's icons.zig.)

const std = @import("std");
const Raster = @import("raster.zig").Raster;

pub const Pen = struct {
    acc: []f32,
    mask: []f32,
    size: usize,
    /// Pixels per grid unit.
    s: f32,

    /// A pen over `mask` (`size × size`, cleared); `acc` must hold `(size + 2) * size`.
    pub fn init(acc: []f32, mask: []f32, size: usize) Pen {
        @memset(mask[0 .. size * size], 0);
        return .{ .acc = acc, .mask = mask, .size = size, .s = @as(f32, @floatFromInt(size)) / 24.0 };
    }

    fn raster(p: *Pen) Raster {
        var r: Raster = .init(p.acc, p.size, p.size);
        r.y_up = false;
        r.scale = p.s;
        return r;
    }

    pub fn fillCircle(p: *Pen, cx: f32, cy: f32, rad: f32) void {
        var r = p.raster();
        addCircle(&r, cx, cy, rad, false);
        r.finish(p.mask);
    }

    pub fn strokeCircle(p: *Pen, cx: f32, cy: f32, rad: f32, width: f32) void {
        const hw = width * 0.5;
        var r = p.raster();
        addCircle(&r, cx, cy, rad + hw, false);
        addCircle(&r, cx, cy, @max(rad - hw, 0.1), true);
        r.finish(p.mask);
    }

    /// A line with round ends.
    pub fn line(p: *Pen, x0: f32, y0: f32, x1: f32, y1: f32, width: f32) void {
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len = @sqrt(dx * dx + dy * dy);
        const hw = width * 0.5;
        if (len < 1e-4) return p.fillCircle(x0, y0, hw);
        const nx = -dy / len * hw;
        const ny = dx / len * hw;
        var r = p.raster();
        r.moveTo(x0 + nx, y0 + ny);
        r.lineTo(x1 + nx, y1 + ny);
        r.lineTo(x1 - nx, y1 - ny);
        r.lineTo(x0 - nx, y0 - ny);
        r.close();
        r.finish(p.mask);
        p.fillCircle(x0, y0, hw);
        p.fillCircle(x1, y1, hw);
    }

    pub fn polyline(p: *Pen, pts: []const [2]f32, width: f32) void {
        if (pts.len < 2) return;
        for (0..pts.len - 1) |i| p.line(pts[i][0], pts[i][1], pts[i + 1][0], pts[i + 1][1], width);
    }

    /// An arc from `a0` to `a1` radians clockwise from twelve o'clock.
    pub fn arc(p: *Pen, cx: f32, cy: f32, rad: f32, a0: f32, a1: f32, width: f32) void {
        const steps: usize = 36;
        var prev: [2]f32 = .{ cx + @sin(a0) * rad, cy - @cos(a0) * rad };
        for (1..steps + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const a = a0 + (a1 - a0) * t;
            const cur: [2]f32 = .{ cx + @sin(a) * rad, cy - @cos(a) * rad };
            p.line(prev[0], prev[1], cur[0], cur[1], width);
            prev = cur;
        }
    }

    pub fn fillRoundedRect(p: *Pen, x: f32, y: f32, w: f32, h: f32, rad_in: f32) void {
        const rad = @min(rad_in, @min(w, h) * 0.5);
        const k: f32 = 0.55228475 * rad;
        const x1 = x + w;
        const y1 = y + h;
        var r = p.raster();
        r.moveTo(x + rad, y);
        r.lineTo(x1 - rad, y);
        r.cubicTo(x1 - rad + k, y, x1, y + rad - k, x1, y + rad);
        r.lineTo(x1, y1 - rad);
        r.cubicTo(x1, y1 - rad + k, x1 - rad + k, y1, x1 - rad, y1);
        r.lineTo(x + rad, y1);
        r.cubicTo(x + rad - k, y1, x, y1 - rad + k, x, y1 - rad);
        r.lineTo(x, y + rad);
        r.cubicTo(x, y + rad - k, x + rad - k, y, x + rad, y);
        r.close();
        r.finish(p.mask);
    }

    /// A filled polygon (straight edges), points in order.
    pub fn fillPolygon(p: *Pen, pts: []const [2]f32) void {
        if (pts.len < 3) return;
        var r = p.raster();
        r.moveTo(pts[0][0], pts[0][1]);
        for (pts[1..]) |q| r.lineTo(q[0], q[1]);
        r.close();
        r.finish(p.mask);
    }
};

fn addCircle(r: *Raster, cx: f32, cy: f32, rad: f32, reverse: bool) void {
    const k = 0.55228475 * rad;
    const s: f32 = if (reverse) -1 else 1;
    r.moveTo(cx, cy - rad);
    r.cubicTo(cx + s * k, cy - rad, cx + s * rad, cy - k, cx + s * rad, cy);
    r.cubicTo(cx + s * rad, cy + k, cx + s * k, cy + rad, cx, cy + rad);
    r.cubicTo(cx - s * k, cy + rad, cx - s * rad, cy + k, cx - s * rad, cy);
    r.cubicTo(cx - s * rad, cy - k, cx - s * k, cy - rad, cx, cy - rad);
    r.close();
}

test "a stroked ring covers about its area" {
    const size = 48;
    var acc: [(size + 2) * size]f32 = undefined;
    var mask: [size * size]f32 = undefined;
    var p: Pen = .init(&acc, &mask, size);
    p.strokeCircle(12, 12, 8, 2);
    var sum: f32 = 0;
    for (mask) |v| sum += v;
    // 2π · 8 · 2 grid units², at 2 px per unit.
    const want = 2 * std.math.pi * 8 * 2 * 4;
    try std.testing.expect(@abs(sum - want) / want < 0.03);
}

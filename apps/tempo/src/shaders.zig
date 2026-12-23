//! The shaders, and the numbers that keep text and curves crisp. One "uber" program draws every
//! shape by its kind; shadows have a lean program of their own. Pure text and arithmetic, so the
//! PC tests it.

const std = @import("std");

// Instance flags.
pub const flag_squircle: f32 = 1;
/// Fades near the scroll viewport's ends.
pub const flag_fade: f32 = 2;
/// From the fill at the left edge to the border's colour at the right.
pub const flag_gradient: f32 = 4;
/// A flat pane that shows the blurred page through its tint (`Batch.veil`).
pub const flag_veil: f32 = 8;

/// Text gamma (coverage exponent), light (0) to dark (1): on a light page 0.92 gives crisp stems;
/// on a dark one 0.58 makes up for blending in sRGB, so white curves don't break into steps.
pub fn textGamma(t: f32) f32 {
    return 0.92 - 0.34 * std.math.clamp(t, 0, 1);
}

/// A glyph quad after `Batch.mapRect`: at scale 1 its top-left goes to a whole pixel, so each
/// atlas texel lands on exactly one pixel (no bilinear smear from fractional scroll or slide).
/// While scaled (press feedback, sheets) it is left alone: the motion hides the softness there.
pub fn snapGlyphRect(m: [4]f32, sx: f32) [4]f32 {
    if (sx != 1) return m;
    return .{ @round(m[0]), @round(m[1]), m[2], m[3] };
}

/// The quadratic flattening tolerance text.zig and icons.zig give zui's rasteriser
/// (`zui.draw.Raster.fineness`, whose default is font-rs's 3). font-rs's `n = 1 + floor((tol·|dev|²)^¼)`
/// segments keep every chord within about 1/(4·√tol) px of the curve, whatever its size:
/// 3.0 gives 0.144 px (facets catch the light on the 200 px timer digits), 14.0 gives 0.067 px
/// for ~2.2× the segments, at bake time only (the atlas is built once at startup).
pub const quad_tolerance: f32 = 14.0;

/// Segments zui's `draw.Raster` cuts a quadratic into, for a given tolerance (its formula).
pub fn quadSegments(p0: [2]f32, p1: [2]f32, p2: [2]f32, tolerance: f32) usize {
    const devx = p0[0] - 2 * p1[0] + p2[0];
    const devy = p0[1] - 2 * p1[1] + p2[1];
    const devsq = devx * devx + devy * devy;
    if (!(devsq >= 0.333)) return 1;
    return 1 + @as(usize, @intFromFloat(@floor(std.math.clamp(@sqrt(@sqrt(tolerance * devsq)), 0, 4096))));
}

// ---------------------------------------------------------------------------------------------
// The programs.
//
// What passes from vertex to fragment is small: on a tiled mobile GPU (Adreno 610 here) reading
// per-pixel inputs cost the most, measured: six flat vec4s took 9.5 ms a frame by themselves. So
// the vertex shader works out each kind's numbers once per corner and hands over ten components:
// a local position, four kind-specific floats, and packed colours.

pub const vertex_src =
    \\#version 320 es
    \\precision highp float;
    \\precision highp int;
    \\layout(location=0) in vec2 a_corner;
    \\layout(location=1) in vec4 i_rect;
    \\layout(location=2) in vec4 i_radii;
    \\layout(location=3) in vec4 i_fill;
    \\layout(location=4) in vec4 i_border;
    \\layout(location=5) in vec4 i_params;
    \\layout(location=6) in vec4 i_extra;
    \\layout(location=7) in vec4 i_clip;
    \\uniform vec2 u_screen;
    \\out vec2 v_q;
    \\flat out vec4 v_a;
    \\flat out uvec4 v_b;
    \\void main() {
    \\  int kind = int(i_params.y + 0.5);
    \\  float pad = kind == 1 ? i_params.z * 2.5 + 1.0 : (kind == 2 || kind == 5 ? 0.0 : 1.0);
    \\  vec2 lo = max(i_rect.xy - pad, i_clip.xy);
    \\  vec2 hi = min(i_rect.xy + i_rect.zw + pad, i_clip.zw);
    \\  hi = max(hi, lo);
    \\  vec2 p = mix(lo, hi, a_corner);
    \\  gl_Position = vec4(p / u_screen * vec2(2.0, -2.0) + vec2(-1.0, 1.0), 0.0, 1.0);
    \\  vec2 hs = i_rect.zw * 0.5;
    \\  vec2 center = i_rect.xy + hs;
    \\  v_q = p - center;
    \\  float rmax = max(min(hs.x, hs.y), 1e-3);
    \\  v_b = uvec4(packUnorm4x8(i_fill), packUnorm4x8(i_border),
    \\              packUnorm4x8(clamp(i_radii / rmax, 0.0, 1.0)),
    \\              uint(kind) | (uint(i_params.w + 0.5) << 4));
    \\  if (kind == 0) v_a = vec4(hs, i_params.x, rmax);
    \\  else if (kind == 5) v_a = vec4(hs, i_params.xz);
    \\  else if (kind == 1) v_a = vec4(hs, i_params.z, min(i_radii.x, rmax));
    \\  else if (kind == 2) {
    \\    v_q = mix(i_extra.xy, i_extra.zw, (p - i_rect.xy) / i_rect.zw);
    \\    v_a = vec4(i_params.z, 0.0, 0.0, 0.0);
    \\  } else if (kind == 3) v_a = vec4(i_extra.x, i_extra.y, i_extra.z, i_extra.w * 0.5);
    \\  else {
    \\    v_q = p - i_extra.xy;
    \\    v_a = vec4(i_extra.zw - i_extra.xy, i_params.z, 0.0);
    \\  }
    \\}
;

/// Every shape but shadows.
pub const fragment_src =
    \\#version 320 es
    \\precision highp float;
    \\precision highp int;
    \\uniform vec2 u_screen;
    \\uniform vec4 u_fade;
    \\// Screen pixels per pixel here: 1, or 4 while the page is redrawn small for a veil.
    \\uniform float u_fc;
    \\uniform mediump sampler2D u_veil;
    \\// How bright the page is (0..1): edges are smoothed against it.
    \\uniform mediump float u_bg_luma;
    \\uniform highp sampler2D u_atlas;
    \\in vec2 v_q;
    \\flat in vec4 v_a;
    \\flat in highp uvec4 v_b;
    \\out mediump vec4 o;
    \\
    \\mediump float aa(float d) { return clamp(0.5 - d * 0.75, 0.0, 1.0); }
    \\
    \\const float CONTINUOUS_K = 1.52866483;
    \\float sd_continuous(vec2 p, vec2 hs, float r) {
    \\  float e = CONTINUOUS_K * r;
    \\  vec2 q = hs - abs(p);
    \\  vec2 v = vec2(e) - q;
    \\  if (v.x <= 0.0 || v.y <= 0.0) return max(-q.x, -q.y);
    \\  float u = atan(v.y, v.x) * (4.0 / 3.14159265) - 1.0;
    \\  float u2 = u * u;
    \\  return length(v) - e * (1.14602295 + u2 * (-0.37573161 + u2 * (0.30796609 - 0.07724354 * u2)));
    \\}
    \\
    \\void main() {
    \\  uint kind = v_b.w & 15u;
    \\  uint flags = (v_b.w >> 4) & 15u;
    \\  mediump vec4 col = unpackUnorm4x8(v_b.x);
    \\  mediump float cov = 1.0;
    \\  vec2 q = v_q;
    \\  if ((flags & 4u) != 0u && kind != 3u) col = mix(col, unpackUnorm4x8(v_b.y), clamp(q.x / (2.0 * v_a.x) + 0.5, 0.0, 1.0));
    \\  if ((flags & 8u) != 0u) {
    \\    // The blurred page, a little more vivid, under the tint; it comes in over `v_a.z` pixels.
    \\    mediump vec3 bg = texture(u_veil, gl_FragCoord.xy * u_fc / u_screen).rgb;
    \\    bg = clamp(mix(vec3(dot(bg, vec3(0.2126, 0.7152, 0.0722))), bg, 1.25), 0.0, 1.0);
    \\    col = vec4(col.rgb + bg * (1.0 - col.a), 1.0);
    \\    cov = v_a.w * (v_a.z > 0.0 ? smoothstep(0.0, v_a.z, q.y + v_a.y) : 1.0);
    \\  }
    \\  // Kind 5, the flat inside of a big box, is its colour and nothing else.
    \\  if (kind == 0u) {
    \\    vec2 hs = v_a.xy;
    \\    float bw = v_a.z;
    \\    vec4 radii = unpackUnorm4x8(v_b.z) * v_a.w;
    \\    float rr = q.x > 0.0 ? (q.y > 0.0 ? radii.z : radii.y) : (q.y > 0.0 ? radii.w : radii.x);
    \\    // Circles and capsules stay round: continuous corners only where a corner has room.
    \\    bool squircle = (flags & 1u) != 0u && rr < min(hs.x, hs.y) - 0.5;
    \\    float r_eff = squircle ? min(rr, min(hs.x, hs.y) / CONTINUOUS_K) : min(rr, min(hs.x, hs.y));
    \\    float reach = squircle ? CONTINUOUS_K * r_eff : r_eff;
    \\    vec2 e = abs(q) - hs + reach;
    \\    // Deep inside (past the corners and the border): covered, no distance needed.
    \\    if (max(e.x, e.y) > -bw - 1.0) {
    \\      float d = (squircle && r_eff > 0.0)
    \\        ? sd_continuous(q, hs, r_eff)
    \\        : (min(max(e.x, e.y), 0.0) + length(max(e, 0.0)) - r_eff);
    \\      if (bw > 0.0) {
    \\        // The border over the fill, source-over, in this one pass: never a second blend.
    \\        mediump vec4 bc = unpackUnorm4x8(v_b.y);
    \\        mediump vec4 over_border = bc + col * (1.0 - bc.a);
    \\        col = mix(over_border, col, aa(d + bw));
    \\      }
    \\      cov = aa(d);
    \\    }
    \\  } else if (kind == 2u) {
    \\    // Snapped quads (CPU side) put each texel on one pixel; the UV is highp throughout.
    \\    highp vec2 uv = q / vec2(textureSize(u_atlas, 0));
    \\    cov = pow(texture(u_atlas, uv).r, v_a.x);
    \\  } else if (kind == 3u) {
    \\    float R = v_a.z, hw = v_a.w;
    \\    float d = abs(length(q) - R) - hw;
    \\    if (d < 1.0 && v_a.y - v_a.x < 6.2831) {
    \\      float rel = mod(atan(q.x, -q.y) - v_a.x, 6.2831853);
    \\      if (rel > v_a.y - v_a.x) {
    \\        vec2 c0 = R * vec2(sin(v_a.x), -cos(v_a.x));
    \\        vec2 c1 = R * vec2(sin(v_a.y), -cos(v_a.y));
    \\        d = min(length(q - c0), length(q - c1)) - hw;
    \\      }
    \\    }
    \\    // Two colours: from one end of the arc to the other, and on past it in the round ends.
    \\    if ((flags & 4u) != 0u) {
    \\      float at = mod(atan(q.x, -q.y) - v_a.x, 6.2831853) / max(v_a.y - v_a.x, 0.001);
    \\      if (at > 1.0) at = at * (v_a.y - v_a.x) > (6.2831853 + v_a.y - v_a.x) * 0.5 ? 0.0 : 1.0;
    \\      col = mix(col, unpackUnorm4x8(v_b.y), at);
    \\    }
    \\    cov = aa(d);
    \\  } else if (kind == 4u) {
    \\    vec2 ba = v_a.xy;
    \\    float h = clamp(dot(q, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    \\    cov = aa(length(q - ba * h) - v_a.z);
    \\  }
    \\  if (kind != 2u && kind != 5u && cov > 0.001 && cov < 0.999) {
    \\    // Perceptual linear-light edge AA in an sRGB framebuffer: lifts bright-on-dark edge pixels
    \\    // so circles and arcs never crush into stair-stepped jaggies.
    \\    mediump float fg = dot(col.rgb, vec3(0.2126, 0.7152, 0.0722)) / max(col.a, 0.001);
    \\    mediump float diff = clamp((fg - u_bg_luma) * 1.6, -1.0, 1.0);
    \\    mediump float g = mix(1.0, diff > 0.0 ? 0.70 : 1.35, abs(diff));
    \\    cov = pow(cov, g);
    \\  }
    \\  if ((flags & 2u) != 0u) {
    \\    float y = u_screen.y - gl_FragCoord.y * u_fc;
    \\    cov *= smoothstep(u_fade.x, u_fade.x + u_fade.y, y) * (1.0 - smoothstep(u_fade.z - u_fade.w, u_fade.z, y));
    \\  }
    \\  o = col * cov;
    \\}
;

/// Shadows alone: few registers, so many more pixels in flight on a small GPU. The uber shader's
/// register count is set by its heaviest branch, and every shadow pixel would pay for it.
pub const shadow_fs =
    \\#version 320 es
    \\precision highp float;
    \\precision highp int;
    \\uniform vec2 u_screen;
    \\uniform vec4 u_fade;
    \\uniform float u_fc;
    \\in vec2 v_q;
    \\flat in vec4 v_a;
    \\flat in highp uvec4 v_b;
    \\out mediump vec4 o;
    \\
    \\mediump vec2 erf2(mediump vec2 x) {
    \\  mediump vec2 s = sign(x), a = abs(x);
    \\  x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    \\  x *= x;
    \\  return s - s / (x * x);
    \\}
    \\
    \\void main() {
    \\  mediump vec2 hs = v_a.xy;
    \\  mediump float sigma = v_a.z;
    \\  mediump float corner = v_a.w;
    \\  mediump float k = 0.70710678 / sigma;
    \\  mediump vec2 mq = v_q;
    \\  mediump float cov = 1.0;
    \\  if (abs(hs.x - hs.y) < 0.5 && corner >= hs.x - 0.5) {
    \\    mediump float dd = length(v_q) - v_a.x;
    \\    if (dd > -2.5 * sigma) cov = 0.5 - 0.5 * erf2(vec2(dd * k)).x;
    \\  } else if (any(greaterThan(abs(mq), hs - corner - 2.5 * sigma))) {
    \\    mediump float delta = min(hs.y - corner - abs(mq.y), 0.0);
    \\    mediump float curved = hs.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
    \\    mediump vec4 e = vec4(mq.x + curved, mq.x - curved, mq.y + hs.y, mq.y - hs.y) * k;
    \\    mediump vec2 ex = erf2(e.xy);
    \\    mediump vec2 ey = erf2(e.zw);
    \\    cov = 0.25 * (ex.x - ex.y) * (ey.x - ey.y);
    \\  }
    \\  if (((v_b.w >> 4) & 2u) != 0u) {
    \\    float y = u_screen.y - gl_FragCoord.y * u_fc;
    \\    cov *= smoothstep(u_fade.x, u_fade.x + u_fade.y, y) * (1.0 - smoothstep(u_fade.z - u_fade.w, u_fade.z, y));
    \\  }
    \\  o = unpackUnorm4x8(v_b.x) * cov;
    \\}
;

// ---------------------------------------------------------------------------------------------
// Glass: the room, and the blur (blur.zig).

/// The room behind the Glass look: a gradient from top to bottom and three soft lights on it.
pub const Room = extern struct {
    top: [3]f32,
    bottom: [3]f32,
    /// Per light: its centre (0..1 of the screen, y down) and 1/r² (r in screen widths).
    pool: [3][3]f32,
    /// Per light: what it adds.
    pool_col: [3][3]f32,
    /// Screen height / width, so the lights stay round.
    ratio: f32,

    /// What `room_fs` works out at (`u`, `v`), y down.
    pub fn at(r: *const Room, u: f32, v: f32) [3]f32 {
        var out: [3]f32 = undefined;
        for (&out, r.top, r.bottom) |*o, a, b| o.* = a + (b - a) * v;
        for (r.pool, r.pool_col) |p, col| {
            const dx = u - p[0];
            const dy = (v - p[1]) * r.ratio;
            const k = @exp2(-(dx * dx + dy * dy) * p[2]);
            for (&out, col) |*o, add| o.* += add * k;
        }
        return out;
    }
};

pub const screen_vs =
    \\#version 320 es
    \\out highp vec2 v_uv;
    \\void main() {
    \\  vec2 p = vec2(float((gl_VertexID & 1) * 2), float(gl_VertexID & 2));
    \\  v_uv = p;
    \\  gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
    \\}
;

pub const room_fs =
    \\#version 320 es
    \\precision highp float;
    \\uniform vec3 u_top;
    \\uniform vec3 u_bottom;
    \\uniform vec3 u_pool[3];
    \\uniform vec3 u_pool_col[3];
    \\uniform float u_ratio;
    \\in vec2 v_uv;
    \\out vec4 o;
    \\void main() {
    \\  vec2 uv = vec2(v_uv.x, 1.0 - v_uv.y);
    \\  vec3 c = mix(u_top, u_bottom, uv.y);
    \\  for (int i = 0; i < 3; i++) {
    \\    vec2 d = vec2(uv.x - u_pool[i].x, (uv.y - u_pool[i].y) * u_ratio);
    \\    c += u_pool_col[i] * exp2(-dot(d, d) * u_pool[i].z);
    \\  }
    \\  // Half a step of noise either way: 8 bits would show bands in the dark.
    \\  float n = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    \\  o = vec4(c + (n - 0.5) / 255.0, 1.0);
    \\}
;

/// The room over the screen, with its own half step of noise.
pub const stretch_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_at;
    \\in highp vec2 v_uv;
    \\out vec4 o;
    \\void main() {
    \\  highp vec2 px = fract(gl_FragCoord.xy * 0.5);
    \\  o = vec4(texture(u_tex, v_uv).rgb + (px.x * 0.5 + px.y * 0.25 - 0.375) / 255.0, 1.0) * u_at.x;
    \\}
;

/// Dual Kawase, down and up: `u_at` is one texel of what is read.
pub const down_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform highp vec2 u_at;
    \\in highp vec2 v_uv;
    \\out vec4 o;
    \\void main() {
    \\  o = (texture(u_tex, v_uv) * 4.0 + texture(u_tex, v_uv - u_at) + texture(u_tex, v_uv + u_at)
    \\     + texture(u_tex, v_uv + vec2(u_at.x, -u_at.y)) + texture(u_tex, v_uv + vec2(-u_at.x, u_at.y))) * 0.125;
    \\}
;

pub const up_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform highp vec2 u_at;
    \\in highp vec2 v_uv;
    \\out vec4 o;
    \\void main() {
    \\  highp vec2 a = u_at;
    \\  vec4 s = texture(u_tex, v_uv + vec2(-a.x * 2.0, 0.0)) + texture(u_tex, v_uv + vec2(0.0, a.y * 2.0))
    \\         + texture(u_tex, v_uv + vec2(a.x * 2.0, 0.0)) + texture(u_tex, v_uv + vec2(0.0, -a.y * 2.0));
    \\  s += (texture(u_tex, v_uv + vec2(-a.x, a.y)) + texture(u_tex, v_uv + a)
    \\      + texture(u_tex, v_uv + vec2(a.x, -a.y)) + texture(u_tex, v_uv - a)) * 2.0;
    \\  o = s / 12.0;
    \\}
;

const testing = std.testing;

test "glyphs snap to whole pixels at scale 1 only" {
    try testing.expectEqual([4]f32{ 13, 41, 20, 30 }, snapGlyphRect(.{ 12.6, 40.5, 20, 30 }, 1));
    try testing.expectEqual([4]f32{ 12.6, 40.4, 20, 30 }, snapGlyphRect(.{ 12.6, 40.4, 20, 30 }, 0.96));
}

test "text gamma: 0.92 on a light page, 0.58 on a dark one" {
    try testing.expectApproxEqAbs(@as(f32, 0.92), textGamma(0), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.58), textGamma(1), 1e-6);
}

/// The furthest a flattened quadratic strays from the true curve, sampled finely.
fn flattenError(p0: [2]f32, p1: [2]f32, p2: [2]f32, n: usize) f32 {
    const B = struct {
        fn at(a: [2]f32, b: [2]f32, c: [2]f32, t: f32) [2]f32 {
            const u = 1 - t;
            return .{ u * u * a[0] + 2 * u * t * b[0] + t * t * c[0], u * u * a[1] + 2 * u * t * b[1] + t * t * c[1] };
        }
    };
    var worst: f32 = 0;
    for (0..n) |i| {
        const t0 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        const t1 = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(n));
        const s = B.at(p0, p1, p2, t0);
        const e = B.at(p0, p1, p2, t1);
        for (1..32) |j| {
            const t = t0 + (t1 - t0) * @as(f32, @floatFromInt(j)) / 32;
            const p = B.at(p0, p1, p2, t);
            // Distance from p to the chord s-e.
            const dx = e[0] - s[0];
            const dy = e[1] - s[1];
            const len = @sqrt(dx * dx + dy * dy);
            const d = if (len > 1e-6) @abs((p[0] - s[0]) * dy - (p[1] - s[1]) * dx) / len else @sqrt((p[0] - s[0]) * (p[0] - s[0]) + (p[1] - s[1]) * (p[1] - s[1]));
            worst = @max(worst, d);
        }
    }
    return worst;
}

test "tolerance 14 halves the flattening error of big glyph curves" {
    // Bowls of a 205 px timer digit (78 dp at 2.625), and a small 30 px one.
    const curves = [_][3][2]f32{
        .{ .{ 0, 0 }, .{ 0, 100 }, .{ 100, 100 } },
        .{ .{ 10, 200 }, .{ 10, 20 }, .{ 120, 10 } },
        .{ .{ 0, 0 }, .{ 15, 30 }, .{ 30, 0 } },
    };
    for (curves) |cv| {
        const old_n = quadSegments(cv[0], cv[1], cv[2], 3.0);
        const new_n = quadSegments(cv[0], cv[1], cv[2], quad_tolerance);
        const old_err = flattenError(cv[0], cv[1], cv[2], old_n);
        const new_err = flattenError(cv[0], cv[1], cv[2], new_n);
        try testing.expect(old_err <= 0.15);
        try testing.expect(new_err <= 0.07);
        try testing.expect(new_err < old_err * 0.75);
        try testing.expect(new_n <= old_n * 2 + 1);
    }
}

test "shaders: one version line first, and the uniforms gpu.zig looks up are declared" {
    for ([_][:0]const u8{ vertex_src, fragment_src, shadow_fs, screen_vs, room_fs, stretch_fs, down_fs, up_fs }) |s| {
        try testing.expect(std.mem.startsWith(u8, s, "#version 320 es\n"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "#version"));
        try testing.expectEqual(std.mem.count(u8, s, "{"), std.mem.count(u8, s, "}"));
    }
    for ([_][]const u8{ "u_screen", "u_fade", "u_fc", "u_bg_luma", "u_atlas", "u_veil" }) |u| try testing.expect(std.mem.indexOf(u8, fragment_src, u) != null);
    for ([_][]const u8{ "u_screen", "u_fade", "u_fc" }) |u| try testing.expect(std.mem.indexOf(u8, shadow_fs, u) != null);
}

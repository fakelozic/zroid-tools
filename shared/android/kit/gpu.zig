//! Drawing with EGL and OpenGL ES 3.2, lean: the whole frame is one instanced draw call in one
//! render pass, straight to the window. Each instance is a 112-byte box that one shader turns
//! into pixels by its kind: a rounded or continuous-corner rectangle (fill, border, vertical
//! gradient), a glyph from the R8 text atlas, an arc with round ends, a capsule line.
//!
//! It is Tempo's renderer (apps/tempo/src/gpu.zig) with the frosted glass taken out: no blur
//! passes, no offscreen targets. On a Mali-G610 the driver's cost is per render pass (Tempo's
//! profile: eglSwapBuffers, glClear and glBindFramebuffer were half the frame thread's time),
//! so an app that needs no glass draws in the one pass the screen needs anyway.

const std = @import("std");
const c = @import("c");
const log = @import("log.zig");
const color = @import("color.zig");
const Color = color.Color;

pub const Kind = enum(u8) { rect = 0, glyph = 2, arc = 3, line = 4 };

const flag_squircle: f32 = 1;
const flag_gradient: f32 = 4;

pub const Instance = extern struct {
    /// x, y, w, h in device pixels.
    rect: [4]f32,
    /// Corner radii: top-left, top-right, bottom-right, bottom-left.
    radii: [4]f32,
    /// Premultiplied.
    fill: [4]f32,
    /// Premultiplied; the gradient's bottom colour for a gradient.
    border: [4]f32,
    /// Border width, kind, text gamma, flags.
    params: [4]f32,
    /// Glyph atlas box, arc (start, end, radius, width), line ends.
    extra: [4]f32,
    /// x0, y0, x1, y1.
    clip: [4]f32,
};

pub const max_instances = 4096;
/// The instance buffer is a ring of this many frames' parts, each fenced: a frame writes its
/// part once the GPU is done with it.
const ring_parts = 3;

/// What is drawn this frame: filled by the app, uploaded and drawn in one call.
pub const Batch = struct {
    items: [max_instances]Instance = undefined,
    len: usize = 0,
    clip: [4]f32 = no_clip,
    /// Multiplies every colour's alpha.
    opacity: f32 = 1,
    /// Scale about a point (press feedback), then move.
    sx: f32 = 1,
    px: f32 = 0,
    py: f32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    /// Text gamma (coverage exponent), set per string by text.zig.
    text_gamma: f32 = 1,

    pub const no_clip: [4]f32 = .{ -1e6, -1e6, 1e6, 1e6 };

    pub fn reset(b: *Batch) void {
        b.len = 0;
        b.clip = no_clip;
        b.opacity = 1;
        b.resetTransform();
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
        if (inst.fill[3] < 0.5 / 255.0 and inst.border[3] < 0.5 / 255.0) return;
        b.items[b.len] = inst;
        b.len += 1;
    }

    /// A rounded rectangle; `squircle` gives continuous (Apple-style) corners.
    pub fn rect(b: *Batch, r: [4]f32, radius: f32, fill: Color, squircle: bool) void {
        b.box(r, @splat(radius), fill, .{ 0, 0, 0, 0 }, 0, squircle);
    }

    pub fn box(b: *Batch, r: [4]f32, radii: [4]f32, fill: Color, border: Color, border_w: f32, squircle: bool) void {
        b.push(.{
            .rect = b.mapRect(r),
            .radii = .{ radii[0] * b.sx, radii[1] * b.sx, radii[2] * b.sx, radii[3] * b.sx },
            .fill = b.col(fill),
            .border = b.col(border),
            .params = .{ border_w * b.sx, @floatFromInt(@backingInt(Kind.rect)), 0, if (squircle) flag_squircle else 0 },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// A rounded rectangle shading from `top` to `bottom`.
    pub fn gradient(b: *Batch, r: [4]f32, radius: f32, top: Color, bottom: Color) void {
        b.push(.{
            .rect = b.mapRect(r),
            .radii = @splat(radius * b.sx),
            .fill = b.col(top),
            .border = b.col(bottom),
            .params = .{ 0, @floatFromInt(@backingInt(Kind.rect)), 0, flag_gradient },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// A glyph: atlas box `uv` (texels) drawn at `r`, snapped to whole pixels at scale 1.
    pub fn glyph(b: *Batch, r: [4]f32, uv: [4]f32, k: Color) void {
        var m = b.mapRect(r);
        if (b.sx == 1) {
            m[0] = @round(m[0]);
            m[1] = @round(m[1]);
        }
        b.push(.{
            .rect = m,
            .radii = @splat(0),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@backingInt(Kind.glyph)), b.text_gamma, 0 },
            .extra = uv,
            .clip = b.clip,
        });
    }

    /// An arc around (`cx`, `cy`) of `radius` (its centre line), `width` wide, from `a0` to `a1`
    /// radians clockwise from twelve o'clock, with round ends.
    pub fn arc(b: *Batch, cx: f32, cy: f32, radius: f32, width: f32, a0: f32, a1: f32, k: Color) void {
        if (a1 - a0 < 1e-4) return;
        const reach = radius + width / 2 + 1;
        b.push(.{
            .rect = b.mapRect(.{ cx - reach, cy - reach, reach * 2, reach * 2 }),
            .radii = @splat(0),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@backingInt(Kind.arc)), 0, 0 },
            .extra = .{ a0, a1, radius * b.sx, width * b.sx },
            .clip = b.clip,
        });
    }

    /// A line from (x0, y0) to (x1, y1), `width` wide, with round ends.
    pub fn line(b: *Batch, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, k: Color) void {
        const ax0 = b.tx(x0);
        const ay0 = b.ty(y0);
        const ax1 = b.tx(x1);
        const ay1 = b.ty(y1);
        const w = width * b.sx;
        const hw = w / 2;
        b.push(.{
            .rect = .{ @min(ax0, ax1) - hw - 1, @min(ay0, ay1) - hw - 1, @abs(ax1 - ax0) + w + 2, @abs(ay1 - ay0) + w + 2 },
            .radii = @splat(0),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@backingInt(Kind.line)), hw, 0 },
            .extra = .{ ax0, ay0, ax1, ay1 },
            .clip = b.clip,
        });
    }
};

// Little passes from vertex to fragment (a tiled GPU pays per varying per pixel): a local
// position, four kind-specific floats and packed colours, as in Tempo.
const vertex_src =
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
    \\  float pad = kind == 2 ? 0.0 : 1.0;
    \\  // Clipped here, so nothing outside the clip is ever shaded.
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

const fragment_src =
    \\#version 320 es
    \\precision highp float;
    \\precision highp int;
    \\uniform mediump sampler2D u_atlas;
    \\in vec2 v_q;
    \\flat in vec4 v_a;
    \\flat in highp uvec4 v_b;
    \\out mediump vec4 o;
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
    \\  if (kind == 0u) {
    \\    vec2 hs = v_a.xy;
    \\    float bw = v_a.z;
    \\    if ((flags & 4u) != 0u) col = mix(col, unpackUnorm4x8(v_b.y), clamp(q.y / (2.0 * hs.y) + 0.5, 0.0, 1.0));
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
    \\      if (bw > 0.0 && (flags & 4u) == 0u) {
    \\        mediump vec4 bc = unpackUnorm4x8(v_b.y);
    \\        mediump float inside = clamp(0.5 - (d + bw), 0.0, 1.0);
    \\        mediump vec4 over_border = vec4(bc.rgb + col.rgb * (1.0 - bc.a), bc.a + col.a * (1.0 - bc.a));
    \\        col = mix(over_border, col, inside);
    \\      }
    \\      cov = clamp(0.5 - d, 0.0, 1.0);
    \\    }
    \\  } else if (kind == 2u) {
    \\    cov = pow(texture(u_atlas, q / vec2(textureSize(u_atlas, 0))).r, v_a.x);
    \\  } else if (kind == 3u) {
    \\    float R = v_a.z, hw = v_a.w;
    \\    float d = abs(length(q) - R) - hw;
    \\    // On the ring's band (where the round ends lie too) the angle decides; off it, nothing.
    \\    if (d < 1.0 && v_a.y - v_a.x < 6.2831) {
    \\      float rel = mod(atan(q.x, -q.y) - v_a.x, 6.2831853);
    \\      if (rel > v_a.y - v_a.x) {
    \\        vec2 c0 = R * vec2(sin(v_a.x), -cos(v_a.x));
    \\        vec2 c1 = R * vec2(sin(v_a.y), -cos(v_a.y));
    \\        d = min(length(q - c0), length(q - c1)) - hw;
    \\      }
    \\    }
    \\    cov = clamp(0.5 - d, 0.0, 1.0);
    \\  } else {
    \\    vec2 ba = v_a.xy;
    \\    float h = clamp(dot(q, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    \\    cov = clamp(0.5 - (length(q - ba * h) - v_a.z), 0.0, 1.0);
    \\  }
    \\  o = col * cov;
    \\}
;

const MAP_PERSISTENT = 0x0040;
const MAP_COHERENT = 0x0080;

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
    u_atlas: c.GLint = 0,
    atlas: c.GLuint = 0,
    ring_i: usize = 0,
    fences: [ring_parts]c.GLsync = @splat(null),
    /// The instance ring mapped once for good (EXT_buffer_storage), when the driver has it.
    mapped: ?[*]u8 = null,

    /// When each frame was ready (EGL_ANDROID_get_frame_timestamps), for the performance hint.
    stamps: ?Stamps = null,
    /// Frames whose ready time arrived at the start of this frame's render, oldest first.
    done: [Stamps.depth]Stamps.Done = undefined,
    done_len: usize = 0,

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
        // Ready (`surface` set) only once it's current and the program is built: a failure
        // leaves no half-made state behind that `ready()` would draw with.
        const surface = c.eglCreateWindowSurface(g.display, g.config, window, null);
        if (surface == null) return error.Surface;
        errdefer {
            _ = c.eglMakeCurrent(g.display, null, null, null);
            _ = c.eglDestroySurface(g.display, surface);
        }
        if (c.eglMakeCurrent(g.display, surface, surface, g.context) == 0) return error.MakeCurrent;
        if (g.prog == 0) try g.build();
        _ = c.eglSwapInterval(g.display, 1);
        g.stamps = Stamps.init(g.display, surface);
        g.surface = surface;
        g.refreshSize();
    }

    /// The window's size now (it can change with no new surface: a resized window).
    pub fn refreshSize(g: *Gpu) void {
        if (g.surface == null) return;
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

    /// Full teardown on activity destroy.
    pub fn deinit(g: *Gpu) void {
        if (g.display == null) return;
        if (g.context != null) {
            if (g.surface != null) {
                _ = c.eglMakeCurrent(g.display, g.surface, g.surface, g.context);
            } else {
                _ = c.eglMakeCurrent(g.display, null, null, g.context);
            }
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
            g.* = .{ .display = g.display, .context = g.context, .surface = g.surface };
        }
        _ = c.eglMakeCurrent(g.display, null, null, null);
        if (g.surface != null) _ = c.eglDestroySurface(g.display, g.surface);
        if (g.context != null) _ = c.eglDestroyContext(g.display, g.context);
        _ = c.eglTerminate(g.display);
        g.* = .{};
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
        g.prog = try program(vertex_src, fragment_src);
        g.u_screen = c.glGetUniformLocation(g.prog, "u_screen");
        g.u_atlas = c.glGetUniformLocation(g.prog, "u_atlas");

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
        if (storage != null) {
            const flags = c.GL_MAP_WRITE_BIT | MAP_PERSISTENT | MAP_COHERENT;
            storage.?(c.GL_ARRAY_BUFFER, ring_bytes, null, flags);
            if (c.glMapBufferRange(c.GL_ARRAY_BUFFER, 0, ring_bytes, flags)) |p| g.mapped = @ptrCast(p);
        }
        if (g.mapped == null) c.glBufferData(c.GL_ARRAY_BUFFER, ring_bytes, null, c.GL_DYNAMIC_DRAW);
        for (0..7) |i| {
            const loc: c.GLuint = @intCast(i + 1);
            c.glEnableVertexAttribArray(loc);
            c.glVertexAttribFormat(loc, 4, c.GL_FLOAT, c.GL_FALSE, @intCast(i * 16));
            c.glVertexAttribBinding(loc, 1);
        }
        c.glVertexBindingDivisor(1, 1);

        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glDisable(c.GL_DEPTH_TEST);
        c.glDisable(c.GL_DITHER);
        const r_raw = c.glGetString(c.GL_RENDERER);
        const renderer: [*:0]const u8 = if (r_raw != null) @ptrCast(r_raw) else "?";
        log.info("gpu: {s}, instance ring {s}", .{ renderer, if (g.mapped != null) "persistently mapped" else "mapped per frame" });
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
    }

    /// Draws `batch` over `clear`: one pass, one draw call. False when the GPU still holds the
    /// ring part this frame needs (then nothing was drawn, and there's nothing to present).
    pub fn render(g: *Gpu, batch: *const Batch, clear: Color) bool {
        g.done_len = if (g.stamps) |*st| st.collect(g.display, g.surface, &g.done) else 0;
        c.glBindVertexArray(g.vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, g.inst_vbo);
        const next = (g.ring_i + 1) % ring_parts;
        if (g.fences[next]) |sync| {
            // Three frames back: done long ago, unless the GPU is far behind. Writing over a part
            // it's still reading would corrupt that frame, so a part not yet free skips this one.
            const st = c.glClientWaitSync(sync, c.GL_SYNC_FLUSH_COMMANDS_BIT, 50 * std.time.ns_per_ms);
            if (st != c.GL_ALREADY_SIGNALED and st != c.GL_CONDITION_SATISFIED) {
                log.warn("gpu: instance ring part still in use ({x}); frame skipped", .{st});
                return false;
            }
            c.glDeleteSync(sync);
            g.fences[next] = null;
        }
        g.ring_i = next;
        const bytes = @sizeOf(Instance) * batch.len;
        const part: usize = g.ring_i * max_instances * @sizeOf(Instance);
        if (g.mapped) |m| {
            @memcpy(m[part..][0..bytes], std.mem.sliceAsBytes(batch.items[0..batch.len]));
        } else if (bytes > 0) {
            const access = c.GL_MAP_WRITE_BIT | c.GL_MAP_INVALIDATE_RANGE_BIT | c.GL_MAP_UNSYNCHRONIZED_BIT;
            if (c.glMapBufferRange(c.GL_ARRAY_BUFFER, @intCast(part), @intCast(bytes), access)) |p| {
                @memcpy(@as([*]u8, @ptrCast(p))[0..bytes], std.mem.sliceAsBytes(batch.items[0..batch.len]));
                _ = c.glUnmapBuffer(c.GL_ARRAY_BUFFER);
            } else c.glBufferSubData(c.GL_ARRAY_BUFFER, @intCast(part), @intCast(bytes), &batch.items);
        }
        c.glBindVertexBuffer(1, g.inst_vbo, @intCast(part), @sizeOf(Instance));

        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        c.glViewport(0, 0, @intFromFloat(g.width), @intFromFloat(g.height));
        c.glClearColor(clear[0], clear[1], clear[2], 1);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        if (batch.len > 0) {
            c.glUseProgram(g.prog);
            c.glUniform2f(g.u_screen, g.width, g.height);
            c.glUniform1i(g.u_atlas, 0);
            c.glActiveTexture(c.GL_TEXTURE0);
            c.glBindTexture(c.GL_TEXTURE_2D, g.atlas);
            c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, 4, @intCast(batch.len));
        }
        g.fences[g.ring_i] = c.glFenceSync(c.GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
        return true;
    }

    /// Shows the frame. `began`: when the frame's work began, for its ready time.
    pub fn present(g: *Gpu, began: u64) void {
        if (g.stamps) |*st| st.next(g.display, g.surface, began);
        _ = c.eglSwapBuffers(g.display, g.surface);
        if (g.stamps) |*st| st.cost(log.now() - began);
    }
};

fn compile(kind: c.GLenum, src: [*:0]const u8) c.GLuint {
    const s = c.glCreateShader(kind);
    const srcs = [_][*c]const u8{src};
    c.glShaderSource(s, 1, &srcs, null);
    c.glCompileShader(s);
    return s;
}

fn program(vs_src: [*:0]const u8, fs_src: [*:0]const u8) !c.GLuint {
    const vs = compile(c.GL_VERTEX_SHADER, vs_src);
    const fs = compile(c.GL_FRAGMENT_SHADER, fs_src);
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
/// (EGL_ANDROID_get_frame_timestamps), counted from the frame's start (see Tempo's gpu.zig).
pub const Stamps = struct {
    get_id: *const fn (c.EGLDisplay, c.EGLSurface, *c.EGLuint64KHR) callconv(.c) c.EGLBoolean,
    get_times: *const fn (c.EGLDisplay, c.EGLSurface, c.EGLuint64KHR, c.EGLint, [*]const c.EGLint, [*]c.EGLnsecsANDROID) callconv(.c) c.EGLBoolean,
    frames: [depth]Frame = @splat(.{}),
    head: usize = 0,

    pub const depth = 8;
    const Frame = struct { id: u64 = 0, start: u64 = 0, cpu_ns: u64 = 0, live: bool = false };
    pub const Done = struct { start: u64, cpu_ns: u64, ready_ns: u64 };
    const pending: c.EGLnsecsANDROID = -2;

    fn init(display: c.EGLDisplay, surface: c.EGLSurface) ?Stamps {
        const ext: [*:0]const u8 = c.eglQueryString(display, c.EGL_EXTENSIONS) orelse return null;
        if (std.mem.indexOf(u8, std.mem.span(ext), "EGL_ANDROID_get_frame_timestamps") == null) return null;
        const id_fn = c.eglGetProcAddress("eglGetNextFrameIdANDROID") orelse return null;
        const times_fn = c.eglGetProcAddress("eglGetFrameTimestampsANDROID") orelse return null;
        const supported_fn = c.eglGetProcAddress("eglGetFrameTimestampSupportedANDROID") orelse return null;
        const supported: *const fn (c.EGLDisplay, c.EGLSurface, c.EGLint) callconv(.c) c.EGLBoolean = @ptrCast(supported_fn);
        if (c.eglSurfaceAttrib(display, surface, c.EGL_TIMESTAMPS_ANDROID, c.EGL_TRUE) == 0) return null;
        if (supported(display, surface, c.EGL_RENDERING_COMPLETE_TIME_ANDROID) == 0) return null;
        return .{ .get_id = @ptrCast(id_fn), .get_times = @ptrCast(times_fn) };
    }

    fn next(st: *Stamps, display: c.EGLDisplay, surface: c.EGLSurface, start: u64) void {
        var id: c.EGLuint64KHR = 0;
        if (st.get_id(display, surface, &id) == 0) return;
        st.frames[st.head] = .{ .id = id, .start = start, .live = true };
        st.head = (st.head + 1) % st.frames.len;
    }

    fn cost(st: *Stamps, ns: u64) void {
        const last = &st.frames[(st.head + st.frames.len - 1) % st.frames.len];
        if (last.live) last.cpu_ns = ns;
    }

    fn collect(st: *Stamps, display: c.EGLDisplay, surface: c.EGLSurface, out: *[depth]Done) usize {
        const names = [_]c.EGLint{c.EGL_RENDERING_COMPLETE_TIME_ANDROID};
        var n: usize = 0;
        for (0..st.frames.len) |k| {
            const f = &st.frames[(st.head + k) % st.frames.len];
            if (!f.live) continue;
            var done: [1]c.EGLnsecsANDROID = .{0};
            if (st.get_times(display, surface, f.id, 1, &names, &done) == 0) {
                f.live = false;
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

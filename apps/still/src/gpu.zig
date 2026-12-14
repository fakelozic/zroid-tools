//! Drawing, with EGL and OpenGL ES 3: the camera's live frames straight from its buffers (no
//! copies: each buffer is wrapped as a texture once and reused), and the controls as shapes
//! worked out per pixel (circles and rounded boxes with soft edges).

const std = @import("std");
const low_light = @import("low_light.zig");
const c = @import("c");
const log = @import("log.zig");

const TEXTURE_EXTERNAL = 0x8D65; // GL_TEXTURE_EXTERNAL_OES

pub const Rect = @import("layout.zig").Rect;

pub const Color = [4]f32;

/// How a live frame is drawn.
pub const FrameStyle = struct {
    /// The part of the picture shown: centre (0..1 across and down, as on screen) and size.
    crop: [4]f32 = .{ 0.5, 0.5, 1, 1 },
    /// Sharp edges glow green, to show what's in focus.
    peaking: bool = false,
    /// Rounded corners.
    radius: f32 = 0,
    /// Flipped left to right, as on screen (the front camera, like a mirror).
    mirror: bool = false,
};

/// A texture that can be drawn into.
const Target = struct {
    fbo: c.GLuint = 0,
    texture: c.GLuint = 0,
    w: i32 = 0,
    h: i32 = 0,
};

/// One picture at each blur level of `flip.zig` (0 sharp .. 3 fully blurred), standing upright
/// (their top row last). Each level about triples the blur of the one before, so blending two
/// neighbours reads as a blur between them rather than two pictures over each other.
pub const Blurred = struct {
    /// Half size, with mipmaps for the way down.
    sharp: Target = .{},
    /// An eighth, blurred once (about 14 screen pixels).
    light: Target = .{},
    /// A sixteenth, blurred to about 48 screen pixels.
    medium: Target = .{},
    /// A sixteenth, blurred to about 110 screen pixels: colours and light, no detail.
    heavy: Target = .{},
    /// Scratch for the passes at each size.
    scratch8: Target = .{},
    scratch16: Target = .{},
    ready: bool = false,

    pub const Which = enum { old, live };
};

/// A camera buffer and the EGL image made from it.
const Wrapped = struct {
    buffer: *c.AHardwareBuffer,
    image: c.EGLImageKHR,
};

pub const Gpu = struct {
    display: c.EGLDisplay = null,
    config: c.EGLConfig = null,
    context: c.EGLContext = null,
    surface: c.EGLSurface = null,
    width: f32 = 0,
    height: f32 = 0,

    vbo: c.GLuint = 0,
    preview_prog: c.GLuint = 0,
    preview_screen: c.GLint = 0,
    preview_rect: c.GLint = 0,
    preview_turn: c.GLint = 0,
    preview_crop: c.GLint = 0,
    preview_peaking: c.GLint = 0,
    preview_texel: c.GLint = 0,
    preview_radius: c.GLint = 0,
    preview_mirror: c.GLint = 0,
    glyph_prog: c.GLuint = 0,
    glyph_screen: c.GLint = 0,
    glyph_rect: c.GLint = 0,
    glyph_uv: c.GLint = 0,
    glyph_color: c.GLint = 0,
    shape_prog: c.GLuint = 0,
    shape_screen: c.GLint = 0,
    shape_rect: c.GLint = 0,
    shape_radius: c.GLint = 0,
    shape_stroke: c.GLint = 0,
    shape_angle: c.GLint = 0,
    shape_color: c.GLint = 0,
    image_prog: c.GLuint = 0,
    image_screen: c.GLint = 0,
    image_rect: c.GLint = 0,
    image_uv: c.GLint = 0,
    image_radius: c.GLint = 0,
    image_alpha: c.GLint = 0,
    image_angle: c.GLint = 0,
    blur_prog: c.GLuint = 0,
    blur_screen: c.GLint = 0,
    blur_rect: c.GLint = 0,
    blur_step: c.GLint = 0,
    frame_texture: c.GLuint = 0,
    meter_fbo: c.GLuint = 0,
    /// A change of camera: the last picture kept, and the new camera's picture, each at every
    /// blur level.
    old: Blurred = .{},
    live: Blurred = .{},
    meter_texture: c.GLuint = 0,

    /// The live frame on screen, held until the next replaces it.
    frame: ?*c.AImage = null,
    wrapped: [8]?Wrapped = @splat(null),
    next_slot: usize = 0,

    pub fn ready(self: *const Gpu) bool {
        return self.surface != null;
    }

    /// Draws into `window` from now on (made the first time: EGL, the shaders).
    pub fn attach(self: *Gpu, window: *c.ANativeWindow) !void {
        if (self.display == null) try self.start();
        self.surface = c.eglCreateWindowSurface(self.display, self.config, window, null);
        if (self.surface == null) return error.Surface;
        if (c.eglMakeCurrent(self.display, self.surface, self.surface, self.context) == 0) return error.MakeCurrent;
        if (self.vbo == 0) try self.build();
        var w: c.EGLint = 0;
        var h: c.EGLint = 0;
        _ = c.eglQuerySurface(self.display, self.surface, c.EGL_WIDTH, &w);
        _ = c.eglQuerySurface(self.display, self.surface, c.EGL_HEIGHT, &h);
        self.width = @floatFromInt(w);
        self.height = @floatFromInt(h);
    }

    /// Android can resize an existing window. The EGL surface can still report
    /// the previous buffer size until the next swap, so query the window.
    pub fn resized(self: *Gpu, window: *c.ANativeWindow) bool {
        if (!self.ready()) return false;
        const w: f32 = @floatFromInt(c.ANativeWindow_getWidth(window));
        const h: f32 = @floatFromInt(c.ANativeWindow_getHeight(window));
        if (w <= 0 or h <= 0 or (self.width == w and self.height == h)) return false;
        self.width = w;
        self.height = h;
        return true;
    }

    /// The window is going away: stop drawing into it (EGL and the shaders stay).
    pub fn detach(self: *Gpu) void {
        if (self.surface == null) return;
        _ = c.eglMakeCurrent(self.display, null, null, self.context);
        _ = c.eglDestroySurface(self.display, self.surface);
        self.surface = null;
    }

    /// Only at activity destruction, after all camera images have been released.
    /// This context has no sharing partner, so destroying it frees the GL objects too.
    pub fn deinit(self: *Gpu) void {
        if (self.display == null) return;
        _ = c.eglMakeCurrent(self.display, null, null, null);
        if (self.surface != null) _ = c.eglDestroySurface(self.display, self.surface);
        if (self.context != null) _ = c.eglDestroyContext(self.display, self.context);
        _ = c.eglTerminate(self.display);
        self.* = .{};
    }

    fn start(self: *Gpu) !void {
        self.display = c.eglGetDisplay(null);
        if (self.display == null or c.eglInitialize(self.display, null, null) == 0) return error.Egl;
        const attribs = [_]c.EGLint{
            c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_ES3_BIT_KHR,
            c.EGL_SURFACE_TYPE,    c.EGL_WINDOW_BIT,
            c.EGL_RED_SIZE,        8,
            c.EGL_GREEN_SIZE,      8,
            c.EGL_BLUE_SIZE,       8,
            c.EGL_NONE,
        };
        var n: c.EGLint = 0;
        if (c.eglChooseConfig(self.display, &attribs, &self.config, 1, &n) == 0 or n == 0) return error.Egl;
        const context_attribs = [_]c.EGLint{ c.EGL_CONTEXT_CLIENT_VERSION, 3, c.EGL_NONE };
        self.context = c.eglCreateContext(self.display, self.config, null, &context_attribs);
        if (self.context == null) return error.Egl;
    }

    fn build(self: *Gpu) !void {
        const quad = [_]f32{ 0, 0, 1, 0, 0, 1, 1, 1 };
        c.glGenBuffers(1, &self.vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(quad)), &quad, c.GL_STATIC_DRAW);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, null);

        self.preview_prog = try program(vertex_shader, preview_fragment);
        self.preview_screen = c.glGetUniformLocation(self.preview_prog, "screen");
        self.preview_rect = c.glGetUniformLocation(self.preview_prog, "rect");
        self.preview_turn = c.glGetUniformLocation(self.preview_prog, "turn");
        self.preview_crop = c.glGetUniformLocation(self.preview_prog, "crop");
        self.preview_peaking = c.glGetUniformLocation(self.preview_prog, "peaking");
        self.preview_texel = c.glGetUniformLocation(self.preview_prog, "texel");
        self.preview_radius = c.glGetUniformLocation(self.preview_prog, "radius");
        self.preview_mirror = c.glGetUniformLocation(self.preview_prog, "mirror");
        self.glyph_prog = try program(vertex_shader, glyph_fragment);
        self.glyph_screen = c.glGetUniformLocation(self.glyph_prog, "screen");
        self.glyph_rect = c.glGetUniformLocation(self.glyph_prog, "rect");
        self.glyph_uv = c.glGetUniformLocation(self.glyph_prog, "uv");
        self.glyph_color = c.glGetUniformLocation(self.glyph_prog, "color");
        self.shape_prog = try program(vertex_shader, shape_fragment);
        self.shape_screen = c.glGetUniformLocation(self.shape_prog, "screen");
        self.shape_rect = c.glGetUniformLocation(self.shape_prog, "rect");
        self.shape_radius = c.glGetUniformLocation(self.shape_prog, "radius");
        self.shape_stroke = c.glGetUniformLocation(self.shape_prog, "stroke");
        self.shape_color = c.glGetUniformLocation(self.shape_prog, "color");
        self.shape_angle = c.glGetUniformLocation(self.shape_prog, "angle");
        self.image_prog = try program(vertex_shader, image_fragment);
        self.image_screen = c.glGetUniformLocation(self.image_prog, "screen");
        self.image_rect = c.glGetUniformLocation(self.image_prog, "rect");
        self.image_uv = c.glGetUniformLocation(self.image_prog, "uv");
        self.image_radius = c.glGetUniformLocation(self.image_prog, "radius");
        self.image_alpha = c.glGetUniformLocation(self.image_prog, "alpha");
        self.image_angle = c.glGetUniformLocation(self.image_prog, "angle");

        self.blur_prog = try program(vertex_shader, blur_fragment);
        self.blur_screen = c.glGetUniformLocation(self.blur_prog, "screen");
        self.blur_rect = c.glGetUniformLocation(self.blur_prog, "rect");
        self.blur_step = c.glGetUniformLocation(self.blur_prog, "dir");

        c.glGenTextures(1, &self.frame_texture);
        c.glBindTexture(TEXTURE_EXTERNAL, self.frame_texture);
        c.glTexParameteri(TEXTURE_EXTERNAL, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(TEXTURE_EXTERNAL, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(TEXTURE_EXTERNAL, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(TEXTURE_EXTERNAL, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);

        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    }

    /// Shows `image` (a live frame) from now on; the one before goes back to the camera.
    pub fn setFrame(self: *Gpu, image: *c.AImage) void {
        var buffer: ?*c.AHardwareBuffer = null;
        if (c.AImage_getHardwareBuffer(image, &buffer) != c.AMEDIA_OK or buffer == null or self.surface == null) {
            c.AImage_delete(image);
            return;
        }
        const egl_image = self.wrap(buffer.?) orelse {
            c.AImage_delete(image);
            return;
        };
        c.glBindTexture(TEXTURE_EXTERNAL, self.frame_texture);
        c.glEGLImageTargetTexture2DOES(TEXTURE_EXTERNAL, egl_image);
        if (self.frame) |old| c.AImage_delete(old);
        self.frame = image;
    }

    fn wrap(self: *Gpu, buffer: *c.AHardwareBuffer) ?c.EGLImageKHR {
        for (self.wrapped) |w| if (w) |found| if (found.buffer == buffer) return found.image;
        const client = c.eglGetNativeClientBufferANDROID(buffer);
        const attribs = [_]c.EGLint{ c.EGL_IMAGE_PRESERVED_KHR, c.EGL_TRUE, c.EGL_NONE };
        const image = c.eglCreateImageKHR(self.display, null, c.EGL_NATIVE_BUFFER_ANDROID, client, &attribs);
        if (image == null) {
            log.err("gpu: can't wrap a camera buffer", .{});
            return null;
        }
        if (self.wrapped[self.next_slot]) |old| _ = c.eglDestroyImageKHR(self.display, old.image);
        self.wrapped[self.next_slot] = .{ .buffer = buffer, .image = image };
        self.next_slot = (self.next_slot + 1) % self.wrapped.len;
        return image;
    }

    /// Gives every camera buffer back (before the camera closes).
    pub fn dropFrames(self: *Gpu) void {
        if (self.frame) |f| c.AImage_delete(f);
        self.frame = null;
        for (&self.wrapped) |*w| if (w.*) |found| {
            _ = c.eglDestroyImageKHR(self.display, found.image);
            w.* = null;
        };
    }

    pub fn hasFrame(self: *const Gpu) bool {
        return self.frame != null;
    }

    /// Starts a frame, all of it `paper`.
    pub fn begin(self: *Gpu, paper: Color) void {
        c.glViewport(0, 0, @intFromFloat(self.width), @intFromFloat(self.height));
        c.glClearColor(paper[0], paper[1], paper[2], 1);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
    }

    pub fn end(self: *Gpu) void {
        _ = c.eglSwapBuffers(self.display, self.surface);
    }

    /// The live frame in `r`, turned by `degrees` (the sensor's orientation) to stand upright.
    /// `texel` is one camera pixel in texture units (for edge finding).
    pub fn drawFrame(self: *Gpu, r: Rect, degrees: i32, texel: [2]f32, style: FrameStyle) void {
        if (self.frame == null) return;
        c.glUseProgram(self.preview_prog);
        c.glUniform2f(self.preview_screen, self.width, self.height);
        c.glUniform4f(self.preview_rect, r.x, r.y, r.w, r.h);
        c.glUniform1i(self.preview_turn, @divFloor(@mod(degrees, 360), 90));
        c.glUniform4f(self.preview_crop, style.crop[0], style.crop[1], style.crop[2], style.crop[3]);
        c.glUniform1i(self.preview_peaking, @intFromBool(style.peaking));
        c.glUniform2f(self.preview_texel, texel[0], texel[1]);
        c.glUniform1f(self.preview_radius, style.radius);
        c.glUniform1i(self.preview_mirror, @intFromBool(style.mirror));
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(TEXTURE_EXTERNAL, self.frame_texture);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    /// Keeps the live frame as `drawFrame` would show it in `r`, at every blur level: the old
    /// picture that covers a change of camera. False when there's no frame to keep (what was
    /// kept before stays).
    pub fn snapshot(self: *Gpu, r: Rect, degrees: i32, mirror: bool) bool {
        return self.blurInto(&self.old, r, degrees, mirror);
    }

    /// The same for the new camera's picture, each frame while it sharpens. Call it before
    /// drawing on the screen begins: a tiled GPU then needn't save and reload the half-drawn
    /// screen.
    pub fn blurLive(self: *Gpu, r: Rect, degrees: i32, mirror: bool) bool {
        return self.blurInto(&self.live, r, degrees, mirror);
    }

    fn blurInto(self: *Gpu, b: *Blurred, r: Rect, degrees: i32, mirror: bool) bool {
        if (self.frame == null or self.surface == null or r.w < 1 or r.h < 1) return false;
        const w = self.width;
        const h = self.height;
        defer {
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
            self.width = w;
            self.height = h;
            c.glViewport(0, 0, @intFromFloat(w), @intFromFloat(h));
        }
        // Each pass covers its whole target with opaque pixels, so nothing needs clearing.
        const half = self.target(&b.sharp, r.w / 2, r.h / 2, true);
        self.drawFrame(half, degrees, .{ 0, 0 }, .{ .mirror = mirror });
        c.glBindTexture(c.GL_TEXTURE_2D, b.sharp.texture);
        c.glGenerateMipmap(c.GL_TEXTURE_2D);
        // Down to an eighth through the mipmaps, then a blur each way.
        const eighth = self.target(&b.light, r.w / 8, r.h / 8, false);
        _ = self.target(&b.scratch8, r.w / 8, r.h / 8, false);
        self.into(&b.light);
        self.photo(b.sharp.texture, eighth, upright, 0, 1, 0);
        self.blurBoth(&b.light, &b.scratch8, eighth, 1);
        // Half that again (each pixel the mean of four), blurred to the medium level, and the
        // heavy one from there: three times the medium blur in all.
        const sixteenth = self.target(&b.medium, r.w / 16, r.h / 16, false);
        _ = self.target(&b.scratch16, r.w / 16, r.h / 16, false);
        _ = self.target(&b.heavy, r.w / 16, r.h / 16, false);
        self.into(&b.medium);
        self.photo(b.light.texture, sixteenth, upright, 0, 1, 0);
        self.blurBoth(&b.medium, &b.scratch16, sixteenth, 3);
        self.into(&b.heavy);
        self.photo(b.medium.texture, sixteenth, upright, 0, 1, 0);
        self.blurBoth(&b.heavy, &b.scratch16, sixteenth, 13);
        b.ready = true;
        return true;
    }

    /// Blurs `t` across and down `times` times, through `scratch` (the same size), back into `t`.
    /// Each time widens the blur's sigma by about 1.7 texels (sigmas add as squares).
    fn blurBoth(self: *Gpu, t: *const Target, scratch: *const Target, r: Rect, times: usize) void {
        for (0..times) |_| {
            self.into(scratch);
            self.blurPass(t.texture, r, .{ 1 / r.w, 0 });
            self.into(t);
            self.blurPass(scratch.texture, r, .{ 0, 1 / r.h });
        }
    }

    /// A kept picture in `r`, `blur` levels blurred (0..3), `alpha` of it showing. `over_live`: the
    /// live frame is already drawn there and stands in for level 0, which is then left out.
    pub fn drawBlurred(self: *Gpu, which: Blurred.Which, r: Rect, radius: f32, alpha: f32, blur: f32, over_live: bool) void {
        const b = switch (which) {
            .old => &self.old,
            .live => &self.live,
        };
        if (!b.ready or alpha <= 0) return;
        const levels = [4]c.GLuint{ b.sharp.texture, b.light.texture, b.medium.texture, b.heavy.texture };
        const level = std.math.clamp(blur, 0, 3);
        const i: usize = @min(@as(usize, @intFromFloat(@floor(level))), 2);
        const frac = level - @as(f32, @floatFromInt(i));
        // The sharper of the two neighbours underneath, the blurrier faded in over it.
        if (frac < 1 and !(i == 0 and over_live)) self.photo(levels[i], r, upright, radius, alpha, 0);
        if (frac > 0) self.photo(levels[i + 1], r, upright, radius, alpha * frac, 0);
    }

    /// `t`, `w` by `h` (made or remade to that size), bound to draw into. The rect that fills it.
    fn target(self: *Gpu, t: *Target, w: f32, h: f32, mipmaps: bool) Rect {
        const iw: i32 = @max(8, @as(i32, @intFromFloat(@round(w))));
        const ih: i32 = @max(8, @as(i32, @intFromFloat(@round(h))));
        if (t.fbo == 0 or t.w != iw or t.h != ih) {
            if (t.texture == 0) c.glGenTextures(1, &t.texture);
            if (t.fbo == 0) c.glGenFramebuffers(1, &t.fbo);
            c.glBindTexture(c.GL_TEXTURE_2D, t.texture);
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, iw, ih, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, if (mipmaps) c.GL_LINEAR_MIPMAP_LINEAR else c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, t.fbo);
            c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, t.texture, 0);
            t.w = iw;
            t.h = ih;
        }
        self.into(t);
        return .{ .x = 0, .y = 0, .w = @floatFromInt(iw), .h = @floatFromInt(ih) };
    }

    fn into(self: *Gpu, t: *const Target) void {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, t.fbo);
        c.glViewport(0, 0, t.w, t.h);
        self.width = @floatFromInt(t.w);
        self.height = @floatFromInt(t.h);
    }

    /// One way of a Gaussian blur: `texture` drawn into `r`, `step` (texture units) apart.
    fn blurPass(self: *Gpu, texture: c.GLuint, r: Rect, step: [2]f32) void {
        c.glUseProgram(self.blur_prog);
        c.glUniform2f(self.blur_screen, self.width, self.height);
        c.glUniform4f(self.blur_rect, r.x, r.y, r.w, r.h);
        c.glUniform2f(self.blur_step, step[0], step[1]);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, texture);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    pub const Measure = struct {
        /// Center-weighted display luma (0..1), for exposure metering.
        luma: f32,
        /// Display luma (0..1) inside the tapped focus ring, if a point is active.
        spot_luma: f32,
        /// Fraction of pixels near clipping (max channel > 0.93), to protect highlights.
        highlight_pct: f32,
        /// Fraction of non-dark pixels pushed strongly blue (detects over-cooled screens/shadows).
        blue_cast: f32,
        /// Neutral-weighted daylight-referenced linear RGB means, for auto white balance.
        r: f32,
        g: f32,
        b: f32,
        wb_weight: f32,
    };

    /// Measures the live frame's brightness (center-weighted and optional tapped spot) and
    /// daylight-referenced neutral-weighted linear RGB by drawing it small (64×48) off screen.
    pub fn measure(self: *Gpu, degrees: i32, mirror: bool, spot: ?[2]f32, wb_shift: [2]f32, motion: ?*low_light.Motion) ?Measure {
        if (self.frame == null or self.surface == null) return null;
        const mw = low_light.width;
        const mh = low_light.height;
        if (self.meter_fbo == 0) {
            c.glGenTextures(1, &self.meter_texture);
            c.glBindTexture(c.GL_TEXTURE_2D, self.meter_texture);
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, mw, mh, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
            c.glGenFramebuffers(1, &self.meter_fbo);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.meter_fbo);
            c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, self.meter_texture, 0);
        }
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.meter_fbo);
        defer c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        c.glViewport(0, 0, mw, mh);
        const w = self.width;
        const h = self.height;
        self.width = mw;
        self.height = mh;
        self.drawFrame(.{ .x = 0, .y = 0, .w = mw, .h = mh }, degrees, .{ 0, 0 }, .{ .mirror = mirror });
        self.width = w;
        self.height = h;
        var px: [mw * mh * 4]u8 = undefined;
        c.glReadPixels(0, 0, mw, mh, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &px);
        if (motion) |m| m.observe(&px, log.now());
        var sum: f32 = 0;
        var weights: f32 = 0;
        var spot_sum: f32 = 0;
        var spot_w: f32 = 0;
        var highlights: f32 = 0;
        var blue_px: f32 = 0;
        const sx: f32 = if (spot) |p| p[0] * @as(f32, mw) else -100;
        // OpenGL glReadPixels y=0 is bottom of the viewport, while screen spot[1]=0 is top.
        const sy: f32 = if (spot) |p| (1.0 - p[1]) * @as(f32, mh) else -100;
        const inv_sr: f32 = 1.0 / @max(wb_shift[0], 0.2);
        const inv_sb: f32 = 1.0 / @max(wb_shift[1], 0.2);
        var wb_r: f32 = 0;
        var wb_g: f32 = 0;
        var wb_b: f32 = 0;
        var wb_w: f32 = 0;
        for (0..mh) |y| for (0..mw) |x| {
            const i = (y * mw + x) * 4;
            const sr = @as(f32, @floatFromInt(px[i])) / 255.0;
            const sg = @as(f32, @floatFromInt(px[i + 1])) / 255.0;
            const sb = @as(f32, @floatFromInt(px[i + 2])) / 255.0;
            const luma = 0.299 * sr + 0.587 * sg + 0.114 * sb;
            if (@max(sr, @max(sg, sb)) > 0.93) highlights += 1;
            const middle = x >= mw / 4 and x < mw * 3 / 4 and y >= mh / 4 and y < mh * 3 / 4;
            const k: f32 = if (middle) 2 else 1;
            sum += luma * k;
            weights += k;

            if (spot != null) {
                // 64x48 holds the portrait 3:4 picture squeezed sideways: one picture-width is
                // 64 px across but only 36 px (48 * 3/4) down, so the radii are 6 and 6 * 36/64
                // to keep the spot round on screen (about the ring's size).
                const dx = ((@as(f32, @floatFromInt(x)) + 0.5) - sx) / 6.0;
                const dy = ((@as(f32, @floatFromInt(y)) + 0.5) - sy) / 3.375;
                if (dx * dx + dy * dy <= 1.0) {
                    spot_sum += luma;
                    spot_w += 1;
                }
            }

            // Linearize sRGB (~gamma 2.2) and undo current WB shift relative to D65 so
            // neutrality weights cannot run away in a positive-feedback loop on coloured walls.
            const lr = sr * sr;
            const lg = sg * sg;
            const lb = sb * sb;
            const llum = 0.299 * lr + 0.587 * lg + 0.114 * lb;
            if (llum > 0.01 and lb > lr * 1.8 and lb > lg * 1.35) blue_px += 1;
            const dr = lr * inv_sr;
            const dg = lg;
            const db = lb * inv_sb;
            const dlum = 0.299 * dr + 0.587 * dg + 0.114 * db;
            const dmx = @max(dr, @max(dg, db));
            const dmn = @min(dr, @min(dg, db));
            const omx = @max(lr, @max(lg, lb));
            if (dlum > 0.008 and omx < 0.90) {
                const dsat = (dmx - dmn) / (dmx + 0.008);
                // Strongly favour truly neutral D65 surfaces (including dark neutral monitors)
                // over saturated coloured walls.
                const wk = std.math.sqrt(dlum) / (dsat * dsat * dsat + 0.006);
                wb_r += dr * wk;
                wb_g += dg * wk;
                wb_b += db * wk;
                wb_w += wk;
            }
        };
        const total: f32 = @floatFromInt(mw * mh);
        return .{
            .luma = sum / weights,
            .spot_luma = if (spot_w > 0) spot_sum / spot_w else sum / weights,
            .highlight_pct = highlights / total,
            .blue_cast = blue_px / total,
            .r = if (wb_w > 0) wb_r / wb_w else 0,
            .g = if (wb_w > 0) wb_g / wb_w else 0,
            .b = if (wb_w > 0) wb_b / wb_w else 0,
            .wb_weight = wb_w,
        };
    }

    /// A texture of coverage (one byte a pixel, rows `stride` apart), with mipmaps: for text.
    pub fn uploadCoverage(self: *Gpu, w: i32, h: i32, stride: i32, pixels: [*]const u8) c.GLuint {
        _ = self;
        var t: c.GLuint = 0;
        c.glGenTextures(1, &t);
        c.glBindTexture(c.GL_TEXTURE_2D, t);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glPixelStorei(c.GL_UNPACK_ROW_LENGTH, stride);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_R8, w, h, 0, c.GL_RED, c.GL_UNSIGNED_BYTE, pixels);
        c.glPixelStorei(c.GL_UNPACK_ROW_LENGTH, 0);
        c.glGenerateMipmap(c.GL_TEXTURE_2D);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR_MIPMAP_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        return t;
    }

    /// A texture of colour (RGBA, premultiplied, rows `stride` bytes apart), with mipmaps: photos.
    pub fn uploadImage(self: *Gpu, w: u32, h: u32, stride: u32, pixels: [*]const u8) c.GLuint {
        _ = self;
        var t: c.GLuint = 0;
        c.glGenTextures(1, &t);
        c.glBindTexture(c.GL_TEXTURE_2D, t);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 4);
        c.glPixelStorei(c.GL_UNPACK_ROW_LENGTH, @intCast(stride / 4));
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, @intCast(w), @intCast(h), 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, pixels);
        c.glPixelStorei(c.GL_UNPACK_ROW_LENGTH, 0);
        c.glGenerateMipmap(c.GL_TEXTURE_2D);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR_MIPMAP_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        return t;
    }

    pub fn dropTexture(self: *Gpu, t: c.GLuint) void {
        _ = self;
        var tex = t;
        if (tex != 0) c.glDeleteTextures(1, &tex);
    }

    /// The part `uv` (left, top, right, bottom in 0..1) of a photo's texture, drawn in `r`,
    /// turned `angle` radians about its middle, corners rounded by `radius`.
    pub fn photo(self: *Gpu, texture: c.GLuint, r: Rect, uv: [4]f32, radius: f32, alpha: f32, angle: f32) void {
        c.glUseProgram(self.image_prog);
        c.glUniform2f(self.image_screen, self.width, self.height);
        c.glUniform4f(self.image_rect, r.x, r.y, r.w, r.h);
        c.glUniform4f(self.image_uv, uv[0], uv[1], uv[2], uv[3]);
        c.glUniform1f(self.image_radius, radius);
        c.glUniform1f(self.image_alpha, alpha);
        c.glUniform1f(self.image_angle, angle);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, texture);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    /// One letter: the part `uv` of `texture`, drawn in `r`.
    pub fn glyph(self: *Gpu, texture: c.GLuint, r: Rect, uv: [4]f32, color: Color) void {
        c.glUseProgram(self.glyph_prog);
        c.glUniform2f(self.glyph_screen, self.width, self.height);
        c.glUniform4f(self.glyph_rect, r.x, r.y, r.w, r.h);
        c.glUniform4f(self.glyph_uv, uv[0], uv[1], uv[2], uv[3]);
        c.glUniform4f(self.glyph_color, color[0], color[1], color[2], color[3]);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, texture);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    /// A rounded box (a circle when `radius` is half its size): filled, or a ring `stroke` wide.
    pub fn shape(self: *Gpu, r: Rect, radius: f32, stroke: f32, color: Color) void {
        self.shapeTurned(r, radius, stroke, color, 0);
    }

    /// `shape`, turned `angle` radians clockwise about its middle.
    pub fn shapeTurned(self: *Gpu, r: Rect, radius: f32, stroke: f32, color: Color, angle: f32) void {
        c.glUseProgram(self.shape_prog);
        c.glUniform1f(self.shape_angle, angle);
        c.glUniform2f(self.shape_screen, self.width, self.height);
        c.glUniform4f(self.shape_rect, r.x, r.y, r.w, r.h);
        c.glUniform1f(self.shape_radius, radius);
        c.glUniform1f(self.shape_stroke, stroke);
        c.glUniform4f(self.shape_color, color[0], color[1], color[2], color[3]);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    pub fn circle(self: *Gpu, cx: f32, cy: f32, radius: f32, stroke: f32, color: Color) void {
        self.shape(.{ .x = cx - radius, .y = cy - radius, .w = radius * 2, .h = radius * 2 }, radius, stroke, color);
    }

    /// A line `len` long and `width` wide with round ends, centred on (cx, cy), at `angle`
    /// radians clockwise from level.
    pub fn line(self: *Gpu, cx: f32, cy: f32, len: f32, width: f32, angle: f32, color: Color) void {
        self.shapeTurned(.{ .x = cx - len / 2, .y = cy - width / 2, .w = len, .h = width }, width / 2, 0, color, angle);
    }
};

/// A texture drawn into stands upright with its top row last (GL's rows go up): sample it with
/// its top at v = 1.
const upright = [4]f32{ 0, 1, 1, 0 };

const vertex_shader =
    \\#version 300 es
    \\layout(location = 0) in vec2 corner;
    \\uniform vec2 screen;
    \\uniform vec4 rect;
    \\uniform float angle;
    \\out vec2 at;
    \\out vec2 px;
    \\void main() {
    \\    at = corner;
    \\    px = corner * rect.zw;
    \\    vec2 half_size = rect.zw * 0.5;
    \\    vec2 local = px - half_size;
    \\    float s = sin(angle);
    \\    float k = cos(angle);
    \\    vec2 p = rect.xy + half_size + vec2(local.x * k - local.y * s, local.x * s + local.y * k);
    \\    gl_Position = vec4(p.x / screen.x * 2.0 - 1.0, 1.0 - p.y / screen.y * 2.0, 0.0, 1.0);
    \\}
;

// `at` runs 0..1 across and down the rect on screen; the sensor's picture is turned from that.
const preview_fragment =
    \\#version 300 es
    \\#extension GL_OES_EGL_image_external_essl3 : require
    \\precision highp float;
    \\uniform samplerExternalOES frame;
    \\uniform int turn;
    \\uniform vec4 rect;
    \\uniform vec4 crop;
    \\uniform int peaking;
    \\uniform vec2 texel;
    \\uniform float radius;
    \\uniform int mirror;
    \\in vec2 at;
    \\in vec2 px;
    \\out vec4 color;
    \\float lum(vec2 uv) { return dot(texture(frame, uv).rgb, vec3(0.299, 0.587, 0.114)); }
    \\void main() {
    \\    vec2 a = crop.xy + (at - 0.5) * crop.zw;
    \\    if (mirror == 1) a.x = 1.0 - a.x;
    \\    vec2 uv = a;
    \\    if (turn == 1) uv = vec2(a.y, 1.0 - a.x);
    \\    else if (turn == 2) uv = vec2(1.0 - a.x, 1.0 - a.y);
    \\    else if (turn == 3) uv = vec2(1.0 - a.y, a.x);
    \\    vec3 rgb = texture(frame, uv).rgb;
    \\    if (peaking == 1) {
    \\        // Sobel: how steeply brightness changes here; in focus, edges are steep.
    \\        float tl = lum(uv + texel * vec2(-1.0, -1.0));
    \\        float t = lum(uv + texel * vec2(0.0, -1.0));
    \\        float tr = lum(uv + texel * vec2(1.0, -1.0));
    \\        float l = lum(uv + texel * vec2(-1.0, 0.0));
    \\        float r = lum(uv + texel * vec2(1.0, 0.0));
    \\        float bl = lum(uv + texel * vec2(-1.0, 1.0));
    \\        float b = lum(uv + texel * vec2(0.0, 1.0));
    \\        float br = lum(uv + texel * vec2(1.0, 1.0));
    \\        float gx = tr + 2.0 * r + br - tl - 2.0 * l - bl;
    \\        float gy = bl + 2.0 * b + br - tl - 2.0 * t - tr;
    \\        float edge = smoothstep(0.3, 0.55, sqrt(gx * gx + gy * gy));
    \\        rgb = mix(rgb, vec3(0.2, 1.0, 0.3), edge);
    \\    }
    \\    float alpha = 1.0;
    \\    if (radius > 0.0) {
    \\        vec2 half_size = rect.zw * 0.5;
    \\        vec2 q = abs(px - half_size) - half_size + radius;
    \\        float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    \\        alpha = clamp(0.5 - d, 0.0, 1.0);
    \\    }
    \\    color = vec4(rgb * alpha, alpha);
    \\}
;

// A 9-tap Gaussian (sigma about 2 texels) along `dir`, in five fetches: the outer pairs are each
// read between their two texels, where linear filtering mixes them in the right amounts.
const blur_fragment =
    \\#version 300 es
    \\precision highp float;
    \\uniform sampler2D img;
    \\uniform vec2 dir;
    \\in vec2 at;
    \\in vec2 px;
    \\out vec4 outColor;
    \\void main() {
    \\    vec2 uv = vec2(at.x, 1.0 - at.y);
    \\    vec4 sum = texture(img, uv) * 0.2270270270;
    \\    sum += (texture(img, uv + dir * 1.3846153846) + texture(img, uv - dir * 1.3846153846)) * 0.3162162162;
    \\    sum += (texture(img, uv + dir * 3.2307692308) + texture(img, uv - dir * 3.2307692308)) * 0.0702702703;
    \\    outColor = sum;
    \\}
;

const glyph_fragment =
    \\#version 300 es
    \\precision highp float;
    \\uniform sampler2D atlas;
    \\uniform vec4 uv;
    \\uniform vec4 color;
    \\in vec2 at;
    \\in vec2 px;
    \\out vec4 outColor;
    \\void main() {
    \\    float a = texture(atlas, mix(uv.xy, uv.zw, at)).r * color.a;
    \\    outColor = vec4(color.rgb * a, a);
    \\}
;

const image_fragment =
    \\#version 300 es
    \\precision highp float;
    \\uniform sampler2D img;
    \\uniform vec4 rect;
    \\uniform vec4 uv;
    \\uniform float radius;
    \\uniform float alpha;
    \\in vec2 at;
    \\in vec2 px;
    \\out vec4 outColor;
    \\void main() {
    \\    float a = alpha;
    \\    if (radius > 0.0) {
    \\        vec2 half_size = rect.zw * 0.5;
    \\        vec2 q = abs(px - half_size) - half_size + radius;
    \\        float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    \\        a *= clamp(0.5 - d, 0.0, 1.0);
    \\    }
    \\    outColor = texture(img, mix(uv.xy, uv.zw, at)) * a;
    \\}
;

const shape_fragment =
    \\#version 300 es
    \\precision highp float;
    \\uniform vec4 rect;
    \\uniform float radius;
    \\uniform float stroke;
    \\uniform vec4 color;
    \\in vec2 at;
    \\in vec2 px;
    \\out vec4 outColor;
    \\void main() {
    \\    vec2 half_size = rect.zw * 0.5;
    \\    vec2 q = abs(px - half_size) - half_size + radius;
    \\    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    \\    float a = stroke > 0.0 ? clamp(0.5 - (abs(d + stroke * 0.5) - stroke * 0.5), 0.0, 1.0)
    \\                         : clamp(0.5 - d, 0.0, 1.0);
    \\    outColor = vec4(color.rgb * color.a, color.a) * a;
    \\}
;

fn program(vertex: [*:0]const u8, fragment: [*:0]const u8) !c.GLuint {
    const vs = try shader(c.GL_VERTEX_SHADER, vertex);
    const fs = try shader(c.GL_FRAGMENT_SHADER, fragment);
    const p = c.glCreateProgram();
    c.glAttachShader(p, vs);
    c.glAttachShader(p, fs);
    c.glLinkProgram(p);
    c.glDeleteShader(vs);
    c.glDeleteShader(fs);
    var ok: c.GLint = 0;
    c.glGetProgramiv(p, c.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        var buf: [1024]u8 = undefined;
        var len: c.GLsizei = 0;
        c.glGetProgramInfoLog(p, buf.len, &len, &buf);
        log.err("gpu: link: {s}", .{buf[0..@intCast(len)]});
        return error.Shader;
    }
    return p;
}

fn shader(kind: c.GLenum, source: [*:0]const u8) !c.GLuint {
    const s = c.glCreateShader(kind);
    const sources = [1][*c]const u8{source};
    c.glShaderSource(s, 1, &sources, null);
    c.glCompileShader(s);
    var ok: c.GLint = 0;
    c.glGetShaderiv(s, c.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var buf: [1024]u8 = undefined;
        var len: c.GLsizei = 0;
        c.glGetShaderInfoLog(s, buf.len, &len, &buf);
        log.err("gpu: compile: {s}", .{buf[0..@intCast(len)]});
        return error.Shader;
    }
    return s;
}

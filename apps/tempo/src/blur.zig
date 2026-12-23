//! The coloured room behind the Glass look, and the frosted views of what lies under a pane.
//!
//! A veil is the page drawn again at a quarter of its size, then blurred down to 1/16 or 1/32 and
//! back up to 1/8 (dual Kawase, a few texture reads a pixel). It is made before the screen's own
//! pass, only over the area that shows it, and only when what lies there changed: behind an open
//! menu the page stands still, so its blur is made once and then only looked up.
//!
//! The room is smooth by itself, so it is worked out at 1/8 size, when its colours or its lights
//! move, and stretched over the screen.

const std = @import("std");
const c = @import("c");
const shaders = @import("shaders.zig");
const Room = shaders.Room;

pub const veils = 2;

/// Sizes of the textures, as parts of the screen: the redrawn page, then the steps down.
const divs = [_]i32{ 4, 8, 16, 32 };
const small = 8;
const n_tex = divs.len + 1 + veils;
const room_at = divs.len;
const veil_at = divs.len + 1;

pub const Blur = struct {
    down: Pass = .{},
    up: Pass = .{},
    light: c.GLuint = 0,
    light_u: [5]c.GLint = @splat(0),
    stretch: Pass = .{},
    vao: c.GLuint = 0,
    tex: [n_tex]c.GLuint = @splat(0),
    fbo: [n_tex]c.GLuint = @splat(0),
    w: i32 = 0,
    h: i32 = 0,
    /// What each veil, and the room, were last made from (0: nothing).
    made: [veils]u64 = @splat(0),
    room: ?Room = null,

    const Pass = struct { prog: c.GLuint = 0, tex: c.GLint = 0, at: c.GLint = 0 };

    pub fn build(b: *Blur, program: *const fn ([*:0]const u8, [*:0]const u8) anyerror!c.GLuint) !void {
        inline for (.{ &b.down, &b.up, &b.stretch }, .{ shaders.down_fs, shaders.up_fs, shaders.stretch_fs }) |p, src| {
            p.prog = try program(shaders.screen_vs, src);
            p.tex = c.glGetUniformLocation(p.prog, "u_tex");
            p.at = c.glGetUniformLocation(p.prog, "u_at");
        }
        b.light = try program(shaders.screen_vs, shaders.room_fs);
        for (&b.light_u, [_][*:0]const u8{ "u_top", "u_bottom", "u_pool", "u_pool_col", "u_ratio" }) |*u, name| u.* = c.glGetUniformLocation(b.light, name);
        c.glGenVertexArrays(1, &b.vao);
    }

    /// The textures, about 1.5 MB on a phone: made on first use, so a page with nothing over it
    /// in the light or dark look never pays for them.
    fn ensure(b: *Blur, w: i32, h: i32) void {
        if (b.fbo[0] != 0 and b.w == w and b.h == h) return;
        b.free();
        b.w = w;
        b.h = h;
        c.glGenTextures(n_tex, &b.tex);
        c.glGenFramebuffers(n_tex, &b.fbo);
        c.glActiveTexture(c.GL_TEXTURE1);
        for (0..n_tex) |i| {
            const s = b.size(i);
            c.glBindTexture(c.GL_TEXTURE_2D, b.tex[i]);
            c.glTexStorage2D(c.GL_TEXTURE_2D, 1, c.GL_RGBA8, s[0], s[1]);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, b.fbo[i]);
            c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, b.tex[i], 0);
        }
    }

    pub fn free(b: *Blur) void {
        if (b.fbo[0] != 0) {
            c.glDeleteFramebuffers(n_tex, &b.fbo);
            c.glDeleteTextures(n_tex, &b.tex);
        }
        b.fbo = @splat(0);
        b.tex = @splat(0);
        b.made = @splat(0);
        b.room = null;
    }

    pub fn deinit(b: *Blur) void {
        b.free();
        for ([_]c.GLuint{ b.down.prog, b.up.prog, b.stretch.prog, b.light }) |p| if (p != 0) c.glDeleteProgram(p);
        if (b.vao != 0) c.glDeleteVertexArrays(1, &b.vao);
        b.* = .{};
    }

    fn size(b: *const Blur, i: usize) [2]i32 {
        const div = if (i < divs.len) divs[i] else small;
        return .{ @max(@divFloor(b.w, div), 1), @max(@divFloor(b.h, div), 1) };
    }

    /// Everything drawn next goes into texture `i`, whose old contents don't matter.
    fn into(b: *const Blur, i: usize) void {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, b.fbo[i]);
        const attachment = [_]c.GLenum{c.GL_COLOR_ATTACHMENT0};
        c.glInvalidateFramebuffer(c.GL_FRAMEBUFFER, 1, &attachment);
        const s = b.size(i);
        c.glViewport(0, 0, s[0], s[1]);
    }

    fn cover(b: *const Blur) void {
        c.glBindVertexArray(b.vao);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
    }

    /// Works the room out, if it isn't the one already there.
    pub fn light_room(b: *Blur, room: *const Room, w: i32, h: i32) void {
        b.ensure(w, h);
        if (b.room) |*had| if (std.mem.eql(u8, std.mem.asBytes(had), std.mem.asBytes(room))) return;
        b.room = room.*;
        c.glDisable(c.GL_BLEND);
        b.into(room_at);
        c.glUseProgram(b.light);
        c.glUniform3fv(b.light_u[0], 1, &room.top);
        c.glUniform3fv(b.light_u[1], 1, &room.bottom);
        c.glUniform3fv(b.light_u[2], 3, &room.pool[0][0]);
        c.glUniform3fv(b.light_u[3], 3, &room.pool_col[0][0]);
        c.glUniform1f(b.light_u[4], room.ratio);
        b.cover();
        c.glEnable(c.GL_BLEND);
    }

    /// The room over all of the current target, `alpha` of it.
    pub fn drawRoom(b: *const Blur, alpha: f32) void {
        if (alpha > 0.999) c.glDisable(c.GL_BLEND);
        c.glUseProgram(b.stretch.prog);
        c.glActiveTexture(c.GL_TEXTURE1);
        c.glBindTexture(c.GL_TEXTURE_2D, b.tex[room_at]);
        c.glUniform1i(b.stretch.tex, 1);
        c.glUniform2f(b.stretch.at, alpha, 0);
        b.cover();
        c.glEnable(c.GL_BLEND);
    }

    /// Ready to draw the page for veil `k` at a quarter size, inside `area` (x0, y0, x1, y1,
    /// screen pixels from the top left).
    pub fn begin(b: *Blur, w: i32, h: i32, area: [4]f32) void {
        b.ensure(w, h);
        c.glEnable(c.GL_SCISSOR_TEST);
        b.scissor(0, area);
        b.into(0);
    }

    /// The page is drawn: blurs it into veil `k`, `steps` halvings deep (2 or 3).
    pub fn finish(b: *Blur, k: usize, area: [4]f32, steps: usize) void {
        c.glDisable(c.GL_BLEND);
        for (0..steps) |i| b.step(&b.down, i, i + 1, area);
        var i = steps;
        while (i > 2) : (i -= 1) b.step(&b.up, i, i - 1, area);
        b.step(&b.up, 2, veil_at + k, area);
        c.glEnable(c.GL_BLEND);
        c.glDisable(c.GL_SCISSOR_TEST);
    }

    fn step(b: *const Blur, p: *const Pass, from: usize, to: usize, area: [4]f32) void {
        b.scissor(to, area);
        b.into(to);
        const s = b.size(from);
        c.glUseProgram(p.prog);
        c.glActiveTexture(c.GL_TEXTURE1);
        c.glBindTexture(c.GL_TEXTURE_2D, b.tex[from]);
        c.glUniform1i(p.tex, 1);
        c.glUniform2f(p.at, 1 / @as(f32, @floatFromInt(s[0])), 1 / @as(f32, @floatFromInt(s[1])));
        b.cover();
    }

    /// `area` in texture `i`, rounded outwards.
    fn scissor(b: *const Blur, i: usize, area: [4]f32) void {
        const s = b.size(i);
        const kx = @as(f32, @floatFromInt(s[0])) / @as(f32, @floatFromInt(b.w));
        const ky = @as(f32, @floatFromInt(s[1])) / @as(f32, @floatFromInt(b.h));
        const x0: i32 = @intFromFloat(@floor(@max(area[0], 0) * kx));
        const x1: i32 = @intFromFloat(@ceil(area[2] * kx));
        const y0: i32 = @intFromFloat(@floor(@max(area[1], 0) * ky));
        const y1: i32 = @intFromFloat(@ceil(area[3] * ky));
        c.glScissor(x0, s[1] - y1, @max(x1 - x0, 0), @max(y1 - y0, 0));
    }

    /// Veil `k`, for the shapes drawn next.
    pub fn bind(b: *const Blur, k: usize) void {
        c.glActiveTexture(c.GL_TEXTURE1);
        c.glBindTexture(c.GL_TEXTURE_2D, b.tex[veil_at + k]);
    }
};

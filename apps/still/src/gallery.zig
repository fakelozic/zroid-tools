//! still's own gallery: only the photos it took, newest first. A grid, and a viewer to swipe
//! through them, pinch or double-tap to zoom (all the way to the sensor's own pixels, to check
//! focus), share, see the settings a photo was taken with, or move it to the trash.

const std = @import("std");
const c = @import("c");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const Rect = gpu_mod.Rect;
const Layout = @import("layout.zig").Layout;
const Color = gpu_mod.Color;
const Font = @import("text.zig").Font;
const library = @import("library.zig");
const Size = library.Size;
const jni = @import("jni.zig");
const log = @import("log.zig");
const store = @import("store.zig");
const yellow = @import("overlay.zig").yellow;

pub const Tex = struct {
    tex: c.GLuint,
    w: u32,
    h: u32,
    /// The photo's own size.
    full_w: u32,
    full_h: u32,
};

const white: Color = .{ 1, 1, 1, 1 };
const grey: Color = .{ 1, 1, 1, 0.6 };
const columns = 3;
/// Thumbnails kept as textures at most (about 1 MB each).
const thumbs_kept = 90;
const double_tap_ns = 300 * std.time.ns_per_ms;
const toast_ns = 4 * std.time.ns_per_s;

const Finger = struct {
    x0: f32,
    y0: f32,
    x: f32,
    y: f32,
    at: u64,
    moved: bool = false,
    axis: enum { none, across, down } = .none,
    /// Speed, px/s, smoothed.
    vx: f32 = 0,
    vy: f32 = 0,
    t: u64,
};

const Pinch = struct {
    d0: f32,
    zoom0: f32,
    /// The point between the fingers at the start, and the photo's centre then.
    f0: [2]f32,
    c0: [2]f32,
};

const Toast = struct {
    photo: library.Photo,
    index: usize,
    until: u64,
};

const Info = struct {
    id: i64,
    buf: [512]u8 = undefined,
    len: usize = 0,
};

const Button = enum { back, share, info, delete, undo };

pub const Gallery = struct {
    view: enum { closed, grid, photo } = .closed,
    photos: std.ArrayList(library.Photo) = .empty,
    listed: bool = false,
    thumbs: std.AutoHashMapUnmanaged(i64, Tex) = .empty,
    /// Viewing size, for the photo shown and its neighbours.
    fulls: std.AutoHashMapUnmanaged(i64, Tex) = .empty,
    /// Every pixel, for the photo shown while zoomed in.
    max: ?struct { id: i64, t: Tex } = null,
    /// Decodes asked for and not yet in (keyed id * 4 + size).
    asked: std.AutoHashMapUnmanaged(i64, void) = .empty,

    w: f32 = 0,
    h: f32 = 0,
    dp: f32 = 1,
    header_y: f32 = 0,
    bottom_inset: f32 = 0,
    /// The grid: how far it's scrolled, and its fling speed (px/s).
    scroll: f32 = 0,
    velocity: f32 = 0,
    /// The viewer: which photo, how it's zoomed and moved, and how far it's swiped aside;
    /// each eases towards its `_to`.
    index: usize = 0,
    zoom: f32 = 1,
    pan: [2]f32 = .{ 0, 0 },
    slide: f32 = 0,
    zoom_to: f32 = 1,
    pan_to: [2]f32 = .{ 0, 0 },
    slide_to: f32 = 0,
    chrome: bool = true,
    info: ?Info = null,
    toast: ?Toast = null,
    finger: ?Finger = null,
    pinch: ?Pinch = null,
    last_tap: u64 = 0,
    last_tap_xy: [2]f32 = .{ 0, 0 },
    pressed: ?Button = null,
    ticked: u64 = 0,

    // -----------------------------------------------------------------------------------------
    // Photos and their pictures

    /// Lists the photos again (and asks for the newest one's thumbnail, for the camera's
    /// gallery button).
    pub fn refresh(self: *Gallery, env: jni.Env) void {
        if (!library.isStarted()) return;
        library.list(env, &self.photos) catch |e| {
            log.err("gallery: listing failed: {t}", .{e});
            return;
        };
        self.listed = true;
        if (self.photos.items.len > 0) self.want(self.photos.items[0].id, .thumb);
        log.info("gallery: {d} photos", .{self.photos.items.len});
    }

    pub fn newest(self: *const Gallery) ?Tex {
        if (self.photos.items.len == 0) return null;
        return self.thumbs.get(self.photos.items[0].id);
    }

    fn want(self: *Gallery, id: i64, size: Size) void {
        const have = switch (size) {
            .thumb => self.thumbs.contains(id),
            .full => self.fulls.contains(id),
            .max => if (self.max) |m| m.id == id else false,
        };
        if (have) return;
        const key = id * 4 + @backingInt(size);
        if (self.asked.contains(key)) return;
        self.asked.put(std.heap.c_allocator, key, {}) catch return;
        library.want(id, size);
    }

    /// Takes in what the decoder finished. True if anything shown changed.
    pub fn receive(self: *Gallery, g: *Gpu) bool {
        _ = library.ready.take();
        var changed = false;
        while (library.take()) |d| {
            defer std.heap.c_allocator.free(d.pixels);
            _ = self.asked.remove(d.id * 4 + @backingInt(d.size));
            if (d.size == .thumb and d.fresh) self.added(d.id);
            if (!self.has(d.id)) continue;
            const t: Tex = .{ .tex = g.uploadImage(d.w, d.h, d.stride, d.pixels.ptr), .w = d.w, .h = d.h, .full_w = d.full_w, .full_h = d.full_h };
            switch (d.size) {
                .thumb => self.replace(g, &self.thumbs, d.id, t),
                .full => self.replace(g, &self.fulls, d.id, t),
                .max => {
                    if (self.max) |m| g.dropTexture(m.t.tex);
                    self.max = .{ .id = d.id, .t = t };
                },
            }
            changed = true;
        }
        if (changed) self.trim(g);
        return changed;
    }

    fn replace(self: *Gallery, g: *Gpu, map: *std.AutoHashMapUnmanaged(i64, Tex), id: i64, t: Tex) void {
        _ = self;
        const slot = map.getOrPut(std.heap.c_allocator, id) catch {
            g.dropTexture(t.tex);
            return;
        };
        if (slot.found_existing) g.dropTexture(slot.value_ptr.tex);
        slot.value_ptr.* = t;
    }

    fn has(self: *const Gallery, id: i64) bool {
        for (self.photos.items) |p| if (p.id == id) return true;
        return false;
    }

    /// A photo just taken goes first.
    fn added(self: *Gallery, id: i64) void {
        if (self.has(id)) return;
        self.photos.insert(std.heap.c_allocator, 0, .{ .id = id, .taken_ms = store.wallMs() }) catch return;
        if (self.view == .photo) self.index += 1;
    }

    /// Lets go of pictures that aren't near what's on screen.
    fn trim(self: *Gallery, g: *Gpu) void {
        // Viewing size: the photo shown and its neighbours only.
        var it = self.fulls.iterator();
        var drop: [16]i64 = undefined;
        var n: usize = 0;
        while (it.next()) |e| if (!self.near(e.key_ptr.*, 1)) {
            if (n < drop.len) {
                drop[n] = e.key_ptr.*;
                n += 1;
            }
        };
        for (drop[0..n]) |id| if (self.fulls.fetchRemove(id)) |e| g.dropTexture(e.value.tex);
        if (self.max) |m| if (self.view != .photo or !self.near(m.id, 0)) {
            g.dropTexture(m.t.tex);
            self.max = null;
        };
        // Thumbnails: the farthest from what's on screen go first.
        while (self.thumbs.count() > thumbs_kept) {
            const mid = self.middle();
            var worst: ?i64 = null;
            var worst_d: usize = 0;
            var ti = self.thumbs.iterator();
            while (ti.next()) |e| {
                const at = self.indexOf(e.key_ptr.*) orelse {
                    worst = e.key_ptr.*;
                    break;
                };
                if (at == 0) continue; // the gallery button's
                const d = if (at > mid) at - mid else mid - at;
                if (worst == null or d > worst_d) {
                    worst = e.key_ptr.*;
                    worst_d = d;
                }
            }
            const id = worst orelse break;
            if (self.thumbs.fetchRemove(id)) |e| g.dropTexture(e.value.tex);
        }
    }

    fn indexOf(self: *const Gallery, id: i64) ?usize {
        for (self.photos.items, 0..) |p, i| if (p.id == id) return i;
        return null;
    }

    fn near(self: *const Gallery, id: i64, reach: usize) bool {
        const at = self.indexOf(id) orelse return false;
        return self.view == .photo and at + reach >= self.index and at <= self.index + reach;
    }

    /// The photo in the middle of what's on screen.
    fn middle(self: *const Gallery) usize {
        if (self.view == .photo) return self.index;
        const cell = self.cellSize();
        const row: usize = @intFromFloat(@max(0, (self.scroll + self.h / 2 - self.top()) / (cell + self.gap())));
        return row * columns + 1;
    }

    // -----------------------------------------------------------------------------------------
    // Opening and closing

    pub fn open(self: *Gallery, env: jni.Env, layout: Layout) void {
        self.refresh(env);
        self.view = .grid;
        self.scroll = 0;
        self.info = null;
        self.resize(layout);
    }

    /// Keep the current photo, but discard gesture coordinates in the old window.
    pub fn resize(self: *Gallery, layout: Layout) void {
        self.w = layout.width;
        self.h = layout.height;
        self.dp = layout.dp;
        self.header_y = layout.buttons_y;
        self.bottom_inset = layout.bottom_inset;
        self.finger = null;
        self.pinch = null;
        self.pressed = null;
        self.last_tap = 0;
        self.velocity = 0;
        self.scroll = @min(self.scroll, self.maxScroll());
        self.slide = 0;
        self.slide_to = 0;
        self.resetZoom(true);
    }

    /// The app is going away. The private GL context releases all the textures.
    pub fn deinit(self: *Gallery) void {
        const gpa = std.heap.c_allocator;
        self.photos.deinit(gpa);
        self.thumbs.deinit(gpa);
        self.fulls.deinit(gpa);
        self.asked.deinit(gpa);
    }

    pub fn close(self: *Gallery, g: *Gpu) void {
        self.view = .closed;
        self.toast = null;
        self.info = null;
        self.finger = null;
        self.pinch = null;
        var it = self.fulls.valueIterator();
        while (it.next()) |t| g.dropTexture(t.tex);
        self.fulls.clearRetainingCapacity();
        if (self.max) |m| g.dropTexture(m.t.tex);
        self.max = null;
        self.trim(g);
    }

    fn openPhoto(self: *Gallery, i: usize) void {
        self.view = .photo;
        self.index = i;
        self.resetZoom(true);
        self.slide = 0;
        self.slide_to = 0;
        self.chrome = true;
        self.info = null;
        self.wantAround();
    }

    fn resetZoom(self: *Gallery, now: bool) void {
        self.zoom_to = 1;
        self.pan_to = .{ 0, 0 };
        if (now) {
            self.zoom = 1;
            self.pan = .{ 0, 0 };
        }
    }

    fn wantAround(self: *Gallery) void {
        const n = self.photos.items.len;
        if (n == 0) return;
        self.want(self.photos.items[self.index].id, .full);
        if (self.index + 1 < n) self.want(self.photos.items[self.index + 1].id, .full);
        if (self.index > 0) self.want(self.photos.items[self.index - 1].id, .full);
        for ([_]usize{ self.index, self.index + 1, self.index -| 1 }) |i| if (i < n) self.want(self.photos.items[i].id, .thumb);
    }

    /// Back: the viewer goes back to the grid, the grid back to the camera. False when
    /// already closed.
    pub fn back(self: *Gallery, g: *Gpu) bool {
        switch (self.view) {
            .closed => return false,
            .photo => {
                self.view = .grid;
                self.info = null;
                self.scrollTo(self.index);
                self.trim(g);
            },
            .grid => self.close(g),
        }
        return true;
    }

    // -----------------------------------------------------------------------------------------
    // The grid's geometry

    fn top(self: *const Gallery) f32 {
        return self.header_y + 26 * self.dp;
    }

    fn gap(self: *const Gallery) f32 {
        return 2 * self.dp;
    }

    fn cellSize(self: *const Gallery) f32 {
        return (self.w - self.gap() * (columns - 1)) / columns;
    }

    fn cellRect(self: *const Gallery, i: usize) Rect {
        const s = self.cellSize();
        const col: f32 = @floatFromInt(i % columns);
        const row: f32 = @floatFromInt(i / columns);
        return .{ .x = col * (s + self.gap()), .y = self.top() + row * (s + self.gap()) - self.scroll, .w = s, .h = s };
    }

    fn maxScroll(self: *const Gallery) f32 {
        const rows: f32 = @floatFromInt((self.photos.items.len + columns - 1) / columns);
        return @max(0, self.top() + rows * (self.cellSize() + self.gap()) + 24 * self.dp - self.h);
    }

    fn scrollTo(self: *Gallery, i: usize) void {
        const r = self.cellRect(i);
        if (r.y < self.top()) self.scroll -= self.top() - r.y;
        if (r.y + r.h > self.h) self.scroll += r.y + r.h - self.h;
        self.scroll = std.math.clamp(self.scroll, 0, self.maxScroll());
    }

    fn cellAt(self: *const Gallery, x: f32, y: f32) ?usize {
        if (y < self.top()) return null;
        const s = self.cellSize() + self.gap();
        const col: usize = @intFromFloat(@max(0, x / s));
        const row: usize = @intFromFloat(@max(0, (y - self.top() + self.scroll) / s));
        const i = row * columns + @min(col, columns - 1);
        return if (i < self.photos.items.len) i else null;
    }

    // -----------------------------------------------------------------------------------------
    // The viewer's geometry

    /// Where photo `t` sits on screen at the current zoom, offset `dx` across.
    fn photoRect(self: *const Gallery, t: Tex, dx: f32, zoom: f32, pan: [2]f32) Rect {
        const fw: f32 = @floatFromInt(t.full_w);
        const fh: f32 = @floatFromInt(t.full_h);
        const fit = @min(self.w / fw, self.h / fh);
        const w = fw * fit * zoom;
        const h = fh * fit * zoom;
        return .{ .x = self.w / 2 + pan[0] + dx - w / 2, .y = self.h / 2 + pan[1] - h / 2, .w = w, .h = h };
    }

    /// How far the photo may be moved at a zoom: no further than its edges.
    fn panLimit(self: *const Gallery, zoom: f32) [2]f32 {
        const t = self.shownTex() orelse return .{ 0, 0 };
        const r = self.photoRect(t, 0, zoom, .{ 0, 0 });
        return .{ @max(0, (r.w - self.w) / 2), @max(0, (r.h - self.h) / 2) };
    }

    fn clampPan(self: *const Gallery, zoom: f32, pan: [2]f32) [2]f32 {
        const lim = self.panLimit(zoom);
        return .{ std.math.clamp(pan[0], -lim[0], lim[0]), std.math.clamp(pan[1], -lim[1], lim[1]) };
    }

    /// The best picture there is of photo `i`.
    fn texOf(self: *const Gallery, i: usize) ?Tex {
        if (i >= self.photos.items.len) return null;
        const id = self.photos.items[i].id;
        if (self.max) |m| if (m.id == id) return m.t;
        return self.fulls.get(id) orelse self.thumbs.get(id);
    }

    fn shownTex(self: *const Gallery) ?Tex {
        return self.texOf(self.index);
    }

    /// The zoom at which one of the photo's pixels is one of the screen's.
    fn pixelZoom(self: *const Gallery) f32 {
        const t = self.shownTex() orelse return 2.5;
        const fw: f32 = @floatFromInt(t.full_w);
        const fh: f32 = @floatFromInt(t.full_h);
        return @max(2, 1 / @min(self.w / fw, self.h / fh));
    }

    // -----------------------------------------------------------------------------------------
    // Buttons

    fn buttonAt(self: *const Gallery, x: f32, y: f32) ?Button {
        const dp = self.dp;
        if (self.toast != null) {
            const r = self.toastRect();
            if (x > r.x + r.w - 96 * dp and r.contains(x, y)) return .undo;
        }
        if (self.view == .grid or self.chrome) {
            if (y < self.top() and x < 80 * dp) return .back;
        }
        if (self.view == .photo and self.chrome and y > self.h - self.bottom_inset - 60 * dp) {
            const third = self.w / 3;
            return if (x < third) .share else if (x < third * 2) .info else .delete;
        }
        return null;
    }

    fn toastRect(self: *const Gallery) Rect {
        const w = @min(self.w - 32 * self.dp, 340 * self.dp);
        const y = if (self.view == .photo and self.chrome) self.h - self.bottom_inset - 126 * self.dp else self.h - self.bottom_inset - 66 * self.dp;
        return .{ .x = (self.w - w) / 2, .y = y, .w = w, .h = 52 * self.dp };
    }

    fn press(self: *Gallery, b: Button, env: jni.Env, activity: c.jobject, g: *Gpu) void {
        switch (b) {
            .back => _ = self.back(g),
            .share => if (self.current()) |p| library.share(env, activity, p.id) catch |e| log.err("gallery: share failed: {t}", .{e}),
            .info => if (self.current()) |p| {
                if (self.info != null) {
                    self.info = null;
                    return;
                }
                var info: Info = .{ .id = p.id };
                const text = library.info(env, p.id, &info.buf) catch |e| {
                    log.err("gallery: no info: {t}", .{e});
                    return;
                };
                info.len = text.len;
                self.info = info;
            },
            .delete => self.delete(env, g),
            .undo => self.undo(env),
        }
    }

    fn current(self: *const Gallery) ?library.Photo {
        if (self.view != .photo or self.index >= self.photos.items.len) return null;
        return self.photos.items[self.index];
    }

    /// Into the trash, with a few seconds to take it back.
    fn delete(self: *Gallery, env: jni.Env, g: *Gpu) void {
        const p = self.current() orelse return;
        library.trash(env, p.id, true) catch |e| {
            log.err("gallery: couldn't move photo {d} to the trash: {t}", .{ p.id, e });
            return;
        };
        _ = self.photos.orderedRemove(self.index);
        self.toast = .{ .photo = p, .index = self.index, .until = log.now() + toast_ns };
        self.info = null;
        if (self.fulls.fetchRemove(p.id)) |e| g.dropTexture(e.value.tex);
        if (self.photos.items.len == 0) {
            self.view = .grid;
            return;
        }
        self.index = @min(self.index, self.photos.items.len - 1);
        self.resetZoom(true);
        self.wantAround();
    }

    fn undo(self: *Gallery, env: jni.Env) void {
        const t = self.toast orelse return;
        self.toast = null;
        library.trash(env, t.photo.id, false) catch |e| {
            log.err("gallery: couldn't take photo {d} out of the trash: {t}", .{ t.photo.id, e });
            return;
        };
        const at = @min(t.index, self.photos.items.len);
        self.photos.insert(std.heap.c_allocator, at, t.photo) catch return;
        if (self.view == .photo) {
            self.index = at;
            self.resetZoom(true);
            self.wantAround();
        }
    }

    // -----------------------------------------------------------------------------------------
    // Touch

    pub fn onMotion(self: *Gallery, event: *const c.AInputEvent, env: jni.Env, activity: c.jobject, g: *Gpu) void {
        const raw = c.AMotionEvent_getAction(event);
        const action = raw & c.AMOTION_EVENT_ACTION_MASK;
        const count = c.AMotionEvent_getPointerCount(event);
        const x = c.AMotionEvent_getX(event, 0);
        const y = c.AMotionEvent_getY(event, 0);
        const now = log.now();
        switch (action) {
            c.AMOTION_EVENT_ACTION_DOWN => {
                self.finger = .{ .x0 = x, .y0 = y, .x = x, .y = y, .at = now, .t = now };
                self.velocity = 0;
                self.pressed = self.buttonAt(x, y);
            },
            c.AMOTION_EVENT_ACTION_POINTER_DOWN => if (self.view == .photo and count >= 2) {
                const a = [2]f32{ c.AMotionEvent_getX(event, 0), c.AMotionEvent_getY(event, 0) };
                const b = [2]f32{ c.AMotionEvent_getX(event, 1), c.AMotionEvent_getY(event, 1) };
                self.pinch = .{
                    .d0 = @max(dist(a, b), 1),
                    .zoom0 = self.zoom,
                    .f0 = .{ (a[0] + b[0]) / 2, (a[1] + b[1]) / 2 },
                    .c0 = .{ self.w / 2 + self.pan[0], self.h / 2 + self.pan[1] },
                };
                self.slide_to = 0;
                self.pressed = null;
                if (self.finger) |*f| f.moved = true;
            },
            c.AMOTION_EVENT_ACTION_POINTER_UP => {
                self.pinch = null;
                // Carry on with the finger that's still down, from where it is.
                const gone: usize = @intCast((raw & c.AMOTION_EVENT_ACTION_POINTER_INDEX_MASK) >> c.AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT);
                const keep: usize = if (gone == 0) 1 else 0;
                if (self.finger) |*f| {
                    f.x = c.AMotionEvent_getX(event, keep);
                    f.y = c.AMotionEvent_getY(event, keep);
                    f.axis = .none;
                }
                self.settleZoom();
            },
            c.AMOTION_EVENT_ACTION_MOVE => self.moved(event, count, x, y, now),
            c.AMOTION_EVENT_ACTION_UP => self.up(x, y, now, env, activity, g),
            c.AMOTION_EVENT_ACTION_CANCEL => {
                self.finger = null;
                self.pinch = null;
                self.pressed = null;
                self.settleZoom();
                self.slide_to = 0;
            },
            else => {},
        }
    }

    fn moved(self: *Gallery, event: *const c.AInputEvent, count: usize, x: f32, y: f32, now: u64) void {
        if (self.pinch) |p| if (count >= 2) {
            const a = [2]f32{ c.AMotionEvent_getX(event, 0), c.AMotionEvent_getY(event, 0) };
            const b = [2]f32{ c.AMotionEvent_getX(event, 1), c.AMotionEvent_getY(event, 1) };
            const f = [2]f32{ (a[0] + b[0]) / 2, (a[1] + b[1]) / 2 };
            const z = std.math.clamp(p.zoom0 * dist(a, b) / p.d0, 0.7, self.pixelZoom() * 2);
            // The point under the fingers stays under them.
            const k = z / p.zoom0;
            self.zoom = z;
            self.pan = .{ f[0] - (p.f0[0] - p.c0[0]) * k - self.w / 2, f[1] - (p.f0[1] - p.c0[1]) * k - self.h / 2 };
            self.zoom_to = z;
            self.pan_to = self.pan;
            self.wantMax();
            return;
        };
        const f = &(self.finger orelse return);
        const dx = x - f.x;
        const dy = y - f.y;
        const dt = @max(@as(f32, @floatFromInt(now - f.t)) / 1e9, 0.001);
        f.vx = f.vx * 0.3 + dx / dt * 0.7;
        f.vy = f.vy * 0.3 + dy / dt * 0.7;
        f.x = x;
        f.y = y;
        f.t = now;
        const slop = 8 * self.dp;
        if (!f.moved and dist(.{ x, y }, .{ f.x0, f.y0 }) > slop) {
            f.moved = true;
            self.pressed = null;
            f.axis = if (@abs(x - f.x0) > @abs(y - f.y0)) .across else .down;
        }
        if (!f.moved) return;
        switch (self.view) {
            .grid => self.scroll = std.math.clamp(self.scroll - dy, 0, self.maxScroll()),
            .photo => if (self.zoom > 1.01) {
                self.pan = self.clampPan(self.zoom, .{ self.pan[0] + dx, self.pan[1] + dy });
                self.pan_to = self.pan;
            } else if (f.axis == .across) {
                // At the first or last photo, it gives a little, then stops.
                const edge = (self.slide + dx > 0 and self.index == 0) or (self.slide + dx < 0 and self.index + 1 >= self.photos.items.len);
                self.slide += if (edge) dx * 0.3 else dx;
                self.slide_to = self.slide;
            } else {
                // Pulled down: on letting go far enough, back to the grid.
                self.pan[1] = @max(0, self.pan[1] + dy);
                self.pan_to = self.pan;
            },
            .closed => {},
        }
    }

    fn up(self: *Gallery, x: f32, y: f32, now: u64, env: jni.Env, activity: c.jobject, g: *Gpu) void {
        const f = self.finger orelse return;
        self.finger = null;
        defer self.pressed = null;
        if (!f.moved) {
            if (self.pressed) |b| if (self.buttonAt(x, y) == b) {
                self.press(b, env, activity, g);
                return;
            };
            self.tap(x, y, now);
            return;
        }
        switch (self.view) {
            .grid => self.velocity = -f.vy,
            .photo => if (self.pinch == null) {
                if (self.zoom > 1.01) return;
                if (f.axis == .across) {
                    const far = @abs(self.slide) > self.w * 0.2 or @abs(f.vx) > 900 * self.dp;
                    const step = self.w + 16 * self.dp;
                    if (far and self.slide < 0 and f.vx <= 300 * self.dp and self.index + 1 < self.photos.items.len) {
                        self.index += 1;
                        self.slide += step;
                        self.info = null;
                        self.wantAround();
                    } else if (far and self.slide > 0 and f.vx >= -300 * self.dp and self.index > 0) {
                        self.index -= 1;
                        self.slide -= step;
                        self.info = null;
                        self.wantAround();
                    }
                    self.slide_to = 0;
                    self.trim(g);
                } else if (self.pan[1] > 110 * self.dp or f.vy > 1200 * self.dp) {
                    _ = self.back(g);
                    self.resetZoom(true);
                } else {
                    self.pan_to = .{ 0, 0 };
                }
            },
            .closed => {},
        }
    }

    fn tap(self: *Gallery, x: f32, y: f32, now: u64) void {
        switch (self.view) {
            .grid => if (self.cellAt(x, y)) |i| self.openPhoto(i),
            .photo => {
                const double = now - self.last_tap < double_tap_ns and dist(.{ x, y }, self.last_tap_xy) < 40 * self.dp;
                self.last_tap = if (double) 0 else now;
                self.last_tap_xy = .{ x, y };
                // A tap shows or hides the buttons; a second one undoes that and zooms instead.
                self.chrome = !self.chrome;
                if (!double) return;
                if (self.zoom_to > 1.05) {
                    self.resetZoom(false);
                    return;
                }
                const z = self.pixelZoom();
                const c0 = [2]f32{ self.w / 2 + self.pan[0], self.h / 2 + self.pan[1] };
                const k = z / self.zoom;
                self.zoom_to = z;
                self.pan_to = self.clampPan(z, .{ x - (x - c0[0]) * k - self.w / 2, y - (y - c0[1]) * k - self.h / 2 });
                self.wantMax();
            },
            .closed => {},
        }
    }

    fn settleZoom(self: *Gallery) void {
        if (self.view != .photo) return;
        if (self.zoom < 1) {
            self.resetZoom(false);
        } else {
            self.pan_to = self.clampPan(self.zoom_to, self.pan);
        }
    }

    /// Zoomed in past the viewing size's pixels: decode every pixel.
    fn wantMax(self: *Gallery) void {
        const p = self.current() orelse return;
        if (self.zoom_to > 1.3 or self.zoom > 1.3) self.want(p.id, .max);
    }

    // -----------------------------------------------------------------------------------------
    // Time

    /// Moves what's easing or flinging along. True while anything still is.
    pub fn tick(self: *Gallery) bool {
        const now = log.now();
        const dt: f32 = if (self.ticked == 0) 0.016 else @min(@as(f32, @floatFromInt(now - self.ticked)) / 1e9, 0.05);
        self.ticked = now;
        var busy = false;
        // The looper wakes at expiry. The static Undo message needs no animation.
        if (self.toast) |t| if (now >= t.until) {
            self.toast = null;
            busy = true;
        };
        switch (self.view) {
            .grid => if (self.velocity != 0) {
                self.scroll = std.math.clamp(self.scroll + self.velocity * dt, 0, self.maxScroll());
                self.velocity *= @exp(-dt * 3.5);
                if (@abs(self.velocity) < 30 or self.scroll == 0 or self.scroll == self.maxScroll()) self.velocity = 0;
                busy = true;
            },
            .photo => {
                const k = 1 - @exp(-dt / 0.055);
                busy = ease(&self.zoom, self.zoom_to, k, 0.002) or busy;
                busy = ease(&self.pan[0], self.pan_to[0], k, 0.5) or busy;
                busy = ease(&self.pan[1], self.pan_to[1], k, 0.5) or busy;
                busy = ease(&self.slide, self.slide_to, k, 0.5) or busy;
            },
            .closed => {},
        }
        if (!busy) self.ticked = 0;
        return busy;
    }

    // -----------------------------------------------------------------------------------------
    // Drawing

    pub fn draw(self: *Gallery, g: *Gpu, font: *Font) void {
        switch (self.view) {
            .grid => self.drawGrid(g, font),
            .photo => self.drawPhoto(g, font),
            .closed => return,
        }
        if (self.toast != null) self.drawToast(g, font);
    }

    fn drawGrid(self: *Gallery, g: *Gpu, font: *Font) void {
        const dp = self.dp;
        const n = self.photos.items.len;
        if (n == 0) {
            font.center(g, "No photos yet", self.w / 2, self.h / 2, 16 * dp, grey);
        } else {
            const cell = self.cellSize() + self.gap();
            const first_row: usize = @intFromFloat(@max(0, (self.scroll) / cell));
            const rows_shown: usize = @intFromFloat(self.h / cell + 2);
            var i = first_row * columns;
            const end = @min(n, (first_row + rows_shown) * columns);
            // Ask a row ahead each way, so scrolling finds them ready.
            const ask_from = (first_row -| 1) * columns;
            const ask_to = @min(n, end + columns * 2);
            for (ask_from..ask_to) |j| self.want(self.photos.items[j].id, .thumb);
            while (i < end) : (i += 1) {
                const r = self.cellRect(i);
                if (self.thumbs.get(self.photos.items[i].id)) |t| {
                    g.photo(t.tex, r, squareUv(t), 0, 1, 0);
                } else {
                    g.shape(r, 0, 0, .{ 0.12, 0.12, 0.12, 1 });
                }
            }
        }
        // The header, over what scrolls under it.
        g.shape(.{ .x = 0, .y = 0, .w = self.w, .h = self.top() }, 0, 0, .{ 0, 0, 0, 0.92 });
        chevron(g, 28 * dp, self.header_y, dp, if (self.pressed == .back) grey else white);
        font.draw(g, "still", 52 * dp, self.header_y + 7 * dp, 20 * dp, white);
        var buf: [32]u8 = undefined;
        const count = std.fmt.bufPrint(&buf, "{d} photo{s}", .{ n, if (n == 1) "" else "s" }) catch "";
        font.draw(g, count, self.w - 16 * dp - font.width(count, 13 * dp), self.header_y + 5 * dp, 13 * dp, grey);
    }

    fn drawPhoto(self: *Gallery, g: *Gpu, font: *Font) void {
        const dp = self.dp;
        const step = self.w + 16 * dp;
        // Pulled down: the black behind fades so it's clear letting go closes it.
        const pull = std.math.clamp(self.pan[1] / (300 * dp), 0, 1);
        if (self.zoom <= 1.01 and pull > 0) g.shape(.{ .x = 0, .y = 0, .w = self.w, .h = self.h }, 0, 0, .{ 0.1, 0.1, 0.1, pull });
        for ([_]i32{ -1, 0, 1 }) |d| {
            const i = @as(i64, @intCast(self.index)) + d;
            if (i < 0) continue;
            const t = self.texOf(@intCast(i)) orelse continue;
            const dx = self.slide + @as(f32, @floatFromInt(d)) * step;
            const r = if (d == 0) self.photoRect(t, dx, self.zoom * (1 - pull * 0.25), self.pan) else self.photoRect(t, dx, 1, .{ 0, 0 });
            if (r.x > self.w or r.x + r.w < 0) continue;
            g.photo(t.tex, r, .{ 0, 0, 1, 1 }, 0, 1, 0);
        }
        if (!self.chrome or pull > 0) return;
        // Top: back and when it was taken; bottom: share, info, delete.
        g.shape(.{ .x = 0, .y = 0, .w = self.w, .h = self.top() }, 0, 0, .{ 0, 0, 0, 0.55 });
        chevron(g, 28 * dp, self.header_y, dp, if (self.pressed == .back) grey else white);
        if (self.current()) |p| {
            var buf: [48]u8 = undefined;
            font.draw(g, dateLabel(&buf, p.taken_ms), 52 * dp, self.header_y + 6 * dp, 15 * dp, white);
            var nbuf: [24]u8 = undefined;
            const pos = std.fmt.bufPrint(&nbuf, "{d} / {d}", .{ self.index + 1, self.photos.items.len }) catch "";
            font.draw(g, pos, self.w - 16 * dp - font.width(pos, 13 * dp), self.header_y + 5 * dp, 13 * dp, grey);
        }
        const bar_y = self.h - self.bottom_inset - 60 * dp;
        g.shape(.{ .x = 0, .y = bar_y, .w = self.w, .h = self.h - bar_y }, 0, 0, .{ 0, 0, 0, 0.55 });
        const labels = [3][]const u8{ "Share", "Info", "Delete" };
        const buttons = [3]Button{ .share, .info, .delete };
        for (labels, buttons, 0..) |s, b, i| {
            const cx = self.w / 3 * (@as(f32, @floatFromInt(i)) + 0.5);
            const on = (b == .info and self.info != null);
            const color: Color = if (self.pressed == b) grey else if (on) yellow else white;
            font.center(g, s, cx, bar_y + 36 * dp, 15 * dp, color);
        }
        if (self.info) |*info| if (self.current()) |p| if (p.id == info.id) self.drawInfo(g, font, info.buf[0..info.len]);
    }

    fn drawInfo(self: *Gallery, g: *Gpu, font: *Font, text: []const u8) void {
        const dp = self.dp;
        var lines: usize = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| if (line.len > 0) {
            lines += 1;
        };
        if (lines == 0) return;
        const line_h = 26 * dp;
        const h = @as(f32, @floatFromInt(lines)) * line_h + 24 * dp;
        const r: Rect = .{ .x = 12 * dp, .y = self.h - self.bottom_inset - 60 * dp - h - 12 * dp, .w = self.w - 24 * dp, .h = h };
        g.shape(r, 16 * dp, 0, .{ 0.08, 0.08, 0.08, 0.92 });
        var y = r.y + 12 * dp + 18 * dp;
        it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            font.draw(g, line[0..tab], r.x + 18 * dp, y, 13 * dp, grey);
            const value = line[tab + 1 ..];
            font.draw(g, value, r.x + r.w - 18 * dp - font.width(value, 14 * dp), y, 14 * dp, white);
            y += line_h;
        }
    }

    fn drawToast(self: *Gallery, g: *Gpu, font: *Font) void {
        const dp = self.dp;
        const r = self.toastRect();
        g.shape(r, 14 * dp, 0, .{ 0.16, 0.16, 0.16, 0.96 });
        font.draw(g, "Moved to trash", r.x + 18 * dp, r.y + 31 * dp, 14 * dp, white);
        font.center(g, "UNDO", r.x + r.w - 48 * dp, r.y + 31 * dp, 14 * dp, if (self.pressed == .undo) grey else yellow);
    }
};

fn dist(a: [2]f32, b: [2]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]));
}

fn ease(v: *f32, to: f32, k: f32, close_enough: f32) bool {
    if (@abs(v.* - to) <= close_enough) {
        v.* = to;
        return false;
    }
    v.* += (to - v.*) * k;
    return true;
}

/// The middle square of a picture.
pub fn squareUv(t: Tex) [4]f32 {
    const w: f32 = @floatFromInt(t.w);
    const h: f32 = @floatFromInt(t.h);
    if (w > h) {
        const m = (1 - h / w) / 2;
        return .{ m, 0, 1 - m, 1 };
    }
    const m = (1 - w / h) / 2;
    return .{ 0, m, 1, 1 - m };
}

/// "‹", pointing at (x - 5dp, y).
pub fn chevron(g: *Gpu, x: f32, y: f32, dp: f32, color: Color) void {
    seg(g, x - 5 * dp, y, x + 4 * dp, y - 9 * dp, 2.4 * dp, color);
    seg(g, x - 5 * dp, y, x + 4 * dp, y + 9 * dp, 2.4 * dp, color);
}

fn seg(g: *Gpu, ax: f32, ay: f32, bx: f32, by: f32, width: f32, color: Color) void {
    const len = dist(.{ ax, ay }, .{ bx, by }) + width;
    g.line((ax + bx) / 2, (ay + by) / 2, len, width, std.math.atan2(by - ay, bx - ax), color);
}

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// "6 Dec 2026 · 14:32".
fn dateLabel(buf: []u8, ms: i64) []const u8 {
    const tm = store.localTime(ms);
    const mon: usize = @intCast(std.math.clamp(tm.mon, 0, 11));
    return std.fmt.bufPrint(buf, "{d} {s} {d} · {d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(tm.mday)), months[mon], @as(u32, @intCast(tm.year + 1900)), @as(u32, @intCast(tm.hour)), @as(u32, @intCast(tm.min)),
    }) catch "";
}

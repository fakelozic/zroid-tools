//! The app's thread: one looper waits on Android's events (main.zig), touches, key events, and
//! the display's vsync (AChoreographer). A frame is asked for only when something changed or
//! still moves, so at rest the thread sleeps in the looper: no polling, no spinning.

const std = @import("std");
const c = @import("c");
const main = @import("main.zig");
const log = @import("log.zig");
const jni = @import("jni.zig");
const gpu_mod = @import("gpu.zig");
const Text = @import("text.zig").Text;
const ui_mod = @import("ui.zig");
const Ui = ui_mod.Ui;
const State = @import("state.zig").State;
const perf_mod = @import("perf.zig");
const editor = @import("editor.zig");
const db_mod = @import("db.zig");
const notify = @import("notify.zig");
const haptics_mod = @import("haptics.zig");
const Pacing = @import("pacing.zig").Pacing;
const vsync_mod = @import("vsync.zig");
const Queue = @import("queue.zig").Queue;
const Hint = @import("hint.zig").Hint;

const id_events = 1;
const id_input = 2;
/// How often the soft keyboard's editor is read while the Quick-Add sheet is open.
const poll_ms = 50;

const App = struct {
    glue: *main.Glue,
    looper: *c.ALooper,
    choreographer: ?*c.AChoreographer = null,
    counting: *perf_mod.Counting,
    gpu: gpu_mod.Gpu = .{},
    batch: gpu_mod.Batch = .{},
    text: Text = .{},
    text_ready: bool = false,
    ui: Ui,
    perf: perf_mod.Perf = .{},
    input: ?*c.AInputQueue = null,
    window: ?*c.ANativeWindow = null,
    resumed: bool = false,
    quit: bool = false,
    frame_pending: bool = false,
    want_frame: bool = false,
    /// The display's frame interval, for predicting when a frame reaches the glass.
    /// The display's refresh period, from Android's refresh-rate callback (or, until that comes,
    /// from the fastest mode the display has).
    period_ns: u64 = 11_111_111,
    period_from_display: bool = false,
    /// Frame timelines (Android 13+), for the time each frame should show (vsync.zig).
    timelines: ?vsync_mod.Timelines = null,
    last_vsync: u64 = 0,
    env: ?jni.Env = null,
    /// Vibrations, made on a thread of their own (haptics.zig).
    haptics: haptics_mod.Worker = .{},
    /// The frame deadline, told to Android (hint.zig).
    hint: Hint = .{},
    /// Notices finished pictures piling up, and drains them (queue.zig).
    queue: Queue = .{},
    /// The last frame asked for another (something is moving).
    animating: bool = false,
    pointer: i32 = -1,
    keep_on: bool = false,
    bars_light: ?bool = null,
    first_frame: bool = true,
    db: ?db_mod.Db = null,
    /// `debug.tempo.demo 1` (light) or `2` (dark): a full made-up list for measuring. Nothing is
    /// read, saved or scheduled, so the real reminders can't be touched.
    demo: bool = false,
    /// While the keyboard animates in or out, its height is read every frame.
    ime_poll_until: u64 = 0,
    /// Report to the log every few seconds of drawing.
    report_at: u64 = 0,
    /// The text the soft keyboard's editor holds, as far as this thread knows.
    ed_synced: [editor.cap]u8 = undefined,
    ed_synced_len: usize = 0,
    /// CPU time split since the last report: tick and build, then render submission.
    build_ns_sum: u64 = 0,
    submit_ns_sum: u64 = 0,
    /// This thread's CPU time over the same frames (the wall time less blocking).
    thread_ns_sum: u64 = 0,
    gl_errors: u32 = 0,
    /// The opt-in log of late frames (pacing.zig, `debug.tempo.late`).
    pacing: Pacing = .{},

    fn visible(self: *const App) bool {
        return self.resumed and self.gpu.ready();
    }

    /// Asks for a frame at the next vsync.
    fn requestFrame(self: *App) void {
        self.want_frame = true;
        self.awaitVsync();
    }

    /// Asks to be called at the next vsync. `frame` does this before its work, not after: a
    /// frame may take longer than a refresh and still be on time (Android gives it 11.6 ms at
    /// 120 Hz, and the swap waits until the GPU has finished the frame before), but asking only
    /// once it was done missed the vsync that came meanwhile, and the screen kept the old
    /// picture for one refresh.
    fn awaitVsync(self: *App) void {
        if (self.frame_pending or !self.visible()) return;
        if (self.choreographer) |ch| {
            if (self.timelines) |t| t.post(ch, onVsync, self) else c.AChoreographer_postFrameCallback64(ch, onFrame, self);
            self.frame_pending = true;
        }
    }

    fn handleEvents(self: *App) void {
        _ = self.glue.bell.take();
        while (self.glue.events.pop()) |event| {
            self.handle(event);
            self.glue.handled.add();
            if (self.quit) return;
        }
    }

    fn handle(self: *App, event: main.Event) void {
        switch (event) {
            .window_created => |window| {
                self.window = window;
                self.gpu.attach(window) catch |e| log.err("app: can't draw: {t}", .{e});
                // Never cap at 90 Hz: vote for the display's real maximum refresh rate (90/120/144+ Hz).
                const hz = self.glue.max_hz;
                if (hz >= 30) {
                    _ = c.ANativeWindow_setFrameRate(window, hz, c.ANATIVEWINDOW_FRAME_RATE_COMPATIBILITY_DEFAULT);
                    if (!self.period_from_display) self.period_ns = @intFromFloat(1e9 / @as(f64, hz));
                    self.ui.target_hz = hz;
                } else {
                    _ = c.ANativeWindow_setFrameRate(window, 0.0, c.ANATIVEWINDOW_FRAME_RATE_COMPATIBILITY_DEFAULT);
                    self.ui.target_hz = 60;
                }
                if (!self.text_ready and self.gpu.ready()) {
                    self.text.init(self.counting.allocator(), &self.gpu, self.glue.density) catch |e| log.err("app: no text: {t}", .{e});
                    self.text_ready = true;
                }
                self.layout();
                self.syncBars();
                log.info("app: window {d:.0}x{d:.0} @ {d:.0} Hz max ({d:.0} ms)", .{ self.gpu.width, self.gpu.height, self.ui.target_hz, log.ms(self.glue.created_at, log.now()) });
                self.requestFrame();
            },
            .window_destroyed => {
                self.gpu.detach();
                self.window = null;
            },
            .window_redraw => {
                self.layout();
                if (self.gpu.ready()) {
                    const now = log.now();
                    self.frame(now, now + self.period_ns);
                }
            },
            .insets_changed => {
                self.readIme();
                self.requestFrame();
            },
            .text_changed => {
                // The soft keyboard typed into the editor: its text becomes the field's.
                const n = self.glue.editor.take(&self.ui.field);
                self.ui.field_len = n;
                @memcpy(self.ed_synced[0..n], self.ui.field[0..n]);
                self.ed_synced_len = n;
                self.ui.caret_t0 = log.now();
                self.requestFrame();
            },
            .input_created => |queue| {
                c.AInputQueue_attachLooper(queue, self.looper, id_input, null, null);
                self.input = queue;
            },
            .input_destroyed => {
                if (self.input) |q| c.AInputQueue_detachLooper(q);
                self.input = null;
            },
            .resumed => {
                self.resumed = true;
                // Back in front: the app shows the session and reminders itself.
                if (!self.demo) if (self.env) |env| notify.clear(env, self.glue.activity.*.clazz);
                // Done and Snooze pressed on notifications while away, before the reminders
                // are looked at (so a done one shows no banner).
                if (!self.demo) if (self.glue.activity.*.internalDataPath) |dir| {
                    var buf: [4096]u8 = undefined;
                    const text = notify.takeActions(std.mem.span(dir), &buf);
                    if (text.len > 0) log.info("notify: {d} notification action(s) applied", .{self.ui.applyActions(text, log.now())});
                };
                self.ui.st.rollDay(ui_mod.dayKey(wallMs()));
                self.ui.tick(log.now(), wallMs());
                self.bars_light = null;
                self.applyEffects();
                self.requestFrame();
            },
            .paused => {
                self.resumed = false;
                if (self.ui.sheet_open) self.glue.editor.send(editor.Cmd.hide, "");
                self.save();
                // Going away: alarms for the session's end and reminders still to come.
                if (!self.demo) if (self.env) |env| {
                    const n = notify.schedule(env, self.glue.activity.*.clazz, &self.ui.st, wallMs());
                    log.info("notify: {d} alarm(s) set", .{n});
                };
                self.logStats("pause");
            },
            .destroy => {
                self.save();
                if (self.db) |*db| {
                    db.close();
                    self.db = null;
                }
                if (self.input) |q| c.AInputQueue_detachLooper(q);
                self.input = null;
                self.haptics.stop();
                self.gpu.deinit();
                _ = c.ALooper_removeFd(self.looper, self.glue.bell.fd);
                self.quit = true;
            },
        }
    }

    fn readIme(self: *App) void {
        if (self.env) |env| if (jni.imeInset(env, self.glue.activity.*.clazz)) |px| @atomicStore(i32, &self.glue.ime, px, .release);
        self.ui.ime = @floatFromInt(@max(@atomicLoad(i32, &self.glue.ime, .acquire), 0));
    }

    fn layout(self: *App) void {
        const dp = self.glue.density;
        const ins = self.glue.insets;
        const top: f32 = if (ins[0] >= 0) @max(@as(f32, @floatFromInt(ins[0])), 24 * dp) else 48 * dp;
        const bottom: f32 = if (ins[1] >= 0) @max(@as(f32, @floatFromInt(ins[1])), 16 * dp) else 32 * dp;
        self.ui.resize(self.gpu.width, self.gpu.height, dp, top, bottom);
        log.info("app: safe area top {d:.0} px, bottom {d:.0} px (insets {d}, {d}), {d:.2} px/dp", .{ top, bottom, ins[0], ins[1], dp });
    }

    fn handleInput(self: *App) void {
        const q = self.input orelse return;
        var event: ?*c.AInputEvent = null;
        while (c.AInputQueue_getEvent(q, &event) >= 0) {
            const e = event orelse continue;
            if (c.AInputQueue_preDispatchEvent(q, e) != 0) continue;
            var handled: c_int = 0;
            switch (c.AInputEvent_getType(e)) {
                c.AINPUT_EVENT_TYPE_MOTION => {
                    self.motion(e);
                    handled = 1;
                },
                c.AINPUT_EVENT_TYPE_KEY => {
                    const code = c.AKeyEvent_getKeyCode(e);
                    const act = c.AKeyEvent_getAction(e);
                    const now = log.now();
                    if (code == c.AKEYCODE_BACK) {
                        if (act == c.AKEY_EVENT_ACTION_UP) {
                            if (self.ui.back(now)) handled = 1;
                        } else {
                            handled = @intFromBool(self.ui.hasOverlay());
                        }
                        self.applyEffects();
                        self.requestFrame();
                    } else if (self.ui.sheet_open and act == c.AKEY_EVENT_ACTION_DOWN) {
                        const meta = c.AKeyEvent_getMetaState(e);
                        const shift = (meta & c.AMETA_SHIFT_ON) != 0;
                        if (self.ui.keyInput(code, shift, now, wallMs())) handled = 1;
                        self.applyEffects();
                        self.requestFrame();
                    }
                },
                else => {},
            }
            c.AInputQueue_finishEvent(q, e, handled);
        }
    }

    fn motion(self: *App, e: *c.AInputEvent) void {
        const action = c.AMotionEvent_getAction(e);
        const kind = action & c.AMOTION_EVENT_ACTION_MASK;
        const index: usize = @intCast((action & c.AMOTION_EVENT_ACTION_POINTER_INDEX_MASK) >> c.AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT);
        const t: u64 = @intCast(c.AMotionEvent_getEventTime(e));
        const wall = wallMs();
        switch (kind) {
            c.AMOTION_EVENT_ACTION_DOWN => {
                if (!self.animating) self.hint.workComing();
                self.pointer = c.AMotionEvent_getPointerId(e, 0);
                self.ui.down(c.AMotionEvent_getX(e, 0), c.AMotionEvent_getY(e, 0), t);
            },
            c.AMOTION_EVENT_ACTION_MOVE => {
                const p = self.pointerIndex(e) orelse return;
                const n = c.AMotionEvent_getHistorySize(e);
                for (0..n) |h| {
                    const ht: u64 = @intCast(c.AMotionEvent_getHistoricalEventTime(e, h));
                    self.ui.move(c.AMotionEvent_getHistoricalX(e, p, h), c.AMotionEvent_getHistoricalY(e, p, h), ht);
                }
                self.ui.move(c.AMotionEvent_getX(e, p), c.AMotionEvent_getY(e, p), t);
            },
            c.AMOTION_EVENT_ACTION_UP => {
                const p = self.pointerIndex(e) orelse 0;
                self.ui.up(c.AMotionEvent_getX(e, p), c.AMotionEvent_getY(e, p), t, wall);
                self.pointer = -1;
            },
            c.AMOTION_EVENT_ACTION_POINTER_UP => {
                if (c.AMotionEvent_getPointerId(e, index) == self.pointer) {
                    self.ui.up(c.AMotionEvent_getX(e, index), c.AMotionEvent_getY(e, index), t, wall);
                    self.pointer = -1;
                }
            },
            c.AMOTION_EVENT_ACTION_CANCEL => {
                self.ui.cancel(t);
                self.pointer = -1;
            },
            else => {},
        }
        self.applyEffects();
        self.requestFrame();
    }

    fn pointerIndex(self: *App, e: *c.AInputEvent) ?usize {
        const n = c.AMotionEvent_getPointerCount(e);
        for (0..n) |i| if (c.AMotionEvent_getPointerId(e, i) == self.pointer) return i;
        return null;
    }

    fn applyEffects(self: *App) void {
        const fx = self.ui.fx;
        self.ui.fx = .{};
        if (fx.haptic) |kind| self.haptics.feel(kind);
        if (fx.ime) |show| {
            // The editor's Java side runs on the main thread (see editor.zig).
            if (show) {
                const text = self.ui.field[0..self.ui.field_len];
                self.glue.editor.send(editor.Cmd.show | editor.Cmd.set, text);
                @memcpy(self.ed_synced[0..text.len], text);
                self.ed_synced_len = text.len;
            } else self.glue.editor.send(editor.Cmd.hide, "");
            self.ime_poll_until = log.now() + 900 * std.time.ns_per_ms;
            self.requestFrame();
        }
        if (fx.save) self.save();
        const on = self.ui.st.run == .running;
        if (on != self.keep_on) {
            self.keep_on = on;
            if (on) c.ANativeActivity_setWindowFlags(self.glue.activity, c.AWINDOW_FLAG_KEEP_SCREEN_ON, 0) else c.ANativeActivity_setWindowFlags(self.glue.activity, 0, c.AWINDOW_FLAG_KEEP_SCREEN_ON);
        }
        self.syncBars();
    }

    /// Dark or light icons in the system bars, to suit the theme. Android lays the whole window out
    /// again for that and holds our pictures back meanwhile, so it waits until the theme has all
    /// but faded across: then a held picture looks the same as the next one.
    fn syncBars(self: *App) void {
        if (self.bars_light != null and self.ui.themeFading()) return;
        const light = self.ui.st.dark == 0;
        if (self.bars_light != light) {
            self.bars_light = light;
            @atomicStore(u8, &self.glue.bars_light, @intFromBool(light), .release);
            self.glue.editor.send(if (light) editor.Cmd.bars_light else editor.Cmd.bars_dark, "");
        }
    }

    /// Android 12: the frame's vsync only; it should show one refresh later.
    fn onFrame(frame_ns: i64, data: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(data.?));
        const vsync: u64 = @intCast(@max(frame_ns, 0));
        self.arrive(vsync, vsync + self.period_ns);
    }

    /// Android 13 and later: the frame's vsync and when Android expects it on screen.
    fn onVsync(data: ?*const vsync_mod.Data, user: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(user.?));
        const t = self.timelines.?.times(data);
        self.arrive(t.vsync, t.present);
    }

    fn arrive(self: *App, vsync: u64, present: u64) void {
        self.frame_pending = false;
        const now = log.now();
        if (self.last_vsync != 0) self.pacing.arrived(vsync -| self.last_vsync, self.period_ns);
        self.last_vsync = vsync;
        // Asked for ahead by the last frame, and nothing moved or changed since.
        if (!self.visible() or !self.want_frame) return;
        if (self.queue.leaveOut()) {
            self.pacing.leftOut();
            return self.awaitVsync();
        }
        self.pacing.callback = now -| vsync;
        self.frame(vsync, present);
    }

    /// The display's refresh rate, now and whenever it changes (also called once on registering).
    fn onRefreshRate(period_ns: i64, data: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(data.?));
        if (period_ns <= 0) return;
        self.period_ns = @intCast(period_ns);
        self.period_from_display = true;
        log.info("app: display refresh {d:.2} Hz", .{1e9 / @as(f64, @floatFromInt(period_ns))});
    }

    /// Builds and draws one frame for the vsync at `vsync`, its animations as at `present`.
    fn frame(self: *App, vsync: u64, present: u64) void {
        self.want_frame = false;
        self.awaitVsync();
        const start = log.now();
        const cpu_start = log.threadCpu();
        const allocs_before = @atomicLoad(u64, &self.counting.count, .monotonic);
        self.pacing.sampled(vsync, present);
        const wall = wallMs();
        if (start < self.ime_poll_until) {
            self.readIme();
            self.want_frame = true;
        } else self.ui.ime = @floatFromInt(@max(@atomicLoad(i32, &self.glue.ime, .acquire), 0));
        self.ui.tick(start, wall);

        self.batch.reset();
        const moving = self.ui.build(&self.batch, &self.text, &self.perf, present, wall);
        const built = log.now();
        const fade = self.ui.fade;
        const sum0 = self.gpu.t_sum;
        self.gpu.render(&self.batch, self.ui.pal.bg, fade);
        // The first drawing command waits for a buffer to draw into.
        self.queue.drew(self.gpu.t_sum[2] - sum0[2], self.period_ns);
        const swap_start = log.now();
        self.thread_ns_sum += log.threadCpu() - cpu_start;
        self.build_ns_sum += built - start;
        self.submit_ns_sum += swap_start - built;
        self.gpu.present(start);
        // The frame's cost: everything the frame thread did for it, the swap included (handing
        // the buffer over is CPU work too). This is what the 6 ms budget is about.
        const frame_ns = log.now() - start;
        // Frames whose GPU work finished since the last frame (EGL frame timestamps).
        for (self.gpu.done[0..self.gpu.done_len]) |r| self.hint.ready(r.start, r.cpu_ns, r.ready_ns);
        self.hint.frame(frame_ns, self.gpu.stamps != null);
        if (self.pacing.on) {
            const p = &self.pacing;
            const done = log.now();
            p.work = swap_start - start;
            p.stages = .{ built - start, self.gpu.t_sum[1] - sum0[1], self.gpu.t_sum[2] - sum0[2] };
            p.swap = done - swap_start;
            p.done = done -| vsync;
            p.thread = log.threadCpu() - cpu_start;
            p.ready = if (self.gpu.done_len > 0) self.gpu.done[self.gpu.done_len - 1].ready_ns else 0;
            p.instances = self.batch.len;
        }

        const allocs = @atomicLoad(u64, &self.counting.count, .monotonic) - allocs_before;
        self.perf.frame_allocs += allocs;
        self.perf.draw_calls = self.gpu.draw_calls;
        const gpu_ns: ?u64 = if (self.gpu.gpu_fresh) self.gpu.gpu_ns else null;
        self.gpu.gpu_fresh = false;
        self.perf.gpu_done = self.gpu.stamps != null;
        self.perf.record(vsync, frame_ns, gpu_ns, self.batch.len);
        if (self.first_frame) {
            self.first_frame = false;
            log.info("app: first frame at {d:.0} ms ({d} instances, {d} draw calls)", .{ log.ms(self.glue.created_at, log.now()), self.batch.len, self.gpu.draw_calls });
            self.report_at = start + 5 * std.time.ns_per_s;
            self.perf.window_start = start;
        }
        const errs = self.gpu.glErrors();
        if (errs > 0) {
            self.gl_errors += errs;
            log.err("gpu: {d} GL errors this frame", .{errs});
        }
        if (start >= self.report_at and self.perf.window_frames >= 30) self.logStats("steady");
        self.applyEffects();
        // The field changed here (a chip, a hardware key, a submit): the editor follows.
        const field = self.ui.field[0..self.ui.field_len];
        if (self.ui.sheet_open and !std.mem.eql(u8, field, self.ed_synced[0..self.ed_synced_len])) {
            self.glue.editor.send(editor.Cmd.set, field);
            @memcpy(self.ed_synced[0..field.len], field);
            self.ed_synced_len = field.len;
        }
        // debug.tempo.spin redraws every vsync, to measure a still screen's steady cost.
        const more = moving or start < self.ime_poll_until or gpu_mod.spin;
        self.pacing.drew(more);
        self.animating = more;
        if (more) self.requestFrame();
    }

    fn logStats(self: *App, why: []const u8) void {
        if (self.perf.len == 0) return;
        const cpu = self.perf.stats(false, perf_mod.ring);
        const gpu_s = self.perf.stats(true, perf_mod.ring);
        const now = log.now();
        log.info("perf ({s}): {d} frames total, {d} in last window; CPU per frame (swap included) median {d:.3} ms p95 {d:.3} ms; {s} median {d:.3} ms p95 {d:.3} ms (n={d}); {d} draw calls, {d} instances; {d} heap allocs inside frames; {d} GL errors", .{
            why,                                                            self.perf.frames,       self.perf.window_frames, cpu.median / 1000, cpu.p95 / 1000,
            if (self.perf.gpu_done) "ready (start to GPU done)" else "GPU", gpu_s.median / 1000,    gpu_s.p95 / 1000,        gpu_s.n,           self.perf.draw_calls,
            self.perf.instances,                                            self.perf.frame_allocs, self.gl_errors,
        });
        const wf: f64 = @floatFromInt(@max(self.perf.window_frames, 1));
        log.info("perf: CPU mean per frame: tick + build {d:.3} ms, GL submit {d:.3} ms (wall); thread CPU time {d:.3} ms", .{
            @as(f64, @floatFromInt(self.build_ns_sum)) / wf / 1e6, @as(f64, @floatFromInt(self.submit_ns_sum)) / wf / 1e6, @as(f64, @floatFromInt(self.thread_ns_sum)) / wf / 1e6,
        });
        self.thread_ns_sum = 0;
        const ts = self.gpu.t_sum;
        log.info("perf: GL mean per frame: timer {d:.3}, upload {d:.3}, draw {d:.3}, swap {d:.3} ms", .{
            @as(f64, @floatFromInt(ts[0])) / wf / 1e6, @as(f64, @floatFromInt(ts[1])) / wf / 1e6, @as(f64, @floatFromInt(ts[2])) / wf / 1e6, @as(f64, @floatFromInt(ts[3])) / wf / 1e6,
        });
        self.gpu.t_sum = @splat(0);
        self.build_ns_sum = 0;
        self.submit_ns_sum = 0;
        self.perf.window_frames = 0;
        self.report_at = now + 5 * std.time.ns_per_s;
        const miss = self.perf.missed(self.period_ns);
        log.info("perf: {d:.1} fps over the last second at a {d:.2} ms vsync; {d} of the last {d} frames came a vsync or more late", .{
            self.perf.fps(self.last_vsync), @as(f32, @floatFromInt(self.period_ns)) / 1e6, miss.late, miss.n,
        });
        const px = self.batch.shaded(0, self.batch.len);
        const screen = self.gpu.width * self.gpu.height;
        log.info("perf: shades {d:.2} screens: flat {d:.2}, edges {d:.2}, shadow {d:.2}, glyph {d:.2}, arc {d:.2}, line {d:.2}", .{
            (px[0] + px[1] + px[2] + px[3] + px[4] + px[5]) / screen, px[5] / screen, px[0] / screen, px[1] / screen, px[2] / screen, px[3] / screen, px[4] / screen,
        });
        if (gpu_mod.spin) {
            // The biggest shaded instances (a debugging aid).
            var top: [10]usize = @splat(0);
            var area: [10]f32 = @splat(0);
            for (0..self.batch.len) |i| {
                const it = self.batch.items[i];
                const kind: usize = @intFromFloat(it.params[1] + 0.5);
                const pad: f32 = if (kind == 1) it.params[2] * 2.5 + 1 else if (kind == 2 or kind == 5) 0 else 1;
                const a = @max(@min(it.rect[0] + it.rect[2] + pad, it.clip[2]) - @max(it.rect[0] - pad, it.clip[0]), 0) * @max(@min(it.rect[1] + it.rect[3] + pad, it.clip[3]) - @max(it.rect[1] - pad, it.clip[1]), 0);
                var j: usize = 10;
                while (j > 0 and area[j - 1] < a) j -= 1;
                if (j == 10) continue;
                var m: usize = 9;
                while (m > j) : (m -= 1) {
                    area[m] = area[m - 1];
                    top[m] = top[m - 1];
                }
                area[j] = a;
                top[j] = i;
            }
            for (top, area) |i, a| {
                const it = self.batch.items[i];
                log.info("  #{d} kind {d:.0} area {d:.3} scr rect {d:.0},{d:.0} {d:.0}x{d:.0} radius {d:.0} flags {d:.0} sigma {d:.0}", .{ i, it.params[1], a / screen, it.rect[0], it.rect[1], it.rect[2], it.rect[3], it.radii[0], it.params[3], it.params[2] });
            }
        }
    }

    fn load(self: *App) void {
        var prop: [c.PROP_VALUE_MAX]u8 = undefined;
        // `debug.tempo.perf 1` shows the frame-time chip, and the panel it opens.
        const dev = c.__system_property_get("debug.tempo.perf", &prop) > 0 and prop[0] == '1';
        self.ui.dev = dev;
        if (c.__system_property_get("debug.tempo.demo", &prop) > 0 and prop[0] >= '1' and prop[0] <= '3') {
            self.demo = true;
            var st: State = .demo(wallMs());
            st.dark = @intFromBool(prop[0] != '1');
            self.ui = Ui.init(st);
            self.ui.dev = dev;
            log.warn("app: a made-up list, never saved (debug.tempo.demo)", .{});
            return;
        }
        const data_path: [*:0]const u8 = self.glue.activity.*.internalDataPath orelse {
            log.warn("app: no internal data path; state will not persist", .{});
            return;
        };
        const dir = std.mem.span(data_path);
        var db_buf: [256]u8 = undefined;
        const db_path = std.fmt.bufPrintSentinel(&db_buf, "{s}/{s}", .{ dir, db_mod.file_name }, 0) catch return;
        var db = db_mod.Db.open(db_path.ptr) catch |e| {
            log.err("app: sqlite open failed ({t}); state will not persist", .{e});
            return;
        };
        var legacy_buf: [256]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&legacy_buf, "{s}/state.bin", .{dir}, 0)) |legacy| {
            const mig = db.importLegacyBin(legacy.ptr);
            if (mig != .no_file and mig != .already_saved) log.info("app: legacy state.bin migration: {t}", .{mig});
        } else |_| {}
        const loaded = db.load(self.ui.st);
        self.ui = Ui.init(loaded);
        self.ui.dev = dev;
        self.db = db;
        log.info("app: sqlite {s} ready (wal={}, {d} tasks, {d} sessions, theme={d})", .{
            db_mod.Db.version(), db.wal, loaded.task_count, loaded.sessions, loaded.dark,
        });
    }

    /// Saves state atomically inside one SQLite WAL transaction.
    fn save(self: *App) void {
        if (self.db) |*db| {
            db.save(&self.ui.st) catch log.warn("app: sqlite save failed: {s}", .{db.errmsg()});
        }
    }
};

fn wallMs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divFloor(@as(i64, ts.nsec), 1_000_000);
}

/// Puts this thread level with Android's own drawing threads. A new thread starts at nice 0,
/// where background work on the same core holds a frame up by milliseconds.
fn raisePriority() void {
    const nice: isize = -10; // what Android gives its RenderThread
    const rc = std.os.linux.syscall3(.setpriority, 0, 0, @bitCast(nice));
    if (std.os.linux.errno(rc) != .SUCCESS) log.warn("app: can't raise the frame thread's priority: {t}", .{std.os.linux.errno(rc)});
}

var counting: perf_mod.Counting = .{ .child = std.heap.c_allocator };

pub fn run(glue: *main.Glue) void {
    const looper = c.ALooper_prepare(c.ALOOPER_PREPARE_ALLOW_NON_CALLBACKS) orelse {
        log.err("app: no looper", .{});
        return;
    };
    const self = counting.allocator().create(App) catch {
        log.err("app: out of memory", .{});
        return;
    };
    defer counting.allocator().destroy(self);
    const now_wall = wallMs();
    self.* = .{ .glue = glue, .looper = looper, .counting = &counting, .ui = Ui.init(State.seeded(now_wall)) };
    self.ui.st.rollDay(ui_mod.dayKey(now_wall));
    self.load();
    self.ui.st.rollDay(ui_mod.dayKey(now_wall));
    self.choreographer = c.AChoreographer_getInstance();
    self.timelines = vsync_mod.Timelines.load();
    log.info("app: animation time from {s}", .{if (self.timelines != null) "frame timelines (expected presentation time)" else "vsync + refresh period"});
    if (self.choreographer) |ch| c.AChoreographer_registerRefreshRateCallback(ch, App.onRefreshRate, self);
    defer if (self.choreographer) |ch| c.AChoreographer_unregisterRefreshRateCallback(ch, App.onRefreshRate, self);
    self.env = jni.attach(glue.activity.*.vm) catch null;
    defer if (self.env != null) jni.detach(glue.activity.*.vm);
    if (self.env) |env| notify.channels(env, glue.activity.*.clazz);
    self.haptics.start(glue.activity.*.vm, glue.activity.*.clazz);
    defer self.haptics.stop();
    raisePriority();
    self.pacing = .init();
    self.hint = .init(perf_mod.budget_ns);
    defer self.hint.deinit();
    _ = c.ALooper_addFd(looper, glue.bell.fd, id_events, c.ALOOPER_EVENT_INPUT, null, null);

    while (!self.quit) {
        var timeout: c_int = -1;
        if (self.visible()) if (self.ui.nextWakeNs(log.now(), wallMs())) |ns| {
            timeout = @intCast(@max(@divFloor(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms), 1));
        };
        // While the Quick-Add sheet is open, the soft keyboard's editor is read every 50 ms
        // (no frame is drawn for that unless its text changed).
        const polling = self.ui.sheet_open and self.visible();
        const ui_timeout = timeout;
        if (polling) timeout = if (timeout < 0) poll_ms else @min(timeout, poll_ms);
        const id = c.ALooper_pollOnce(timeout, null, null, null);
        switch (id) {
            id_events => self.handleEvents(),
            id_input => self.handleInput(),
            c.ALOOPER_POLL_TIMEOUT => {
                if (polling) self.glue.editor.send(editor.Cmd.poll, "");
                if (ui_timeout >= 0 and ui_timeout <= timeout) self.requestFrame();
            },
            else => {},
        }
    }
}

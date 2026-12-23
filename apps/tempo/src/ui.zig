//! Tempo's two screens, Focus and Tasks, immediate mode: each frame lays out and draws everything
//! into the GPU batch from the state and a set of springs, and records where the touchable things
//! are for the next touch. Nothing here allocates.
//!
//! Interaction rules (interaction-intent):
//! - Buttons act on release while still over them; sliding off cancels.
//! - Everything that can be done is a labelled button somewhere; gestures are only short cuts.
//! - A tap on a task opens its menu. Press and hold (270 ms) opens it too, and without lifting
//!   the finger can slide onto an item (a detent each time the highlight moves) and let go to
//!   choose it; slide away to choose nothing. A quick lift leaves the menu open to tap.
//! - Swipes commit past a threshold the finger can feel and back out when reversed.
//! - Dragging a task by its grip reorders it live; near the list's ends the list scrolls,
//!   faster the closer the finger is to the edge.
//! - Deleting, clearing, resetting and skipping act at once and offer Undo: nothing asks first.

const std = @import("std");
const c = @import("c");
const motion = @import("motion.zig");
const Anim = motion.Anim;
const color = @import("color.zig");
const Color = color.Color;
const theme = @import("theme.zig");
const Palette = theme.Palette;
const gpu = @import("gpu.zig");
const Batch = gpu.Batch;
const shaders = @import("shaders.zig");
const text_mod = @import("text.zig");
const Text = text_mod.Text;
const Style = text_mod.Style;
const state_mod = @import("state.zig");
const State = state_mod.State;
const Mode = state_mod.Mode;
const Tab = state_mod.Tab;
const Priority = state_mod.Priority;
const Tag = state_mod.Tag;
const perf_mod = @import("perf.zig");
const Perf = perf_mod.Perf;
const jni = @import("jni.zig");
const Haptic = jni.Haptic;
const intent = @import("intent.zig");
const Section = intent.Section;

const tau = std.math.pi * 2.0;
const ms = std.time.ns_per_ms;
const max_tasks = state_mod.max_tasks;
const clear: Color = .{ 0, 0, 0, 0 };

pub const Hit = enum(u8) {
    none,
    theme,
    perf,
    panel,
    hold_hz,
    seg,
    dial,
    preset,
    reset,
    primary,
    skip,
    now_card,
    nav_focus,
    nav_tasks,
    fab,
    filter,
    section,
    clear_done,
    row,
    check,
    grip,
    toast,
    undo,
    banner,
    banner_done,
    banner_snooze,
    menu_scrim,
    menu_item,
    sheet_scrim,
    sheet,
    sheet_close,
    field,
    due_chip,
    prio_chip,
    tag_chip,
    add,
};

const HitRec = struct {
    /// x0, y0, x1, y1.
    r: [4]f32 = @splat(0),
    id: Hit = .none,
    idx: u8 = 0,

    fn same(a: HitRec, b: HitRec) bool {
        return a.id == b.id and a.idx == b.idx;
    }

    fn contains(h: HitRec, x: f32, y: f32, slop: f32) bool {
        return x >= h.r[0] - slop and x < h.r[2] + slop and y >= h.r[1] - slop and y < h.r[3] + slop;
    }
};

const Gesture = struct {
    x0: f32 = 0,
    y0: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    last_y: f32 = 0,
    t0: u64 = 0,
    hit: HitRec = .{},
    kind: enum { pending, scroll, swipe, dial, reorder, menu, dead } = .pending,
    /// The finger stopped a moving list: not a tap.
    caught: bool = false,
    /// The finger stopped the list (fast or not); it is let go on lift unless the touch scrolled.
    held: bool = false,
    crossed: bool = false,
    last_minute: u8 = 0,
    /// The reminder under the finger (its stable slot), for row gestures.
    slot: u8 = 0,
};

/// Per reminder, by stable slot (`Ui.ids` maps list position to slot), so animations follow a
/// reminder through reorders, deletions and Undo.
const RowFx = struct {
    swipe: Anim = .init(0, .{ .duration = 0.42, .bounce = 0.12 }, 0.3),
    /// 0 open, 1 done: the check springs in with a little overshoot.
    done_t: Anim = .init(0, .{ .duration = 0.4, .bounce = 0.32 }, 0.002),
    /// 1 shown, 0 filtered out or collapsed.
    vis: Anim = .init(1, .{ .duration = 0.36, .bounce = 0 }, 0.002),
    /// Content y: rows glide to new places.
    y: Anim = .init(0, .{ .duration = 0.44, .bounce = 0.1 }, 0.4),
    now_t: Anim = .init(0, .{ .duration = 0.3, .bounce = 0 }, 0.002),
    lift: Anim = .init(0, .{ .duration = 0.32, .bounce = 0.2 }, 0.002),
    placed: bool = false,
    /// A reminder just checked off stays in its section for a moment, so the check is seen.
    linger_until: u64 = 0,
    linger_sec: Section = .today,
};

const Ghost = struct {
    active: bool = false,
    title: [state_mod.title_cap]u8 = undefined,
    title_len: usize = 0,
    /// Content y and the section it was in.
    y: f32 = 0,
    height: Anim = .init(1, .{ .duration = 0.36, .bounce = 0 }, 0.002),
    slide: Anim = .init(0, .{ .duration = 0.3, .bounce = 0 }, 0.5),
};

const Toast = struct {
    msg: [96]u8 = undefined,
    len: usize = 0,
    until: u64 = 0,
    undo: bool = false,
    show: Anim = .init(0, .{ .duration = 0.42, .bounce = 0.18 }, 0.001),
};

const Banner = struct {
    active: bool = false,
    slot: u8 = 0,
    until: u64 = 0,
    t: Anim = .init(0, .{ .duration = 0.5, .bounce = 0.2 }, 0.001),
};

const menu_items = [_][]const u8{ "Start focus", "Edit", "Remind me in 15 min", "Move to tomorrow", "Priority", "Delete" };
const menu_priority = 4;

const Menu = struct {
    open: bool = false,
    slot: u8 = 0,
    t: Anim = .init(0, .{ .duration = 0.42, .bounce = 0.2 }, 0.001),
    /// The highlight pill's position (in items) and opacity.
    hl: Anim = .init(0, .{ .duration = 0.24, .bounce = 0.16 }, 0.002),
    hl_a: Anim = .init(0, .{ .duration = 0.16, .bounce = 0 }, 0.002),
    item: ?u8 = null,
    /// The finger is down (from the long press, or a new press while open).
    drag: bool = false,
    moved: bool = false,
    from_scrim: bool = false,
    /// The row's screen rect when it opened (x, y, w, h), and the menu's place.
    anchor: [4]f32 = @splat(0),
    x: f32 = 0,
    y: f32 = 0,
    below: bool = true,
};

const Drag = struct {
    slot: u8,
    origin: usize,
    /// Finger y minus the row's top, and the finger's screen y.
    grab: f32,
    y: f32,
    sec: Section,
};

const due_names = [_][]const u8{ "Never", "15 min", "1 hour", "Tomorrow" };
/// Editing a task whose reminder is already set: none of `due_names`, leave it as it is.
const due_keep: u8 = 255;
const prio_names = [_][]const u8{ "None", "Low", "Medium", "High" };
const tag_names = [_][]const u8{ "Inbox", "Work", "Personal" };
const filter_names = [_][]const u8{ "All", "Inbox", "Work", "Personal" };
const section_names = [_][]const u8{ "Today", "Upcoming", "Done" };
/// The lengths offered under the ring, minutes, by kind of session. The ring sets any other.
const presets = [2][4]u8{ .{ 15, 25, 45, 60 }, .{ 5, 10, 15, 30 } };

/// Sizes used in more than one place, dp.
const margin = 20;
const fab_size = 56;
const menu_item_h = 52;

/// What the app should do on the UI's behalf after a touch or frame.
pub const Effects = struct {
    haptic: ?Haptic = null,
    /// Show (true) or hide (false) the soft keyboard.
    ime: ?bool = null,
    save: bool = false,
};

const Undo = struct { st: State, ids: [max_tasks]u8 };

pub const Ui = struct {
    st: State,
    ids: [max_tasks]u8 = blk: {
        var a: [max_tasks]u8 = undefined;
        for (&a, 0..) |*v, i| v.* = @intCast(i);
        break :blk a;
    },
    rows: [max_tasks]RowFx = @splat(.{}),
    undo: ?Undo = null,

    w: f32 = 1080,
    h: f32 = 2400,
    dp: f32 = 2.5,
    top: f32 = 0,
    bottom: f32 = 0,
    /// The soft keyboard's height, pixels (0 while hidden).
    ime: f32 = 0,
    /// The display's refresh rate the app asked for.
    target_hz: f32 = 60,
    /// The local zone's offset from UTC, ms, and the wall clock, as of the last tick or frame.
    tz: i64 = 0,
    wall: i64 = 0,

    theme_t: Anim = .init(0, .{ .duration = 0.6, .bounce = 0 }, 0.001),
    /// 0 on Focus, 1 on Break.
    mode_t: Anim = .init(0, .{ .duration = 0.45 }, 0.001),
    seg_x: Anim = .init(0, .{ .duration = 0.36, .bounce = 0 }, 0.001),
    sweep: Anim = .init(25.0 / 60.0, .{ .duration = 0.45, .bounce = 0.12 }, 0.0002),
    handle: Anim = .init(0, .{ .duration = 0.3, .bounce = 0.35 }, 0.001),
    pulse: Anim = .init(0, .{ .duration = 0.6, .bounce = 0.45 }, 0.001),
    panel: Anim = .init(0, .{ .duration = 0.38, .bounce = 0.12 }, 0.001),
    hold_knob: Anim = .init(0, .{ .duration = 0.3, .bounce = 0.3 }, 0.001),
    run_t: Anim = .init(0, .{ .duration = 0.4, .bounce = 0 }, 0.001),
    tab_t: Anim = .init(0, .{ .duration = 0.46, .bounce = 0.14 }, 0.001),
    fab_t: Anim = .init(0, .{ .duration = 0.42, .bounce = 0.3 }, 0.001),
    filter_x: Anim = .init(0, .{ .duration = 0.36, .bounce = 0.14 }, 0.001),
    sec_top: [3]Anim = @splat(.init(0, .{ .duration = 0.44, .bounce = 0.1 }, 0.4)),
    sec_h: [3]Anim = @splat(.init(0, .{ .duration = 0.44, .bounce = 0.1 }, 0.4)),
    sec_vis: [3]Anim = @splat(.init(0, .{ .duration = 0.36, .bounce = 0 }, 0.002)),
    sec_placed: [3]bool = @splat(false),
    sec_card: [3]f32 = @splat(0),
    chev: Anim = .init(1, .{ .duration = 0.32, .bounce = 0.2 }, 0.002),
    press: Anim = .init(0, .{ .duration = 0.18, .bounce = 0 }, 0.002),
    press_key: HitRec = .{},
    ghost: Ghost = .{},
    toast: Toast = .{},
    banner: Banner = .{},
    menu: Menu = .{},
    scroll: [2]motion.Scroller = .{ .{}, .{} },
    vel: motion.Velocity = .{},
    drag: ?Drag = null,
    last_build: u64 = 0,

    /// `debug.tempo.perf 1`: the frame timer's chip in the header, and its panel.
    dev: bool = false,
    hold_hz: bool = false,
    /// The perf chip's reading, latched four times a second (see `header`).
    chip_us: f32 = 0,
    chip_ok: bool = true,
    chip_at: u64 = 0,
    perf_open: bool = false,
    dragging_dial: bool = false,

    sheet_open: bool = false,
    sheet_t: Anim = .init(0, .{ .duration = 0.46, .bounce = 0.1 }, 0.001),
    field: [state_mod.title_cap]u8 = undefined,
    field_len: usize = 0,
    caret_t0: u64 = 0,
    /// The task being edited (its slot); null: a new one.
    editing: ?u8 = null,
    due_pick: u8 = 0,
    prio_pick: Priority = .none,
    tag_pick: Tag = .inbox,

    hits: [224]HitRec = undefined,
    hit_len: usize = 0,
    /// Touch areas are cut to this (the scroll viewport while its content is laid out).
    hit_clip: [4]f32 = .{ 0, 0, 1e6, 1e6 },
    /// Only the tab being shown takes touches.
    hits_on: bool = true,
    /// The dial's centre and radius as last laid out.
    dial_geo: [3]f32 = .{ 0, 0, 1 },
    /// Each reminder's row on screen as last drawn (x, y, w, h), by slot.
    row_rect: [max_tasks][4]f32 = @splat(@splat(0)),
    gesture: ?Gesture = null,
    fx: Effects = .{},

    /// This frame's colours, and how dark they are (0 light, 1 dark).
    pal: Palette = theme.light,
    accent: Color = .{ 0, 0, 0, 1 },
    dk: f32 = 0,
    fade: [4]f32 = .{ 0, 0, 0, 0 },
    /// The current tab layer's sideways offset and opacity.
    base_dx: f32 = 0,
    base_op: f32 = 1,
    vp_top: f32 = 0,
    nav_top: f32 = 0,

    pub fn init(st: State) Ui {
        var u: Ui = .{ .st = st };
        // 2 was a third look, frosted glass on black: dark now.
        if (u.st.dark > 1) u.st.dark = 1;
        if (u.st.task_count > max_tasks) u.st.task_count = 0;
        u.st.fixCurrent();
        const m = @backingInt(st.mode);
        u.mode_t.set(@floatFromInt(m));
        u.seg_x.set(@floatFromInt(m));
        u.theme_t.set(@floatFromInt(u.st.dark));
        u.tab_t.set(@floatFromInt(@backingInt(st.tab)));
        u.fab_t.set(@floatFromInt(@backingInt(st.tab)));
        u.chev.set(@floatFromInt(st.completed_open));
        u.filter_x.set(@floatFromInt(@min(st.filter_tag, 3)));
        for (0..u.st.task_count) |i| {
            const f = &u.rows[u.ids[i]];
            f.done_t.set(@floatFromInt(u.st.tasks[i].done));
            f.now_t.set(if (u.st.current == @as(i8, @intCast(i))) 1 else 0);
        }
        u.run_t.set(if (st.run == .running) 1 else 0);
        return u;
    }

    /// The theme is still visibly fading from one to the other (as of the last frame).
    pub fn themeFading(u: *const Ui) bool {
        return @abs(u.dk - @as(f32, @floatFromInt(@min(u.st.dark, 1)))) > 0.04;
    }

    pub fn resize(u: *Ui, w: f32, h: f32, dp: f32, top: f32, bottom: f32) void {
        u.w = w;
        u.h = h;
        u.dp = dp;
        u.top = top;
        u.bottom = bottom;
    }

    fn d(u: *const Ui, v: f32) f32 {
        return v * u.dp;
    }

    fn feel(u: *Ui, k: Haptic) void {
        if (u.fx.haptic) |have| if (@backingInt(have) >= @backingInt(k)) return;
        u.fx.haptic = k;
    }

    // ---------------------------------------------------------------------------------------
    // The list, keeping the slots in step with the state.

    fn indexOfSlot(u: *const Ui, slot: u8) ?usize {
        for (u.ids[0..u.st.task_count], 0..) |s, i| if (s == slot) return i;
        return null;
    }

    fn rowFx(u: *Ui, i: usize) *RowFx {
        return &u.rows[u.ids[i]];
    }

    fn listRemove(u: *Ui, i: usize) void {
        const n = u.st.task_count;
        if (i >= n) return;
        const slot = u.ids[i];
        var k = i;
        while (k + 1 < n) : (k += 1) u.ids[k] = u.ids[k + 1];
        u.ids[n - 1] = slot;
        u.st.removeTask(i);
    }

    fn listMove(u: *Ui, from: usize, to: usize) void {
        if (from >= u.st.task_count or to >= u.st.task_count or from == to) return;
        const slot = u.ids[from];
        if (from < to) {
            var k = from;
            while (k < to) : (k += 1) u.ids[k] = u.ids[k + 1];
        } else {
            var k = from;
            while (k > to) : (k -= 1) u.ids[k] = u.ids[k - 1];
        }
        u.ids[to] = slot;
        u.st.moveTask(from, to);
    }

    fn listAdd(u: *Ui, title: []const u8, prio: Priority, tag: Tag, due: i64) bool {
        const n = u.st.task_count;
        if (u.st.addTask(title, prio, tag, due) == null) return false;
        const slot = u.ids[n];
        var k = n;
        while (k > 0) : (k -= 1) u.ids[k] = u.ids[k - 1];
        u.ids[0] = slot;
        u.rows[slot] = .{};
        u.rows[slot].vis.set(0);
        return true;
    }

    fn snapshot(u: *Ui) void {
        u.undo = .{ .st = u.st, .ids = u.ids };
    }

    fn syncRows(u: *Ui, now: u64) void {
        u.st.fixCurrent();
        for (0..u.st.task_count) |i| {
            const f = u.rowFx(i);
            f.done_t.to(@floatFromInt(u.st.tasks[i].done), now);
            f.now_t.to(if (u.st.current == @as(i8, @intCast(i))) 1 else 0, now);
        }
    }

    fn rowSection(u: *const Ui, i: usize, now: u64, wall: i64) Section {
        const f = &u.rows[u.ids[i]];
        if (now < f.linger_until) return f.linger_sec;
        const tk = &u.st.tasks[i];
        return intent.sectionOf(tk.done == 1, tk.due_ms, wall, u.tz);
    }

    fn passesFilter(u: *const Ui, i: usize) bool {
        const ft = u.st.filter_tag;
        return ft == 0 or @backingInt(u.st.tasks[i].tag) == ft - 1;
    }

    // ---------------------------------------------------------------------------------------
    // Actions

    fn say(u: *Ui, now: u64, undo: bool, comptime fmt: []const u8, args: anytype) void {
        u.sayFor(now, undo, if (undo) 6000 else 3200, fmt, args);
    }

    fn sayFor(u: *Ui, now: u64, undo: bool, ms_long: u64, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&u.toast.msg, fmt, args) catch u.toast.msg[0..0];
        u.toast.len = s.len;
        u.toast.until = now + ms_long * ms;
        u.toast.undo = undo;
        u.toast.show.to(1, now);
        if (!undo) u.undo = null;
    }

    fn setMode(u: *Ui, m: Mode, now: u64) void {
        u.st.setMode(m);
        u.syncMode(now);
    }

    fn syncMode(u: *Ui, now: u64) void {
        const mi = @backingInt(u.st.mode);
        u.mode_t.to(@floatFromInt(mi), now);
        u.seg_x.to(@floatFromInt(mi), now);
        u.run_t.to(if (u.st.run == .running) 1 else 0, now);
    }

    fn setTab(u: *Ui, tab: Tab, now: u64) void {
        if (u.st.tab == tab) return;
        u.st.tab = tab;
        const v: f32 = @floatFromInt(@backingInt(tab));
        u.tab_t.to(v, now);
        u.fab_t.to(v, now);
        u.fx.save = true;
    }

    fn setCurrent(u: *Ui, i: usize, now: u64) void {
        u.st.current = @intCast(i);
        u.syncRows(now);
        u.fx.save = true;
    }

    fn switchTheme(u: *Ui, now: u64) void {
        u.st.dark ^= 1;
        u.theme_t.to(@floatFromInt(u.st.dark), now);
        u.feel(.tick);
        u.fx.save = true;
    }

    fn activate(u: *Ui, h: HitRec, now: u64, wall: i64) void {
        switch (h.id) {
            .theme => u.switchTheme(now),
            .perf => {
                u.perf_open = !u.perf_open;
                u.panel.to(if (u.perf_open) 1 else 0, now);
            },
            .hold_hz => {
                u.hold_hz = !u.hold_hz;
                u.hold_knob.to(if (u.hold_hz) 1 else 0, now);
                u.feel(.tick);
            },
            .seg => {
                const m: Mode = @fromBackingInt(@intCast(h.idx));
                if (m == u.st.mode) return;
                const was_on = u.st.run != .idle;
                if (was_on) u.snapshot();
                const name = modeName(u.st.mode);
                u.setMode(m, now);
                u.feel(.detent);
                if (was_on) u.say(now, true, "{s} session stopped", .{name});
                u.fx.save = true;
            },
            .primary => {
                switch (u.st.run) {
                    .idle, .paused => u.st.start(wall),
                    .running => u.st.pause(wall),
                }
                u.run_t.to(if (u.st.run == .running) 1 else 0, now);
                u.feel(.click);
                u.fx.save = true;
            },
            .skip => {
                u.snapshot();
                const from = u.st.mode;
                u.st.finish(false);
                u.syncMode(now);
                u.feel(.tick);
                u.say(now, true, "Skipped the {s}", .{shortName(from)});
                u.fx.save = true;
            },
            .preset => {
                if (u.st.run != .idle) return;
                const mi = @backingInt(u.st.mode);
                u.st.minutes[mi] = presets[mi][h.idx];
                u.feel(.detent);
                u.fx.save = true;
            },
            .reset => {
                u.snapshot();
                u.st.reset();
                u.syncMode(now);
                u.feel(.tick);
                u.say(now, true, "Timer reset", .{});
                u.fx.save = true;
            },
            .clear_done => {
                u.snapshot();
                var n: usize = 0;
                var i: usize = 0;
                while (i < u.st.task_count) {
                    if (u.st.tasks[i].done == 1) {
                        u.listRemove(i);
                        n += 1;
                    } else i += 1;
                }
                u.syncRows(now);
                u.feel(.confirm);
                u.say(now, true, "Cleared {d} done", .{n});
                u.fx.save = true;
            },
            .now_card => u.setTab(.tasks, now),
            .nav_focus => {
                u.feel(.detent);
                u.setTab(.focus, now);
            },
            .nav_tasks => {
                u.feel(.detent);
                u.setTab(.tasks, now);
            },
            .fab => u.openSheet(null, now),
            .filter => {
                if (u.st.filter_tag == h.idx) return;
                u.st.filter_tag = h.idx;
                u.feel(.detent);
                u.fx.save = true;
            },
            .section => {
                u.st.completed_open ^= 1;
                u.chev.to(@floatFromInt(u.st.completed_open), now);
                u.feel(.detent);
                u.fx.save = true;
            },
            .row => if (h.idx < u.st.task_count) u.openMenu(u.ids[h.idx], false, now),
            .check => u.toggleDone(h.idx, now, false),
            .undo => u.restore(now),
            .toast => {},
            .banner => {
                u.dismissBanner(now);
                u.setTab(.tasks, now);
            },
            .banner_done => {
                if (u.indexOfSlot(u.banner.slot)) |i| {
                    if (u.st.tasks[i].done == 0) u.toggleDone(i, now, true);
                }
                u.dismissBanner(now);
            },
            .banner_snooze => {
                if (u.indexOfSlot(u.banner.slot)) |i| {
                    u.snapshot();
                    u.st.snoozeTask(i, wall + 15 * 60_000);
                    u.say(now, true, "Reminder in 15 minutes", .{});
                    u.fx.save = true;
                }
                u.feel(.click);
                u.dismissBanner(now);
            },
            .sheet_scrim, .sheet_close => u.closeSheet(now),
            .field => u.fx.ime = true,
            .due_chip => {
                u.due_pick = h.idx;
                u.feel(.detent);
            },
            .prio_chip => {
                u.prio_pick = @fromBackingInt(@intCast(h.idx));
                u.feel(.detent);
            },
            .tag_chip => {
                u.tag_pick = @fromBackingInt(@intCast(h.idx));
                u.feel(.detent);
            },
            .add => u.submitSheet(now, wall),
            else => {},
        }
    }

    fn restore(u: *Ui, now: u64) void {
        const un = u.undo orelse return;
        var was: [max_tasks]bool = @splat(false);
        for (u.ids[0..u.st.task_count]) |s| was[s] = true;
        u.st = un.st;
        u.ids = un.ids;
        u.undo = null;
        u.ghost.active = false;
        for (u.ids[0..u.st.task_count]) |s| if (!was[s]) {
            u.rows[s] = .{};
            u.rows[s].vis.set(0);
        };
        for (0..u.st.task_count) |i| u.rowFx(i).done_t.set(@floatFromInt(u.st.tasks[i].done));
        u.syncRows(now);
        u.syncMode(now);
        u.chev.to(@floatFromInt(u.st.completed_open), now);
        u.toast.show.to(0, now);
        u.toast.until = 0;
        u.feel(.tick);
        u.fx.save = true;
    }

    fn toggleDone(u: *Ui, i: usize, now: u64, with_undo: bool) void {
        if (i >= u.st.task_count) return;
        const tk = &u.st.tasks[i];
        const f = u.rowFx(i);
        f.linger_sec = u.rowSection(i, now, u.wall);
        f.linger_until = now + 650 * ms;
        if (with_undo) u.snapshot();
        tk.done ^= 1;
        f.done_t.to(@floatFromInt(tk.done), now);
        u.feel(if (tk.done == 1) .click else .tick);
        if (with_undo) {
            var short: [40]u8 = undefined;
            u.say(now, true, "Completed \u{201C}{s}\u{201D}", .{clip(&short, tk.name(), 22)});
        }
        u.fx.save = true;
    }

    fn removeRow(u: *Ui, i: usize, now: u64, slide_from: f32) void {
        if (i >= u.st.task_count) return;
        u.snapshot();
        const name = u.st.tasks[i].name();
        const f = u.rowFx(i);
        u.ghost = .{ .active = true, .y = f.y.get(now) };
        @memcpy(u.ghost.title[0..name.len], name);
        u.ghost.title_len = name.len;
        u.ghost.slide.set(slide_from);
        u.ghost.slide.to(-u.w, now);
        u.ghost.height.set(1);
        u.ghost.height.to(0, now);
        u.listRemove(i);
        u.syncRows(now);
        var short: [40]u8 = undefined;
        u.say(now, true, "Deleted \u{201C}{s}\u{201D}", .{clip(&short, u.ghost.title[0..u.ghost.title_len], 22)});
        u.fx.save = true;
    }

    fn openSheet(u: *Ui, edit: ?u8, now: u64) void {
        u.sheet_open = true;
        u.sheet_t.to(1, now);
        u.editing = null;
        u.field_len = 0;
        u.due_pick = 0;
        u.prio_pick = .none;
        u.tag_pick = if (u.st.filter_tag > 0) @fromBackingInt(@intCast(u.st.filter_tag - 1)) else .inbox;
        if (edit) |slot| if (u.indexOfSlot(slot)) |i| {
            const tk = &u.st.tasks[i];
            u.editing = slot;
            u.field_len = tk.name().len;
            @memcpy(u.field[0..u.field_len], tk.name());
            u.due_pick = if (tk.due_ms == 0) 0 else due_keep;
            u.prio_pick = tk.priority;
            u.tag_pick = tk.tag;
        };
        u.caret_t0 = now;
        u.fx.ime = true;
        u.feel(.tick);
    }

    fn closeSheet(u: *Ui, now: u64) void {
        if (!u.sheet_open) return;
        u.sheet_open = false;
        u.sheet_t.to(0, now);
        u.fx.ime = false;
    }

    fn submitSheet(u: *Ui, now: u64, wall: i64) void {
        const title = std.mem.trim(u8, u.field[0..u.field_len], " ");
        if (title.len == 0) {
            u.feel(.tick);
            return;
        }
        const due: i64 = switch (u.due_pick) {
            1 => wall + 15 * 60_000,
            2 => wall + 60 * 60_000,
            3 => intent.atLocal(wall, u.tz, 1, 9 * 60),
            else => 0,
        };
        var short: [40]u8 = undefined;
        if (u.editing) |slot| {
            if (u.indexOfSlot(slot)) |i| {
                const tk = &u.st.tasks[i];
                tk.rename(title);
                tk.priority = u.prio_pick;
                tk.tag = u.tag_pick;
                if (u.due_pick != due_keep) u.st.snoozeTask(i, due);
            }
        } else if (u.listAdd(title, u.prio_pick, u.tag_pick, due)) {
            u.scroll[1].pos = 0;
            u.scroll[1].mode = .idle;
            u.say(now, false, "Added \u{201C}{s}\u{201D}", .{clip(&short, title, 24)});
        } else {
            u.say(now, false, "The list is full. Clear some tasks first.", .{});
            u.feel(.tick);
            return;
        }
        u.syncRows(now);
        if (u.st.filter_tag != 0 and u.st.filter_tag != @backingInt(u.tag_pick) + 1) u.st.filter_tag = 0;
        u.feel(.confirm);
        u.fx.save = true;
        u.closeSheet(now);
    }

    fn showBanner(u: *Ui, slot: u8, now: u64) void {
        u.banner.active = true;
        u.banner.slot = slot;
        u.banner.until = now + 12 * std.time.ns_per_s;
        u.banner.t.to(1, now);
        u.feel(.confirm);
    }

    fn dismissBanner(u: *Ui, now: u64) void {
        u.banner.active = false;
        u.banner.until = 0;
        u.banner.t.to(0, now);
    }

    fn openMenu(u: *Ui, slot: u8, held: bool, now: u64) void {
        const r = u.row_rect[slot];
        // `held`: from a press and hold, so the finger can slide onto an item and let go.
        u.menu = .{ .open = true, .slot = slot, .drag = held, .anchor = r };
        u.menu.t.set(0);
        u.menu.t.to(1, now);
        const place = intent.placeMenu(r[1], r[1] + r[3], u.menuHeight(), u.d(10), u.top + u.d(12), u.h - u.bottom - u.d(12));
        u.menu.y = @round(place.y);
        u.menu.below = place.below;
        u.menu.x = @round(r[0] + r[2] - u.menuWidth());
        u.press.to(0, now);
        u.feel(if (held) .pop else .detent);
    }

    fn closeMenu(u: *Ui, now: u64) void {
        u.menu.open = false;
        u.menu.drag = false;
        u.menu.t.to(0, now);
        u.menu.hl_a.to(0, now);
    }

    fn menuHeight(u: *const Ui) f32 {
        return u.d(menu_item_h * menu_items.len + 12);
    }

    fn menuWidth(u: *const Ui) f32 {
        return @round(@min(u.d(264), u.w - u.d(48)));
    }

    fn menuItemAt(u: *const Ui, x: f32, y: f32) ?u8 {
        const mw = u.menuWidth();
        if (x < u.menu.x or x > u.menu.x + mw) return null;
        const rel = y - u.menu.y - u.d(6);
        if (rel < 0 or rel >= u.d(menu_item_h) * menu_items.len) return null;
        return @intFromFloat(@floor(rel / u.d(menu_item_h)));
    }

    fn menuTrack(u: *Ui, x: f32, y: f32, now: u64) void {
        const item = u.menuItemAt(x, y);
        if (item != u.menu.item) {
            if (item) |k| {
                if (u.menu.item == null) u.menu.hl.set(@floatFromInt(k)) else u.menu.hl.to(@floatFromInt(k), now);
                u.feel(.detent);
            }
            u.menu.item = item;
            u.menu.hl_a.to(if (item != null) 1 else 0, now);
        }
    }

    fn menuCommit(u: *Ui, k: u8, now: u64, wall: i64) void {
        u.closeMenu(now);
        u.feel(.click);
        const i = u.indexOfSlot(u.menu.slot) orelse return;
        const tk = &u.st.tasks[i];
        switch (k) {
            0 => if (tk.done == 1) u.toggleDone(i, now, false) else {
                u.setCurrent(i, now);
                if (u.st.run == .idle) {
                    if (u.st.mode != .focus) u.setMode(.focus, now);
                    u.st.start(wall);
                    u.syncMode(now);
                }
                u.setTab(.focus, now);
            },
            1 => u.openSheet(u.menu.slot, now),
            2 => {
                u.snapshot();
                u.st.snoozeTask(i, wall + 15 * 60_000);
                u.say(now, true, "Reminder in 15 minutes", .{});
            },
            3 => {
                u.snapshot();
                const minute: i64 = if (tk.due_ms > 0) @divFloor(@mod(tk.due_ms + u.tz, intent.day_ms), 60_000) else 9 * 60;
                u.st.snoozeTask(i, intent.atLocal(wall, u.tz, 1, minute));
                u.say(now, true, "Moved to tomorrow", .{});
            },
            menu_priority => {
                const p = u.st.cyclePriority(i);
                u.say(now, false, "Priority: {s}", .{prio_names[@backingInt(p)]});
            },
            5 => u.removeRow(i, now, 0),
            else => {},
        }
        u.fx.save = true;
    }

    /// Back: closes what's open, then returns to Focus; false when there was nothing to do.
    pub fn back(u: *Ui, now: u64) bool {
        if (u.drag != null or u.gesture != null) u.cancel(now);
        if (u.sheet_open) {
            u.closeSheet(now);
            return true;
        }
        if (u.menu.open) {
            u.closeMenu(now);
            return true;
        }
        if (u.perf_open) {
            u.perf_open = false;
            u.panel.to(0, now);
            return true;
        }
        if (u.banner.active) {
            u.dismissBanner(now);
            return true;
        }
        if (u.toast.show.target > 0) {
            u.toast.show.to(0, now);
            u.toast.until = 0;
            return true;
        }
        if (u.st.tab == .tasks) {
            u.setTab(.focus, now);
            return true;
        }
        return false;
    }

    /// Back would be used by the app (so the key's down is claimed too).
    pub fn hasOverlay(u: *const Ui) bool {
        return u.sheet_open or u.menu.open or u.perf_open or u.banner.active or u.toast.show.target > 0 or u.st.tab == .tasks;
    }

    /// Typing into the Quick-Add field. True when the key was used.
    pub fn keyInput(u: *Ui, code: i32, shift: bool, now: u64, wall: i64) bool {
        if (!u.sheet_open) return false;
        u.caret_t0 = now;
        switch (code) {
            intent.key.enter => u.submitSheet(now, wall),
            intent.key.del => intent.backspace(&u.field, &u.field_len),
            intent.key.escape => u.closeSheet(now),
            else => {
                const ch = intent.keyChar(code, shift) orelse return false;
                if (!intent.typeInto(&u.field, &u.field_len, ch)) u.feel(.tick);
            },
        }
        return true;
    }

    /// Time passing: the session running out, reminders coming due, presses becoming holds.
    /// Applies the notification buttons pressed while Tempo was away (`State.applyActions`) and
    /// lets the rows follow. Returns how many applied.
    pub fn applyActions(u: *Ui, text: []const u8, now: u64) usize {
        const n = u.st.applyActions(text);
        if (n > 0) {
            u.syncRows(now);
            u.fx.save = true;
        }
        return n;
    }

    pub fn tick(u: *Ui, now: u64, wall: i64) void {
        const tm = localTime(wall);
        u.tz = @as(i64, tm.tm_gmtoff) * 1000;
        u.wall = wall;

        if (u.st.due(wall)) {
            const was = u.st.mode;
            u.st.finish(true);
            u.syncMode(now);
            u.syncRows(now);
            u.pulse.set(0);
            u.pulse.toWith(0, 0, 6, now);
            u.feel(.confirm);
            u.fx.save = true;
            if (was == .focus) {
                u.say(now, false, "Focus done. Take {d} min.", .{u.st.minutes[@backingInt(u.st.mode)]});
            } else u.say(now, false, "Break over. Ready when you are.", .{});
        }

        if (u.st.nextDueTask(wall)) |i| {
            u.st.tasks[i].alerted = 1;
            u.showBanner(u.ids[i], now);
            u.fx.save = true;
        }

        if (u.gesture) |*g| {
            if (g.kind == .pending and g.hit.id == .row and !g.caught and now >= g.t0 + intent.long_press_ns) {
                g.kind = .menu;
                u.openMenu(g.slot, true, now);
            }
        }
    }

    /// When the screen must change next without any touch.
    pub fn nextWakeNs(u: *const Ui, now: u64, wall: i64) ?u64 {
        var best: ?u64 = null;
        const Min = struct {
            fn take(b: *?u64, v: u64) void {
                b.* = if (b.*) |x| @min(x, v) else v;
            }
        };
        if (u.st.run == .running) {
            const left = u.st.remainingMs(wall);
            const into: i64 = @mod(left, 1000);
            const wait_ms: i64 = if (into == 0) 1000 else into;
            Min.take(&best, @as(u64, @intCast(wait_ms)) * ms + 2 * ms);
        }
        if (u.toast.until > 0) Min.take(&best, u.toast.until -| now);
        if (u.banner.until > 0) Min.take(&best, u.banner.until -| now);
        if (u.st.nextReminderMs(wall)) |r| Min.take(&best, @as(u64, @intCast(@max(r, 0))) * ms + 5 * ms);
        // Due labels ("In 14m") turn over with the minute.
        if (u.st.tab == .tasks) Min.take(&best, @as(u64, @intCast(60_000 - @mod(wall, 60_000))) * ms + 20 * ms);
        if (u.sheet_open) {
            const period = 530 * ms;
            Min.take(&best, period - (now -| u.caret_t0) % period);
        }
        if (u.gesture) |g| if (g.kind == .pending and g.hit.id == .row)
            Min.take(&best, (g.t0 + intent.long_press_ns) -| now);
        return best;
    }

    // ---------------------------------------------------------------------------------------
    // Touch

    fn hitAt(u: *const Ui, x: f32, y: f32) HitRec {
        var i = u.hit_len;
        while (i > 0) {
            i -= 1;
            if (u.hits[i].contains(x, y, 0)) return u.hits[i];
        }
        return .{};
    }

    /// Drawn over the scrolling content rather than part of it: dragging these does not scroll,
    /// and touching them does not stop a moving list.
    fn floats(h: HitRec) bool {
        return switch (h.id) {
            .panel, .hold_hz, .toast, .undo, .banner, .banner_done, .banner_snooze, .nav_focus, .nav_tasks, .fab => true,
            else => @backingInt(h.id) >= @backingInt(Hit.menu_scrim),
        };
    }

    fn pressable(h: HitRec) bool {
        return switch (h.id) {
            .none, .panel, .dial, .toast, .banner, .menu_scrim, .sheet_scrim, .sheet, .grip => false,
            else => true,
        };
    }

    fn pressK(u: *const Ui, h: HitRec, now: u64) f32 {
        if (!u.press_key.same(h)) return 0;
        return std.math.clamp(u.press.get(now), 0, 1);
    }

    fn pressStart(u: *Ui, h: HitRec, now: u64) void {
        u.press_key = h;
        u.press.set(0);
        u.press.to(1, now);
    }

    pub fn down(u: *Ui, x: f32, y: f32, now: u64) void {
        var g: Gesture = .{ .x0 = x, .y0 = y, .x = x, .y = y, .last_y = y, .t0 = now };
        g.hit = u.hitAt(x, y);
        // A finger on a moving list stops it, and that touch is not a tap. Only on the list
        // itself: the tab bar, the + button and the other controls floating over it (and the
        // header above it) take their taps even while the list moves.
        const sc = &u.scroll[@backingInt(u.st.tab)];
        if (y >= u.vp_top and !floats(g.hit) and sc.update(now)) {
            const fast = sc.mode == .spring or @abs(sc.decay.velocity(now)) > 150;
            sc.grab(now);
            sc.mode = .idle;
            g.caught = fast;
            g.held = true;
        }
        u.vel.reset();
        u.vel.add(now, -y);

        if (u.menu.open) {
            // Tap-to-choose: press, slide and release work again.
            g.kind = .menu;
            u.menu.drag = true;
            u.menu.moved = false;
            u.menu.from_scrim = g.hit.id != .menu_item;
            u.menuTrack(x, y, now);
            u.gesture = g;
            return;
        }

        switch (g.hit.id) {
            .dial => if (u.st.run == .idle) {
                const cx = u.dial_geo[0];
                const cy = u.dial_geo[1];
                const dist = @sqrt((x - cx) * (x - cx) + (y - cy) * (y - cy));
                const radius = u.dial_geo[2];
                if (dist > radius - u.d(44) and dist < radius + u.d(10)) {
                    g.kind = .dial;
                    g.last_minute = u.st.minutes[@backingInt(u.st.mode)];
                    u.dragging_dial = true;
                    u.handle.to(1, now);
                    u.dialTo(&g, x, y, cx, cy, now);
                }
            },
            .row, .check, .grip => {
                if (g.hit.idx < u.st.task_count) g.slot = u.ids[g.hit.idx];
                if (g.hit.id == .grip and !g.caught) {
                    g.kind = .reorder;
                    const r = u.row_rect[g.slot];
                    const i: usize = g.hit.idx;
                    u.drag = .{ .slot = g.slot, .origin = i, .grab = y - r[1], .y = y, .sec = u.rowSection(i, now, u.wall) };
                    u.rows[g.slot].lift.to(1, now);
                    u.feel(.tick);
                }
            },
            else => {},
        }
        if (!g.caught and pressable(g.hit) and g.kind != .reorder) u.pressStart(g.hit, now);
        u.gesture = g;
    }

    fn dialTo(u: *Ui, g: *Gesture, x: f32, y: f32, cx: f32, cy: f32, now: u64) void {
        var ang = std.math.atan2(x - cx, -(y - cy));
        if (ang < 0) ang += tau;
        var m: i32 = @intFromFloat(@round(ang / tau * 60));
        // Across twelve o'clock: hold at the end rather than wrap from 60 to 1.
        if (g.last_minute >= 45 and m < 15) m = 60;
        if (g.last_minute <= 15 and m > 45) m = 1;
        if (m == 0) m = if (g.last_minute > 30) 60 else 1;
        const mm: u8 = @intCast(std.math.clamp(m, 1, 60));
        if (mm != g.last_minute) {
            u.feel(.detent);
            g.last_minute = mm;
            u.st.minutes[@backingInt(u.st.mode)] = mm;
        }
        u.sweep.to(@as(f32, @floatFromInt(mm)) / 60.0, now);
    }

    pub fn move(u: *Ui, x: f32, y: f32, now: u64) void {
        const g = if (u.gesture) |*gp| gp else return;
        g.x = x;
        g.y = y;
        u.vel.add(now, -y);
        const dx = x - g.x0;
        const dy = y - g.y0;
        const slop = u.d(8);
        const tab: usize = @backingInt(u.st.tab);
        switch (g.kind) {
            .pending => if (dx * dx + dy * dy > slop * slop) {
                u.press.to(0, now);
                const rowish = g.hit.id == .row or g.hit.id == .check;
                if (rowish and @abs(dx) > @abs(dy) * 1.2) {
                    g.kind = .swipe;
                } else if (floats(g.hit)) {
                    g.kind = .dead;
                } else {
                    g.kind = .scroll;
                    u.scroll[tab].grab(now);
                    g.last_y = y;
                }
            },
            .scroll => {
                u.scroll[tab].drag(g.last_y - y);
                g.last_y = y;
            },
            .swipe => {
                const f = &u.rows[g.slot];
                const lim = u.w * 0.42;
                const off = if (@abs(dx) > lim) std.math.sign(dx) * (lim + motion.rubber(@abs(dx) - lim, u.w)) else dx;
                f.swipe.set(off);
                const over = @abs(off) > u.w * 0.28;
                if (over != g.crossed) {
                    g.crossed = over;
                    u.feel(if (over) .pop else .tick);
                }
            },
            .dial => u.dialTo(g, x, y, u.dial_geo[0], u.dial_geo[1], now),
            .reorder => if (u.drag) |*dr| {
                dr.y = y;
            },
            .menu => {
                if (dx * dx + dy * dy > slop * slop) u.menu.moved = true;
                u.menuTrack(x, y, now);
            },
            .dead => {},
        }
    }

    pub fn up(u: *Ui, x: f32, y: f32, now: u64, wall: i64) void {
        const g = u.gesture orelse return;
        u.gesture = null;
        u.press.to(0, now);
        const tab: usize = @backingInt(u.st.tab);
        // Stopped and let go without a scroll: past an edge, it springs back from where it stopped.
        if (g.held and g.kind != .scroll) u.scroll[tab].release(0, now);
        switch (g.kind) {
            .pending => {
                if (g.hit.contains(x, y, u.d(12)) and !g.caught) u.activate(g.hit, now, wall);
            },
            .scroll => u.scroll[tab].release(u.vel.get(now), now),
            .swipe => {
                const f = &u.rows[g.slot];
                const off = f.swipe.get(now);
                const i = u.indexOfSlot(g.slot) orelse return;
                if (off > u.w * 0.28) {
                    u.toggleDone(i, now, false);
                    f.swipe.to(0, now);
                } else if (off < -u.w * 0.28) {
                    f.swipe.set(0);
                    u.removeRow(i, now, off);
                } else f.swipe.to(0, now);
            },
            .dial => {
                u.dragging_dial = false;
                u.handle.to(0, now);
                u.fx.save = true;
            },
            .reorder => u.endDrag(now, false),
            .menu => {
                u.menu.drag = false;
                if (u.menu.item) |k| {
                    u.menuCommit(k, now, wall);
                } else if (u.menu.from_scrim and !u.menu.moved and g.hit.id == .menu_scrim) {
                    u.closeMenu(now);
                }
                // Otherwise (a quick lift after it opened, or let go away from the items): it
                // stays open, nothing chosen.
                u.menu.hl_a.to(0, now);
                u.menu.item = null;
            },
            .dead => {},
        }
    }

    fn endDrag(u: *Ui, now: u64, cancelled: bool) void {
        const dr = u.drag orelse return;
        u.drag = null;
        const f = &u.rows[dr.slot];
        f.lift.to(0, now);
        if (cancelled) {
            // Escape hatch: back where it started.
            if (u.indexOfSlot(dr.slot)) |i| u.listMove(i, @min(dr.origin, u.st.task_count - 1));
        }
        u.feel(.click);
        u.fx.save = true;
    }

    pub fn cancel(u: *Ui, now: u64) void {
        if (u.gesture) |g| {
            u.press.to(0, now);
            if (g.held and g.kind != .scroll) u.scroll[@backingInt(u.st.tab)].release(0, now);
            switch (g.kind) {
                .swipe => u.rows[g.slot].swipe.to(0, now),
                .scroll => u.scroll[@backingInt(u.st.tab)].release(0, now),
                .dial => {
                    u.dragging_dial = false;
                    u.handle.to(0, now);
                },
                .reorder => u.endDrag(now, true),
                .menu => {
                    u.menu.drag = false;
                    u.menu.item = null;
                    u.menu.hl_a.to(0, now);
                },
                else => {},
            }
        }
        u.gesture = null;
    }

    fn addHit(u: *Ui, r: [4]f32, id: Hit, idx: u8) void {
        if (!u.hits_on or u.hit_len == u.hits.len) return;
        const k = u.hit_clip;
        const box: [4]f32 = .{ @max(r[0], k[0]), @max(r[1], k[1]), @min(r[0] + r[2], k[2]), @min(r[1] + r[3], k[3]) };
        if (box[2] <= box[0] or box[3] <= box[1]) return;
        u.hits[u.hit_len] = .{ .r = box, .id = id, .idx = idx };
        u.hit_len += 1;
    }

    fn pressScale(u: *const Ui, id: Hit, idx: u8, now: u64, depth: f32) f32 {
        return 1 - depth * u.pressK(.{ .id = id, .idx = idx }, now);
    }

    // ---------------------------------------------------------------------------------------
    // Drawing helpers

    /// Back to the current layer's transform (its tab offset), no scale.
    fn reset(u: *const Ui, b: *Batch) void {
        b.resetTransform();
        b.dx = u.base_dx;
    }

    fn op(u: *const Ui, b: *Batch, a: f32) void {
        b.opacity = a * u.base_op;
    }

    fn circle(b: *Batch, cx: f32, cy: f32, r: f32, k: Color) void {
        b.rect(.{ cx - r, cy - r, r * 2, r * 2 }, r, k, false);
    }

    fn ring(b: *Batch, cx: f32, cy: f32, r: f32, w: f32, k: Color) void {
        b.box(.{ cx - r, cy - r, r * 2, r * 2 }, @splat(r), clear, k, w, false);
    }

    /// The thinnest edge that still reads: whole pixels, so it is sharp.
    fn hair(u: *const Ui) f32 {
        return @max(1, @round(u.d(0.6)));
    }

    /// A card on the page: a step up in tone and a thin edge.
    fn surface(u: *const Ui, b: *Batch, r: [4]f32, radius: f32) void {
        b.box(crisp(r), @splat(radius), u.pal.surface, u.pal.faint, u.hair(), true);
    }

    /// A pane over everything: a stronger edge, and in the light a shadow (black can't show one).
    fn float(u: *const Ui, b: *Batch, r: [4]f32, radius: f32) void {
        const q = crisp(r);
        if (u.dk < 0.99) b.shadowUnder(.{ q[0] + u.d(6), q[1] + u.d(10), q[2] - u.d(12), q[3] }, radius, u.d(14), color.alpha(u.pal.shadow, 0.22 * (1 - u.dk)), q, radius);
        b.box(q, @splat(radius), u.pal.raised, u.pal.outline, u.hair(), true);
    }

    /// A button with words on it; `on`: the one chosen of its row.
    fn option(u: *Ui, b: *Batch, t: *const Text, r: [4]f32, label: []const u8, on: bool, id: Hit, idx: u8, now: u64) void {
        const pal = &u.pal;
        const q = crisp(r);
        const dx = b.dx;
        b.scaleAbout(u.pressScale(id, idx, now, 0.04), q[0] + q[2] / 2, q[1] + q[3] / 2);
        b.box(q, @splat(u.d(13)), if (on) pal.inverse else pal.sunken, if (on) clear else pal.faint, if (on) 0 else u.hair(), true);
        t.drawCentered(b, .label, q[0] + q[2] / 2, t.baselineFor(.label, q[1] + q[3] / 2), if (on) pal.inverse_ink else pal.ink, label);
        b.resetTransform();
        b.dx = dx;
        // Neighbours are 8 dp apart: each takes half the gap.
        u.addHit(.{ q[0] - u.d(4), q[1] - u.d(2), q[2] + u.d(8), q[3] + u.d(4) }, id, idx);
    }

    fn prioColor(u: *const Ui, p: Priority) Color {
        return switch (p) {
            .high => u.pal.accent[0],
            .medium => u.pal.amber,
            .low => u.pal.blue,
            .none => u.pal.muted,
        };
    }

    fn mixAccent(u: *Ui, pal: *const Palette, now: u64) Color {
        return color.mix(pal.accent[0], pal.accent[1], u.mode_t.get(now));
    }

    // ---------------------------------------------------------------------------------------
    // The frame

    /// Whether any spring still moves at `now`. No side effects, so `build` asks again at its
    /// end: springs that the frame itself starts (the filter capsule, rows that a filter
    /// shows or hides) must keep frames coming, or the motion freezes on its first frame.
    fn springsActive(u: *Ui, now: u64) bool {
        var moving = false;
        inline for (.{ &u.theme_t, &u.mode_t, &u.seg_x, &u.handle, &u.pulse, &u.panel, &u.hold_knob, &u.run_t, &u.tab_t, &u.fab_t, &u.filter_x, &u.chev, &u.press, &u.sheet_t, &u.menu.t, &u.menu.hl, &u.menu.hl_a, &u.banner.t, &u.toast.show }) |a| {
            moving = a.active(now) or moving;
        }
        for (0..3) |s| {
            moving = u.sec_top[s].active(now) or moving;
            moving = u.sec_h[s].active(now) or moving;
            moving = u.sec_vis[s].active(now) or moving;
        }
        for (&u.rows) |*f| {
            moving = f.swipe.active(now) or moving;
            moving = f.done_t.active(now) or moving;
            moving = f.vis.active(now) or moving;
            moving = f.y.active(now) or moving;
            moving = f.now_t.active(now) or moving;
            moving = f.lift.active(now) or moving;
        }
        return moving;
    }

    fn animate(u: *Ui, now: u64) bool {
        var moving = u.springsActive(now);
        for (&u.rows) |*f| {
            if (f.linger_until > 0) {
                if (now < f.linger_until) moving = true else f.linger_until = 0;
            }
        }
        if (u.ghost.active) {
            const h_on = u.ghost.height.active(now);
            const s_on = u.ghost.slide.active(now);
            if (!h_on and !s_on) u.ghost.active = false;
            moving = moving or h_on or s_on;
        }
        if (u.toast.until > 0 and now >= u.toast.until) {
            u.toast.until = 0;
            u.toast.show.to(0, now);
            moving = true;
        }
        if (u.banner.until > 0 and now >= u.banner.until) u.dismissBanner(now);
        for (&u.scroll) |*s| moving = s.update(now) or moving;
        if (u.gesture) |g| if (g.kind == .reorder) {
            moving = true;
        };
        return moving;
    }

    /// Builds the frame at `now` (the predicted present time). True while anything still moves.
    pub fn build(u: *Ui, b: *Batch, t: *const Text, perf: *const Perf, now: u64, wall: i64) bool {
        var moving = u.animate(now);
        const dt: f32 = if (u.last_build == 0) 0 else std.math.clamp(@as(f32, @floatFromInt(now -| u.last_build)) / 1e9, 0, 0.05);
        u.last_build = now;
        u.wall = wall;

        // The arc follows the session: what is set while idle, what is left while running.
        const left = u.st.remainingMs(wall);
        if (!u.dragging_dial) {
            const target: f32 = if (u.st.run == .idle)
                @as(f32, @floatFromInt(u.st.minutes[@backingInt(u.st.mode)])) / 60.0
            else
                @as(f32, @floatFromInt(left)) / 3_600_000.0;
            if (@abs(target - u.sweep.target) > 1e-5) u.sweep.to(target, now);
        }
        moving = u.sweep.active(now) or moving;

        u.dk = std.math.clamp(u.theme_t.get(now), 0, 1);
        u.pal = theme.mix(&theme.light, &theme.dark, u.dk);
        u.accent = u.mixAccent(&u.pal, now);
        b.text_gamma = shaders.textGamma(u.dk);
        u.hit_len = 0;

        u.vp_top = @round(u.top + u.d(60));
        u.nav_top = @round(u.h - u.bottom - u.d(64));
        // Content fades out just under the header; the bar covers it at the bottom.
        u.fade = .{ u.vp_top, u.d(10), u.h + u.d(10), u.d(1) };

        // Both tabs' content (one fades and slides out as the other comes in).
        if (u.drag) |dr| {
            const sc = &u.scroll[1];
            const v = intent.edgeScrollSpeed(dr.y, u.vp_top, u.nav_top, u.d(72), u.d(900));
            if (v != 0) {
                sc.mode = .idle;
                sc.pos = std.math.clamp(sc.pos + v * dt, 0, sc.max);
                moving = true;
            }
        }
        const tab_k = std.math.clamp(u.tab_t.get(now), -0.1, 1.1);
        const slide = u.d(28);
        inline for (.{ Tab.focus, Tab.tasks }) |tab| {
            const ti: usize = @backingInt(tab);
            const vis: f32 = if (tab == .focus) 1 - tab_k else tab_k;
            if (vis > 0.004) {
                u.base_dx = (if (tab == .focus) -tab_k else 1 - tab_k) * slide;
                u.base_op = std.math.clamp(vis, 0, 1);
                u.hits_on = u.st.tab == tab;
                b.opacity = u.base_op;
                u.reset(b);
                b.clip = .{ 0, u.vp_top, u.w, u.nav_top };
                b.fade = true;
                u.hit_clip = .{ 0, u.vp_top, u.w, u.nav_top };
                const sc = &u.scroll[ti];
                const y0 = @round(u.vp_top - sc.pos);
                const content_h = if (tab == .focus) u.focusContent(b, t, now, wall, left, y0) else u.tasksContent(b, t, now, wall, y0);
                sc.setBounds(content_h - (u.nav_top - u.vp_top), u.nav_top - u.vp_top);
            }
        }
        u.base_dx = 0;
        u.base_op = 1;
        u.hits_on = true;
        b.opacity = 1;
        u.reset(b);
        u.hit_clip = .{ 0, 0, u.w, u.h };
        b.clip = .{ 0, 0, u.w, u.h };
        b.fade = false;

        u.header(b, t, perf, now, tab_k);

        u.navBar(b, t, now, wall, tab_k);
        u.toastLayer(b, t, now);
        u.bannerLayer(b, t, now, wall);
        if (u.panel.get(now) > 0.002 or u.perf_open) u.perfPanel(b, t, perf, now);
        if (u.menu.open or u.menu.t.get(now) > 0.002) u.menuLayer(b, t, now, wall);
        if (u.sheet_open or u.sheet_t.get(now) > 0.002) u.sheetLayer(b, t, now);
        return moving or u.hold_hz or u.springsActive(now);
    }

    fn header(u: *Ui, b: *Batch, t: *const Text, perf: *const Perf, now: u64, tab_k: f32) void {
        const pal = &u.pal;
        const m = u.d(margin);
        const cy = u.top + u.d(30);
        // Where am I: the title crossfades with the tab.
        const k = std.math.clamp(tab_k, 0, 1);
        b.opacity = 1 - k;
        _ = t.draw(b, .title, m, t.baselineFor(.title, cy), pal.ink, "Focus");
        b.opacity = k;
        const tw = t.draw(b, .title, m, t.baselineFor(.title, cy), pal.ink, "Tasks");
        var nb: [8]u8 = undefined;
        const left = u.st.activeCount();
        if (left > 0) _ = t.draw(b, .title, m + tw + u.d(10), t.baselineFor(.title, cy), pal.muted, std.fmt.bufPrint(&nb, "{d}", .{left}) catch "");
        b.opacity = 1;

        // Light or dark: the sun or the moon now showing.
        const tr = u.d(22);
        const tx = u.w - m - u.d(11);
        b.scaleAbout(u.pressScale(.theme, 0, now, 0.1), tx, cy);
        if (u.dk < 0.99) {
            b.opacity = 1 - u.dk;
            t.drawIcon(b, .sun, tx, cy, pal.ink);
        }
        if (u.dk > 0.01) {
            b.opacity = u.dk;
            t.drawIcon(b, .moon, tx, cy, pal.ink);
        }
        b.opacity = 1;
        b.resetTransform();
        u.addHit(.{ tx - u.d(26), cy - u.d(26), u.d(52), u.d(52) }, .theme, 0);
        if (u.dev) u.perfChip(b, t, perf, now, tx - tr - u.d(12), cy);
    }

    /// The frame timer's chip (`debug.tempo.perf 1`): the worst CPU time of the frames in the last
    /// quarter second, and a dot that says whether they all made the 6 ms budget.
    fn perfChip(u: *Ui, b: *Batch, t: *const Text, perf: *const Perf, now: u64, right: f32, cy: f32) void {
        const pal = &u.pal;
        const budget_us = perf_mod.budget_us;
        if (u.chip_at == 0 or now -| u.chip_at >= 250 * std.time.ns_per_ms) {
            u.chip_at = now;
            const n = @min(perf.len, @as(usize, @intFromFloat(@ceil(u.target_hz / 4))));
            var worst: f32 = 0;
            var ok = true;
            for (0..n) |i| {
                worst = @max(worst, perf.recentCpu(i));
                ok = ok and perf.recentCpu(i) < budget_us and perf.recentGpu(i) < budget_us;
            }
            u.chip_us = worst;
            u.chip_ok = ok;
        }
        var buf: [32]u8 = undefined;
        const label = if (perf.len == 0) "perf" else std.fmt.bufPrint(&buf, "{d:.2} ms", .{u.chip_us / 1000}) catch "perf";
        const w = t.width(.tiny, label) + u.d(30);
        const h = u.d(32);
        const x = right - w;
        u.surface(b, .{ x, cy - h / 2, w, h }, h / 2);
        circle(b, x + u.d(14), cy, u.d(3.5), if (u.chip_ok) pal.accent[1] else pal.danger);
        _ = t.draw(b, .tiny, x + u.d(23), t.baselineFor(.tiny, cy), pal.muted, label);
        u.addHit(.{ x - u.d(4), cy - u.d(24), w + u.d(8), u.d(48) }, .perf, 0);
    }

    // ---------------------------------------------------------------------------------------
    // Focus

    /// Lays out and draws the Focus tab from `y0`; returns its height.
    fn focusContent(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, left_ms: i64, y0: f32) f32 {
        const pal = &u.pal;
        const m = u.d(margin);
        const cw = u.w - 2 * m;
        const mi = @backingInt(u.st.mode);
        // The ring takes the room the rest leaves, so everything fits without scrolling; what is
        // left over after that opens the gaps.
        const room = u.nav_top - u.vp_top;
        const rest = u.d(8 + 44 + 24 + 24 + 46 + 12 + 60 + 24 + 64 + 12 + 46 + 20);
        const dia = @round(std.math.clamp(room - rest, u.d(220), @min(cw, u.d(340))));
        const gap = std.math.clamp((room - rest - dia) / 3, 0, u.d(36));
        var y = y0 + u.d(8);

        // What kind of session: a segmented control whose thumb springs across.
        {
            const sh = u.d(44);
            b.box(crisp(.{ m, y, cw, sh }), @splat(u.d(14)), pal.sunken, clear, 0, true);
            const seg_w = (cw - u.d(6)) / 2;
            const sx = std.math.clamp(u.seg_x.get(now), -0.02, 1.02);
            const thumb: [4]f32 = .{ m + u.d(3) + sx * seg_w, y + u.d(3), seg_w, sh - u.d(6) };
            b.box(thumb, @splat(u.d(11)), pal.raised, pal.faint, u.hair(), true);
            for ([_][]const u8{ "Focus", "Break" }, 0..) |name, i| {
                const fi: f32 = @floatFromInt(i);
                const near = 1 - std.math.clamp(@abs(sx - fi), 0, 1);
                const cx = m + u.d(3) + seg_w * (fi + 0.5);
                t.drawCentered(b, .label, cx, t.baselineFor(.label, y + sh / 2), color.mix(pal.muted, pal.ink, near), name);
                u.addHit(.{ cx - seg_w / 2, y - u.d(2), seg_w, sh + u.d(4) }, .seg, @intCast(i));
            }
            y += sh + u.d(24) + gap;
        }

        // The ring.
        {
            const cx = u.w / 2;
            const cy = @round(y + dia / 2);
            u.dial_geo = .{ cx + u.base_dx, cy, dia / 2 };
            u.dial(b, t, now, left_ms, cx, cy, dia / 2);
            u.addHit(.{ cx - dia / 2, cy - dia / 2, dia, dia }, .dial, 0);
            y += dia + u.d(24) + gap;
        }

        // Before a session, how long; during one, ways out of it. The same place and size, so
        // the big button under them never moves.
        {
            const g = u.d(8);
            const h = u.d(46);
            if (u.st.run == .idle) {
                const w = (cw - 3 * g) / 4;
                for (presets[mi], 0..) |minutes, i| {
                    var pb: [12]u8 = undefined;
                    const label = std.fmt.bufPrint(&pb, "{d} min", .{minutes}) catch "";
                    const x = m + @as(f32, @floatFromInt(i)) * (w + g);
                    u.option(b, t, .{ x, y, w, h }, label, u.st.minutes[mi] == minutes, .preset, @intCast(i), now);
                }
            } else {
                const w = (cw - g) / 2;
                u.option(b, t, .{ m, y, w, h }, "Reset", false, .reset, 0, now);
                u.option(b, t, .{ m + w + g, y, w, h }, if (u.st.mode == .focus) "Skip to break" else "Skip break", false, .skip, 0, now);
            }
            y += h + u.d(12);
        }

        // Start, pause, resume.
        {
            const h = u.d(60);
            const label: []const u8 = switch (u.st.run) {
                .idle => if (u.st.mode == .focus) "Start focus" else "Start break",
                .running => "Pause",
                .paused => "Resume",
            };
            b.scaleAbout(u.pressScale(.primary, 0, now, 0.025), m + cw / 2, y + h / 2);
            // Running, the button steps back: the time is what matters then.
            const rk = std.math.clamp(u.run_t.get(now), 0, 1);
            b.box(crisp(.{ m, y, cw, h }), @splat(u.d(18)), color.mix(u.accent, pal.raised, rk), color.alpha(pal.faint, rk), u.hair(), true);
            t.drawCentered(b, .button, m + cw / 2, t.baselineFor(.button, y + h / 2), color.mix(pal.on_accent, pal.ink, rk), label);
            u.reset(b);
            u.addHit(.{ m, y, cw, h }, .primary, 0);
            y += h + u.d(24) + gap;
        }

        // The task that sessions count towards.
        {
            const h = u.d(64);
            u.surface(b, .{ m, y, cw, h }, u.d(18));
            const p = u.pressK(.{ .id = .now_card }, now);
            if (p > 0.01) b.rect(crisp(.{ m, y, cw, h }), u.d(18), color.alpha(pal.ink, 0.06 * p), true);
            const px = m + u.d(18);
            const ci = u.st.current;
            const picked = ci >= 0 and ci < u.st.task_count;
            _ = t.draw(b, .small, px, y + u.d(25), pal.muted, if (picked) "Working on" else "Working on nothing yet");
            _ = t.drawFit(b, .body_med, px, y + u.d(48), pal.ink, if (picked) u.st.tasks[@intCast(ci)].name() else "Choose a task", cw - u.d(64));
            t.drawIcon(b, .chevron_right, m + cw - u.d(24), y + h / 2, pal.muted);
            u.addHit(.{ m, y, cw, h }, .now_card, 0);
            y += h + u.d(12);
        }

        // Today: how long, how many sessions, and how far to the goal.
        {
            var tb: [32]u8 = undefined;
            const mins: i64 = @divFloor(u.st.focus_ms, 60_000);
            const total = if (mins >= 60)
                std.fmt.bufPrint(&tb, "{d} h {d} min today", .{ @divFloor(mins, 60), @mod(mins, 60) }) catch ""
            else
                std.fmt.bufPrint(&tb, "{d} min today", .{mins}) catch "";
            const by = y + u.d(24);
            _ = t.draw(b, .label, m + u.d(2), by, pal.ink, total);
            var gb: [32]u8 = undefined;
            const goal = @max(u.st.goal, 1);
            const s = std.fmt.bufPrint(&gb, "{d} of {d} sessions", .{ u.st.sessions, goal }) catch "";
            _ = t.draw(b, .small, m + cw - u.d(2) - t.width(.small, s), by, pal.muted, s);
            const bar: [4]f32 = crisp(.{ m, y + u.d(38), cw, u.d(6) });
            b.rect(bar, bar[3] / 2, pal.track, false);
            const k = @min(@as(f32, @floatFromInt(u.st.sessions)) / @as(f32, @floatFromInt(goal)), 1);
            if (k > 0) b.rect(.{ bar[0], bar[1], @max(bar[2] * k, bar[3]), bar[3] }, bar[3] / 2, u.accent, false);
            y += u.d(46);
        }
        _ = wall;
        return y - y0 + u.d(20);
    }

    fn dial(u: *Ui, b: *Batch, t: *const Text, now: u64, left_ms: i64, cx: f32, cy: f32, R0: f32) void {
        const pal = &u.pal;
        const R = R0 * (1 + 0.025 * u.pulse.get(now));
        const sweep_ang = std.math.clamp(u.sweep.get(now), 0, 1) * tau;
        const idle = u.st.run == .idle;

        const tr = R - u.d(14);
        const tw = u.d(8);
        b.arc(cx, cy, tr, tw, 0, tau, pal.track);
        if (sweep_ang > 0.003) b.arc(cx, cy, tr, tw, 0, sweep_ang, u.accent);
        if (idle) {
            // The handle, to drag: only while there is a length to set.
            const hr = u.d(13) * (1 + 0.2 * u.handle.get(now));
            const hx = cx + @sin(sweep_ang) * tr;
            const hy = cy - @cos(sweep_ang) * tr;
            b.box(.{ hx - hr, hy - hr, hr * 2, hr * 2 }, @splat(hr), pal.knob, u.accent, u.d(4), false);
        }

        const secs: i64 = if (u.dragging_dial) @as(i64, u.st.minutes[@backingInt(u.st.mode)]) * 60 else @divFloor(left_ms + 999, 1000);
        var tb: [16]u8 = undefined;
        t.drawCentered(b, .timer, cx, t.baselineFor(.timer, cy - u.d(6)), pal.ink, clockText(&tb, secs * 1000 - 999));
        var cb: [64]u8 = undefined;
        const cap: []const u8 = switch (u.st.run) {
            .idle => "Drag the ring to set",
            .running => endsAt(&cb, u.st.end_ms),
            .paused => "Paused",
        };
        t.drawCentered(b, .small, cx, cy + u.d(62), pal.muted, cap);
    }

    // ---------------------------------------------------------------------------------------
    // Tasks

    fn tasksContent(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, y0: f32) f32 {
        const pal = &u.pal;
        const m = u.d(20);
        const cw = u.w - 2 * m;
        const row_h = u.d(66);
        const n = u.st.task_count;
        var y: f32 = u.d(8);

        // Live reorder: the dragged reminder takes the slot under its centre (within its
        // section); each change of slot is a detent.
        if (u.drag) |dr| u.reorderStep(dr, y0, row_h, now, wall);

        // Which list, a highlight springing between them.
        {
            const hgt = u.d(40);
            const g = u.d(8);
            const ws = (cw - 3 * g) / 4;
            const sel: f32 = @floatFromInt(@min(u.st.filter_tag, 3));
            u.filter_x.to(sel, now);
            const cy = y0 + y;
            for (filter_names, 0..) |_, i| {
                const x = m + @as(f32, @floatFromInt(i)) * (ws + g);
                b.box(crisp(.{ x, cy, ws, hgt }), @splat(u.d(13)), pal.sunken, pal.faint, u.hair(), true);
            }
            const hx = u.filter_x.get(now);
            b.rect(.{ m + hx * (ws + g), cy, ws, hgt }, u.d(13), pal.inverse, true);
            for (filter_names, 0..) |name, i| {
                const fi: f32 = @floatFromInt(i);
                const mid = m + fi * (ws + g) + ws / 2;
                const on = 1 - std.math.clamp(@abs(hx - fi), 0, 1);
                t.drawCentered(b, .label, mid, t.baselineFor(.label, cy + hgt / 2), color.mix(pal.ink, pal.inverse_ink, on), name);
                u.addHit(.{ mid - ws / 2 - g / 2, cy - u.d(4), ws + g, hgt + u.d(8) }, .filter, @intCast(i));
            }
            y += hgt + u.d(12);
        }

        // Sections: target layout first (content coordinates), then drawing.
        var counts: [3]usize = @splat(0);
        var totals: [3]usize = @splat(0);
        for (0..n) |i| {
            const s = @backingInt(u.rowSection(i, now, wall));
            if (u.passesFilter(i)) totals[s] += 1;
        }
        const header_h = u.d(40);
        const empty_h = u.d(76);
        var card_top: [3]f32 = @splat(0);
        var card_h: [3]f32 = @splat(0);
        for (0..3) |s| {
            const sec: Section = @fromBackingInt(@intCast(s));
            const shown = switch (sec) {
                .today => true,
                .upcoming => totals[s] > 0,
                .completed => totals[s] > 0,
            };
            const open = sec != .completed or u.st.completed_open == 1;
            const rows_n: f32 = if (open) @floatFromInt(totals[s]) else 0;
            const body = if (totals[s] == 0 and sec == .today) empty_h else rows_n * row_h;
            if (!u.sec_placed[s]) {
                u.sec_top[s].set(y);
                u.sec_h[s].set(body);
                u.sec_vis[s].set(if (shown) 1 else 0);
                u.sec_placed[s] = true;
            } else {
                u.sec_top[s].to(y, now);
                u.sec_h[s].to(body, now);
                u.sec_vis[s].to(if (shown) 1 else 0, now);
            }
            card_top[s] = y + header_h;
            card_h[s] = body;
            u.sec_card[s] = card_top[s];
            if (shown) y += header_h + body + u.d(20);
        }
        // Each reminder's place.
        for (0..n) |i| {
            const s = @backingInt(u.rowSection(i, now, wall));
            const f = u.rowFx(i);
            const open = s != 2 or u.st.completed_open == 1;
            const visible = u.passesFilter(i) and open;
            const target = card_top[s] + @as(f32, @floatFromInt(counts[s])) * row_h;
            if (visible) counts[s] += 1;
            const dragging = if (u.drag) |dr| dr.slot == u.ids[i] else false;
            if (!f.placed) {
                f.y.set(target);
                f.placed = true;
                if (f.vis.target == 0 and visible) f.vis.to(1, now);
            } else if (!dragging) f.y.to(target, now);
            if (f.vis.target != @as(f32, if (visible) 1 else 0) and f.placed) f.vis.to(if (visible) 1 else 0, now);
        }

        // Draw: sections and their cards.
        for (0..3) |s| {
            const sv = std.math.clamp(u.sec_vis[s].get(now), 0, 1);
            if (sv < 0.01) continue;
            const sec: Section = @fromBackingInt(@intCast(s));
            u.op(b, sv);
            const top = y0 + u.sec_top[s].get(now);
            const ch = @max(u.sec_h[s].get(now), 0);
            // Header: name, a count badge; Completed also folds and has hold-to-clear.
            const hy = top + u.d(24);
            var hx = m + u.d(4);
            if (sec == .completed) {
                const rot = std.math.clamp(u.chev.get(now), -0.2, 1.2) * std.math.pi / 2.0;
                const ccx = hx + u.d(5);
                const ccy = hy - u.d(4);
                const ax = @cos(rot);
                const ay = @sin(rot);
                // A chevron pointing right when folded, down when open.
                const p0 = .{ ccx + (-u.d(2.5)) * ax - (-u.d(5)) * ay, ccy + (-u.d(2.5)) * ay + (-u.d(5)) * ax };
                const p1 = .{ ccx + u.d(2.5) * ax, ccy + u.d(2.5) * ay };
                const p2 = .{ ccx + (-u.d(2.5)) * ax - u.d(5) * ay, ccy + (-u.d(2.5)) * ay + u.d(5) * ax };
                b.line(p0[0], p0[1], p1[0], p1[1], u.d(2), pal.muted);
                b.line(p1[0], p1[1], p2[0], p2[1], u.d(2), pal.muted);
                hx += u.d(18);
            }
            const lw = t.draw(b, .label, hx, hy, pal.ink, section_names[s]);
            var nb: [8]u8 = undefined;
            const ns = std.fmt.bufPrint(&nb, "{d}", .{totals[s]}) catch "";
            _ = t.draw(b, .label, hx + lw + u.d(8), hy, pal.muted, ns);
            if (sec == .completed) {
                const w = u.d(76);
                u.addHit(.{ m, top, cw - w, header_h }, .section, 0);
                const p = u.pressK(.{ .id = .clear_done }, now);
                _ = t.draw(b, .label, m + cw - u.d(4) - t.width(.label, "Clear"), hy, color.mix(pal.muted, pal.ink, p), "Clear");
                u.addHit(.{ m + cw - w, top, w, header_h }, .clear_done, 0);
            }
            if (ch > 0.5) {
                u.surface(b, .{ m, top + header_h, cw, ch }, u.d(18));
                if (sec == .today and totals[s] == 0) {
                    const ey = top + header_h;
                    t.drawCentered(b, .body_med, u.w / 2, ey + u.d(33), pal.ink, if (u.st.filter_tag == 0) "Nothing for today" else "Nothing in this list today");
                    t.drawCentered(b, .small, u.w / 2, ey + u.d(55), pal.muted, "Tap + to add a task");
                }
            }
            u.op(b, 1);
        }

        // The deleted reminder, sliding away while the gap closes.
        if (u.ghost.active) {
            const gh = row_h * std.math.clamp(u.ghost.height.get(now), 0, 1);
            if (gh > 0.5) {
                const gy = y0 + u.ghost.y;
                const saved = b.clip;
                b.clip = .{ saved[0], @max(saved[1], gy), saved[2], @min(saved[3], gy + gh) };
                const off = u.ghost.slide.get(now);
                const k = std.math.clamp(1 + off / u.w, 0, 1);
                u.op(b, k);
                b.box(.{ m, gy, cw, row_h }, @splat(u.d(18)), color.mix(pal.surface, pal.accent[0], 0.85), clear, 0, true);
                _ = t.drawFit(b, .body, m + u.d(56) + off, t.baselineFor(.body, gy + row_h / 2), pal.on_accent, u.ghost.title[0..u.ghost.title_len], cw - u.d(80));
                u.op(b, 1);
                b.clip = saved;
            }
        }

        // Rows.
        var first_in: [3]bool = @splat(true);
        var shown: [3]usize = @splat(0);
        for (0..n) |i| {
            const slot = u.ids[i];
            const f = &u.rows[slot];
            const s = @backingInt(u.rowSection(i, now, wall));
            const vis = std.math.clamp(f.vis.get(now), 0, 1);
            const visible_target = f.vis.target > 0.5;
            if (visible_target) shown[s] += 1;
            const dragging = if (u.drag) |dr| dr.slot == slot else false;
            if (dragging) continue;
            if (u.menu.open and u.menu.slot == slot) {
                // It is drawn lifted, over the blur.
                u.row_rect[slot] = .{ m + u.base_dx, y0 + f.y.get(now), cw, row_h };
                if (visible_target) first_in[s] = false;
                continue;
            }
            if (vis < 0.01) continue;
            const ry = y0 + f.y.get(now);
            if (ry > u.h or ry + row_h < u.vp_top) {
                if (visible_target) first_in[s] = false;
                continue;
            }
            const is_first = first_in[s];
            const is_last = shown[s] == totals[s] and visible_target;
            const settled = @abs(f.y.get(now) - f.y.target) < u.d(2);
            const corners: [4]f32 = .{
                if (is_first) u.d(18) else 0, if (is_first) u.d(18) else 0,
                if (is_last) u.d(18) else 0,  if (is_last) u.d(18) else 0,
            };
            u.op(b, vis);
            if (!is_first and settled and vis > 0.99)
                b.rect(.{ m + u.d(58), ry, cw - u.d(58), u.hair() }, 0, pal.faint, false);
            u.taskRow(b, t, now, wall, i, m, ry, cw, row_h, corners, !settled, false);
            u.op(b, 1);
            if (visible_target) first_in[s] = false;
            if (vis > 0.6 and settled) {
                u.addHit(.{ m, ry, cw, row_h }, .row, @intCast(i));
                u.addHit(.{ m, ry, u.d(54), row_h }, .check, @intCast(i));
                u.addHit(.{ m + cw - u.d(46), ry, u.d(46), row_h }, .grip, @intCast(i));
            }
        }

        // The dragged reminder: lifted, over everything, with the drop line where it lands.
        if (u.drag) |dr| if (u.indexOfSlot(dr.slot)) |i| {
            const f = &u.rows[dr.slot];
            const lift = std.math.clamp(f.lift.get(now), 0, 1.2);
            // Where it will land.
            const land = y0 + f.y.target;
            b.rect(.{ m, land, cw, row_h }, u.d(18), color.alpha(u.accent, 0.07), true);
            b.line(m + u.d(16), land + u.d(1), m + cw - u.d(16), land + u.d(1), u.d(2.5), u.accent);
            const ry = dr.y - dr.grab;
            f.y.set(ry - y0);
            u.liftedRow(b, t, now, wall, i, m, ry, cw, row_h, lift);
        };

        t.drawCentered(b, .small, u.w / 2, y0 + y + u.d(14), pal.muted, "Tap a task for more. Drag the dots to reorder.");
        // Room to scroll the last task clear of the add button.
        return y + u.d(26 + 16 + fab_size + 12);
    }

    fn reorderStep(u: *Ui, dr: Drag, y0: f32, row_h: f32, now: u64, wall: i64) void {
        const i = u.indexOfSlot(dr.slot) orelse return;
        const s = dr.sec;
        // The visible reminders of its section, in order.
        var list: [max_tasks]usize = undefined;
        var n: usize = 0;
        var pos: usize = 0;
        for (0..u.st.task_count) |k| {
            if (u.rowSection(k, now, wall) != s or !u.passesFilter(k)) continue;
            if (s == .completed and u.st.completed_open == 0) continue;
            if (k == i) pos = n;
            list[n] = k;
            n += 1;
        }
        if (n < 2) return;
        const centre = dr.y - dr.grab + row_h / 2 - y0;
        const rel = (centre - u.sec_card[@backingInt(s)]) / row_h;
        const want: usize = @intFromFloat(std.math.clamp(@floor(rel), 0, @as(f32, @floatFromInt(n - 1))));
        if (want == pos) return;
        u.listMove(i, list[want]);
        u.syncRows(now);
        u.feel(.detent);
    }

    /// One reminder: priority checkbox, title, due pill, list and pips, focus button and grip.
    fn taskRow(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, i: usize, x: f32, y: f32, w: f32, h: f32, corners: [4]f32, floating: bool, lifted: bool) void {
        const pal = &u.pal;
        const tk = &u.st.tasks[i];
        const slot = u.ids[i];
        const f = &u.rows[slot];
        const off = if (lifted) 0 else f.swipe.get(now);
        const cy = y + h / 2;
        const thresh = u.w * 0.28;
        u.row_rect[slot] = .{ x + u.base_dx, y, w, h };

        // What a swipe will do, revealed underneath.
        if (off > 0.5) {
            const k = std.math.clamp(off / thresh, 0, 1);
            b.box(.{ x, y, off + u.d(26), h }, .{ corners[0], 0, 0, corners[3] }, color.mix(pal.sunken, pal.accent[1], 0.35 + 0.65 * k), clear, 0, true);
            const ink = color.mix(pal.muted, pal.on_accent, k);
            t.drawIcon(b, .check, x + u.d(30), cy, ink);
            _ = t.draw(b, .label, x + u.d(48), t.baselineFor(.label, cy), ink, if (tk.done == 1) "Not done" else "Done");
        } else if (off < -0.5) {
            const k = std.math.clamp(-off / thresh, 0, 1);
            b.box(.{ x + w + off - u.d(26), y, -off + u.d(26), h }, .{ 0, corners[1], corners[2], 0 }, color.mix(pal.sunken, pal.accent[0], 0.35 + 0.65 * k), clear, 0, true);
            const ink = color.mix(pal.muted, pal.on_accent, k);
            const lx = x + w - u.d(22) - t.width(.label, "Delete");
            _ = t.draw(b, .label, lx, t.baselineFor(.label, cy), ink, "Delete");
            t.drawIcon(b, .trash, lx - u.d(18), cy, ink);
        }

        b.dx = u.base_dx + off;
        const now_k = std.math.clamp(f.now_t.get(now), 0, 1);
        const press = if (lifted) 0 else u.pressK(.{ .id = .row, .idx = @intCast(i) }, now);
        if (@abs(off) > 0.5 or (floating and !lifted)) {
            const sr = if (floating) u.d(16) else u.d(16) * std.math.clamp(@abs(off) / u.d(24), 0, 1);
            const rr: [4]f32 = .{ @max(corners[0], sr), @max(corners[1], sr), @max(corners[2], sr), @max(corners[3], sr) };
            b.box(.{ x, y, w, h }, rr, pal.surface, clear, 0, true);
        }
        if (press > 0.01) b.box(.{ x, y, w, h }, corners, color.alpha(pal.ink, 0.06 * press), clear, 0, true);

        // The check, its ring in the priority's colour.
        const dk = std.math.clamp(f.done_t.get(now), -0.1, 1.25);
        const dkc = std.math.clamp(dk, 0, 1);
        const ccx = @round(x + u.d(30));
        const cr = @round(u.d(12) * (1 - 0.12 * u.pressK(.{ .id = .check, .idx = @intCast(i) }, now)));
        const ring_k = if (tk.priority == .none) pal.outline else u.prioColor(tk.priority);
        b.box(.{ ccx - cr, @round(cy) - cr, cr * 2, cr * 2 }, @splat(cr), color.alpha(pal.muted, dkc), color.mix(ring_k, pal.muted, dkc), u.d(2), false);
        if (dkc > 0.02) {
            const saved = b.opacity;
            b.opacity = saved * dkc;
            t.drawIconScaled(b, .check, ccx, @round(cy), 0.72 + 0.28 * dk, pal.bg);
            b.opacity = saved;
        }

        // The task, struck through as it gets done.
        const tx = x + u.d(58);
        var right = x + w - u.d(44);
        if (now_k > 0.01) {
            // The one that focus sessions count towards.
            const label = "In focus";
            const pw = t.width(.tiny, label) + u.d(18);
            right -= pw + u.d(4);
            const saved = b.opacity;
            b.opacity = saved * now_k;
            b.rect(.{ right + u.d(4), cy - u.d(12), pw, u.d(24) }, u.d(8), color.alpha(u.accent, 0.16), true);
            _ = t.draw(b, .tiny, right + u.d(13), t.baselineFor(.tiny, cy), color.mix(u.accent, pal.ink, 0.45), label);
            b.opacity = saved;
        }
        const base_y = y + u.d(29);
        const tw = t.drawFit(b, .body, tx, base_y, color.mix(pal.ink, pal.muted, dkc), tk.name(), right - tx - u.d(8));
        if (dkc > 0.01) b.rect(.{ tx, base_y - u.d(5.5), tw * dkc, @max(1.5, u.d(1.2)) }, u.d(0.7), pal.muted, false);

        // In words: when, how important, which list.
        const my = y + u.d(49);
        var mx = tx;
        var db: [32]u8 = undefined;
        const due = intent.dueLabel(&db, tk.due_ms, wall, u.tz);
        if (due.kind != .anytime and tk.done == 0) {
            mx += t.draw(b, .small, mx, my, switch (due.kind) {
                .overdue => pal.danger,
                .soon, .today => pal.ink,
                else => pal.muted,
            }, due.text);
            mx += t.draw(b, .small, mx, my, pal.muted, " \u{00B7} ");
        }
        if (tk.priority != .none and tk.done == 0) {
            mx += t.draw(b, .small, mx, my, pal.muted, prio_names[@backingInt(tk.priority)]);
            mx += t.draw(b, .small, mx, my, pal.muted, " \u{00B7} ");
        }
        _ = t.draw(b, .small, mx, my, pal.muted, tag_names[@backingInt(tk.tag)]);

        t.drawIcon(b, .grip, x + w - u.d(22), cy, pal.outline);
        u.reset(b);
    }

    fn liftedRow(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, i: usize, x: f32, y: f32, w: f32, h: f32, lift: f32) void {
        const pal = &u.pal;
        const sc = 1 + 0.02 * lift;
        b.scaleAbout(sc, x + w / 2, y + h / 2);
        const r = u.d(18);
        if (u.dk < 0.99) b.shadowUnder(.{ x + u.d(6), y + u.d(10), w - u.d(12), h }, r, u.d(12), color.alpha(pal.shadow, 0.2 * (1 - u.dk) * std.math.clamp(lift, 0, 1)), .{ x, y, w, h }, r);
        b.box(.{ x, y, w, h }, @splat(r), pal.raised, pal.outline, u.hair(), true);
        const saved_dx = u.base_dx;
        u.base_dx = b.dx;
        u.taskRow(b, t, now, wall, i, x, y, w, h, @splat(r), true, true);
        u.base_dx = saved_dx;
        u.reset(b);
    }

    // ---------------------------------------------------------------------------------------
    // Floating layers

    fn navBar(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, tab_k: f32) void {
        const pal = &u.pal;
        const y = u.nav_top;
        const seg = u.w / 2;
        b.rect(.{ 0, y, u.w, u.h - y }, 0, pal.bg, false);
        b.rect(.{ 0, y, u.w, u.hair() }, 0, pal.faint, false);
        // A short bar on the edge, over the tab being shown.
        const k = std.math.clamp(tab_k, -0.05, 1.05);
        const mark = @round(u.d(32));
        b.rect(.{ (k + 0.5) * seg - mark / 2, y, mark, @round(u.d(3)) }, u.d(1.5), u.accent, false);
        inline for (.{ Hit.nav_focus, Hit.nav_tasks }, .{ .clock, .tasks }, 0..) |id, icon, i| {
            const fi: f32 = @floatFromInt(i);
            const mid = @round((fi + 0.5) * seg);
            const ink = color.mix(pal.muted, pal.ink, 1 - std.math.clamp(@abs(k - fi), 0, 1));
            b.scaleAbout(u.pressScale(id, 0, now, 0.07), mid, y + u.d(32));
            var lb: [16]u8 = undefined;
            const label: []const u8 = if (i == 0)
                (if (u.st.run != .idle) clockText(&lb, u.st.remainingMs(wall)) else "Focus")
            else
                "Tasks";
            t.drawIcon(b, icon, mid, @round(y + u.d(24)), ink);
            t.drawCentered(b, .label, mid, t.baselineFor(.label, y + u.d(47)), ink, label);
            b.resetTransform();
            u.addHit(.{ fi * seg, y, seg, u.h - y }, id, 0);
        }

        // Add a task: where the thumb is, only where tasks are.
        const fk = std.math.clamp(u.fab_t.get(now), 0, 1.2);
        if (fk > 0.01) {
            const size = u.d(fab_size);
            const x = @round(u.w - u.d(margin) - size);
            const fy = @round(y - u.d(16) - size);
            const s = (0.7 + 0.3 * fk) * u.pressScale(.fab, 0, now, 0.07);
            b.opacity = std.math.clamp(fk, 0, 1);
            b.scaleAbout(s, x + size / 2, fy + size / 2);
            b.rect(.{ x, fy, size, size }, u.d(18), u.accent, true);
            t.drawIcon(b, .plus, x + size / 2, fy + size / 2, pal.on_accent);
            b.resetTransform();
            b.opacity = 1;
            if (u.st.tab == .tasks) u.addHit(.{ x - u.d(4), fy - u.d(4), size + u.d(8), size + u.d(8) }, .fab, 0);
        }
    }

    fn toastLayer(u: *Ui, b: *Batch, t: *const Text, now: u64) void {
        const show = u.toast.show.get(now);
        if (show < 0.002 and u.toast.show.target == 0) return;
        const pal = &u.pal;
        const m = u.d(margin);
        const h = u.d(52);
        // Beside the add button, never over it.
        const w = u.w - 2 * m - u.d(fab_size + 12) * std.math.clamp(u.fab_t.get(now), 0, 1);
        const y = @round(u.nav_top - u.d(18) - h + (1 - show) * u.d(24));
        b.opacity = std.math.clamp(show * 1.5, 0, 1);
        b.rect(crisp(.{ m, y, w, h }), u.d(16), pal.inverse, true);
        const undo_w: f32 = if (u.toast.undo) u.d(76) else 0;
        _ = t.drawFit(b, .label, m + u.d(18), t.baselineFor(.label, y + h / 2), pal.inverse_ink, u.toast.msg[0..u.toast.len], w - u.d(30) - undo_w);
        u.addHit(.{ m, y, w, h }, .toast, 0);
        if (u.toast.undo) {
            const ux = m + w - undo_w;
            const p = u.pressK(.{ .id = .undo }, now);
            if (p > 0.001) b.rect(.{ ux + u.d(4), y + u.d(6), undo_w - u.d(10), h - u.d(12) }, u.d(12), color.alpha(pal.inverse_ink, 0.12 * p), true);
            t.drawCentered(b, .button, ux + undo_w / 2 - u.d(2), t.baselineFor(.button, y + h / 2), pal.inverse_ink, "Undo");
            u.addHit(.{ ux, y, undo_w, h }, .undo, 0);
        }
        b.opacity = 1;
    }

    fn bannerLayer(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64) void {
        const show = u.banner.t.get(now);
        if (show < 0.002 and !u.banner.active) return;
        const i = u.indexOfSlot(u.banner.slot) orelse return;
        const tk = &u.st.tasks[i];
        const pal = &u.pal;
        const m = u.d(12);
        const bh = u.d(132);
        const bw = u.w - 2 * m;
        const y = @round(u.top + u.d(6) - (1 - show) * (bh + u.top + u.d(12)));
        b.opacity = std.math.clamp(show * 1.4, 0, 1);
        u.float(b, .{ m, y, bw, bh }, u.d(22));
        u.addHit(.{ m, y, bw, bh }, .banner, 0);
        t.drawIcon(b, .bell, m + u.d(30), y + u.d(36), u.accent);
        const tx = m + u.d(54);
        _ = t.drawFit(b, .body_med, tx, y + u.d(33), pal.ink, tk.name(), bw - u.d(72));
        var db: [32]u8 = undefined;
        const due = intent.dueLabel(&db, tk.due_ms, wall + 1, u.tz);
        _ = t.draw(b, .small, tx, y + u.d(54), pal.muted, if (due.kind == .overdue) "Reminder \u{00B7} now" else "Reminder \u{00B7} soon");
        const g = u.d(8);
        const x0 = m + u.d(14);
        const w = (bw - u.d(28) - g) / 2;
        const by = y + bh - u.d(14 + 44);
        u.option(b, t, .{ x0, by, w, u.d(44) }, "In 15 min", false, .banner_snooze, 0, now);
        u.option(b, t, .{ x0 + w + g, by, w, u.d(44) }, "Done", true, .banner_done, 0, now);
        b.opacity = 1;
    }

    fn perfPanel(u: *Ui, b: *Batch, t: *const Text, perf: *const Perf, now: u64) void {
        const pal = &u.pal;
        const k = std.math.clamp(u.panel.get(now), 0, 1.2);
        const pw = @min(u.w - u.d(32), u.d(318));
        const ph = u.d(236);
        const x = u.w - u.d(16) - pw;
        const y = u.top + u.d(56);
        b.opacity = std.math.clamp(k, 0, 1);
        b.scaleAbout(0.92 + 0.08 * k, x + pw - u.d(40), y);
        u.float(b, .{ x, y, pw, ph }, u.d(18));
        const ink = pal.ink;
        const dim = pal.muted;
        const px = x + u.d(18);
        _ = t.draw(b, .tiny, px, y + u.d(28), dim, "Frame times");

        // Hold: draw every frame at the display's own rate to see the steady-state cost.
        const sw_w = u.d(40);
        const sw_h = u.d(24);
        const sx = x + pw - u.d(18) - sw_w;
        const sy = y + u.d(14);
        const hk = std.math.clamp(u.hold_knob.get(now), -0.1, 1.1);
        const on_col = color.mix(color.alpha(ink, 0.2), u.accent, std.math.clamp(hk, 0, 1));
        b.rect(.{ sx, sy, sw_w, sw_h }, sw_h / 2, on_col, true);
        const kx = sx + u.d(3) + hk * (sw_w - sw_h);
        circle(b, kx + (sw_h - u.d(6)) / 2, sy + sw_h / 2, (sw_h - u.d(6)) / 2, pal.surface);
        var hzb: [24]u8 = undefined;
        const hz_label = std.fmt.bufPrint(&hzb, "Hold {d:.0} Hz", .{u.target_hz}) catch "Hold";
        _ = t.draw(b, .tiny, sx - u.d(8) - t.width(.tiny, hz_label), t.baselineFor(.tiny, sy + sw_h / 2), dim, hz_label);
        u.addHit(.{ x, y, pw, ph }, .panel, 0);
        u.addHit(.{ sx - u.d(84), sy - u.d(12), sw_w + u.d(96), sw_h + u.d(24) }, .hold_hz, 0);

        const fps = perf.fps(now);
        const cpu = perf.stats(false, 90);
        const gpu_s = perf.stats(true, 90);
        var buf: [48]u8 = undefined;
        const col_w = (pw - u.d(36)) / 3;
        const rows_y = y + u.d(78);
        const fps_s = if (fps < 1) "idle" else std.fmt.bufPrint(&buf, "{d:.0}", .{fps}) catch "";
        _ = t.draw(b, .headline, px - u.d(1), rows_y, ink, fps_s);
        _ = t.draw(b, .tiny, px, rows_y + u.d(18), dim, if (fps < 1) "0% at rest" else "frames / s");
        var b2: [32]u8 = undefined;
        _ = t.draw(b, .body_med, px + col_w, rows_y - u.d(10), ink, std.fmt.bufPrint(&b2, "{d:.2} ms", .{cpu.median / 1000}) catch "");
        var b3: [32]u8 = undefined;
        _ = t.draw(b, .tiny, px + col_w, rows_y + u.d(8), dim, std.fmt.bufPrint(&b3, "CPU p95 {d:.2}", .{cpu.p95 / 1000}) catch "");
        var b4: [32]u8 = undefined;
        _ = t.draw(b, .body_med, px + col_w * 2, rows_y - u.d(10), ink, if (gpu_s.n == 0) "n/a" else std.fmt.bufPrint(&b4, "{d:.2} ms", .{gpu_s.median / 1000}) catch "");
        var b5: [32]u8 = undefined;
        _ = t.draw(b, .tiny, px + col_w * 2, rows_y + u.d(8), dim, if (gpu_s.n == 0) "GPU timer" else std.fmt.bufPrint(&b5, "{s} p95 {d:.2}", .{ if (perf.gpu_done) "Ready" else "GPU", gpu_s.p95 / 1000 }) catch "");

        // The last 90 frames against the 6 ms budget: when each was ready (start to GPU done,
        // from frame timestamps), or the GPU timer's time, or without either the CPU time.
        const gx = px;
        const gy = y + u.d(110);
        const gw = pw - u.d(36);
        const gh = u.d(70);
        b.rect(.{ gx, gy, gw, gh }, u.d(10), color.alpha(ink, 0.06), true);
        const budget_us = perf_mod.budget_us;
        const scale_us = budget_us * 1.25;
        const bottom = gy + gh - u.d(6);
        const top_y = gy + u.d(8);
        const budget_y = bottom - (budget_us / scale_us) * (bottom - top_y);
        var lb: [24]u8 = undefined;
        const blabel = std.fmt.bufPrint(&lb, "{d:.1} ms budget", .{budget_us / 1000}) catch "";
        const blw = t.width(.tiny, blabel);
        b.rect(.{ gx + u.d(6), budget_y, gw - blw - u.d(20), @max(1, u.d(1)) }, 0, color.alpha(ink, 0.25), false);
        _ = t.draw(b, .tiny, gx + gw - blw - u.d(8), budget_y + u.d(4), dim, blabel);
        const bars = 90;
        const bw = gw / @as(f32, bars);
        const use_gpu = gpu_s.n > 0;
        for (0..bars) |i| {
            const v = if (use_gpu) perf.recentGpu(bars - 1 - i) else perf.recentCpu(bars - 1 - i);
            if (v <= 0) continue;
            const hh = @max(@min(v / scale_us, 1) * (bottom - top_y), u.d(1.5));
            b.rect(.{ gx + @as(f32, @floatFromInt(i)) * bw + bw * 0.18, bottom - hh, bw * 0.64, hh }, bw * 0.3, if (v > budget_us) pal.danger else color.alpha(u.accent, 0.9), false);
        }
        var b6: [96]u8 = undefined;
        const foot = std.fmt.bufPrint(&b6, "{s} \u{00B7} {d} draws \u{00B7} {d} inst \u{00B7} {d} allocs", .{ if (!use_gpu) "CPU bars" else if (perf.gpu_done) "Ready bars" else "GPU bars", perf.draw_calls, perf.instances, perf.frame_allocs }) catch "";
        _ = t.drawFit(b, .tiny, px, y + ph - u.d(22), dim, foot, pw - u.d(36));
        b.opacity = 1;
        b.resetTransform();
    }

    fn menuLayer(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64) void {
        const pal = &u.pal;
        const k = std.math.clamp(u.menu.t.get(now), 0, 1.2);
        const kc = std.math.clamp(k, 0, 1);
        b.rect(.{ 0, 0, u.w, u.h }, 0, color.alpha(pal.scrim, pal.scrim[3] * kc), false);
        if (u.menu.open) u.addHit(.{ 0, 0, u.w, u.h }, .menu_scrim, 0);
        const i = u.indexOfSlot(u.menu.slot) orelse return;
        // The task, over the dimmed list.
        const r = u.menu.anchor;
        b.opacity = kc;
        u.liftedRow(b, t, now, wall, i, r[0], r[1], r[2], r[3], kc);

        const mw = u.menuWidth();
        const mh = u.menuHeight();
        b.scaleAbout(0.92 + 0.08 * k, u.menu.x + u.d(24), if (u.menu.below) u.menu.y else u.menu.y + mh);
        u.float(b, .{ u.menu.x, u.menu.y, mw, mh }, u.d(18));
        const ih = u.d(menu_item_h);
        const iy0 = u.menu.y + u.d(6);
        // The highlight glides between items.
        const ha = std.math.clamp(u.menu.hl_a.get(now), 0, 1);
        if (ha > 0.01) b.rect(.{ u.menu.x + u.d(6), iy0 + u.menu.hl.get(now) * ih, mw - u.d(12), ih }, u.d(12), color.alpha(pal.ink, 0.08 * ha), true);
        const tk = &u.st.tasks[i];
        for (menu_items, 0..) |name, j| {
            const iy = iy0 + @as(f32, @floatFromInt(j)) * ih;
            const label = if (j == 0 and tk.done == 1) "Mark as not done" else name;
            const by = t.baselineFor(.body, iy + ih / 2);
            _ = t.draw(b, .body, u.menu.x + u.d(20), by, if (j == menu_items.len - 1) pal.danger else pal.ink, label);
            if (j == menu_priority) {
                const p = prio_names[@backingInt(tk.priority)];
                _ = t.draw(b, .label, u.menu.x + mw - u.d(20) - t.width(.label, p), by, pal.muted, p);
            }
            if (u.menu.open) u.addHit(.{ u.menu.x, iy, mw, ih }, .menu_item, @intCast(j));
        }
        b.opacity = 1;
        b.resetTransform();
    }

    fn sheetLayer(u: *Ui, b: *Batch, t: *const Text, now: u64) void {
        const pal = &u.pal;
        const k = std.math.clamp(u.sheet_t.get(now), 0, 1.1);
        const pad = u.d(margin);
        const r = u.d(26);
        const field_h = u.d(54);
        const row_h = u.d(24 + 44 + 14);
        const sh = u.d(58) + field_h + u.d(16) + 3 * row_h + u.d(6 + 56 + 14);
        // On the keyboard, or on the bottom edge with room for the gesture bar.
        const floor_y = u.h - @max(u.ime, u.bottom);
        const y = @round(floor_y - sh + (1 - k) * (sh + u.d(40)));

        b.rect(.{ 0, 0, u.w, u.h }, 0, color.alpha(pal.scrim, pal.scrim[3] * std.math.clamp(k, 0, 1)), false);
        if (u.sheet_open) u.addHit(.{ 0, 0, u.w, u.h }, .sheet_scrim, 0);
        // It runs on past the bottom of the screen, behind the keyboard.
        const line = u.hair();
        b.box(.{ -line, y, u.w + 2 * line, u.h - y + r + u.d(40) }, .{ r, r, 0, 0 }, pal.surface, pal.outline, line, true);
        if (u.sheet_open) u.addHit(.{ 0, y, u.w, u.h - y }, .sheet, 0);
        const inner = u.w - 2 * pad;
        var cy = y;

        _ = t.draw(b, .headline, pad, t.baselineFor(.headline, cy + u.d(32)), pal.ink, if (u.editing != null) "Edit task" else "New task");
        t.drawIcon(b, .close, u.w - pad - u.d(9), cy + u.d(32), pal.muted);
        if (u.sheet_open) u.addHit(.{ u.w - pad - u.d(38), cy + u.d(4), u.d(56), u.d(56) }, .sheet_close, 0);
        cy += u.d(58);

        // The field, with a blinking caret.
        {
            b.box(crisp(.{ pad, cy, inner, field_h }), @splat(u.d(14)), pal.sunken, pal.outline, line, true);
            const by = t.baselineFor(.body, cy + field_h / 2);
            const fx0 = pad + u.d(16);
            var caret_x = fx0;
            if (u.field_len == 0) {
                _ = t.draw(b, .body, fx0 + u.d(5), by, pal.muted, "What needs doing?");
            } else {
                const s = u.field[0..u.field_len];
                // Keep the end in view.
                var start: usize = 0;
                while (start < s.len and t.width(.body, s[start..]) > inner - u.d(36)) start += 1;
                caret_x = fx0 + t.draw(b, .body, fx0, by, pal.ink, s[start..]);
            }
            const blink = ((now -| u.caret_t0) / (530 * ms)) % 2 == 0;
            if (blink and u.sheet_open) b.rect(crisp(.{ caret_x + u.d(1), cy + u.d(16), u.d(2), field_h - u.d(32) }), 0, u.accent, false);
            if (u.sheet_open) u.addHit(.{ pad, cy, inner, field_h }, .field, 0);
            cy += field_h + u.d(16);
        }

        const rows = .{
            .{ "Remind me", due_names[0..], Hit.due_chip, u.due_pick },
            .{ "Priority", prio_names[0..], Hit.prio_chip, @backingInt(u.prio_pick) },
            .{ "List", tag_names[0..], Hit.tag_chip, @backingInt(u.tag_pick) },
        };
        inline for (rows) |row| {
            _ = t.draw(b, .small, pad, cy + u.d(14), pal.muted, row[0]);
            // A reminder already set for some other time, until a new one is picked.
            if (row[2] == .due_chip and u.due_pick == due_keep) if (u.editing) |slot| if (u.indexOfSlot(slot)) |i| {
                var db: [32]u8 = undefined;
                const s = intent.dueLabel(&db, u.st.tasks[i].due_ms, u.wall, u.tz).text;
                _ = t.draw(b, .small, u.w - pad - t.width(.small, s), cy + u.d(14), pal.ink, s);
            };
            const n: f32 = @floatFromInt(row[1].len);
            const g = u.d(8);
            const w = (inner - (n - 1) * g) / n;
            for (row[1], 0..) |name, i| {
                const x = pad + @as(f32, @floatFromInt(i)) * (w + g);
                u.option(b, t, .{ x, cy + u.d(24), w, u.d(44) }, name, row[3] == i, row[2], @intCast(i), now);
            }
            cy += row_h;
        }

        {
            cy += u.d(6);
            const h = u.d(56);
            const ok = std.mem.trim(u8, u.field[0..u.field_len], " ").len > 0;
            b.scaleAbout(u.pressScale(.add, 0, now, 0.025), pad + inner / 2, cy + h / 2);
            b.rect(crisp(.{ pad, cy, inner, h }), u.d(18), if (ok) u.accent else pal.sunken, true);
            t.drawCentered(b, .button, pad + inner / 2, t.baselineFor(.button, cy + h / 2), if (ok) pal.on_accent else pal.muted, if (u.editing != null) "Save" else "Add task");
            b.resetTransform();
            if (u.sheet_open) u.addHit(.{ pad, cy, inner, h }, .add, 0);
        }
    }
};

/// Whole pixels, so straight edges are sharp.
fn crisp(r: [4]f32) [4]f32 {
    const x = @round(r[0]);
    const y = @round(r[1]);
    return .{ x, y, @round(r[0] + r[2]) - x, @round(r[1] + r[3]) - y };
}

fn modeName(m: Mode) []const u8 {
    return switch (m) {
        .focus => "Focus",
        .rest => "Break",
    };
}

fn shortName(m: Mode) []const u8 {
    return switch (m) {
        .focus => "session",
        .rest => "break",
    };
}

fn clip(buf: []u8, s: []const u8, most: usize) []const u8 {
    if (s.len <= most) return s;
    var end = most;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    const cut = std.mem.trimEnd(u8, s[0..end], " ");
    @memcpy(buf[0..cut.len], cut);
    const ell = "\u{2026}";
    @memcpy(buf[cut.len..][0..ell.len], ell);
    return buf[0 .. cut.len + ell.len];
}

fn clockText(buf: []u8, left_ms: i64) []const u8 {
    const secs: i64 = @divFloor(left_ms + 999, 1000);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(@divFloor(secs, 60))), @as(u64, @intCast(@mod(secs, 60))) }) catch "";
}

fn localTime(wall_ms: i64) c.struct_tm {
    var t: c.time_t = @intCast(@divFloor(wall_ms, 1000));
    var tm: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tm);
    return tm;
}

pub fn dayKey(wall_ms: i64) i32 {
    const tm = localTime(wall_ms);
    return (tm.tm_year + 1900) * 10000 + (tm.tm_mon + 1) * 100 + tm.tm_mday;
}

fn endsAt(buf: []u8, end_ms: i64) []const u8 {
    const tm = localTime(end_ms);
    return std.fmt.bufPrint(buf, "Ends at {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(tm.tm_hour)), @as(u32, @intCast(tm.tm_min)) }) catch "";
}

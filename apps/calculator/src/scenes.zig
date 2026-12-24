//! The screen played headless at the phone's size (1084 × 2412 px at 281/120): each scene sets
//! the app up, presses what it presses, and stops at an instant. The tests play them all with
//! every frame checked against a whole redraw; `zig build calculator-shots -- DIR` writes each
//! last frame as DIR/NAME.png, to look at without the phone.

const std = @import("std");
const zui = @import("zui");
const roid = @import("zui_roid");
const screen = @import("screen.zig");
const history = @import("history.zig");
const engine = @import("engine.zig");
const fonts_mod = @import("fonts.zig");

const Harness = zui.ui.testing.Harness;
const ms = zui.motion.ms;

/// The phone's window in logical pixels, its scale, and its bars.
pub const size: [2]u32 = .{ 463, 1030 };
pub const scale: zui.draw.Scale = .{ .per120 = 281 };
pub const insets: roid.Insets = .{ .top = 41, .bottom = 20 };
/// The same phone on its side: the camera's cutout is at the left.
pub const side_size: [2]u32 = .{ size[1], size[0] };
pub const side_insets: roid.Insets = .{ .left = 41, .top = 28, .bottom = 20 };

pub const Scene = struct {
    name: []const u8,
    look: @import("theme.zig").Look = .quiet,
    night: bool = true,
    rail: bool = false,
    side: bool = false,
    run: *const fn (*Play) anyerror!void = idle,
};

pub const scenes = [_]Scene{
    .{ .name = "quiet-dark" },
    .{ .name = "quiet-light", .night = false },
    .{ .name = "dot-dark", .look = .dot },
    .{ .name = "dot-light", .look = .dot, .night = false },
    .{ .name = "quiet-rail", .rail = true },
    .{ .name = "dot-rail-light", .look = .dot, .rail = true, .night = false },
    .{ .name = "quiet-press", .run = pressSeven },
    .{ .name = "dot-press", .look = .dot, .run = pressSeven },
    .{ .name = "quiet-equals", .run = equalsMid },
    .{ .name = "quiet-answer", .run = equalsDone },
    .{ .name = "quiet-sheet", .run = openSheet },
    .{ .name = "dot-sheet-light", .look = .dot, .night = false, .run = openSheet },
    .{ .name = "quiet-wipe", .run = clearMid },
    .{ .name = "dot-undo", .look = .dot, .run = clearDone },
    .{ .name = "quiet-undo", .run = clearDone },
    .{ .name = "rail-opening", .run = railMid },
    .{ .name = "dot-hold-ac", .look = .dot, .run = holdAcMid },
    .{ .name = "quiet-copied", .run = copiedAnswer },
    .{ .name = "dot-copied-row-light", .look = .dot, .night = false, .run = copiedRow },
    .{ .name = "science-quiet-dark", .side = true },
    .{ .name = "science-quiet-light", .side = true, .night = false },
    .{ .name = "science-dot-dark", .side = true, .look = .dot, .run = scienceSum },
    .{ .name = "science-dot-light", .side = true, .look = .dot, .night = false, .run = scienceSum },
    // The left column's switch changes nothing here.
    .{ .name = "science-press", .side = true, .rail = true, .run = pressSin },
    .{ .name = "science-equals", .side = true, .run = equalsMid },
    .{ .name = "science-sheet", .side = true, .run = openSheet },
    .{ .name = "science-undo", .side = true, .look = .dot, .run = clearDone },
};

/// One scene being played.
pub const Play = struct {
    h: *Harness,
    app: *screen.App,
    env: screen.Env,

    fn view(ui: *zui.Ui, p: *Play) void {
        screen.view(ui, p.app, p.env);
    }

    pub fn frame(p: *Play) !void {
        _ = try p.h.frame(view, p);
    }

    pub fn settle(p: *Play) !void {
        _ = try p.h.settle(view, p);
    }

    /// Runs frames 8 ms apart for `t` ms.
    pub fn wait(p: *Play, t: u64) !void {
        var gone: u64 = 0;
        while (gone < t) : (gone += 8) {
            p.h.advance(ms(8));
            try p.frame();
        }
    }

    fn geo(p: *Play) screen.Geo {
        const s = p.app.saved.settings;
        return .of(p.h.size, p.env.insets, s.look, if (s.rail) 1 else 0);
    }

    /// Presses and lets go of key `i` (the order in `screen.keys`), in its middle.
    pub fn key(p: *Play, i: usize) !void {
        const c = p.geo().cell(i);
        p.h.press(c.x + c.w / 2, c.y + c.h / 2);
        try p.frame();
        p.h.release(c.x + c.w / 2, c.y + c.h / 2);
        try p.frame();
    }

    /// Presses the key that says `words`: on its side the science one, not the left column's.
    pub fn say(p: *Play, words: []const u8) !void {
        const g = p.geo();
        for (screen.keys, 0..) |k, i| if (std.mem.eql(u8, k.words, words) and g.cell(i).w > 0) return p.key(i);
        return error.NoSuchKey;
    }

    /// Taps the middle of what is called `name`.
    pub fn tapOn(p: *Play, name: []const u8) !void {
        const h = try p.h.handle(name);
        try p.tap(h.rect.x + h.rect.w / 2, h.rect.y + h.rect.h / 2);
    }

    /// The back gesture, after which zui draws anew.
    pub fn back(p: *Play) void {
        screen.back(p.app);
        p.h.ui.refresh();
    }

    /// The phone turns, as it does a moment after it is asked to.
    pub fn turn(p: *Play, side: bool) !void {
        try p.h.resize(if (side) side_size else size);
        p.env.insets = if (side) side_insets else insets;
        try p.frame();
    }

    /// Taps at (x, y).
    pub fn tap(p: *Play, x: f32, y: f32) !void {
        p.h.press(x, y);
        try p.frame();
        p.h.release(x, y);
        try p.frame();
    }
};

fn idle(_: *Play) !void {}

const k7 = 4;
const k_eq = 19;

fn pressSeven(p: *Play) !void {
    const c = p.geo().cell(k7);
    p.h.press(c.x + c.w * 0.3, c.y + c.h * 0.4);
    try p.frame();
    try p.wait(90);
}

fn equalsMid(p: *Play) !void {
    try p.key(k_eq);
    try p.wait(110);
}

fn equalsDone(p: *Play) !void {
    try p.key(k_eq);
    try p.settle();
}

fn openSheet(p: *Play) !void {
    const g = p.geo();
    try p.tap(g.look_btn.x + 20, g.look_btn.y + 20);
    try p.settle();
}

/// Clear from the sheet: the sheet's "Clear" sits at its bottom right.
fn clear(p: *Play) !void {
    try openSheet(p);
    const g = p.geo();
    const y = g.win.h - insets.bottom - 26 - 25;
    try p.tap(g.safe.right() - 40, y);
}

fn clearMid(p: *Play) !void {
    try clear(p);
    try p.wait(220 + 390);
}

fn clearDone(p: *Play) !void {
    try clear(p);
    try p.wait(1500);
}

/// AC held down at its middle for `t` ms (and still held).
fn holdAc(p: *Play, t: u64) !void {
    const c = p.geo().cell(0);
    p.h.press(c.x + c.w / 2, c.y + c.h / 2);
    try p.frame();
    try p.wait(t);
}

fn holdAcMid(p: *Play) !void {
    try holdAc(p, 2000 + 390);
}

fn railMid(p: *Play) !void {
    p.app.saved.settings.rail = true;
    try p.wait(150);
}

/// = and then its answer held until it is copied, and let go.
fn copiedAnswer(p: *Play) !void {
    try equalsDone(p);
    const g = p.geo();
    try holdAt(p, g.disp.right() - 20, g.disp.bottom() - 50, 700);
}

fn copiedRow(p: *Play) !void {
    const h = try p.h.handle("history");
    try holdAt(p, h.rect.right() - 20, h.rect.bottom() - 20, 700);
}

fn holdAt(p: *Play, x: f32, y: f32, t: u64) !void {
    p.h.press(x, y);
    try p.frame();
    try p.wait(t);
    p.h.release(x, y);
    try p.frame();
}

fn scienceSum(p: *Play) !void {
    for ([_][]const u8{ "AC", "√", "2", "( )", "×", "sin", "4", "5" }) |w| try p.say(w);
    try p.settle();
}

fn pressSin(p: *Play) !void {
    const c = p.geo().cell(screen.sci_first);
    p.h.press(c.x + c.w * 0.3, c.y + c.h * 0.4);
    try p.frame();
    try p.wait(90);
}

/// A day's worth of sums, as the prototype seeds them, and a sum being typed.
fn seed(app: *screen.App) !void {
    const now = history.nowMs();
    const day = 86_400_000;
    const sums = [_]struct { []const u8, f64, i64 }{
        .{ "1,499 × 12", 17988, now - day - 3_000_000 },
        .{ "17,988 − 20%", 14390.4, now - day - 2_900_000 },
        .{ "12 × 8", 96, now - 400_000 },
        .{ "340 + 15%", 391, now - 300_000 },
    };
    for (sums) |s| try app.hist.add(s[0], s[1], s[2]);
    for ("12*8+3") |ch| {
        var answered: ?f64 = null;
        _ = app.saved.calc.press(switch (ch) {
            '0'...'9' => .{ .digit = ch },
            '*' => .{ .op = .mul },
            '+' => .{ .op = .add },
            else => unreachable,
        }, &answered);
    }
}

/// What the scenes copied last.
var clip: screen.Clip = .{};

/// Plays `scene` and returns the harness at its last frame (deinit it).
pub fn play(gpa: std.mem.Allocator, scene: Scene, h: *Harness, fonts: *const zui.text.Fonts, app: *screen.App) !void {
    try h.init(gpa, .{ .size = if (scene.side) side_size else size, .scale = scale, .fonts = fonts });
    errdefer h.deinit();
    app.* = .init(gpa);
    errdefer app.deinit();
    try seed(app);
    app.saved.settings = .{ .look = scene.look, .rail = scene.rail };
    var p: Play = .{ .h = h, .app = app, .env = .{ .insets = if (scene.side) side_insets else insets, .night = scene.night, .clip = &clip } };
    try p.frame();
    try scene.run(&p);
}

/// Writes every scene's last frame to `dir`.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dir = if (args.len > 1) args[1] else "calc-shots";
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const fonts = fonts_mod.make();
    for (scenes) |scene| {
        var h: Harness = undefined;
        var app: screen.App = undefined;
        try play(gpa, scene, &h, &fonts, &app);
        defer h.deinit();
        defer app.deinit();
        const png = try h.png(gpa);
        defer gpa.free(png);
        var name: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "{s}/{s}.png", .{ dir, scene.name });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
    }
}

/// AC, then 2 + 3 =, Clear, 4 + 5 =, and Undo.
fn sumAfterClear(p: *Play) !void {
    try p.key(0);
    for ([_]usize{ 13, 15, 14, k_eq }) |i| try p.key(i); // 2 + 3 =
    try clear(p); // which closes the sheet
    try p.wait(400);
    try p.key(0);
    for ([_]usize{ 8, 15, 9, k_eq }) |i| try p.key(i); // 4 + 5 =
    const undo = try p.h.handle("undo");
    try p.tap(undo.rect.x + undo.rect.w / 2, undo.rect.y + undo.rect.h / 2);
    try p.wait(1000);
}

test "every scene draws the same in pieces as whole" {
    const fonts = fonts_mod.make();
    for (scenes) |scene| {
        var h: Harness = undefined;
        var app: screen.App = undefined;
        play(std.testing.allocator, scene, &h, &fonts, &app) catch |e| {
            std.debug.print("scene {s}: {t}\n", .{ scene.name, e });
            return e;
        };
        h.deinit();
        app.deinit();
    }
}

test "Undo after Clear puts the cleared sums back before the ones worked out since" {
    const fonts = fonts_mod.make();
    var h: Harness = undefined;
    var app: screen.App = undefined;
    try play(std.testing.allocator, .{ .name = "t", .run = sumAfterClear }, &h, &fonts, &app);
    defer h.deinit();
    defer app.deinit();
    const items = app.hist.items();
    // The four seeded, then 2 + 3, then 4 + 5.
    try std.testing.expectEqual(@as(usize, 6), items.len);
    try std.testing.expectEqualStrings("1,499×12", items[0].sum);
    try std.testing.expectEqual(@as(f64, 5), items[4].value);
    try std.testing.expectEqual(@as(f64, 9), items[5].value);
    try std.testing.expectEqual(@as(usize, 0), app.undo.items().len);
}

/// Plays a scene for a test, with the haptics counted.
fn playCounted(scene: Scene, h: *Harness, app: *screen.App, felt: *u32) !Play {
    const fonts = &test_fonts;
    try play(std.testing.allocator, scene, h, fonts, app);
    return .{ .h = h, .app = app, .env = .{ .insets = if (scene.side) side_insets else insets, .night = scene.night, .felt = felt, .clip = &clip } };
}

var test_fonts: zui.text.Fonts = undefined;

test "holding AC two seconds clears the history, to be undone; a shorter hold or sliding off doesn't" {
    test_fonts = fonts_mod.make();
    var h: Harness = undefined;
    var app: screen.App = undefined;
    var felt: u32 = 0;
    var p = try playCounted(.{ .name = "t" }, &h, &app, &felt);
    defer h.deinit();
    defer app.deinit();
    const c = p.geo().cell(0);

    // Let go after a second and a half: only the sum is cleared.
    try holdAc(&p, 1500);
    p.h.release(c.x + c.w / 2, c.y + c.h / 2);
    try p.frame();
    try p.wait(1000);
    try std.testing.expectEqual(@as(usize, 0), app.saved.calc.len);
    try std.testing.expectEqual(@as(usize, 4), app.hist.items().len);

    // Slid off the key: called off.
    try holdAc(&p, 500);
    p.h.move(c.x + c.w / 2, c.y - c.h);
    try p.frame();
    try p.wait(2000);
    p.h.release(c.x + c.w / 2, c.y - c.h);
    try p.frame();
    try std.testing.expectEqual(@as(usize, 4), app.hist.items().len);

    // Held on: at two seconds it clears, once, felt, with Undo offered.
    const before = felt;
    try holdAc(&p, 1990);
    try std.testing.expectEqual(@as(usize, 4), app.hist.items().len);
    try p.wait(20);
    try std.testing.expectEqual(@as(usize, 0), app.hist.items().len);
    try std.testing.expectEqual(@as(usize, 4), app.undo.items().len);
    try std.testing.expectEqual(before + 2, felt); // the press, then the clear
    try p.wait(1000);
    p.h.release(c.x + c.w / 2, c.y + c.h / 2);
    try p.frame();
    const undo = try p.h.handle("undo");
    try p.tap(undo.rect.x + undo.rect.w / 2, undo.rect.y + undo.rect.h / 2);
    try p.wait(1000);
    try std.testing.expectEqual(@as(usize, 4), app.hist.items().len);

    // With nothing to clear a long hold does nothing more than AC.
    app.hist.clear();
    const quiet = felt;
    try holdAc(&p, 2500);
    try std.testing.expectEqual(quiet + 1, felt);
    try std.testing.expect(app.toast_at == null);
}

test "the Vibration switch silences every haptic, and is felt as it comes back on" {
    test_fonts = fonts_mod.make();
    var h: Harness = undefined;
    var app: screen.App = undefined;
    var felt: u32 = 0;
    var p = try playCounted(.{ .name = "t" }, &h, &app, &felt);
    defer h.deinit();
    defer app.deinit();

    try p.key(13);
    try std.testing.expectEqual(@as(u32, 2), felt); // down and up

    try openSheet(&p);
    const row = try p.h.handle("vibrate");
    try p.tap(row.rect.x + row.rect.w / 2, row.rect.y + row.rect.h / 2);
    try p.settle();
    try std.testing.expect(!app.saved.settings.vibrate);
    try std.testing.expectEqual(@as(u32, 2), felt);
    // Every other haptic is quiet too: a look tile, the keys.
    const tile = try p.h.handle("tile1");
    try p.tap(tile.rect.x + tile.rect.w / 2, tile.rect.y + tile.rect.h / 2);
    try std.testing.expectEqual(@import("theme.zig").Look.dot, app.saved.settings.look);
    try p.tap(row.rect.x + row.rect.w / 2, row.rect.y + row.rect.h / 2);
    try std.testing.expect(app.saved.settings.vibrate);
    try std.testing.expectEqual(@as(u32, 3), felt);
    try p.tap(row.rect.x + row.rect.w / 2, row.rect.y + row.rect.h / 2);
    p.back();
    try p.settle();
    try p.key(13);
    try std.testing.expectEqual(@as(u32, 3), felt);
}

test "holding the answer copies it; holding a sum in the history copies its answer and doesn't use it" {
    test_fonts = fonts_mod.make();
    var h: Harness = undefined;
    var app: screen.App = undefined;
    var felt: u32 = 0;
    var p = try playCounted(.{ .name = "t" }, &h, &app, &felt);
    defer h.deinit();
    defer app.deinit();
    const g = p.geo();
    const x = g.disp.right() - 20;
    const y = g.disp.bottom() - 50;

    // While typing, what the sum comes to so far.
    try holdAt(&p, x, y, 500);
    try std.testing.expectEqualStrings("99", clip.words());
    try std.testing.expectEqual(@as(u32, 1), felt);
    try std.testing.expectEqual(@as(usize, 6), app.saved.calc.len);

    // Too short, or moved off: nothing.
    clip = .{};
    try holdAt(&p, x, y, 300);
    p.h.press(x, y);
    try p.frame();
    p.h.move(x - 30, y);
    try p.frame();
    try p.wait(800);
    p.h.release(x - 30, y);
    try p.frame();
    try std.testing.expectEqualStrings("", clip.words());
    try std.testing.expectEqual(@as(u32, 1), felt);

    // A big answer has no separators.
    try p.key(0);
    for ([_][]const u8{ "1", "2", "3", "4", "5", "×", "1", "0", "=" }) |w| try p.say(w);
    try p.settle();
    try holdAt(&p, x, y, 500);
    try std.testing.expectEqualStrings("123450", clip.words());
    try std.testing.expect(app.copied != null);
    // "Copied" goes by itself.
    try p.wait(2000);
    try std.testing.expect(app.copied == null);

    // The newest sum in the history: copied, and the sum on screen stays.
    try p.key(0);
    try p.say("7");
    const rows = try p.h.handle("history");
    try holdAt(&p, x, rows.rect.bottom() - 20, 500);
    try std.testing.expectEqualStrings("123450", clip.words());
    try std.testing.expectEqual(@as(usize, 1), app.saved.calc.len);
    // A key takes the line back at once.
    try p.say("8");
    try std.testing.expect(app.copied == null);
    // A tap still uses it.
    try p.key(0);
    try p.tap(x, rows.rect.bottom() - 20);
    try std.testing.expectEqual(@as(f64, 123450), app.saved.calc.tokens[0].num);

    // Nothing there: nothing copied, nothing felt.
    try p.key(0);
    clip = .{};
    const before = felt;
    try holdAt(&p, x, y, 800);
    try std.testing.expectEqualStrings("", clip.words());
    try std.testing.expectEqual(before, felt);
}

test "Science turns it on its side with fifteen more keys; Basic and back turn it upright with the sum kept" {
    test_fonts = fonts_mod.make();
    var h: Harness = undefined;
    var app: screen.App = undefined;
    var felt: u32 = 0;
    var p = try playCounted(.{ .name = "t" }, &h, &app, &felt);
    defer h.deinit();
    defer app.deinit();
    try std.testing.expectError(error.NoSuchKey, p.say("sin"));
    try p.key(0);
    try p.tapOn("science");
    try std.testing.expect(app.science);
    // Until the window has turned it is drawn, and works, upright.
    try std.testing.expect(!p.geo().wide);
    try p.say("3");
    try p.turn(true);
    for ([_][]const u8{ "0", "+", "sin", "3", "0", "=" }) |w| try p.say(w);
    try std.testing.expectEqual(@as(f64, 30.5), app.saved.calc.tokens[0].num);

    // Radians, kept for the next sum.
    try p.tapOn("angle");
    try std.testing.expectEqual(engine.Angle.rad, app.saved.calc.angle);
    for ([_][]const u8{ "AC", "sin", "π", "=" }) |w| try p.say(w);
    try std.testing.expectEqual(@as(f64, 0), app.saved.calc.tokens[0].num);

    // Every key is on the screen, clear of the others and of the display.
    const g = p.geo();
    for (0..screen.keys.len) |i| {
        const a = g.cell(i);
        if (i >= 20 and i < screen.sci_first) {
            try std.testing.expectEqual(@as(f32, 0), a.w);
            continue;
        }
        try std.testing.expect(a.w > 48 and a.h > 48);
        try std.testing.expect(a.x >= g.disp.right() and a.y >= g.safe.y and a.right() <= g.safe.right() + 0.01 and a.bottom() <= g.safe.bottom() + 0.01);
        for (0..i) |k| {
            const b = g.cell(k);
            if (b.w == 0) continue;
            try std.testing.expect(a.x >= b.right() - 0.01 or b.x >= a.right() - 0.01 or a.y >= b.bottom() - 0.01 or b.y >= a.bottom() - 0.01);
        }
    }

    // Back closes the sheet first, then turns it.
    try openSheet(&p);
    p.back();
    try std.testing.expect(app.science and !app.sheet_open);
    try p.settle();
    p.back();
    try std.testing.expect(!app.science);
    app.science = true;
    try p.tapOn("science");
    try std.testing.expect(!app.science);
    for ([_][]const u8{ "AC", "5", "n!" }) |w| try p.say(w);
    try p.turn(false);
    try p.say("=");
    try std.testing.expectEqual(@as(f64, 120), app.saved.calc.tokens[0].num);
}

test "started again in the same process, it has every sum once" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var app: screen.App = .init(gpa);
    defer app.deinit();
    app.load(dir);
    try std.testing.expectEqual(@as(usize, 0), app.hist.items().len);
    try app.hist.add("6×7", 42, 1);
    try app.hist.add("8×8", 64, 2);
    app.saved.settings.look = .quiet;
    app.save();
    // As Android leaves it: on its side, a finger down, the sums still there.
    app.science = true;
    app.held_done = true;
    for (0..3) |_| {
        app.load(dir);
        try std.testing.expectEqual(@as(usize, 2), app.hist.items().len);
        try std.testing.expectEqualStrings("8×8", app.hist.items()[1].sum);
        try std.testing.expectEqual(.quiet, app.saved.settings.look);
        try std.testing.expect(!app.science and !app.held_done);
        app.save();
    }
}

//! What the calculator keeps when it is closed: the answered sums (the history is the display
//! itself: scroll up for older ones), the sum being typed, and the look. One small text file in
//! the app's private folder, replaced whole (`zui.os.private_file.replace`: a power cut leaves
//! the old file or the new one, never half).
//!
//! The file, line by line:
//!
//!     calculator 1
//!     look quiet            quiet | dot
//!     mode system           system | dark | light
//!     rail off              on | off
//!     feel on               on | off: the keys' vibration
//!     angle deg             deg | rad
//!     done 0                1: the sum is an answer = just gave
//!     sum 12+#3.5;          the tokens (see `writeTokens`)
//!     e 1765704000000 42 6×7
//!
//! An `e` line is one answered sum: when (wall-clock ms), its value (Zig's shortest exact
//! decimal, so it reads back to the same f64), then the sum as it was shown. A line that doesn't
//! read is skipped; a file from a newer version is not read at all.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const roid = @import("zui_roid");
const engine = @import("engine.zig");
const theme = @import("theme.zig");

/// The most sums kept: the oldest go first.
pub const max_entries = 500;
/// The longest sum kept, in bytes (a longer one is cut to this).
pub const max_sum = 512;
/// The largest file read.
const max_file = 2 << 20;
const file_name = "calculator.txt";
const header = "calculator 1";

pub const Mode = enum { system, dark, light };

pub const Settings = struct {
    look: theme.Look = .quiet,
    mode: Mode = .system,
    rail: bool = false,
    /// The keys and switches vibrate (as the phone's own touch-feedback setting allows).
    vibrate: bool = true,
};

pub const Entry = struct {
    /// The sum as it was shown; owned by the history.
    sum: []u8,
    value: f64,
    /// Wall-clock ms since 1970.
    ms: i64,
};

pub const History = struct {
    gpa: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(gpa: std.mem.Allocator) History {
        return .{ .gpa = gpa };
    }

    pub fn deinit(h: *History) void {
        h.clear();
        h.entries.deinit(h.gpa);
    }

    pub fn items(h: *const History) []const Entry {
        return h.entries.items;
    }

    /// Adds an answered sum, dropping the oldest past `max_entries`. Its spaces are left out:
    /// sums are shown without them, and files from before 14 Dec 2026 have "6 × 7". Only "mod" has
    /// spaces round it, and it is newer than those files.
    pub fn add(h: *History, sum: []const u8, value: f64, ms: i64) error{OutOfMemory}!void {
        var tight: [max_sum]u8 = undefined;
        var n: usize = 0;
        const spaced = std.mem.indexOf(u8, sum, "mod") != null;
        for (sum) |b| {
            if (b == ' ' and !spaced) continue;
            if (n == tight.len) break;
            tight[n] = b;
            n += 1;
        }
        const kept = try h.gpa.dupe(u8, tight[0..n]);
        errdefer h.gpa.free(kept);
        if (h.entries.items.len == max_entries) {
            h.gpa.free(h.entries.items[0].sum);
            _ = h.entries.orderedRemove(0);
        }
        try h.entries.append(h.gpa, .{ .sum = kept, .value = value, .ms = ms });
    }

    /// Empties it.
    pub fn clear(h: *History) void {
        for (h.entries.items) |e| h.gpa.free(e.sum);
        h.entries.clearRetainingCapacity();
    }

    /// Hands every sum over to `into` (emptied first) and leaves this one empty: for clearing
    /// with an undo.
    pub fn moveTo(h: *History, into: *History) void {
        into.clear();
        std.mem.swap(std.ArrayList(Entry), &h.entries, &into.entries);
    }

    /// Takes every sum of `older` back, before the ones added since, oldest first, and leaves
    /// `older` empty: for the undo of a clear. Past `max_entries` the oldest go. Out of memory,
    /// nothing changes.
    pub fn putBefore(h: *History, older: *History) error{OutOfMemory}!void {
        // One allocator for both: the same vtable (`ptr` is undefined in `std.heap.c_allocator`,
        // and comparing undefined values can come out false in a release build).
        std.debug.assert(h.gpa.vtable == older.gpa.vtable);
        try older.entries.appendSlice(older.gpa, h.entries.items);
        // The sums are `older`'s now.
        h.entries.clearRetainingCapacity();
        std.mem.swap(std.ArrayList(Entry), &h.entries, &older.entries);
        const extra = h.entries.items.len -| max_entries;
        if (extra == 0) return;
        for (h.entries.items[0..extra]) |e| h.gpa.free(e.sum);
        const kept = h.entries.items.len - extra;
        std.mem.copyForwards(Entry, h.entries.items[0..kept], h.entries.items[extra..]);
        h.entries.shrinkRetainingCapacity(kept);
    }
};

/// Everything kept.
pub const Saved = struct {
    settings: Settings = .{},
    calc: engine.Calc = .{},
};

/// A line in the log on the phone (logcat); nothing on this PC, where only the tests run.
fn note(comptime fmt: []const u8, args: anytype) void {
    if (builtin.abi.isAndroid()) roid.log(.warn, fmt, args);
}

/// The file's path in `dir`.
fn pathIn(dir: []const u8, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, file_name }) catch null;
}

/// Reads what was kept in `dir` into `saved` and `hist`. Nothing there, or a file that doesn't
/// read, leaves them as they are.
pub fn load(gpa: std.mem.Allocator, dir: []const u8, saved: *Saved, hist: *History) void {
    if (dir.len == 0) return;
    var buf: [4096]u8 = undefined;
    const path = zui.os.Path.from(pathIn(dir, &buf) orelse return) catch return;
    const bytes = zui.os.private_file.readAlloc(gpa, path.z(), max_file, null) catch |err| {
        if (err != error.NotFound) note("calculator: history not read: {s}", .{zui.os.sys.describe(err)});
        return;
    };
    defer gpa.free(bytes);
    parse(bytes, saved, hist);
}

/// Reads the file's text.
pub fn parse(bytes: []const u8, saved: *Saved, hist: *History) void {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    if (!std.mem.eql(u8, lines.first(), header)) return;
    while (lines.next()) |line| {
        const word, const rest = cut(line);
        if (std.mem.eql(u8, word, "look")) {
            saved.settings.look = std.meta.stringToEnum(theme.Look, rest) orelse saved.settings.look;
        } else if (std.mem.eql(u8, word, "mode")) {
            saved.settings.mode = std.meta.stringToEnum(Mode, rest) orelse saved.settings.mode;
        } else if (std.mem.eql(u8, word, "rail")) {
            saved.settings.rail = std.mem.eql(u8, rest, "on");
        } else if (std.mem.eql(u8, word, "feel")) {
            saved.settings.vibrate = !std.mem.eql(u8, rest, "off");
        } else if (std.mem.eql(u8, word, "angle")) {
            saved.calc.angle = std.meta.stringToEnum(engine.Angle, rest) orelse saved.calc.angle;
        } else if (std.mem.eql(u8, word, "done")) {
            saved.calc.done = std.mem.eql(u8, rest, "1");
        } else if (std.mem.eql(u8, word, "sum")) {
            saved.calc.len = readTokens(rest, &saved.calc.tokens) orelse 0;
        } else if (std.mem.eql(u8, word, "e")) {
            const when, const after = cut(rest);
            const value, const sum = cut(after);
            const ms = std.fmt.parseInt(i64, when, 10) catch continue;
            const v = std.fmt.parseFloat(f64, value) catch continue;
            if (!std.math.isFinite(v) or sum.len == 0) continue;
            hist.add(sum, v, ms) catch return;
        }
    }
    // An answer is a single number; anything else isn't one.
    if (saved.calc.done and !(saved.calc.len == 1 and saved.calc.tokens[0] == .num)) saved.calc.done = false;
}

fn cut(line: []const u8) struct { []const u8, []const u8 } {
    const i = std.mem.indexOfScalar(u8, line, ' ') orelse return .{ line, "" };
    return .{ line[0..i], line[i + 1 ..] };
}

/// Writes the file's text into `out`.
pub fn write(out: *std.Io.Writer, saved: *const Saved, hist: *const History) std.Io.Writer.Error!void {
    try out.print("{s}\nlook {t}\nmode {t}\nrail {s}\nfeel {s}\nangle {t}\ndone {d}\nsum ", .{
        header,
        saved.settings.look,
        saved.settings.mode,
        if (saved.settings.rail) "on" else "off",
        if (saved.settings.vibrate) "on" else "off",
        saved.calc.angle,
        @intFromBool(saved.calc.done),
    });
    try writeTokens(out, saved.calc.sum());
    try out.writeByte('\n');
    for (hist.items()) |e| {
        try out.print("e {d} {d} ", .{ e.ms, e.value });
        // A sum is one line.
        for (e.sum) |b| try out.writeByte(if (b == '\n') ' ' else b);
        try out.writeByte('\n');
    }
}

/// Keeps everything in `dir`, replacing the file whole.
pub fn save(gpa: std.mem.Allocator, dir: []const u8, saved: *const Saved, hist: *const History) void {
    if (dir.len == 0) return;
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    write(&w.writer, saved, hist) catch return note("calculator: out of memory saving", .{});
    var buf: [4096]u8 = undefined;
    const path = pathIn(dir, &buf) orelse return;
    zui.os.private_file.replace(path, w.written()) catch |err|
        note("calculator: history not saved: {s}", .{zui.os.sys.describe(err)});
}

/// Tokens as text: digits and '.' as they are, + - * / ^ % ! ( ) for the operators and brackets,
/// `m` for mod, `s` √(, `S` sin(, `C` cos(, `T` tan(, `L` ln(, `G` log(, `p` π, `E` e, and a
/// whole number as `#value;`.
pub fn writeTokens(out: *std.Io.Writer, tokens: []const engine.Token) std.Io.Writer.Error!void {
    for (tokens) |t| switch (t) {
        .digit => |d| try out.writeByte(d),
        .op => |o| try out.writeByte(switch (o) {
            .add => '+',
            .sub => '-',
            .mul => '*',
            .div => '/',
            .pow => '^',
            .mod => 'm',
        }),
        .pct => try out.writeByte('%'),
        .fact => try out.writeByte('!'),
        .open => try out.writeByte('('),
        .close => try out.writeByte(')'),
        .func => |f| try out.writeByte(switch (f) {
            .sqrt => 's',
            .sin => 'S',
            .cos => 'C',
            .tan => 'T',
            .ln => 'L',
            .log => 'G',
        }),
        .pi => try out.writeByte('p'),
        .e => try out.writeByte('E'),
        .num => |v| try out.print("#{d};", .{v}),
    };
}

/// Reads `writeTokens`' text; null if it doesn't read or is too long.
pub fn readTokens(s: []const u8, out: *[engine.max_tokens]engine.Token) ?usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        if (n == out.len) return null;
        const b = s[i];
        i += 1;
        out[n] = switch (b) {
            '0'...'9', '.' => .{ .digit = b },
            '+' => .{ .op = .add },
            '-' => .{ .op = .sub },
            '*' => .{ .op = .mul },
            '/' => .{ .op = .div },
            '^' => .{ .op = .pow },
            'm' => .{ .op = .mod },
            '%' => .pct,
            '!' => .fact,
            '(' => .open,
            ')' => .close,
            's' => .{ .func = .sqrt },
            'S' => .{ .func = .sin },
            'C' => .{ .func = .cos },
            'T' => .{ .func = .tan },
            'L' => .{ .func = .ln },
            'G' => .{ .func = .log },
            'p' => .pi,
            'E' => .e,
            '#' => blk: {
                const end = std.mem.indexOfScalarPos(u8, s, i, ';') orelse return null;
                const v = std.fmt.parseFloat(f64, s[i..end]) catch return null;
                if (!std.math.isFinite(v)) return null;
                i = end + 1;
                break :blk .{ .num = v };
            },
            else => return null,
        };
    }
    return n;
}

// ── days ─────────────────────────────────────────────────────────────────────────────────────

/// Bionic's and glibc's `struct tm` (the same on 64-bit Linux).
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(t: *const i64, out: *Tm) ?*Tm;

/// The local calendar day of a wall-clock time, as a number that goes up by one a day, and its
/// day of the month and month (0–11).
pub const Day = struct {
    n: i64,
    mday: u8,
    mon: u8,

    /// Days already asked for. The C library reads the time zone's rules anew for each time, a
    /// microsecond or so, and the history's length needs the day of every sum in every frame.
    /// A quarter of an hour is always within one day, and clocks change only between two.
    const Known = struct { quarter: i32 = 0, day: i32 = 0, mday: u8 = 0, mon: u8 = 0 };
    threadlocal var known: [512]Known = @splat(.{});

    pub fn of(ms: i64) Day {
        const quarter = std.math.cast(i32, @divFloor(ms, 15 * std.time.ms_per_min)) orelse return ask(ms);
        const k = &known[@as(u32, @bitCast(quarter)) % known.len];
        // An unused place says quarter 0, the first of 1970: that one is always asked.
        if (k.quarter == quarter and quarter != 0) return .{ .n = k.day, .mday = k.mday, .mon = k.mon };
        const d = ask(ms);
        k.* = .{ .quarter = quarter, .day = @intCast(d.n), .mday = d.mday, .mon = d.mon };
        return d;
    }

    fn ask(ms: i64) Day {
        const s: i64 = @divFloor(ms, 1000);
        var tm: Tm = undefined;
        if (localtime_r(&s, &tm) == null) return .{ .n = @divFloor(s, 86400), .mday = 1, .mon = 0 };
        return .{
            .n = @divFloor(s + tm.gmtoff, 86400),
            .mday = @intCast(std.math.clamp(tm.mday, 1, 31)),
            .mon = @intCast(std.math.clamp(tm.mon, 0, 11)),
        };
    }

    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

    /// "TODAY", "YESTERDAY" or "14 DEC", as the header over its sums (they are shown in capitals).
    pub fn name(d: Day, today: Day, buf: *[16]u8) []const u8 {
        if (d.n == today.n) return "TODAY";
        if (d.n == today.n - 1) return "YESTERDAY";
        const m = months[d.mon];
        return std.fmt.bufPrint(buf, "{d} {c}{c}{c}", .{
            d.mday, std.ascii.toUpper(m[0]), std.ascii.toUpper(m[1]), std.ascii.toUpper(m[2]),
        }) catch "";
    }
};

/// Now, wall-clock ms since 1970.
pub fn nowMs() i64 {
    return @intCast(zui.os.sys.wallNs() / std.time.ns_per_ms);
}

// ── tests ────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a day remembered is the day asked for, across years and changes of the clock" {
    var prng: std.Random.DefaultPrng = .init(20261223);
    const r = prng.random();
    for (0..4000) |i| {
        // Steps of minutes to months from 2020 on, and some before 1970.
        const ms: i64 = if (i % 50 == 0) -r.intRangeAtMost(i64, 1, 1 << 40) else 1577836800000 + r.intRangeAtMost(i64, 0, 1 << 38);
        for ([_]i64{ ms, ms + 60_000, ms + 86_400_000, ms }) |at| try testing.expectEqual(Day.ask(at), Day.of(at));
    }
    try testing.expectEqual(Day.ask(5), Day.of(5));
}

test "the file reads back as it was written" {
    var hist: History = .init(testing.allocator);
    defer hist.deinit();
    try hist.add("6 × 7", 42, 1765704000000);
    try hist.add("1 ÷ 3", 1.0 / 3.0, 1765704000001);
    try hist.add("7 mod 4", 3, 1765704000002);
    var saved: Saved = .{ .calc = .{ .angle = .rad }, .settings = .{ .look = .dot, .mode = .light, .rail = true, .vibrate = false } };
    for ([_]engine.Token{ .{ .digit = '1' }, .{ .op = .add }, .{ .num = 0.1 + 0.2 }, .{ .func = .sqrt }, .{ .func = .sin }, .{ .func = .log }, .pi, .e, .fact, .{ .op = .mod }, .pct, .close }) |t| {
        saved.calc.tokens[saved.calc.len] = t;
        saved.calc.len += 1;
    }

    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try write(&w.writer, &saved, &hist);

    var back_hist: History = .init(testing.allocator);
    defer back_hist.deinit();
    var back: Saved = .{};
    parse(w.written(), &back, &back_hist);
    try testing.expectEqual(saved.settings, back.settings);
    try testing.expectEqualSlices(engine.Token, saved.calc.sum(), back.calc.sum());
    try testing.expectEqual(engine.Angle.rad, back.calc.angle);
    try testing.expectEqual(@as(usize, 3), back_hist.items().len);
    try testing.expectEqualStrings("7 mod 4", back_hist.items()[2].sum);
    // Kept without its spaces.
    try testing.expectEqualStrings("1÷3", back_hist.items()[1].sum);
    // Exactly the same number, not one close to it.
    try testing.expectEqual(1.0 / 3.0, back_hist.items()[1].value);
    try testing.expectEqual(@as(i64, 1765704000001), back_hist.items()[1].ms);
}

test "a broken line is skipped, a newer file isn't read" {
    var hist: History = .init(testing.allocator);
    defer hist.deinit();
    var saved: Saved = .{};
    parse("calculator 1\nlook glass\ne x 1 2\ne 5 nan 1\ne 5 2 1 + 1\nsum 1+#oops\n", &saved, &hist);
    try testing.expectEqual(theme.Look.quiet, saved.settings.look);
    try testing.expectEqual(@as(usize, 1), hist.items().len);
    try testing.expectEqual(@as(usize, 0), saved.calc.len);

    parse("calculator 2\nlook dot\n", &saved, &hist);
    try testing.expectEqual(theme.Look.quiet, saved.settings.look);

    // A file from before the vibration switch vibrates, as the app did then.
    var old: Saved = .{};
    parse("calculator 1\nlook dot\n", &old, &hist);
    try testing.expect(old.settings.vibrate);
    // And one from before the science keys is in degrees; its √( still reads.
    parse("calculator 1\nsum s9)\n", &old, &hist);
    try testing.expectEqual(engine.Angle.deg, old.calc.angle);
    try testing.expectEqualSlices(engine.Token, &.{ .{ .func = .sqrt }, .{ .digit = '9' }, .close }, old.calc.sum());
}

test "the oldest sums go past the limit, and clearing can be undone" {
    var hist: History = .init(testing.allocator);
    defer hist.deinit();
    for (0..max_entries + 3) |i| try hist.add("1 + 1", @floatFromInt(i), 0);
    try testing.expectEqual(@as(usize, max_entries), hist.items().len);
    try testing.expectEqual(@as(f64, 3), hist.items()[0].value);

    var undo: History = .init(testing.allocator);
    defer undo.deinit();
    hist.moveTo(&undo);
    try testing.expectEqual(@as(usize, 0), hist.items().len);
    try hist.putBefore(&undo);
    try testing.expectEqual(@as(usize, max_entries), hist.items().len);
    try testing.expectEqual(@as(usize, 0), undo.items().len);
}

test "the undo puts the cleared sums back before the ones added since" {
    var hist: History = .init(testing.allocator);
    defer hist.deinit();
    var undo: History = .init(testing.allocator);
    defer undo.deinit();
    try hist.add("2+3", 5, 1);
    hist.moveTo(&undo);
    try hist.add("4+5", 9, 2);
    try hist.putBefore(&undo);
    try testing.expectEqual(@as(usize, 2), hist.items().len);
    try testing.expectEqual(@as(f64, 5), hist.items()[0].value);
    try testing.expectEqual(@as(f64, 9), hist.items()[1].value);
    try testing.expectEqualStrings("4+5", hist.items()[1].sum);
    try testing.expectEqual(@as(usize, 0), undo.items().len);

    // Past the limit, the oldest cleared ones go; every sum added since stays.
    for (0..max_entries) |i| try undo.add("1+1", @floatFromInt(i), 0);
    hist.clear();
    for (0..3) |i| try hist.add("2+2", 1000 + @as(f64, @floatFromInt(i)), 0);
    try hist.putBefore(&undo);
    try testing.expectEqual(@as(usize, max_entries), hist.items().len);
    try testing.expectEqual(@as(f64, 3), hist.items()[0].value);
    try testing.expectEqual(@as(f64, 1002), hist.items()[max_entries - 1].value);
}

test "day names" {
    var buf: [16]u8 = undefined;
    const today: Day = .{ .n = 100, .mday = 14, .mon = 11 };
    try testing.expectEqualStrings("TODAY", today.name(today, &buf));
    try testing.expectEqualStrings("YESTERDAY", (Day{ .n = 99, .mday = 13, .mon = 11 }).name(today, &buf));
    try testing.expectEqualStrings("2 MAR", (Day{ .n = 3, .mday = 2, .mon = 2 }).name(today, &buf));
}

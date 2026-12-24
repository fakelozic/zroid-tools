//! The pure parts of Tempo's gestures and reminder times, tested on the PC (`zig build test`).
//!
//! A tap acts at once. A drag near the list's edge scrolls, faster the closer it gets. A long press
//! opens a row's menu over the length of the press, and can be backed out of.

const std = @import("std");

const ms: u64 = std.time.ns_per_ms;

/// Press and hold until a row's menu opens.
pub const long_press_ns: u64 = 270 * ms;

/// Edge auto-scroll: pixels per second, negative upwards, 0 outside the two
/// `edge`-tall zones inside [`top`, `bottom`]. Quadratic: slow at the zone's start, `most` at
/// (or past) the edge itself.
pub fn edgeScrollSpeed(y: f32, top: f32, bottom: f32, edge: f32, most: f32) f32 {
    const from_top = y - top;
    const from_bottom = bottom - y;
    if (from_top < edge and from_top <= from_bottom) return -ramp(from_top, edge, most);
    if (from_bottom < edge) return ramp(from_bottom, edge, most);
    return 0;
}

fn ramp(d: f32, edge: f32, most: f32) f32 {
    const k = 1 - std.math.clamp(d, 0, edge) / edge;
    return most * k * k;
}

pub const Placement = struct { y: f32, below: bool };

/// Where a `h`-tall menu goes for a row spanning [`top`, `bottom`]: below it if it fits in
/// [`lo`, `hi`], else above, else on the roomier side, pulled inside the bounds. Never clipped.
pub fn placeMenu(top: f32, bottom: f32, h: f32, gap: f32, lo: f32, hi: f32) Placement {
    if (bottom + gap + h <= hi) return .{ .y = bottom + gap, .below = true };
    if (top - gap - h >= lo) return .{ .y = top - gap - h, .below = false };
    const below = hi - bottom >= top - lo;
    const y = if (below) bottom + gap else top - gap - h;
    return .{ .y = std.math.clamp(y, lo, @max(lo, hi - h)), .below = below };
}

// ---------------------------------------------------------------------------------------------
// Reminder times, in wall-clock milliseconds.

pub const day_ms: i64 = 24 * 60 * 60 * 1000;

pub fn localDay(wall: i64, offset: i64) i64 {
    return @divFloor(wall + offset, day_ms);
}

/// How far local clocks are ahead of UTC (ms), at any moment: not only now, because they may change
/// before a reminder is due. It keeps the last answers, since every row asks on every frame.
pub const Zone = struct {
    /// Asks the system.
    ask: *const fn (wall: i64) i64,
    known: [32]?Known = @splat(null),
    /// The minute the answers are from.
    from: i64 = 0,

    const Known = struct { minute: i64, offset: i64 };

    /// Asks anew each minute, as the phone may have travelled.
    pub fn tick(z: *Zone, now: i64) void {
        const minute = @divFloor(now, 60_000);
        if (minute == z.from) return;
        z.from = minute;
        z.known = @splat(null);
    }

    pub fn at(z: *Zone, wall: i64) i64 {
        // Clocks change on a whole minute.
        const minute = @divFloor(wall, 60_000);
        const slot = &z.known[@intCast(@mod(minute, z.known.len))];
        if (slot.*) |k| if (k.minute == minute) return k.offset;
        const offset = z.ask(wall);
        slot.* = .{ .minute = minute, .offset = offset };
        return offset;
    }

    fn day(z: *Zone, wall: i64) i64 {
        return localDay(wall, z.at(wall));
    }

    /// Minutes after midnight on local clocks.
    pub fn minuteOfDay(z: *Zone, wall: i64) i64 {
        return @divFloor(@mod(wall + z.at(wall), day_ms), 60_000);
    }
};

/// Wall-clock ms of local `minute` (minutes after midnight) `days` days after today: the first time
/// the clocks show it, if they do twice, and as long after the jump if they jump over it.
pub fn atLocal(zone: *Zone, now: i64, days: i64, minute: i64) i64 {
    const there = (zone.day(now) + days) * day_ms + minute * 60_000;
    const before = zone.at(there - day_ms);
    const after = zone.at(there + day_ms);
    if (zone.at(there - before) != before and zone.at(there - after) == after) return there - after;
    return there - before;
}

pub const Section = enum(u8) { today = 0, upcoming = 1, completed = 2 };

pub fn sectionOf(zone: *Zone, done: bool, due: i64, now: i64) Section {
    if (done) return .completed;
    if (due == 0 or zone.day(due) <= zone.day(now)) return .today;
    return .upcoming;
}

pub const DueKind = enum { anytime, overdue, soon, today, later };

pub const Due = struct { text: []const u8, kind: DueKind };

/// The due pill's words: "Anytime", "Overdue", "In 15m", "18:30", "Tomorrow 09:00", "Fri 09:00",
/// "12 Dec".
pub fn dueLabel(buf: []u8, zone: *Zone, due: i64, now: i64) Due {
    if (due == 0) return .{ .text = "Anytime", .kind = .anytime };
    if (due <= now) return .{ .text = "Overdue", .kind = .overdue };
    const left = due - now;
    if (left < 60 * 60_000) {
        const mins = @divFloor(left + 59_999, 60_000);
        return .{ .text = std.fmt.bufPrint(buf, "In {d}m", .{mins}) catch "Soon", .kind = .soon };
    }
    const minute_of_day = zone.minuteOfDay(due);
    const hh: u32 = @intCast(@divFloor(minute_of_day, 60));
    const mm: u32 = @intCast(@mod(minute_of_day, 60));
    const day = zone.day(due);
    const days = day - zone.day(now);
    if (days <= 0) return .{ .text = std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ hh, mm }) catch "", .kind = .today };
    if (days == 1) return .{ .text = std.fmt.bufPrint(buf, "Tomorrow {d:0>2}:{d:0>2}", .{ hh, mm }) catch "", .kind = .later };
    if (days < 7) {
        const names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
        // 1970-01-01 was a Thursday.
        const wd: usize = @intCast(@mod(day + 4, 7));
        return .{ .text = std.fmt.bufPrint(buf, "{s} {d:0>2}:{d:0>2}", .{ names[wd], hh, mm }) catch "", .kind = .later };
    }
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const yd = (std.time.epoch.EpochDay{ .day = @intCast(@max(day, 0)) }).calculateYearDay();
    const md = yd.calculateMonthDay();
    return .{ .text = std.fmt.bufPrint(buf, "{d} {s}", .{ @as(u32, md.day_index) + 1, months[md.month.numeric() - 1] }) catch "", .kind = .later };
}

// ---------------------------------------------------------------------------------------------
// Typing into the Quick-Add field from Android key events (the soft keyboard sends them to a
// NativeActivity). Codes from <android/keycodes.h>.

pub const key = struct {
    pub const num_0 = 7;
    pub const num_9 = 16;
    pub const a = 29;
    pub const z = 54;
    pub const comma = 55;
    pub const period = 56;
    pub const space = 62;
    pub const enter = 66;
    pub const del = 67;
    pub const minus = 69;
    pub const equals = 70;
    pub const semicolon = 74;
    pub const apostrophe = 75;
    pub const slash = 76;
    pub const at = 77;
    pub const plus = 81;
    pub const escape = 111;
    pub const forward_del = 112;
};

/// The character a key types, or null for keys that don't type.
pub fn keyChar(code: i32, shift: bool) ?u8 {
    if (code >= key.a and code <= key.z) {
        const ch: u8 = @intCast('a' + (code - key.a));
        return if (shift) std.ascii.toUpper(ch) else ch;
    }
    if (code >= key.num_0 and code <= key.num_9) {
        const d: usize = @intCast(code - key.num_0);
        return if (shift) ")!@#$%^&*("[d] else @intCast('0' + d);
    }
    return switch (code) {
        key.space => ' ',
        key.comma => if (shift) '<' else ',',
        key.period => if (shift) '>' else '.',
        key.minus => if (shift) '_' else '-',
        key.equals => if (shift) '+' else '=',
        key.semicolon => if (shift) ':' else ';',
        key.apostrophe => if (shift) '"' else '\'',
        key.slash => if (shift) '?' else '/',
        key.at => '@',
        key.plus => '+',
        else => null,
    };
}

/// Appends `ch` to the field, capitalising the first letter (as a keyboard's sentence case
/// would); false when it doesn't fit.
pub fn typeInto(buf: []u8, len: *usize, ch: u8) bool {
    if (len.* >= buf.len) return false;
    if (ch == ' ' and len.* == 0) return true;
    buf[len.*] = if (len.* == 0) std.ascii.toUpper(ch) else ch;
    len.* += 1;
    return true;
}

/// Deletes the last UTF-8 character.
pub fn backspace(buf: []const u8, len: *usize) void {
    if (len.* == 0) return;
    var n = len.* - 1;
    while (n > 0 and (buf[n] & 0xC0) == 0x80) n -= 1;
    len.* = n;
}

const testing = std.testing;

test "edge scroll speed ramps quadratically toward each edge" {
    const top: f32 = 100;
    const bottom: f32 = 1100;
    try testing.expectEqual(@as(f32, 0), edgeScrollSpeed(600, top, bottom, 64, 1000));
    try testing.expectApproxEqAbs(@as(f32, -1000), edgeScrollSpeed(100, top, bottom, 64, 1000), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -1000), edgeScrollSpeed(40, top, bottom, 64, 1000), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -250), edgeScrollSpeed(132, top, bottom, 64, 1000), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 250), edgeScrollSpeed(1068, top, bottom, 64, 1000), 1e-3);
    try testing.expect(edgeScrollSpeed(1090, top, bottom, 64, 1000) > edgeScrollSpeed(1080, top, bottom, 64, 1000));
}

test "the menu goes below the row, else above, and is never clipped" {
    const below = placeMenu(200, 260, 300, 8, 50, 1000);
    try testing.expect(below.below);
    try testing.expectEqual(@as(f32, 268), below.y);
    const above = placeMenu(800, 860, 300, 8, 50, 1000);
    try testing.expect(!above.below);
    try testing.expectEqual(@as(f32, 492), above.y);
    const squeezed = placeMenu(400, 460, 700, 8, 50, 1000);
    try testing.expect(squeezed.y >= 50 and squeezed.y + 700 <= 1000);
}

/// Zones for the tests.
const zones = struct {
    fn utc(_: i64) i64 {
        return 0;
    }
    fn india(_: i64) i64 {
        return (5 * 60 + 30) * 60_000;
    }
    /// Berlin in 2027: an hour more from 28 March to 31 October, both at 01:00 UTC.
    const spring: i64 = 1_806_195_600_000;
    const autumn: i64 = 1_824_944_400_000;
    fn berlin(wall: i64) i64 {
        return if (wall >= spring and wall < autumn) 2 * hour else hour;
    }
    const hour: i64 = 3_600_000;
};

test "due labels" {
    var buf: [32]u8 = undefined;
    var utc: Zone = .{ .ask = zones.utc };
    // 2026-12-10 12:00 UTC, a Thursday.
    const now: i64 = 1_796_904_000_000;
    try testing.expectEqualStrings("Anytime", dueLabel(&buf, &utc, 0, now).text);
    try testing.expectEqualStrings("Overdue", dueLabel(&buf, &utc, now - 1, now).text);
    try testing.expectEqualStrings("In 15m", dueLabel(&buf, &utc, now + 15 * 60_000, now).text);
    try testing.expectEqualStrings("In 1m", dueLabel(&buf, &utc, now + 1_000, now).text);
    try testing.expectEqualStrings("18:30", dueLabel(&buf, &utc, now + 6 * 3_600_000 + 30 * 60_000, now).text);
    try testing.expectEqualStrings("Tomorrow 09:00", dueLabel(&buf, &utc, atLocal(&utc, now, 1, 9 * 60), now).text);
    try testing.expectEqualStrings("Sat 09:00", dueLabel(&buf, &utc, atLocal(&utc, now, 2, 9 * 60), now).text);
    try testing.expectEqualStrings("25 Dec", dueLabel(&buf, &utc, atLocal(&utc, now, 15, 9 * 60), now).text);
    // A zone east of UTC moves the day boundary.
    var ist: Zone = .{ .ask = zones.india };
    try testing.expectEqualStrings("Tomorrow 09:00", dueLabel(&buf, &ist, atLocal(&ist, now, 1, 9 * 60), now).text);
}

test "sections follow the local day" {
    var utc: Zone = .{ .ask = zones.utc };
    const now: i64 = 1_796_904_000_000;
    try testing.expectEqual(Section.today, sectionOf(&utc, false, 0, now));
    try testing.expectEqual(Section.today, sectionOf(&utc, false, now - day_ms, now));
    try testing.expectEqual(Section.today, sectionOf(&utc, false, now + 3_600_000, now));
    try testing.expectEqual(Section.upcoming, sectionOf(&utc, false, now + day_ms, now));
    try testing.expectEqual(Section.completed, sectionOf(&utc, true, now + day_ms, now));
}

test "a reminder set before the clocks change comes at the time it says" {
    const hour = zones.hour;
    var buf: [32]u8 = undefined;
    // The evening before each change, at 20:00: tomorrow at 9 is 12 hours away in spring, 14 in autumn.
    for ([_]i64{ zones.spring - 6 * hour, zones.autumn - 7 * hour }, [_]i64{ 12, 14 }) |now, hours| {
        var z: Zone = .{ .ask = zones.berlin };
        try testing.expectEqual(20 * 60, z.minuteOfDay(now));
        const due = atLocal(&z, now, 1, 9 * 60);
        try testing.expectEqual(hours * hour, due - now);
        try testing.expectEqualStrings("Tomorrow 09:00", dueLabel(&buf, &z, due, now).text);
        // The last minutes of tomorrow and the first of the day after stay on their days.
        const late = atLocal(&z, now, 1, 23 * 60 + 45);
        try testing.expectEqualStrings("Tomorrow 23:45", dueLabel(&buf, &z, late, now).text);
        try testing.expectEqual(Section.today, sectionOf(&z, false, late, late - hour));
        const early = atLocal(&z, now, 2, 15);
        try testing.expectEqual(30 * 60_000, early - late);
        try testing.expectEqual(Section.upcoming, sectionOf(&z, false, early, late));
    }
    // 02:30 doesn't exist on 28 March: 03:30. It comes twice on 31 October: the first.
    var z: Zone = .{ .ask = zones.berlin };
    try testing.expectEqual(zones.spring + hour / 2, atLocal(&z, zones.spring - 6 * hour, 1, 150));
    try testing.expectEqual(zones.autumn - hour / 2, atLocal(&z, zones.autumn - 7 * hour, 1, 150));
}

test "the zone is asked anew each minute, and only then" {
    const S = struct {
        var asked: usize = 0;
        fn ask(_: i64) i64 {
            asked += 1;
            return 0;
        }
    };
    var z: Zone = .{ .ask = S.ask };
    const now: i64 = 1_796_904_000_000;
    z.tick(now);
    for (0..100) |i| {
        z.tick(now + @as(i64, @intCast(i)));
        _ = z.at(now + zones.hour);
    }
    try testing.expectEqual(@as(usize, 1), S.asked);
    z.tick(now + 60_000);
    _ = z.at(now + zones.hour);
    try testing.expectEqual(@as(usize, 2), S.asked);
}

test "keys type characters, sentence case, backspace by character" {
    try testing.expectEqual(@as(?u8, 'q'), keyChar(key.a + 16, false));
    try testing.expectEqual(@as(?u8, 'Q'), keyChar(key.a + 16, true));
    try testing.expectEqual(@as(?u8, '!'), keyChar(key.num_0 + 1, true));
    try testing.expectEqual(@as(?u8, '7'), keyChar(key.num_0 + 7, false));
    try testing.expectEqual(@as(?u8, '?'), keyChar(key.slash, true));
    try testing.expectEqual(@as(?u8, null), keyChar(key.enter, false));
    var buf: [8]u8 = undefined;
    var len: usize = 0;
    for ("  walk") |ch| _ = typeInto(&buf, &len, ch);
    try testing.expectEqualStrings("Walk", buf[0..len]);
    for ("ing!") |ch| _ = typeInto(&buf, &len, ch);
    try testing.expect(!typeInto(&buf, &len, 'x'));
    backspace(&buf, &len);
    try testing.expectEqualStrings("Walking", buf[0..len]);
}

//! Mirroring a JPEG without touching its pixels: the EXIF orientation tag says how a viewer
//! must turn (and flip) the picture, so changing it flips the photo losslessly and at once.

const std = @import("std");

/// The orientation (TIFF tag 274) of a picture shown as `o` shows it, then flipped left to
/// right. 0 (which some cameras write) means as stored, like 1.
pub fn mirrored(o: u16) u16 {
    return switch (o) {
        2 => 1,
        3 => 4,
        4 => 3,
        5 => 6,
        6 => 5,
        7 => 8,
        8 => 7,
        else => 2,
    };
}

/// Flips `jpeg` left to right in place, through the orientation tag in its EXIF. False, and
/// `jpeg` as it was, if it has no such tag to change.
pub fn mirror(jpeg: []u8) bool {
    const at = orientationAt(jpeg) orelse return false;
    const big = at.big;
    const old = std.mem.readInt(u16, jpeg[at.offset..][0..2], if (big) .big else .little);
    std.mem.writeInt(u16, jpeg[at.offset..][0..2], mirrored(old), if (big) .big else .little);
    return true;
}

/// Where the orientation's value is in `jpeg`, and the byte order it's written in.
fn orientationAt(jpeg: []const u8) ?struct { offset: usize, big: bool } {
    if (jpeg.len < 4 or jpeg[0] != 0xFF or jpeg[1] != 0xD8) return null;
    var i: usize = 2;
    while (i + 4 <= jpeg.len) {
        if (jpeg[i] != 0xFF) return null;
        const marker = jpeg[i + 1];
        // Padding before a marker.
        if (marker == 0xFF) {
            i += 1;
            continue;
        }
        // The picture itself begins: no EXIF before it.
        if (marker == 0xDA or marker == 0xD9) return null;
        const len = std.mem.readInt(u16, jpeg[i + 2 ..][0..2], .big);
        if (len < 2 or i + 2 + len > jpeg.len) return null;
        const body = jpeg[i + 4 .. i + 2 + len];
        if (marker == 0xE1 and std.mem.startsWith(u8, body, "Exif\x00\x00")) {
            const tiff = body[6..];
            const start = i + 4 + 6;
            const at = tagIn(tiff, 274) orelse return null;
            return .{ .offset = start + at.offset, .big = at.big };
        }
        i += 2 + len;
    }
    return null;
}

/// A one-value SHORT tag in a TIFF's first directory: where its value is, from the TIFF's start.
fn tagIn(tiff: []const u8, tag: u16) ?struct { offset: usize, big: bool } {
    if (tiff.len < 8) return null;
    const big = if (std.mem.eql(u8, tiff[0..2], "MM")) true else if (std.mem.eql(u8, tiff[0..2], "II")) false else return null;
    const order: std.builtin.Endian = if (big) .big else .little;
    if (std.mem.readInt(u16, tiff[2..4], order) != 42) return null;
    const ifd = std.mem.readInt(u32, tiff[4..8], order);
    if (ifd > tiff.len or tiff.len - ifd < 2) return null;
    const count = std.mem.readInt(u16, tiff[ifd..][0..2], order);
    for (0..count) |k| {
        const e = ifd + 2 + 12 * k;
        if (e + 12 > tiff.len) return null;
        if (std.mem.readInt(u16, tiff[e..][0..2], order) != tag) continue;
        const kind = std.mem.readInt(u16, tiff[e + 2 ..][0..2], order);
        const n = std.mem.readInt(u32, tiff[e + 4 ..][0..4], order);
        // SHORT, one of them: the value sits in the entry itself.
        if (kind != 3 or n != 1) return null;
        return .{ .offset = e + 8, .big = big };
    }
    return null;
}

const testing = std.testing;

/// A JPEG's start with an APP0, then EXIF holding a few tags, orientation `o` among them
/// (none if null), then the start of the picture.
fn sample(buf: []u8, big: bool, o: ?u16) []u8 {
    const order: std.builtin.Endian = if (big) .big else .little;
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("\xFF\xD8") catch unreachable;
    w.writeAll("\xFF\xE0\x00\x06JFIF") catch unreachable;
    var tiff: [128]u8 = undefined;
    var t: std.Io.Writer = .fixed(&tiff);
    t.writeAll(if (big) "MM" else "II") catch unreachable;
    t.writeInt(u16, 42, order) catch unreachable;
    t.writeInt(u32, 8, order) catch unreachable;
    const tags = [_][2]u16{ .{ 271, 3 }, .{ 274, 3 }, .{ 305, 3 } };
    t.writeInt(u16, if (o == null) 2 else 3, order) catch unreachable;
    for (tags) |tag| {
        if (tag[0] == 274 and o == null) continue;
        t.writeInt(u16, tag[0], order) catch unreachable;
        t.writeInt(u16, tag[1], order) catch unreachable;
        t.writeInt(u32, 1, order) catch unreachable;
        t.writeInt(u16, if (tag[0] == 274) o.? else 0x7777, order) catch unreachable;
        t.writeInt(u16, 0, order) catch unreachable;
    }
    t.writeInt(u32, 0, order) catch unreachable;
    const body = t.buffered();
    w.writeAll("\xFF\xE1") catch unreachable;
    w.writeInt(u16, @intCast(2 + 6 + body.len), .big) catch unreachable;
    w.writeAll("Exif\x00\x00") catch unreachable;
    w.writeAll(body) catch unreachable;
    w.writeAll("\xFF\xDA\x00\x02\x12\x34\xFF\xD9") catch unreachable;
    return w.buffered();
}

test "mirroring a photo flips its orientation, whichever way it was turned" {
    for ([_]bool{ false, true }) |big| {
        for ([_][2]u16{ .{ 0, 2 }, .{ 1, 2 }, .{ 3, 4 }, .{ 6, 5 }, .{ 8, 7 }, .{ 2, 1 } }) |pair| {
            var buf: [256]u8 = undefined;
            const jpeg = sample(&buf, big, pair[0]);
            const before = try testing.allocator.dupe(u8, jpeg);
            defer testing.allocator.free(before);
            try testing.expect(mirror(jpeg));
            const at = orientationAt(jpeg).?;
            try testing.expectEqual(pair[1], std.mem.readInt(u16, jpeg[at.offset..][0..2], if (big) .big else .little));
            // Only those two bytes change: the neighbouring tags and the picture stay.
            var changed: usize = 0;
            for (jpeg, before) |a, b| changed += @intFromBool(a != b);
            try testing.expect(changed >= 1 and changed <= 2);
            // Twice is as it was (0 comes back as 1: both mean "as stored").
            try testing.expect(mirror(jpeg));
            const back = std.mem.readInt(u16, jpeg[at.offset..][0..2], if (big) .big else .little);
            try testing.expectEqual(if (pair[0] == 0) 1 else pair[0], back);
        }
    }
}

test "a photo without an orientation to change is left alone" {
    var buf: [256]u8 = undefined;
    const jpeg = sample(&buf, false, null);
    const before = try testing.allocator.dupe(u8, jpeg);
    defer testing.allocator.free(before);
    try testing.expect(!mirror(jpeg));
    try testing.expectEqualSlices(u8, before, jpeg);
    // Cut short anywhere, or not a JPEG at all: no tag found, nothing read past the end.
    const whole = sample(&buf, true, 6);
    for (0..whole.len) |n| _ = orientationAt(whole[0..n]);
    var junk = [_]u8{ 0x89, 'P', 'N', 'G', 0, 0 };
    try testing.expect(!mirror(&junk));
}

test "rotations and their mirror images pair up" {
    for (1..9) |o| {
        const m = mirrored(@intCast(o));
        try testing.expect(m != o);
        try testing.expectEqual(@as(u16, @intCast(o)), mirrored(m));
    }
}

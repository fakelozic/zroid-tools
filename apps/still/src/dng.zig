//! DNG: the sensor's own values, before any of the phone's processing, in Adobe's open raw
//! format (a TIFF file with the camera's colour calibration in it), so raw editors (Lightroom,
//! darktable, RawTherapee, Snapseed) can develop them. Android's DngCreator is Java-only, so
//! this writes the file itself.

const std = @import("std");

/// What a camera always is: from its characteristics, read once when it opens.
pub const Profile = struct {
    /// CFA colour at each of the 2×2 positions, row by row (0 red, 1 green, 2 blue).
    cfa: [4]u8 = .{ 1, 2, 0, 1 },
    white: u32 = 1023,
    black: [4]u32 = .{ 64, 64, 64, 64 },
    /// EXIF light sources (21 D65, 17 standard light A).
    illuminant: [2]u16 = .{ 21, 17 },
    /// Row by row; numerators over 65536-ish denominators, as the camera gives them.
    color: [2][9][2]i32 = @splat(@splat(.{ 0, 1 })),
    forward: [2][9][2]i32 = @splat(@splat(.{ 0, 1 })),
    calibration: [2][9][2]i32 = @splat(@splat(.{ 0, 1 })),
    has_forward: bool = false,
    aperture: f32 = 0,
    focal_mm: f32 = 0,
};

/// What one shot was: from its capture result.
pub const Shot = struct {
    neutral: [3][2]i32 = .{ .{ 1, 1 }, .{ 1, 1 }, .{ 1, 1 } },
    /// Per CFA position, if the camera measured it for this shot.
    black: ?[4]f32 = null,
    white: ?u32 = null,
    exposure_ns: i64 = 0,
    iso: i32 = 0,
    /// The lens shading map: gains [rows][cols][4] in Android's order (R, G even, G odd, B).
    shading: ?[]f32 = null,
    shading_size: [2]u32 = .{ 0, 0 },
    /// Noise model pairs (scale, offset) per CFA position.
    noise: ?[4][2]f64 = null,
};

pub const Image = struct {
    /// Row after row, `w` values each.
    pixels: []const u16,
    w: u32,
    h: u32,
    /// Degrees clockwise the picture must turn to stand upright.
    upright: i32,
    /// "YYYY:MM:DD HH:MM:SS".
    date: []const u8,
    make: []const u8,
    model: []const u8,
};

const Type = enum(u16) { byte = 1, ascii = 2, short = 3, long = 4, rational = 5, undefined = 7, srational = 10, double = 12 };

const Entry = struct {
    tag: u16,
    type: Type,
    count: u32,
    /// Little-endian bytes (except where a format says otherwise, as opcode lists do).
    data: []const u8,
};

const Builder = struct {
    entries: std.ArrayList(Entry) = .empty,
    arena: std.heap.ArenaAllocator,

    fn add(self: *Builder, tag: u16, t: Type, count: u32, data: []const u8) !void {
        try self.entries.append(self.arena.allocator(), .{ .tag = tag, .type = t, .count = count, .data = data });
    }

    fn bytes(self: *Builder, comptime T: type, values: []const T) ![]const u8 {
        const out = try self.arena.allocator().alloc(u8, values.len * @sizeOf(T));
        for (values, 0..) |v, i| std.mem.writeInt(@Int(.unsigned, @bitSizeOf(T)), out[i * @sizeOf(T) ..][0..@sizeOf(T)], @bitCast(v), .little);
        return out;
    }

    fn short(self: *Builder, tag: u16, values: []const u16) !void {
        try self.add(tag, .short, @intCast(values.len), try self.bytes(u16, values));
    }

    fn long(self: *Builder, tag: u16, values: []const u32) !void {
        try self.add(tag, .long, @intCast(values.len), try self.bytes(u32, values));
    }

    fn byte(self: *Builder, tag: u16, values: []const u8) !void {
        try self.add(tag, .byte, @intCast(values.len), try self.arena.allocator().dupe(u8, values));
    }

    fn ascii(self: *Builder, tag: u16, s: []const u8) !void {
        const z = try self.arena.allocator().alloc(u8, s.len + 1);
        @memcpy(z[0..s.len], s);
        z[s.len] = 0;
        try self.add(tag, .ascii, @intCast(z.len), z);
    }

    fn rational(self: *Builder, tag: u16, values: []const [2]u32) !void {
        var flat = try self.arena.allocator().alloc(u32, values.len * 2);
        for (values, 0..) |v, i| {
            flat[i * 2] = v[0];
            flat[i * 2 + 1] = v[1];
        }
        try self.add(tag, .rational, @intCast(values.len), try self.bytes(u32, flat));
    }

    fn srational(self: *Builder, tag: u16, values: []const [2]i32) !void {
        var flat = try self.arena.allocator().alloc(i32, values.len * 2);
        for (values, 0..) |v, i| {
            flat[i * 2] = v[0];
            flat[i * 2 + 1] = v[1];
        }
        try self.add(tag, .srational, @intCast(values.len), try self.bytes(i32, flat));
    }

    fn double(self: *Builder, tag: u16, values: []const f64) !void {
        try self.add(tag, .double, @intCast(values.len), try self.bytes(f64, values));
    }
};

fn ratio(v: f64, den: u32) [2]u32 {
    return .{ @intFromFloat(@max(0, @round(v * @as(f64, @floatFromInt(den))))), den };
}

/// TIFF's orientation for a picture that must turn `degrees` clockwise to stand upright.
fn orientation(degrees: i32) u16 {
    return switch (@mod(degrees, 360)) {
        90 => 6,
        180 => 3,
        270 => 8,
        else => 1,
    };
}

/// The whole file: the header and tags (returned, from `gpa`) and then `image.pixels` after
/// them, as the caller writes them out.
pub fn header(gpa: std.mem.Allocator, image: Image, profile: Profile, shot: Shot) ![]u8 {
    var b: Builder = .{ .arena = .init(gpa) };
    defer b.arena.deinit();

    try b.long(254, &.{0}); // NewSubFileType: the main image
    try b.long(256, &.{image.w});
    try b.long(257, &.{image.h});
    try b.short(258, &.{16}); // BitsPerSample
    try b.short(259, &.{1}); // Compression: none
    try b.short(262, &.{32803}); // PhotometricInterpretation: CFA
    try b.ascii(271, image.make);
    try b.ascii(272, image.model);
    try b.long(273, &.{0}); // StripOffsets: set below
    try b.short(274, &.{orientation(image.upright)});
    try b.short(277, &.{1}); // SamplesPerPixel
    try b.long(278, &.{image.h}); // RowsPerStrip
    try b.long(279, &.{image.w * image.h * 2}); // StripByteCounts
    try b.short(284, &.{1}); // PlanarConfiguration
    try b.ascii(305, "still");
    try b.ascii(306, image.date);
    try b.short(33421, &.{ 2, 2 }); // CFARepeatPatternDim
    try b.byte(33422, &profile.cfa); // CFAPattern
    if (shot.exposure_ns > 0) try b.rational(33434, &.{exposureRatio(shot.exposure_ns)});
    if (profile.aperture > 0) try b.rational(33437, &.{ratio(profile.aperture, 100)});
    if (shot.iso > 0) try b.short(34855, &.{@intCast(std.math.clamp(shot.iso, 0, 65535))});
    try b.ascii(36867, image.date); // DateTimeOriginal
    if (profile.focal_mm > 0) try b.rational(37386, &.{ratio(profile.focal_mm, 100)});
    try b.byte(50706, &.{ 1, 4, 0, 0 }); // DNGVersion
    try b.byte(50707, &.{ 1, 3, 0, 0 }); // DNGBackwardVersion
    var model_buf: [128]u8 = undefined;
    try b.ascii(50708, std.fmt.bufPrint(&model_buf, "{s} {s}", .{ image.make, image.model }) catch image.model); // UniqueCameraModel
    try b.byte(50710, &.{ 0, 1, 2 }); // CFAPlaneColor
    try b.short(50711, &.{1}); // CFALayout: rectangular
    try b.short(50713, &.{ 2, 2 }); // BlackLevelRepeatDim
    if (shot.black) |bl| {
        var r: [4][2]u32 = undefined;
        for (bl, 0..) |v, i| r[i] = ratio(v, 100);
        try b.rational(50714, &r);
    } else {
        try b.long(50714, &profile.black);
    }
    try b.long(50717, &.{shot.white orelse profile.white});
    try b.rational(50718, &.{ .{ 1, 1 }, .{ 1, 1 } }); // DefaultScale
    try b.srational(50721, &profile.color[0]); // ColorMatrix1
    try b.srational(50722, &profile.color[1]); // ColorMatrix2
    try b.srational(50723, &profile.calibration[0]); // CameraCalibration1
    try b.srational(50724, &profile.calibration[1]); // CameraCalibration2
    var neutral: [3][2]u32 = undefined;
    for (shot.neutral, 0..) |n, i| neutral[i] = .{ @intCast(@max(n[0], 0)), @intCast(@max(n[1], 1)) };
    try b.rational(50728, &neutral); // AsShotNeutral
    try b.short(50778, &.{profile.illuminant[0]}); // CalibrationIlluminant1
    try b.short(50779, &.{profile.illuminant[1]}); // CalibrationIlluminant2
    if (shot.shading) |map| try b.add(51009, .undefined, 0, try gainMaps(b.arena.allocator(), map, shot.shading_size, profile.cfa, image.w, image.h)); // OpcodeList2
    if (profile.has_forward) {
        try b.srational(50964, &profile.forward[0]); // ForwardMatrix1
        try b.srational(50965, &profile.forward[1]); // ForwardMatrix2
    }
    if (shot.noise) |noise| {
        // One (scale, offset) pair per colour, red, green, blue, from the CFA positions.
        var pairs: [6]f64 = undefined;
        for (0..3) |colour| {
            const at = std.mem.indexOfScalar(u8, &profile.cfa, @intCast(colour)) orelse 0;
            pairs[colour * 2] = noise[at][0];
            pairs[colour * 2 + 1] = noise[at][1];
        }
        try b.double(51041, &pairs); // NoiseProfile
    }

    // Opcode lists' counts are their byte length.
    for (b.entries.items) |*e| if (e.type == .undefined) {
        e.count = @intCast(e.data.len);
    };
    std.mem.sort(Entry, b.entries.items, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return x.tag < y.tag;
        }
    }.lt);

    // Layout: header, the one IFD, the values too big for it, then the pixels.
    const n: u32 = @intCast(b.entries.items.len);
    const ifd_end: u32 = 8 + 2 + n * 12 + 4;
    var extra: u32 = 0;
    for (b.entries.items) |e| if (e.data.len > 4) {
        extra += @intCast(std.mem.alignForward(usize, e.data.len, 2));
    };
    const pixels_at: u32 = @intCast(std.mem.alignForward(u32, ifd_end + extra, 16));
    for (b.entries.items) |*e| if (e.tag == 273) {
        e.data = try b.bytes(u32, &.{pixels_at});
    };

    var out = try gpa.alloc(u8, pixels_at);
    @memset(out, 0);
    @memcpy(out[0..4], "II*\x00");
    std.mem.writeInt(u32, out[4..8], 8, .little);
    std.mem.writeInt(u16, out[8..10], @intCast(n), .little);
    var at: u32 = ifd_end;
    for (b.entries.items, 0..) |e, i| {
        const p = out[10 + i * 12 ..][0..12];
        std.mem.writeInt(u16, p[0..2], e.tag, .little);
        std.mem.writeInt(u16, p[2..4], @intFromEnum(e.type), .little);
        std.mem.writeInt(u32, p[4..8], e.count, .little);
        if (e.data.len <= 4) {
            @memcpy(p[8..][0..e.data.len], e.data);
        } else {
            std.mem.writeInt(u32, p[8..12], at, .little);
            @memcpy(out[at..][0..e.data.len], e.data);
            at += @intCast(std.mem.alignForward(usize, e.data.len, 2));
        }
    }
    std.mem.writeInt(u32, out[10 + n * 12 ..][0..4], 0, .little); // no next IFD
    return out;
}

fn exposureRatio(ns: i64) [2]u32 {
    // Microseconds over a million keeps both parts in range up to an hour.
    return .{ @intCast(@divTrunc(ns, 1000)), 1_000_000 };
}

/// The lens shading map as four DNG GainMap opcodes, one per CFA position, so raw editors
/// even out the corners the lens leaves darker (big-endian, as opcode lists always are).
fn gainMaps(a: std.mem.Allocator, map: []const f32, size: [2]u32, cfa: [4]u8, w: u32, h: u32) ![]const u8 {
    const cols = size[0];
    const rows = size[1];
    var out: std.ArrayList(u8) = .empty;
    const wr = struct {
        fn u(list: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u32) !void {
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, v, .big);
            try list.appendSlice(alloc, &buf);
        }
        fn d(list: *std.ArrayList(u8), alloc: std.mem.Allocator, v: f64) !void {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @bitCast(v), .big);
            try list.appendSlice(alloc, &buf);
        }
        fn f(list: *std.ArrayList(u8), alloc: std.mem.Allocator, v: f32) !void {
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, @bitCast(v), .big);
            try list.appendSlice(alloc, &buf);
        }
    };
    try wr.u(&out, a, 4);
    // Android's map channels: R, G on even rows, G on odd rows, B.
    for (0..4) |pos| {
        const row = pos / 2;
        const channel: usize = switch (cfa[pos]) {
            0 => 0,
            2 => 3,
            else => if (row == 0) 1 else 2,
        };
        try wr.u(&out, a, 9); // GainMap
        try wr.u(&out, a, 0x01030000);
        try wr.u(&out, a, 1); // optional: skipping it is fine
        try wr.u(&out, a, 76 + rows * cols * 4);
        try wr.u(&out, a, @intCast(row)); // top
        try wr.u(&out, a, @intCast(pos % 2)); // left
        try wr.u(&out, a, h);
        try wr.u(&out, a, w);
        try wr.u(&out, a, 0); // plane
        try wr.u(&out, a, 1); // planes
        try wr.u(&out, a, 2); // row pitch
        try wr.u(&out, a, 2); // column pitch
        try wr.u(&out, a, rows);
        try wr.u(&out, a, cols);
        try wr.d(&out, a, 1.0 / @as(f64, @floatFromInt(@max(rows, 2) - 1)));
        try wr.d(&out, a, 1.0 / @as(f64, @floatFromInt(@max(cols, 2) - 1)));
        try wr.d(&out, a, 0);
        try wr.d(&out, a, 0);
        try wr.u(&out, a, 1); // map planes
        for (0..rows) |y| for (0..cols) |x| try wr.f(&out, a, map[(y * cols + x) * 4 + channel]);
    }
    return out.items;
}

test "a small DNG has a sorted, well-formed IFD" {
    const gpa = std.testing.allocator;
    const px: [16]u16 = @splat(0);
    const head = try header(gpa, .{ .pixels = &px, .w = 4, .h = 4, .upright = 90, .date = "2026:12:06 10:00:00", .make = "Make", .model = "Model" }, .{}, .{});
    defer gpa.free(head);
    try std.testing.expectEqualSlices(u8, "II*\x00", head[0..4]);
    const n = std.mem.readInt(u16, head[8..10], .little);
    var last: u16 = 0;
    for (0..n) |i| {
        const tag = std.mem.readInt(u16, head[10 + i * 12 ..][0..2], .little);
        try std.testing.expect(tag > last);
        last = tag;
        if (tag == 273) try std.testing.expectEqual(@as(u32, @intCast(head.len)), std.mem.readInt(u32, head[10 + i * 12 + 8 ..][0..4], .little));
        if (tag == 274) try std.testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, head[10 + i * 12 + 8 ..][0..2], .little));
    }
}

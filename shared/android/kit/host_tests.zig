//! The kit's parts that need no Android, tested on this PC (`zig build test-kit`).
test {
    _ = @import("pen.zig");
    _ = @import("text.zig");
    _ = @import("motion.zig");
    _ = @import("color.zig");
    _ = @import("raster.zig");
}

const std = @import("std");
const Font = @import("font.zig").Font;

test "Inter has × − · … – (its Latin subset has no ÷ or ±: draw those as icons)" {
    for ([_][]const u8{
        @embedFile("fonts/Inter-Regular.ttf"),
        @embedFile("fonts/Inter-Medium.ttf"),
        @embedFile("fonts/InterDisplay-Light.ttf"),
    }) |data| {
        const f = try Font.init(data);
        for ([_]u21{ 0xD7, 0x2212, 0xB7, 0x2026, 0x2013 }) |ch| try std.testing.expect(f.glyphIndex(ch) != 0);
        for ([_]u21{ 0xF7, 0xB1 }) |ch| try std.testing.expect(f.glyphIndex(ch) == 0);
    }
}

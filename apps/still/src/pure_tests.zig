//! still's tests that run on this PC (`zig build test-still`): the parts that need no Android.

test {
    _ = @import("dng.zig");
    _ = @import("layout.zig");
    _ = @import("low_light.zig");
    _ = @import("shutter.zig");
    _ = @import("text_bake.zig");
}

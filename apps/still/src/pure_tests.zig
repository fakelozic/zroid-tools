//! still's tests that run on this PC (`zig build test-still`): the parts that need no Android.

test {
    _ = @import("dng.zig");
    _ = @import("exif.zig");
    _ = @import("flip.zig");
    _ = @import("layout.zig");
    _ = @import("light.zig");
    _ = @import("low_light.zig");
    _ = @import("shutter.zig");
    _ = @import("tap_focus.zig");
    _ = @import("text_bake.zig");
    _ = @import("work_queue.zig");
}

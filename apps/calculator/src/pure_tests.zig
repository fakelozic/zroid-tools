//! The calculator's parts that run on this PC (`zig build test-calculator`).
test {
    _ = @import("calc.zig");
    _ = @import("theme.zig");
}

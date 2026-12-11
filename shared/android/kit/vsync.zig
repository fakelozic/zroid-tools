//! The time each frame's animations should show. Android says not to advance animation clocks
//! with a frame callback's vsync time, but with the frame timeline's "expected presentation
//! time": when the frame should actually reach the screen (choreographer.h, API 33,
//! `AChoreographerFrameCallbackData_getFrameTimelineExpectedPresentationTimeNanos`).
//!
//! Tempo (apps/tempo) used to show each frame at "vsync + refresh period", with the period learned as a
//! running average of the gaps between frames. One missed frame pulled that average from 8.33 to
//! ~9.4 ms, so the following frames' animations ran up to 1 ms off the screen's timing and took a
//! dozen frames to settle: on a phone, a 3.6 ms worst case and 121 uneven steps in 16 flings.
//!
//! On Android 13 (API 33) and later: frame callbacks through `AChoreographer_postVsyncCallback`
//! and the expected presentation time of the frame timeline Android prefers. The apps support
//! Android 12 (API 31), so those functions are looked up at run time from libandroid.so. Before
//! 13: `AChoreographer_postFrameCallback64` and vsync + the display's exact refresh period, from
//! `AChoreographer_registerRefreshRateCallback` (API 30), not learned from the gaps.

const std = @import("std");
const c = @import("c");

pub const Data = opaque {};
pub const Callback = *const fn (?*const Data, ?*anyopaque) callconv(.c) void;

pub const Timelines = struct {
    post: *const fn (*c.AChoreographer, Callback, ?*anyopaque) callconv(.c) void,
    frame_time: *const fn (?*const Data) callconv(.c) i64,
    preferred: *const fn (?*const Data) callconv(.c) usize,
    expected: *const fn (?*const Data, usize) callconv(.c) i64,

    /// The API 33 functions, or null before Android 13.
    pub fn load() ?Timelines {
        const lib = std.c.dlopen("libandroid.so", .{ .NOW = true }) orelse return null;
        return .{
            .post = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographer_postVsyncCallback") orelse return null)),
            .frame_time = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographerFrameCallbackData_getFrameTimeNanos") orelse return null)),
            .preferred = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographerFrameCallbackData_getPreferredFrameTimelineIndex") orelse return null)),
            .expected = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographerFrameCallbackData_getFrameTimelineExpectedPresentationTimeNanos") orelse return null)),
        };
    }

    /// A frame callback's vsync, and when the frame Android prefers is expected on screen.
    pub fn times(t: Timelines, data: ?*const Data) struct { vsync: u64, present: u64 } {
        const vsync: u64 = @intCast(@max(t.frame_time(data), 0));
        const present: u64 = @intCast(@max(t.expected(data, t.preferred(data)), 0));
        return .{ .vsync = vsync, .present = @max(present, vsync) };
    }
};

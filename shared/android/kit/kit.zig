//! The kit: what zroid-tools' apps share to run as a NativeActivity drawn from Zig. Tempo's
//! engine (apps/tempo/src), lifted out so a new app is its own screens and nothing else:
//! the glue between Android's threads and the app's, a one-pass GPU renderer, text and icons
//! baked into one atlas, springs, haptics on their own thread, performance hints.
//!
//! An app's main.zig:
//!   const kit = @import("kit");
//!   pub const std_options = kit.std_options;
//!   pub const panic = kit.panic;
//!   export fn ANativeActivity_onCreate(a: [*c]kit.c.ANativeActivity, _: ?*anyopaque, _: usize) void {
//!       kit.glue.onCreate(App, a);
//!   }
//! (glue.zig lists what `App` declares.)

const std = @import("std");
pub const c = @import("c");
pub const log = @import("log.zig");
pub const glue = @import("glue.zig");
pub const gpu = @import("gpu.zig");
pub const text = @import("text.zig");
pub const color = @import("color.zig");
pub const motion = @import("motion.zig");
pub const jni = @import("jni.zig");
pub const sync = @import("sync.zig");
pub const material = @import("material.zig");

pub const Kit = glue.Kit;
pub const Touch = glue.Touch;
pub const Batch = gpu.Batch;
pub const Color = color.Color;
pub const Text = text.Text;
pub const Pen = @import("pen.zig").Pen;
pub const Haptic = jni.Haptic;
pub const hex = color.hex;
pub const budget_ns = glue.budget_ns;

/// Inter (SIL OFL, fonts/LICENSE-Inter.txt), subset to Latin. Only the faces an app names are
/// built into it.
pub const fonts = struct {
    pub const regular = @embedFile("fonts/Inter-Regular.ttf");
    pub const medium = @embedFile("fonts/Inter-Medium.ttf");
    pub const semibold = @embedFile("fonts/Inter-SemiBold.ttf");
    pub const display_light = @embedFile("fonts/InterDisplay-Light.ttf");
};

pub const std_options: std.Options = .{ .logFn = log.stdLog };
pub const panic = std.debug.FullPanic(log.panic);

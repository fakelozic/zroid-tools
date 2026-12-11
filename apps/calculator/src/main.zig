//! Calculator: a calculator for every day, drawn on the GPU from Zig on the shared kit.

const kit = @import("kit");
const App = @import("app.zig").App;

pub const std_options = kit.std_options;
pub const panic = kit.panic;

export fn ANativeActivity_onCreate(activity: [*c]kit.c.ANativeActivity, saved: ?*anyopaque, saved_size: usize) void {
    _ = saved;
    _ = saved_size;
    kit.glue.onCreate(App, activity);
}

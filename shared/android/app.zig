//! One app's part of the repo build, for apps on the kit (shared/android/kit): lib<name>.so for
//! 64-bit ARM Android, which shared/android/apk.sh wraps in an APK, and its tests on this PC.

const std = @import("std");
const Ndk = @import("ndk.zig").Ndk;

pub const Options = struct {
    /// The app's directory name under apps/, its library's name and its log tag.
    name: []const u8,
    /// NDK libraries beyond the kit's own.
    libs: []const []const u8 = &.{},
};

const kit_libs = [_][]const u8{ "android", "nativewindow", "log", "EGL", "GLESv3" };

pub fn add(b: *std.Build, ndk: *const Ndk, optimize: std.builtin.OptimizeMode, tests: *std.Build.Step, o: Options) *std.Build.Step.Compile {
    const dir = b.fmt("apps/{s}/", .{o.name});
    const c = ndk.translateC(b.path("shared/android/kit/c.h"));
    const options = b.addOptions();
    options.addOption([]const u8, "name", o.name);
    const kit = b.createModule(.{
        .root_source_file = b.path("shared/android/kit/kit.zig"),
        .target = ndk.target,
        .optimize = optimize,
        .link_libc = true,
    });
    kit.addImport("c", c);
    kit.addImport("kit_options", options.createModule());
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("{s}src/main.zig", .{dir})),
        .target = ndk.target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
    });
    module.addImport("c", c);
    module.addImport("kit", kit);
    var libs: std.ArrayList([]const u8) = .empty;
    libs.appendSlice(b.allocator, &kit_libs) catch @panic("OOM");
    libs.appendSlice(b.allocator, o.libs) catch @panic("OOM");
    const lib = ndk.nativeLibrary(o.name, module, libs.items);

    // The pure parts (maths, parsing, layout) run on this PC: src/pure_tests.zig imports them.
    const run = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path(b.fmt("{s}src/pure_tests.zig", .{dir})),
        .target = b.graph.host,
        .optimize = optimize,
    }) }));
    b.step(b.fmt("test-{s}", .{o.name}), b.fmt("Run {s}'s host-side tests", .{o.name})).dependOn(&run.step);
    tests.dependOn(&run.step);
    return lib;
}

/// The kit's own tests on this PC (the parts that need no Android).
pub fn kitTests(b: *std.Build, optimize: std.builtin.OptimizeMode, tests: *std.Build.Step) void {
    const options = b.addOptions();
    options.addOption([]const u8, "name", "kit");
    const mod = b.createModule(.{
        .root_source_file = b.path("shared/android/kit/host_tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const run = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
    b.step("test-kit", "Run the shared kit's host-side tests").dependOn(&run.step);
    tests.dependOn(&run.step);
}

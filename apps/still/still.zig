//! still's part of the repo build (the root build.zig calls `add`): lib/libstill.so for 64-bit ARM
//! Android, which shared/android/apk.sh wraps in an APK, and the tests that run on this PC.
//! The camera, EGL drawing and Android glue are still's own; its text and thread handoff come
//! from zui (github.com/fakelozic/zui), the library zroid-tools' apps are moving onto.

const std = @import("std");
const Ndk = @import("../../shared/android/ndk.zig").Ndk;

const dir = "apps/still/";

/// The NDK libraries still links: the activity, log, window, EGL and GLES, the camera, the image
/// reader, and bitmaps for the gallery.
const libs = [_][]const u8{ "android", "log", "EGL", "GLESv3", "camera2ndk", "mediandk", "nativewindow", "jnigraphics" };

/// Adds libstill.so to the install step and still's host tests to `tests`.
pub fn add(b: *std.Build, ndk: *const Ndk, optimize: std.builtin.OptimizeMode, tests: *std.Build.Step) *std.Build.Step.Compile {
    const zui = b.dependency("zui", .{ .target = ndk.target, .optimize = optimize }).module("zui");
    const module = b.createModule(.{
        .root_source_file = b.path(dir ++ "src/main.zig"),
        .target = ndk.target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
    });
    // Share the kit's window insets query without pulling in its renderer.
    const c = ndk.translateC(b.path(dir ++ "src/c.h"));
    const kit_jni = b.createModule(.{
        .root_source_file = b.path("shared/android/kit/jni.zig"),
        .target = ndk.target,
        .optimize = optimize,
    });
    kit_jni.addImport("c", c);
    const options = b.addOptions();
    options.addOption([]const u8, "name", "still");
    kit_jni.addImport("kit_options", options.createModule());
    module.addImport("kit_jni", kit_jni);
    module.addImport("c", c);
    module.addImport("zui", zui);
    const lib = ndk.nativeLibrary("still", module, &libs);

    // The pure parts (DNG, text, layout and shutter timing) run on this PC.
    const test_mod = b.createModule(.{
        .root_source_file = b.path(dir ++ "src/pure_tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("zui", b.dependency("zui", .{ .target = b.graph.host, .optimize = optimize }).module("zui"));
    const run = b.addRunArtifact(b.addTest(.{ .root_module = test_mod }));
    b.step("test-still", "Run still's host-side tests").dependOn(&run.step);
    tests.dependOn(&run.step);
    return lib;
}

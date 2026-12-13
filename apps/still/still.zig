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
    const step = b.step("test-still", "Run still's host-side tests");
    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_mod })).step);
    step.dependOn(&appTests(b, ndk, optimize, test_mod.import_table.get("zui").?).step);
    tests.dependOn(step);
    return lib;
}

/// The app's thread and its camera code, unchanged, on this PC against a pretend phone
/// (test/phone.zig) instead of the NDK's libraries. Only the log is swapped, for the clock.
fn appTests(b: *std.Build, ndk: *const Ndk, optimize: std.builtin.OptimizeMode, zui: *std.Build.Module) *std.Build.Step.Run {
    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(b.path(dir ++ "src"), "", .{ .exclude_extensions = &.{"log.zig"} });
    _ = files.addCopyDirectory(b.path(dir ++ "test"), "", .{});
    // The NDK's headers once more, for this PC's processor.
    const arch = @tagName(b.graph.host.result.cpu.arch);
    const headers = b.addTranslateC(.{
        .root_source_file = b.path(dir ++ "src/c.h"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = b.graph.host.result.cpu.arch, .os_tag = .linux, .abi = .android, .android_api_level = ndk.min_api }),
        .optimize = .debug,
        .link_libc = false,
    });
    headers.defineCMacro("__ANDROID_MIN_SDK_VERSION__", b.fmt("{d}", .{ndk.min_api}));
    headers.defineCMacro("__STDC_HOSTED__", "0");
    headers.addSystemIncludePath(.{ .cwd_relative = ndk.include });
    headers.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/{s}-linux-android", .{ ndk.include, arch }) });
    const c = b.createModule(.{ .root_source_file = headers.getOutput() });

    const module = b.createModule(.{
        .root_source_file = files.getDirectory().path(b, "app_tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    const options = b.addOptions();
    options.addOption([]const u8, "name", "still");
    const kit_jni = b.createModule(.{ .root_source_file = b.path("shared/android/kit/jni.zig") });
    kit_jni.addImport("c", c);
    kit_jni.addImport("kit_options", options.createModule());
    module.addImport("kit_jni", kit_jni);
    module.addImport("c", c);
    module.addImport("zui", zui);
    return b.addRunArtifact(b.addTest(.{ .name = "still-app", .root_module = module }));
}

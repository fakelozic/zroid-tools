//! The calculator's part of the repo build (the root build.zig calls `add`): lib/libcalculator.so
//! for 64-bit ARM Android, the Kotlin host it runs behind, and the tests that run on this PC.
//! It is a zui app (github.com/fakelozic/zui): zui.android runs its view, drawn on the CPU, behind
//! zui's `ZuiActivity`.

const std = @import("std");
const Ndk = @import("../../shared/android/ndk.zig").Ndk;

const dir = "apps/calculator/";

/// What zui.android needs: the activity, input, looper and choreographer; the window; the log.
const libs = [_][]const u8{ "android", "nativewindow", "log" };

/// Adds libcalculator.so and zui's Kotlin host (zig-out/kotlin/calculator, for apk.sh) to the
/// install step, and the calculator's host tests to `tests`.
pub fn add(b: *std.Build, ndk: *const Ndk, optimize: std.builtin.OptimizeMode, tests: *std.Build.Step) *std.Build.Step.Compile {
    const zui_dep = b.dependency("zui", .{ .target = ndk.target, .optimize = optimize });
    const module = b.createModule(.{
        .root_source_file = b.path(dir ++ "src/main.zig"),
        .target = ndk.target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
    });
    module.addImport("zui", zui_dep.module("zui"));
    const lib = ndk.nativeLibrary("calculator", module, &libs);
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = zui_dep.path("src/android/kotlin"),
        .install_dir = .prefix,
        .install_subdir = "kotlin/calculator",
    }).step);

    // The engine and the screen, headless, on this PC.
    const test_mod = b.createModule(.{
        .root_source_file = b.path(dir ++ "src/tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("zui", b.dependency("zui", .{ .target = b.graph.host, .optimize = optimize }).module("zui"));
    const step = b.step("test-calculator", "Run the calculator's host-side tests");
    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_mod })).step);
    tests.dependOn(step);

    // The screen's scenes as pictures: `zig build calculator-shots -- DIR`.
    const shots_mod = b.createModule(.{
        .root_source_file = b.path(dir ++ "src/scenes.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    shots_mod.addImport("zui", b.dependency("zui", .{ .target = b.graph.host, .optimize = .ReleaseFast }).module("zui"));
    const shots = b.addRunArtifact(b.addExecutable(.{ .name = "calculator-shots", .root_module = shots_mod }));
    shots.addPassthruArgs();
    b.step("calculator-shots", "Draw the calculator's scenes headless into PNGs (-- DIR)").dependOn(&shots.step);
    return lib;
}

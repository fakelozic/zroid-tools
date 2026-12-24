//! The calculator's part of the repo build (the root build.zig calls `add`): lib/libcalculator.so
//! for 64-bit ARM Android, the Kotlin host it runs behind, and the tests that run on this PC.
//! It is a zui app (github.com/fakelozic/zui): zui-roid (github.com/fakelozic/zui-roid) runs its view,
//! drawn on the CPU, behind its `ZuiActivity`.

const std = @import("std");
const Ndk = @import("../../shared/android/ndk.zig").Ndk;

const dir = "apps/calculator/";

/// Adds libcalculator.so and zui-roid's Kotlin host (zig-out/kotlin/calculator, for apk.sh) to the
/// install step, and the calculator's host tests to `tests`.
pub fn add(b: *std.Build, ndk: *const Ndk, optimize: std.builtin.OptimizeMode, tests: *std.Build.Step) *std.Build.Step.Compile {
    const roid = b.dependency("zui_roid", .{ .target = ndk.target, .optimize = optimize });
    const module = b.createModule(.{
        .root_source_file = b.path(dir ++ "src/main.zig"),
        .target = ndk.target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
    });
    addZui(module, roid);
    const lib = ndk.nativeLibrary("calculator", module, &@import("zui_roid").libs);
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = roid.path("kotlin"),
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
    addZui(test_mod, b.dependency("zui_roid", .{ .target = b.graph.host, .optimize = optimize }));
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
    addZui(shots_mod, b.dependency("zui_roid", .{ .target = b.graph.host, .optimize = .ReleaseFast }));
    const shots = b.addRunArtifact(b.addExecutable(.{ .name = "calculator-shots", .root_module = shots_mod }));
    shots.addPassthruArgs();
    b.step("calculator-shots", "Draw the calculator's scenes headless into PNGs (-- DIR)").dependOn(&shots.step);
    return lib;
}

/// zui-roid, and the zui it was built with: only that one's types fit it.
fn addZui(module: *std.Build.Module, roid: *std.Build.Dependency) void {
    module.addImport("zui", roid.module("zui"));
    module.addImport("zui_roid", roid.module("zui_roid"));
}

//! Tempo's part of the repo build (the root build.zig calls `add`): lib/libtempo.so for 64-bit
//! ARM Android, which shared/android/apk.sh wraps in an APK, and the tests that run on this PC.
//! Its fonts are read and rasterised by zui (github.com/fakelozic/zui, pinned in build.zig.zon);
//! the atlas, the GPU drawing and everything else are Tempo's own (src/text.zig says which is which).

const std = @import("std");
const Ndk = @import("../../shared/android/ndk.zig").Ndk;

const dir = "apps/tempo/";

const sqlite_flags = [_][]const u8{
    "-DSQLITE_THREADSAFE=1",
    "-DSQLITE_OMIT_LOAD_EXTENSION=1",
    "-DSQLITE_DQS=0",
    "-DSQLITE_TEMP_STORE=3",
    "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
    "-DSQLITE_OMIT_DEPRECATED=1",
    "-DSQLITE_OMIT_SHARED_CACHE=1",
    "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS=1",
    "-DSQLITE_USE_ALLOCA=1",
    "-DHAVE_USLEEP=1",
};

/// Adds libtempo.so to the install step and Tempo's host tests to `tests`.
pub fn add(b: *std.Build, ndk: *const Ndk, optimize: std.builtin.OptimizeMode, tests: *std.Build.Step) *std.Build.Step.Compile {
    const zui = b.dependency("zui", .{ .target = ndk.target, .optimize = optimize }).module("zui");
    const module = b.createModule(.{
        .root_source_file = b.path(dir ++ "src/main.zig"),
        .target = ndk.target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
    });
    module.addImport("c", ndk.translateC(b.path(dir ++ "src/c.h")));
    module.addImport("zui", zui);
    module.addIncludePath(b.path(dir ++ "third_party"));
    module.addCSourceFile(.{ .file = b.path(dir ++ "third_party/sqlite3.c"), .flags = &sqlite_flags });
    const lib = ndk.nativeLibrary("tempo", module, &.{ "android", "nativewindow", "log", "EGL", "GLESv3" });

    // The pure parts (springs, colour, layout maths, SQLite DB, glass tokens, the text atlas and
    // its layout against zui's) run on this PC.
    const test_mod = b.createModule(.{
        .root_source_file = b.path(dir ++ "src/pure_tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("zui", b.dependency("zui", .{ .target = b.graph.host, .optimize = optimize }).module("zui"));
    test_mod.addIncludePath(b.path(dir ++ "third_party"));
    test_mod.addCSourceFile(.{ .file = b.path(dir ++ "third_party/sqlite3.c"), .flags = &sqlite_flags });
    const run = b.addRunArtifact(b.addTest(.{ .root_module = test_mod }));
    b.step("test-tempo", "Run Tempo's host-side tests").dependOn(&run.step);
    tests.dependOn(&run.step);
    return lib;
}

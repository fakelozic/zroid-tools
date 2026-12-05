//! `zig build` builds lib/libstill.so for 64-bit ARM Android; scripts/apk.sh wraps it in an APK.
//! The C side (Android's native activity, camera, image reader, EGL, GLES, JNI) comes from the
//! Android NDK: its headers are translated to Zig here, its stub libraries are linked against.

const std = @import("std");

/// The NDK and the oldest Android this runs on (12, for the camera and media calls it makes).
const ndk_version = "30.0.16248370";
const min_api = 31;

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const home = b.graph.environ_map.get("HOME") orelse "/";
    const sdk = b.option([]const u8, "sdk", "The Android SDK (default: $ANDROID_HOME or ~/Android/Sdk)") orelse
        b.graph.environ_map.get("ANDROID_HOME") orelse b.fmt("{s}/Android/Sdk", .{home});
    const sysroot = b.fmt("{s}/ndk/{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ sdk, ndk_version });
    const include = b.fmt("{s}/usr/include", .{sysroot});
    const arch_include = b.fmt("{s}/usr/include/aarch64-linux-android", .{sysroot});
    const libs = b.fmt("{s}/usr/lib/aarch64-linux-android/{d}", .{ sysroot, min_api });

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .android,
        .android_api_level = min_api,
    });

    // Where Android's C library is, for Zig (it brings no Bionic of its own).
    const libc_file = b.addWriteFiles().add("libc.txt", b.fmt(
        \\include_dir={s}
        \\sys_include_dir={s}
        \\cc_dir={s}
        \\crt_dir={s}
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\darwin_sdk_dir=
        \\
    , .{ include, arch_include, libs, libs }));

    // Declarations only, so built as for debug: a safe build would turn on Bionic's
    // _FORTIFY_SOURCE wrappers, which use a clang extension (overloading) translate-c lacks.
    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = .debug,
        .link_libc = false,
    });
    // The API level clang would otherwise take from the target triple.
    c.defineCMacro("__ANDROID_MIN_SDK_VERSION__", b.fmt("{d}", .{min_api}));
    // Stops the compiler's limits.h reaching past the NDK for this PC's (glibc's).
    c.defineCMacro("__STDC_HOSTED__", "0");
    c.addSystemIncludePath(.{ .cwd_relative = include });
    c.addSystemIncludePath(.{ .cwd_relative = arch_include });

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
    });
    module.addImport("c", c.createModule());
    module.addLibraryPath(.{ .cwd_relative = libs });
    for ([_][]const u8{ "android", "log", "EGL", "GLESv3", "camera2ndk", "mediandk", "nativewindow", "jnigraphics" }) |name|
        module.linkSystemLibrary(name, .{});

    const lib = b.addLibrary(.{ .name = "still", .linkage = .dynamic, .root_module = module });
    lib.setLibCFile(libc_file);
    // Loadable on phones with 16 KB memory pages too.
    lib.link_z_max_page_size = 16384;
    b.installArtifact(lib);
}

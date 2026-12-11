//! Building a native Android library with Zig and the Android NDK, for every app in this repo.
//! Zig brings no Bionic (Android's C library), so it gets the NDK's headers and stub libraries:
//! the headers are translated to Zig with translate-c, the stubs are linked against.
//! The pipeline is the one from still (github.com/fakelozic/still).

const std = @import("std");

pub const ndk_version = "30.0.16248370";

pub const Options = struct {
    /// The oldest Android an app runs on (31 is Android 12).
    min_api: u32 = 31,
};

/// Where the SDK and the NDK's sysroot are, and the 64-bit ARM Android target.
pub const Ndk = struct {
    b: *std.Build,
    min_api: u32,
    target: std.Build.ResolvedTarget,
    include: []const u8,
    arch_include: []const u8,
    libs: []const u8,
    libc_file: std.Build.LazyPath,

    pub fn init(b: *std.Build, options: Options) Ndk {
        const home = b.graph.environ_map.get("HOME") orelse "/";
        const sdk = b.option([]const u8, "sdk", "The Android SDK (default: $ANDROID_HOME or ~/Android/Sdk)") orelse
            b.graph.environ_map.get("ANDROID_HOME") orelse b.fmt("{s}/Android/Sdk", .{home});
        const sysroot = b.fmt("{s}/ndk/{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ sdk, ndk_version });
        const include = b.fmt("{s}/usr/include", .{sysroot});
        const arch_include = b.fmt("{s}/usr/include/aarch64-linux-android", .{sysroot});
        const libs = b.fmt("{s}/usr/lib/aarch64-linux-android/{d}", .{ sysroot, options.min_api });
        return .{
            .b = b,
            .min_api = options.min_api,
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                .abi = .android,
                .android_api_level = options.min_api,
            }),
            .include = include,
            .arch_include = arch_include,
            .libs = libs,
            // Where Android's C library is, for Zig.
            .libc_file = b.addWriteFiles().add("libc.txt", b.fmt(
                \\include_dir={s}
                \\sys_include_dir={s}
                \\cc_dir={s}
                \\crt_dir={s}
                \\msvc_lib_dir=
                \\kernel32_lib_dir=
                \\darwin_sdk_dir=
                \\
            , .{ include, arch_include, libs, libs })),
        };
    }

    /// The NDK headers that `header` includes, as a Zig module (import it as "c").
    pub fn translateC(ndk: *const Ndk, header: std.Build.LazyPath) *std.Build.Module {
        const b = ndk.b;
        // Declarations only, so built as for debug: a safe build would turn on Bionic's
        // _FORTIFY_SOURCE wrappers, which use a clang extension (overloading) translate-c lacks.
        const c = b.addTranslateC(.{
            .root_source_file = header,
            .target = ndk.target,
            .optimize = .debug,
            .link_libc = false,
        });
        c.defineCMacro("__ANDROID_MIN_SDK_VERSION__", b.fmt("{d}", .{ndk.min_api}));
        c.defineCMacro("__STDC_HOSTED__", "0");
        c.addSystemIncludePath(.{ .cwd_relative = ndk.include });
        c.addSystemIncludePath(.{ .cwd_relative = ndk.arch_include });
        return c.createModule();
    }

    /// `lib<name>.so` from `module` (made with `ndk.target`), linked against the NDK libraries
    /// in `system_libs` (such as "android", "log", "EGL"), and installed to zig-out/lib.
    pub fn nativeLibrary(ndk: *const Ndk, name: []const u8, module: *std.Build.Module, system_libs: []const []const u8) *std.Build.Step.Compile {
        module.addLibraryPath(.{ .cwd_relative = ndk.libs });
        for (system_libs) |lib_name| module.linkSystemLibrary(lib_name, .{});
        const lib = ndk.b.addLibrary(.{ .name = name, .linkage = .dynamic, .root_module = module });
        lib.setLibCFile(ndk.libc_file);
        // Loadable on phones with 16 KB memory pages too.
        lib.link_z_max_page_size = 16384;
        ndk.b.installArtifact(lib);
        return lib;
    }
};

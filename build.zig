//! zroid-tools: small Android apps in Zig, no Gradle. Each app lives in apps/<name>/ and adds
//! itself here; what they share (the NDK build, the APK packaging) is in shared/android/.
//!
//!   zig build                    every app's native library, in zig-out/lib/
//!   zig build test               every app's tests that run on this PC
//!   zig build test-<app>         one app's tests
//!   shared/android/apk.sh <app>  the app's APK, in zig-out/<app>.apk (see README.md)

const std = @import("std");
const Ndk = @import("shared/android/ndk.zig").Ndk;

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const ndk: Ndk = .init(b, .{ .min_api = 31 });
    const tests = b.step("test", "Run every app's host-side tests");

    _ = @import("apps/tempo/tempo.zig").add(b, &ndk, optimize, tests);
    _ = @import("apps/still/still.zig").add(b, &ndk, optimize, tests);
    _ = @import("apps/calculator/calculator.zig").add(b, &ndk, optimize, tests);
    // Apps on the shared kit (shared/android/kit).
    const app = @import("shared/android/app.zig");
    app.kitTests(b, optimize, tests);
}

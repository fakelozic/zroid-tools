//! Saving photos to the phone's photo library, in DCIM/still, on a thread of its own so the
//! shutter is free again at once. Through MediaStore: an app needs no storage permission for
//! photos it adds itself, and they show in every gallery app too.

const std = @import("std");
const c = @import("c");
const jni = @import("jni.zig");
const log = @import("log.zig");
const sync = @import("sync.zig");
const library = @import("library.zig");
const dng = @import("dng.zig");
const linux = std.os.linux;

pub const Photo = struct {
    /// A whole JPEG, from std.heap.c_allocator; the saver frees it.
    jpeg: []u8,
    /// When the shutter was pressed (log.now()), for the timing log.
    pressed: u64,
    /// Wall-clock milliseconds at the press, for the file's name and date.
    wall_ms: i64,
};

/// A raw photo: the sensor's values, for a DNG beside the JPEG.
pub const Raw = struct {
    /// From std.heap.c_allocator, like `shot.shading`; the saver frees both.
    pixels: []u16,
    w: u32,
    h: u32,
    shot: dng.Shot,
    profile: dng.Profile,
    wall_ms: i64,
    upright: i32,
    pressed: u64,
};

const Job = union(enum) { jpeg: Photo, raw: Raw };

var queue: sync.Queue(Job, 16) = .{};
var bell: sync.Bell = undefined;
var started = false;
var vm: [*c]c.JavaVM = undefined;

/// Java things looked up once, on the main thread (global references).
pub var resolver: c.jobject = null;
pub var collection: c.jobject = null;
pub var values_class: c.jclass = null;
pub var integer_class: c.jclass = null;
var long_class: c.jclass = null;
pub var values_new: c.jmethodID = null;
var put_string: c.jmethodID = null;
pub var put_integer: c.jmethodID = null;
var put_long: c.jmethodID = null;
pub var integer_of: c.jmethodID = null;
var long_of: c.jmethodID = null;
var insert: c.jmethodID = null;
pub var update: c.jmethodID = null;
pub var open_fd: c.jmethodID = null;
pub var detach_fd: c.jmethodID = null;
var parse_id: c.jmethodID = null;
var uris_class: c.jclass = null;
/// The phone's maker and model, for DNGs.
var make_buf: [64]u8 = undefined;
var make: []const u8 = "";
var model_buf: [64]u8 = undefined;
var model: []const u8 = "";

/// Starts the saver, once per process. On the main thread, with its environment.
pub fn start(env: jni.Env, java_vm: [*c]c.JavaVM, activity: c.jobject) void {
    if (started) return;
    lookUp(env, activity) catch {
        log.err("store: the photo library can't be reached; photos won't be saved", .{});
        return;
    };
    bell = sync.Bell.open() catch return;
    vm = java_vm;
    _ = std.Thread.spawn(.{}, run, .{}) catch {
        log.err("store: no saver thread", .{});
        return;
    };
    started = true;
}

fn lookUp(env: jni.Env, activity: c.jobject) jni.Error!void {
    const context = try env.callObject(activity, try env.method(env.classOf(activity), "getApplicationContext", "()Landroid/content/Context;"), &.{});
    const r = try env.callObject(context, try env.method(env.classOf(context), "getContentResolver", "()Landroid/content/ContentResolver;"), &.{});
    resolver = env.global(r);
    const media = try env.class("android/provider/MediaStore$Images$Media");
    const get_uri = try env.staticMethod(media, "getContentUri", "(Ljava/lang/String;)Landroid/net/Uri;");
    collection = env.global(try env.callStaticObject(media, get_uri, &.{jni.ref(try env.string("external_primary"))}));

    values_class = env.global(try env.class("android/content/ContentValues"));
    integer_class = env.global(try env.class("java/lang/Integer"));
    long_class = env.global(try env.class("java/lang/Long"));
    values_new = try env.method(values_class, "<init>", "()V");
    put_string = try env.method(values_class, "put", "(Ljava/lang/String;Ljava/lang/String;)V");
    put_integer = try env.method(values_class, "put", "(Ljava/lang/String;Ljava/lang/Integer;)V");
    put_long = try env.method(values_class, "put", "(Ljava/lang/String;Ljava/lang/Long;)V");
    integer_of = try env.staticMethod(integer_class, "valueOf", "(I)Ljava/lang/Integer;");
    long_of = try env.staticMethod(long_class, "valueOf", "(J)Ljava/lang/Long;");
    const resolver_class = env.classOf(resolver);
    insert = try env.method(resolver_class, "insert", "(Landroid/net/Uri;Landroid/content/ContentValues;)Landroid/net/Uri;");
    update = try env.method(resolver_class, "update", "(Landroid/net/Uri;Landroid/content/ContentValues;Ljava/lang/String;[Ljava/lang/String;)I");
    open_fd = try env.method(resolver_class, "openFileDescriptor", "(Landroid/net/Uri;Ljava/lang/String;)Landroid/os/ParcelFileDescriptor;");
    detach_fd = try env.method(try env.class("android/os/ParcelFileDescriptor"), "detachFd", "()I");
    uris_class = env.global(try env.class("android/content/ContentUris"));
    parse_id = try env.staticMethod(uris_class, "parseId", "(Landroid/net/Uri;)J");
    const build = try env.class("android/os/Build");
    make = buildField(env, build, "MANUFACTURER", &make_buf);
    model = buildField(env, build, "MODEL", &model_buf);
}

fn buildField(env: jni.Env, build: c.jclass, name: [*:0]const u8, buf: []u8) []const u8 {
    const value = env.staticObjectField(build, name, "Ljava/lang/String;") catch return "";
    const chars = env.e.*.*.GetStringUTFChars.?(env.e, value, null) orelse return "";
    defer env.e.*.*.ReleaseStringUTFChars.?(env.e, value, chars);
    const s = std.mem.span(chars);
    const n = @min(s.len, buf.len);
    @memcpy(buf[0..n], s[0..n]);
    return buf[0..n];
}

/// Hands a photo to the saver (from any thread). False if it can't take it; then the caller
/// still owns `photo.jpeg`.
pub fn save(photo: Photo) bool {
    if (!started) return false;
    if (!queue.push(.{ .jpeg = photo })) return false;
    bell.ring();
    return true;
}

/// Hands a raw photo to the saver; false if it can't (the caller still owns its memory).
pub fn saveRaw(raw: Raw) bool {
    if (!started) return false;
    if (!queue.push(.{ .raw = raw })) return false;
    bell.ring();
    return true;
}

fn run() void {
    const env = jni.attach(vm) catch {
        log.err("store: couldn't attach to Java", .{});
        return;
    };
    while (true) {
        bell.wait();
        while (queue.pop()) |job| {
            const photo = switch (job) {
                .jpeg => |p| p,
                .raw => |r| {
                    defer std.heap.c_allocator.free(r.pixels);
                    defer if (r.shot.shading) |m| std.heap.c_allocator.free(m);
                    const began = log.now();
                    writeRaw(env, r) catch |e| {
                        log.err("store: saving a raw photo failed: {t}", .{e});
                        continue;
                    };
                    log.info("saved DNG: {d:.0} ms writing, {d:.0} ms from the press", .{ log.ms(began, log.now()), log.ms(r.pressed, log.now()) });
                    continue;
                },
            };
            defer std.heap.c_allocator.free(photo.jpeg);
            const began = log.now();
            const id = write(env, photo) catch |e| {
                log.err("store: saving a photo failed: {t}", .{e});
                continue;
            };
            const done = log.now();
            log.info("saved {d} KB: {d:.0} ms writing, {d:.0} ms from the press", .{ photo.jpeg.len / 1024, log.ms(began, done), log.ms(photo.pressed, done) });
            // The gallery button's picture, straight from the bytes in hand.
            if (library.decode(.{ .bytes = photo.jpeg }, id, .thumb)) |d| {
                var fresh = d;
                fresh.fresh = true;
                library.give(fresh);
            } else |_| {}
        }
    }
}

/// A new file in DCIM/still, still hidden while it's written: its uri and a descriptor.
fn create(env: jni.Env, name: [:0]const u8, mime: [*:0]const u8, wall_ms: i64) !struct { uri: c.jobject, fd: i32 } {
    const values = try env.new(values_class, values_new, &.{});
    try putString(env, values, "_display_name", name);
    try putString(env, values, "mime_type", mime);
    try putString(env, values, "relative_path", "DCIM/still");
    try putInt(env, values, "is_pending", 1);
    try putLong(env, values, "datetaken", wall_ms);
    const uri = try env.callObject(resolver, insert, &.{ jni.ref(collection), jni.ref(values) }) orelse return error.NoUri;
    const pfd = try env.callObject(resolver, open_fd, &.{ jni.ref(uri), jni.ref(try env.string("w")) }) orelse return error.NoFile;
    return .{ .uri = uri, .fd = try env.callInt(pfd, detach_fd, &.{}) };
}

fn writeAll(fd: i32, bytes: []const u8) !void {
    var left = bytes;
    while (left.len > 0) {
        const rc = linux.write(fd, left.ptr, left.len);
        if (linux.errno(rc) != .SUCCESS) return error.Write;
        left = left[rc..];
    }
}

fn finish(env: jni.Env, uri: c.jobject) !void {
    const done = try env.new(values_class, values_new, &.{});
    try putInt(env, done, "is_pending", 0);
    _ = try env.callInt(resolver, update, &.{ jni.ref(uri), jni.ref(done), jni.ref(null), jni.ref(null) });
}

fn writeRaw(env: jni.Env, raw: Raw) !void {
    try env.push(32);
    defer env.pop();
    var name_buf: [64]u8 = undefined;
    const name = fileName(&name_buf, raw.wall_ms, "dng");
    const tm = localTime(raw.wall_ms);
    var date_buf: [32]u8 = undefined;
    const date = std.fmt.bufPrint(&date_buf, "{d:0>4}:{d:0>2}:{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(tm.year + 1900)), @as(u32, @intCast(tm.mon + 1)), @as(u32, @intCast(tm.mday)),
        @as(u32, @intCast(tm.hour)),        @as(u32, @intCast(tm.min)),     @as(u32, @intCast(tm.sec)),
    }) catch "";
    const head = try dng.header(std.heap.c_allocator, .{
        .pixels = raw.pixels,
        .w = raw.w,
        .h = raw.h,
        .upright = raw.upright,
        .date = date,
        .make = make,
        .model = model,
    }, raw.profile, raw.shot);
    defer std.heap.c_allocator.free(head);
    const file = try create(env, name, "image/x-adobe-dng", raw.wall_ms);
    defer _ = linux.close(file.fd);
    try writeAll(file.fd, head);
    // The sensor's values as they are: 16-bit, little-endian (this phone's own order).
    try writeAll(file.fd, std.mem.sliceAsBytes(raw.pixels));
    try finish(env, file.uri);
}

/// Returns the new photo's id in the library.
fn write(env: jni.Env, photo: Photo) !i64 {
    try env.push(32);
    defer env.pop();
    var name_buf: [64]u8 = undefined;
    const name = fileName(&name_buf, photo.wall_ms, "jpg");
    const file = try create(env, name, "image/jpeg", photo.wall_ms);
    {
        defer _ = linux.close(file.fd);
        try writeAll(file.fd, photo.jpeg);
    }
    try finish(env, file.uri);
    const id = env.e.*.*.CallStaticLongMethodA.?(env.e, uris_class, parse_id, &[_]c.jvalue{jni.ref(file.uri)});
    try env.check();
    return id;
}

fn putString(env: jni.Env, values: c.jobject, key: [*:0]const u8, value: [*:0]const u8) !void {
    try env.callVoid(values, put_string, &.{ jni.ref(try env.string(key)), jni.ref(try env.string(value)) });
}

fn putInt(env: jni.Env, values: c.jobject, key: [*:0]const u8, value: i32) !void {
    const boxed = try env.callStaticObject(integer_class, integer_of, &.{jni.int(value)});
    try env.callVoid(values, put_integer, &.{ jni.ref(try env.string(key)), jni.ref(boxed) });
}

fn putLong(env: jni.Env, values: c.jobject, key: [*:0]const u8, value: i64) !void {
    const boxed = try env.callStaticObject(long_class, long_of, &.{jni.long(value)});
    try env.callVoid(values, put_long, &.{ jni.ref(try env.string(key)), jni.ref(boxed) });
}

// ---------------------------------------------------------------------------------------------
// Names like STILL_20261206_143205_123.jpg, in the phone's local time.

/// Bionic's `struct tm` (64-bit).
pub const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(t: *const i64, out: *Tm) ?*Tm;

pub fn localTime(wall_ms: i64) Tm {
    const secs = @divFloor(wall_ms, 1000);
    var tm: Tm = std.mem.zeroes(Tm);
    _ = localtime_r(&secs, &tm);
    return tm;
}

pub fn wallMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn fileName(buf: []u8, wall_ms: i64, ext: []const u8) [:0]const u8 {
    const secs = @divFloor(wall_ms, 1000);
    var tm: Tm = std.mem.zeroes(Tm);
    _ = localtime_r(&secs, &tm);
    return std.mem.printSentinel(buf, "STILL_{d:0>4}{d:0>2}{d:0>2}_{d:0>2}{d:0>2}{d:0>2}_{d:0>3}.{s}", .{
        @as(u32, @intCast(tm.year + 1900)), @as(u32, @intCast(tm.mon + 1)), @as(u32, @intCast(tm.mday)),
        @as(u32, @intCast(tm.hour)),        @as(u32, @intCast(tm.min)),     @as(u32, @intCast(tm.sec)),
        @as(u32, @intCast(@mod(wall_ms, 1000))),                            ext,
    }, 0) catch "STILL";
}

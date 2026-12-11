//! The photos still took. Listed from Android's photo library: an app that hasn't asked for
//! access to photos sees only its own there, so this is exactly still's photos, wherever else
//! they show up. Decoded (Android's own JPEG decoder, scaled down while decoding) on a thread
//! of their own; the app thread turns the pixels into textures.

const std = @import("std");
const c = @import("c");
const jni = @import("jni.zig");
const log = @import("log.zig");
const store = @import("store.zig");
const sync = @import("zui").os.sync;
const linux = std.os.linux;

pub const Photo = struct {
    id: i64,
    taken_ms: i64,
};

pub const Size = enum {
    /// For the grid and the button by the shutter: about 500 px across.
    thumb,
    /// For viewing: about 2000 px across.
    full,
    /// Every pixel: for zooming in close.
    max,
};

const Want = struct { id: i64, size: Size };

pub const Decoded = struct {
    id: i64,
    size: Size,
    w: u32,
    h: u32,
    stride: u32,
    /// The photo's own size, upright.
    full_w: u32,
    full_h: u32,
    /// Just taken (from the saver): a photo the list doesn't have yet.
    fresh: bool = false,
    /// RGBA, premultiplied; from std.heap.c_allocator, the receiver frees it.
    pixels: []u8,
};

var wants: sync.Queue(Want, 128) = .{};
var results: sync.Queue(Decoded, 64) = .{};
var wake: sync.Bell = undefined;
/// Rings when decoded photos are waiting (the app's looper watches it).
pub var ready: sync.Bell = undefined;
var started = false;
var vm: [*c]c.JavaVM = undefined;

var uris_class: c.jclass = null;
var with_id: c.jmethodID = null;
var query: c.jmethodID = null;
var delete_uri: c.jmethodID = null;

/// Starts the decoder, once per process, on the main thread (after store.start).
pub fn start(env: jni.Env, java_vm: [*c]c.JavaVM) void {
    if (started or store.resolver == null) return;
    lookUp(env) catch {
        log.err("library: can't reach the photo library", .{});
        return;
    };
    wake = sync.Bell.open() catch return;
    ready = sync.Bell.open() catch return;
    vm = java_vm;
    _ = std.Thread.spawn(.{}, run, .{}) catch return;
    started = true;
}

fn lookUp(env: jni.Env) jni.Error!void {
    uris_class = env.global(try env.class("android/content/ContentUris"));
    with_id = try env.staticMethod(uris_class, "withAppendedId", "(Landroid/net/Uri;J)Landroid/net/Uri;");
    const resolver_class = env.classOf(store.resolver);
    query = try env.method(resolver_class, "query", "(Landroid/net/Uri;[Ljava/lang/String;Ljava/lang/String;[Ljava/lang/String;Ljava/lang/String;)Landroid/database/Cursor;");
    delete_uri = try env.method(resolver_class, "delete", "(Landroid/net/Uri;Ljava/lang/String;[Ljava/lang/String;)I");
}

pub fn isStarted() bool {
    return started;
}

/// Asks for a photo decoded (answered through `ready` and `take`).
pub fn want(id: i64, size: Size) void {
    if (!started) return;
    if (wants.push(.{ .id = id, .size = size })) wake.ring();
}

/// Hands over a decoded photo (from the saver too: a new photo's thumbnail).
pub fn give(d: Decoded) void {
    if (!started or !results.push(d)) {
        std.heap.c_allocator.free(d.pixels);
        return;
    }
    ready.ring();
}

pub fn take() ?Decoded {
    return results.pop();
}

fn run() void {
    const env = jni.attach(vm) catch return;
    while (true) {
        wake.wait();
        while (wants.pop()) |w| {
            const fd = openFd(env, w.id, "r") catch continue;
            defer _ = linux.close(fd);
            const d = decode(.{ .fd = fd }, w.id, w.size) catch |e| {
                log.warn("library: photo {d} didn't decode: {t}", .{ w.id, e });
                continue;
            };
            give(d);
        }
    }
}

pub const Source = union(enum) { fd: i32, bytes: []const u8 };

/// Decodes a JPEG, scaled down by a power of two while decoding (fast) to about the size asked.
pub fn decode(source: Source, id: i64, size: Size) !Decoded {
    var dec: ?*c.AImageDecoder = null;
    const rc = switch (source) {
        .fd => |fd| c.AImageDecoder_createFromFd(fd, &dec),
        .bytes => |b| c.AImageDecoder_createFromBuffer(b.ptr, b.len, &dec),
    };
    if (rc != c.ANDROID_IMAGE_DECODER_SUCCESS or dec == null) return error.Decoder;
    defer c.AImageDecoder_delete(dec);
    const header = c.AImageDecoder_getHeaderInfo(dec);
    const w = c.AImageDecoderHeaderInfo_getWidth(header);
    const h = c.AImageDecoderHeaderInfo_getHeight(header);
    const long = @max(w, h);
    const goal: i32 = switch (size) {
        .thumb => 480,
        .full => 2000,
        .max => std.math.maxInt(i32),
    };
    var sample: c_int = 1;
    while (@divTrunc(long, sample * 2) >= goal) sample *= 2;
    var tw: i32 = w;
    var th: i32 = h;
    if (sample > 1) {
        if (c.AImageDecoder_computeSampledSize(dec, sample, &tw, &th) != c.ANDROID_IMAGE_DECODER_SUCCESS) return error.Decoder;
        if (c.AImageDecoder_setTargetSize(dec, tw, th) != c.ANDROID_IMAGE_DECODER_SUCCESS) return error.Decoder;
    }
    const stride = c.AImageDecoder_getMinimumStride(dec);
    const pixels = try std.heap.c_allocator.alloc(u8, stride * @as(usize, @intCast(th)));
    errdefer std.heap.c_allocator.free(pixels);
    if (c.AImageDecoder_decodeImage(dec, pixels.ptr, stride, pixels.len) != c.ANDROID_IMAGE_DECODER_SUCCESS) return error.Decode;
    return .{ .id = id, .size = size, .w = @intCast(tw), .h = @intCast(th), .stride = @intCast(stride), .full_w = @intCast(w), .full_h = @intCast(h), .pixels = pixels };
}

fn uriOf(env: jni.Env, id: i64) jni.Error!c.jobject {
    return try env.callStaticObject(uris_class, with_id, &.{ jni.ref(store.collection), jni.long(id) }) orelse error.Java;
}

/// A file descriptor for the photo (the caller closes it).
fn openFd(env: jni.Env, id: i64, mode: [*:0]const u8) !i32 {
    try env.push(8);
    defer env.pop();
    const pfd = try env.callObject(store.resolver, store.open_fd, &.{ jni.ref(try uriOf(env, id)), jni.ref(try env.string(mode)) }) orelse return error.NoFile;
    return try env.callInt(pfd, store.detach_fd, &.{});
}

/// still's photos, newest first (into `out`, cleared first).
pub fn list(env: jni.Env, out: *std.ArrayList(Photo)) !void {
    out.clearRetainingCapacity();
    try env.push(32);
    defer env.pop();
    const string_class = try env.class("java/lang/String");
    const columns = try env.objectArray(string_class, &.{ try env.string("_id"), try env.string("datetaken") });
    const args = try env.objectArray(string_class, &.{try env.string("DCIM/still/")});
    const cursor = try env.callObject(store.resolver, query, &.{
        jni.ref(store.collection),
        jni.ref(columns),
        jni.ref(try env.string("relative_path = ? AND mime_type = 'image/jpeg'")),
        jni.ref(args),
        jni.ref(try env.string("datetaken DESC, _id DESC")),
    }) orelse return;
    const cursor_class = env.classOf(cursor);
    const next = try env.method(cursor_class, "moveToNext", "()Z");
    const get_long = try env.method(cursor_class, "getLong", "(I)J");
    const close = try env.method(cursor_class, "close", "()V");
    defer env.callVoid(cursor, close, &.{}) catch {};
    while (env.e.*.*.CallBooleanMethodA.?(env.e, cursor, next, null) != 0) {
        const id = env.e.*.*.CallLongMethodA.?(env.e, cursor, get_long, &[_]c.jvalue{jni.int(0)});
        const taken = env.e.*.*.CallLongMethodA.?(env.e, cursor, get_long, &[_]c.jvalue{jni.int(1)});
        try env.check();
        try out.append(std.heap.c_allocator, .{ .id = id, .taken_ms = taken });
    }
}

/// Into the system's trash (Files and Photos can bring it back for 30 days), or back out;
/// its DNG, if it has one, goes along.
pub fn trash(env: jni.Env, id: i64, on: bool) !void {
    try setTrashed(env, id, on);
    if (companion(env, id, !on) catch null) |raw| setTrashed(env, raw, on) catch |e| log.warn("library: the DNG beside {d} stayed: {t}", .{ id, e });
}

/// The DNG taken with photo `id` (same name, .dng), if there is one; `trashed`: look in the
/// trash for it.
pub fn companion(env: jni.Env, id: i64, trashed: bool) !?i64 {
    try env.push(32);
    defer env.pop();
    var name_buf: [96]u8 = undefined;
    const name = (try nameOf(env, id, &name_buf)) orelse return null;
    if (!std.mem.endsWith(u8, name, ".jpg")) return null;
    var dng_buf: [100]u8 = undefined;
    const dng_name = std.mem.printSentinel(&dng_buf, "{s}.dng", .{name[0 .. name.len - 4]}, 0) catch return null;
    const string_class = try env.class("java/lang/String");
    const columns = try env.objectArray(string_class, &.{try env.string("_id")});
    const args = try env.objectArray(string_class, &.{ try env.string("DCIM/still/"), try env.string(dng_name.ptr) });
    // Trashed files only show to a query that asks for them (a Bundle query, API 30+).
    const bundle_class = try env.class("android/os/Bundle");
    const bundle = try env.new(bundle_class, try env.method(bundle_class, "<init>", "()V"), &.{});
    const put_string = try env.method(bundle_class, "putString", "(Ljava/lang/String;Ljava/lang/String;)V");
    const put_array = try env.method(bundle_class, "putStringArray", "(Ljava/lang/String;[Ljava/lang/String;)V");
    const put_int = try env.method(bundle_class, "putInt", "(Ljava/lang/String;I)V");
    try env.callVoid(bundle, put_string, &.{ jni.ref(try env.string("android:query-arg-sql-selection")), jni.ref(try env.string("relative_path = ? AND _display_name = ?")) });
    try env.callVoid(bundle, put_array, &.{ jni.ref(try env.string("android:query-arg-sql-selection-args")), jni.ref(args) });
    // MediaStore.QUERY_ARG_MATCH_TRASHED: 1 = include trashed.
    try env.callVoid(bundle, put_int, &.{ jni.ref(try env.string("android:query-arg-match-trashed")), jni.int(if (trashed) 1 else 0) });
    const query_bundle = try env.method(env.classOf(store.resolver), "query", "(Landroid/net/Uri;[Ljava/lang/String;Landroid/os/Bundle;Landroid/os/CancellationSignal;)Landroid/database/Cursor;");
    const cursor = try env.callObject(store.resolver, query_bundle, &.{ jni.ref(store.collection), jni.ref(columns), jni.ref(bundle), jni.ref(null) }) orelse return null;
    const cursor_class = env.classOf(cursor);
    const close = try env.method(cursor_class, "close", "()V");
    defer env.callVoid(cursor, close, &.{}) catch {};
    const first = try env.method(cursor_class, "moveToFirst", "()Z");
    if (env.e.*.*.CallBooleanMethodA.?(env.e, cursor, first, null) == 0) return null;
    const raw = env.e.*.*.CallLongMethodA.?(env.e, cursor, try env.method(cursor_class, "getLong", "(I)J"), &[_]c.jvalue{jni.int(0)});
    try env.check();
    return raw;
}

/// The photo's file name.
fn nameOf(env: jni.Env, id: i64, buf: []u8) !?[]const u8 {
    const string_class = try env.class("java/lang/String");
    const columns = try env.objectArray(string_class, &.{try env.string("_display_name")});
    const cursor = try env.callObject(store.resolver, query, &.{ jni.ref(try uriOf(env, id)), jni.ref(columns), jni.ref(null), jni.ref(null), jni.ref(null) }) orelse return null;
    const cursor_class = env.classOf(cursor);
    const close = try env.method(cursor_class, "close", "()V");
    defer env.callVoid(cursor, close, &.{}) catch {};
    const first = try env.method(cursor_class, "moveToFirst", "()Z");
    if (env.e.*.*.CallBooleanMethodA.?(env.e, cursor, first, null) == 0) return null;
    const value = try env.callObject(cursor, try env.method(cursor_class, "getString", "(I)Ljava/lang/String;"), &.{jni.int(0)}) orelse return null;
    const chars = env.e.*.*.GetStringUTFChars.?(env.e, value, null) orelse return null;
    defer env.e.*.*.ReleaseStringUTFChars.?(env.e, value, chars);
    const s = std.mem.span(chars);
    if (s.len > buf.len) return null;
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

fn setTrashed(env: jni.Env, id: i64, on: bool) !void {
    try env.push(16);
    defer env.pop();
    const values = try env.new(store.values_class, store.values_new, &.{});
    const boxed = try env.callStaticObject(store.integer_class, store.integer_of, &.{jni.int(@intFromBool(on))});
    try env.callVoid(values, store.put_integer, &.{ jni.ref(try env.string("is_trashed")), jni.ref(boxed) });
    const n = try env.callInt(store.resolver, store.update, &.{ jni.ref(try uriOf(env, id)), jni.ref(values), jni.ref(null), jni.ref(null) });
    if (n < 1) return error.NotTrashed;
}

/// Opens Android's share sheet for the photo.
pub fn share(env: jni.Env, activity: c.jobject, id: i64) !void {
    try env.push(16);
    defer env.pop();
    const intent_class = try env.class("android/content/Intent");
    const intent = try env.new(intent_class, try env.method(intent_class, "<init>", "(Ljava/lang/String;)V"), &.{jni.ref(try env.string("android.intent.action.SEND"))});
    _ = try env.callObject(intent, try env.method(intent_class, "setType", "(Ljava/lang/String;)Landroid/content/Intent;"), &.{jni.ref(try env.string("image/jpeg"))});
    _ = try env.callObject(intent, try env.method(intent_class, "putExtra", "(Ljava/lang/String;Landroid/os/Parcelable;)Landroid/content/Intent;"), &.{ jni.ref(try env.string("android.intent.extra.STREAM")), jni.ref(try uriOf(env, id)) });
    _ = try env.callObject(intent, try env.method(intent_class, "addFlags", "(I)Landroid/content/Intent;"), &.{jni.int(1)}); // FLAG_GRANT_READ_URI_PERMISSION
    const chooser = try env.callStaticObject(intent_class, try env.staticMethod(intent_class, "createChooser", "(Landroid/content/Intent;Ljava/lang/CharSequence;)Landroid/content/Intent;"), &.{ jni.ref(intent), jni.ref(null) });
    try env.callVoid(activity, try env.method(env.classOf(activity), "startActivity", "(Landroid/content/Intent;)V"), &.{jni.ref(chooser)});
}

/// The photo's settings, from its EXIF: one line each, into `buf`.
pub fn info(env: jni.Env, id: i64, buf: []u8) ![]const u8 {
    try env.push(32);
    defer env.pop();
    const pfd = try env.callObject(store.resolver, store.open_fd, &.{ jni.ref(try uriOf(env, id)), jni.ref(try env.string("r")) }) orelse return error.NoFile;
    const pfd_class = env.classOf(pfd);
    const close = try env.method(pfd_class, "close", "()V");
    defer env.callVoid(pfd, close, &.{}) catch {};
    const fd_obj = try env.callObject(pfd, try env.method(pfd_class, "getFileDescriptor", "()Ljava/io/FileDescriptor;"), &.{});
    const exif_class = try env.class("android/media/ExifInterface");
    const exif = try env.new(exif_class, try env.method(exif_class, "<init>", "(Ljava/io/FileDescriptor;)V"), &.{jni.ref(fd_obj)});
    const get = try env.method(exif_class, "getAttribute", "(Ljava/lang/String;)Ljava/lang/String;");
    const Tag = struct { key: [*:0]const u8, name: []const u8 };
    const tags = [_]Tag{
        .{ .key = "DateTimeOriginal", .name = "Taken" },
        .{ .key = "ImageWidth", .name = "Width" },
        .{ .key = "ImageLength", .name = "Height" },
        .{ .key = "PhotographicSensitivity", .name = "ISO" },
        .{ .key = "ExposureTime", .name = "Shutter" },
        .{ .key = "FNumber", .name = "Aperture" },
        .{ .key = "FocalLength", .name = "Focal length" },
        .{ .key = "WhiteBalance", .name = "White balance" },
    };
    var len: usize = 0;
    if (companion(env, id, false) catch null) |_| {
        const line = std.fmt.bufPrint(buf[len..], "Raw\tDNG beside it\n", .{}) catch "";
        len += line.len;
    }
    for (tags) |tag| {
        const value = try env.callObject(exif, get, &.{jni.ref(try env.string(tag.key))}) orelse continue;
        const chars = env.e.*.*.GetStringUTFChars.?(env.e, value, null) orelse continue;
        defer env.e.*.*.ReleaseStringUTFChars.?(env.e, value, chars);
        const raw = std.mem.span(chars);
        var vbuf: [48]u8 = undefined;
        const shown = pretty(&vbuf, tag.key, raw);
        const line = std.fmt.bufPrint(buf[len..], "{s}\t{s}\n", .{ tag.name, shown }) catch break;
        len += line.len;
    }
    return buf[0..len];
}

/// EXIF values as people read them: "1/120 s", "f/1.9", "5.6 mm".
fn pretty(buf: []u8, key: [*:0]const u8, raw: []const u8) []const u8 {
    const k = std.mem.span(key);
    if (std.mem.eql(u8, k, "ExposureTime")) {
        const t = std.fmt.parseFloat(f64, raw) catch return raw;
        if (t > 0 and t < 0.3) return std.fmt.bufPrint(buf, "1/{d:.0} s", .{1 / t}) catch raw;
        return std.fmt.bufPrint(buf, "{d:.1} s", .{t}) catch raw;
    }
    if (std.mem.eql(u8, k, "FNumber")) {
        const f = std.fmt.parseFloat(f64, raw) catch return raw;
        return std.fmt.bufPrint(buf, "f/{d:.2}", .{f}) catch raw;
    }
    if (std.mem.eql(u8, k, "FocalLength")) {
        const f = ratio(raw) orelse return raw;
        return std.fmt.bufPrint(buf, "{d:.2} mm", .{f}) catch raw;
    }
    if (std.mem.eql(u8, k, "WhiteBalance")) return if (std.mem.eql(u8, raw, "0")) "Auto" else "Manual";
    return raw;
}

fn ratio(raw: []const u8) ?f64 {
    const slash = std.mem.indexOfScalar(u8, raw, '/') orelse return std.fmt.parseFloat(f64, raw) catch null;
    const a = std.fmt.parseFloat(f64, raw[0..slash]) catch return null;
    const b = std.fmt.parseFloat(f64, raw[slash + 1 ..]) catch return null;
    return if (b == 0) null else a / b;
}

/// Deletes the photo for good (used when the trash isn't available).
pub fn delete(env: jni.Env, id: i64) !void {
    try env.push(8);
    defer env.pop();
    _ = try env.callInt(store.resolver, delete_uri, &.{ jni.ref(try uriOf(env, id)), jni.ref(null), jni.ref(null) });
}

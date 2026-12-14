//! What the app remembers between runs, in a small file in its private storage:
//! one `name=value` line each.

const std = @import("std");
const log = @import("log.zig");
const linux = std.os.linux;

pub const Settings = struct {
    /// Lines dividing the picture in thirds.
    grid: bool = false,
    /// A line showing whether the phone is held level.
    level: bool = false,
    /// A raw DNG beside each JPEG.
    raw: bool = false,
    /// Selfies saved flipped left to right, as the screen shows them.
    mirror: bool = false,

    /// From `dir`/settings; defaults for anything missing.
    pub fn load(dir: [*:0]const u8) Settings {
        var out: Settings = .{};
        var path_buf: [512]u8 = undefined;
        const path = pathIn(&path_buf, dir) orelse return out;
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return out;
        const fd: i32 = @intCast(rc);
        defer _ = linux.close(fd);
        var buf: [1024]u8 = undefined;
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return out;
        var lines = std.mem.tokenizeScalar(u8, buf[0..n], '\n');
        while (lines.next()) |line| {
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[0..eq];
            const on = std.mem.eql(u8, line[eq + 1 ..], "1");
            inline for (@typeInfo(Settings).@"struct".field_names) |name| {
                if (std.mem.eql(u8, key, name)) @field(out, name) = on;
            }
        }
        return out;
    }

    /// Written whole to a new file, then renamed over the old one.
    pub fn save(self: Settings, dir: [*:0]const u8) void {
        var text_buf: [1024]u8 = undefined;
        var len: usize = 0;
        inline for (@typeInfo(Settings).@"struct".field_names) |name| {
            const line = std.fmt.bufPrint(text_buf[len..], "{s}={d}\n", .{ name, @intFromBool(@field(self, name)) }) catch return;
            len += line.len;
        }
        var path_buf: [512]u8 = undefined;
        var tmp_buf: [520]u8 = undefined;
        const path = pathIn(&path_buf, dir) orelse return;
        const tmp = std.mem.printSentinel(&tmp_buf, "{s}.new", .{path}, 0) catch return;
        _ = linux.mkdir(dir, 0o700);
        const rc = linux.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(rc) != .SUCCESS) {
            log.warn("settings: can't write {s}", .{tmp});
            return;
        }
        const fd: i32 = @intCast(rc);
        _ = linux.write(fd, &text_buf, len);
        _ = linux.fsync(fd);
        _ = linux.close(fd);
        _ = linux.rename(tmp, path);
    }
};

/// What the selfie camera's mirror button just chose, in words.
pub fn mirrorHint(on: bool) []const u8 {
    return if (on) "Mirrored · saved as you see it" else "Not mirrored · saved as others see you";
}

fn pathIn(buf: []u8, dir: [*:0]const u8) ?[:0]const u8 {
    return std.mem.printSentinel(buf, "{s}/settings", .{std.mem.span(dir)}, 0) catch null;
}

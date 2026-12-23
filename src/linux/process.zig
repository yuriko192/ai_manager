//! Looks up processes in /proc.
const std = @import("std");
const util = @import("../util.zig");
const Ctx = util.Ctx;
const Proc = util.Proc;

/// Reads /proc/<pid>/stat. Null if the process is gone.
pub fn get(ctx: Ctx, arena: std.mem.Allocator, pid: i64) ?Proc {
    if (pid <= 0) return null;
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
    // Files in /proc report a size of zero, so read until the end instead of trusting it.
    var file = std.Io.Dir.openFileAbsolute(ctx.io, path, .{}) catch return null;
    defer file.close(ctx.io);
    var buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(ctx.io, &buf);
    const data = reader.interface.allocRemaining(arena, .limited(4096)) catch return null;
    const open = std.mem.indexOfScalar(u8, data, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, data, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, data[close + 1 ..], ' ');
    var out: Proc = .{ .comm = data[open + 1 .. close], .ppid = 0, .session = 0, .start = 0 };
    var i: usize = 0;
    while (it.next()) |f| : (i += 1) switch (i) {
        1 => out.ppid = std.fmt.parseInt(i64, f, 10) catch return null,
        3 => out.session = std.fmt.parseInt(i64, f, 10) catch return null,
        19 => {
            out.start = std.fmt.parseInt(i64, f, 10) catch return null;
            return out;
        },
        else => {},
    };
    return null;
}

/// All processes.
pub fn pids(ctx: Ctx, arena: std.mem.Allocator) ![]const i64 {
    var dir = try std.Io.Dir.openDirAbsolute(ctx.io, "/proc", .{ .iterate = true });
    defer dir.close(ctx.io);
    var out: std.ArrayList(i64) = .empty;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        try out.append(arena, std.fmt.parseInt(i64, entry.name, 10) catch continue);
    }
    return out.items;
}

/// Whether this is a helper that Claude Code keeps running in a session of its own. None are known on Linux.
pub fn isHelper(_: Ctx, _: std.mem.Allocator, _: i64) bool {
    return false;
}

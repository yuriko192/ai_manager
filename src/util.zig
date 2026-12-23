const std = @import("std");

/// Shared state for one run of the program.
pub const Ctx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    env: *std.process.Environ.Map,
    data_dir: []const u8,

    pub fn now(ctx: Ctx) i64 {
        return std.Io.Timestamp.now(ctx.io, .real).toSeconds();
    }

    pub fn nowMs(ctx: Ctx) i64 {
        return std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
    }

    pub fn print(ctx: Ctx, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(ctx.arena, fmt, args);
        try std.Io.File.stdout().writeStreamingAll(ctx.io, s);
    }

    pub fn home(ctx: Ctx) ![]const u8 {
        return ctx.env.get("HOME") orelse error.NoHome;
    }

    pub fn claudeDir(ctx: Ctx, arena: std.mem.Allocator) ![]const u8 {
        if (ctx.env.get("CLAUDE_CONFIG_DIR")) |d| if (d.len > 0) return d;
        return std.fs.path.join(arena, &.{ try ctx.home(), ".claude" });
    }
};

pub fn dataDir(arena: std.mem.Allocator, env: *std.process.Environ.Map) ![]const u8 {
    if (env.get("AIM_DATA_DIR")) |d| if (d.len > 0) return d;
    if (env.get("XDG_DATA_HOME")) |d| if (d.len > 0) return std.fs.path.join(arena, &.{ d, "aim" });
    return std.fs.path.join(arena, &.{ env.get("HOME") orelse return error.NoHome, ".local/share/aim" });
}

pub fn dbPath(arena: std.mem.Allocator, data_dir: []const u8) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "{s}/aim.db", .{data_dir}, 0);
}

/// One line of printable text, cut to `max` bytes at a character boundary.
pub fn clean(arena: std.mem.Allocator, s: []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = true;
    const valid = std.unicode.utf8ValidateSlice(s);
    for (s) |c| {
        if (c <= ' ' or c == 0x7f or (!valid and c >= 0x80)) {
            if (!space) try out.append(arena, ' ');
            space = true;
        } else {
            try out.append(arena, c);
            space = false;
        }
        if (out.items.len > max) break;
    }
    var len = @min(out.items.len, max);
    if (len < out.items.len) while (len > 0 and out.items[len] & 0xC0 == 0x80) : (len -= 1) {};
    return std.mem.trim(u8, out.items[0..len], " ");
}

pub fn uuid(io: std.Io, arena: std.mem.Allocator) ![]const u8 {
    var b: [16]u8 = undefined;
    std.Io.random(io, &b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    return std.fmt.allocPrint(arena, "{x}-{x}-{x}-{x}-{x}", .{ b[0..4], b[4..6], b[6..8], b[8..10], b[10..16] });
}

pub const Proc = struct { comm: []const u8, ppid: i64, session: i64, start: i64 };

/// Reads /proc/<pid>/stat. Null if the process is gone.
pub fn proc(ctx: Ctx, arena: std.mem.Allocator, pid: i64) ?Proc {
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

/// True if the recorded process still runs. The start time guards against pid reuse.
pub fn alive(ctx: Ctx, arena: std.mem.Allocator, pid: i64, start: i64) bool {
    const p = proc(ctx, arena, pid) orelse return false;
    return p.start == start;
}

/// Whether the agent with this process runs a command, also one in the background. True
/// if that is unknown. Claude Code starts each command in a session of its own, unlike
/// helpers such as MCP servers, which run as long as the agent does.
pub fn runsCommand(ctx: Ctx, arena: std.mem.Allocator, pid: i64, start: i64) bool {
    const agent = proc(ctx, arena, pid) orelse return true;
    if (agent.start != start) return true;
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, "/proc", .{ .iterate = true }) catch return true;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch return true) |entry| {
        const child = std.fmt.parseInt(i64, entry.name, 10) catch continue;
        const p = proc(ctx, arena, child) orelse continue;
        if (p.ppid == pid and p.session != agent.session) return true;
    }
    return false;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

const std = @import("std");
const process = @import("platform.zig").process;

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

    pub fn agyConfigDir(ctx: Ctx, arena: std.mem.Allocator) ![]const u8 {
        if (ctx.env.get("AGY_CONFIG_DIR")) |d| if (d.len > 0) return d;
        return std.fs.path.join(arena, &.{ try ctx.home(), ".gemini", "config" });
    }

    pub fn agyCliDir(ctx: Ctx, arena: std.mem.Allocator) ![]const u8 {
        if (ctx.env.get("AGY_CLI_DIR")) |d| if (d.len > 0) return d;
        return std.fs.path.join(arena, &.{ try ctx.home(), ".gemini", "antigravity-cli" });
    }

    pub fn jcodeDir(ctx: Ctx, arena: std.mem.Allocator) ![]const u8 {
        if (ctx.env.get("JCODE_HOME")) |d| if (d.len > 0) return d;
        return std.fs.path.join(arena, &.{ try ctx.home(), ".jcode" });
    }

    pub fn ompDir(ctx: Ctx, arena: std.mem.Allocator) ![]const u8 {
        if (ctx.env.get("PI_CODING_AGENT_DIR")) |d| if (d.len > 0) return d;
        return std.fs.path.join(arena, &.{ try ctx.home(), ".omp", "agent" });
    }
};

/// The name of this computer, such as `Ivan-Wijaya.local`.
pub fn hostName(arena: std.mem.Allocator) ?[]const u8 {
    var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const raw = std.posix.gethostname(&buf) catch return null;
    const name = clean(arena, raw, 64) catch return null;
    return if (name.len == 0) null else name;
}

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

/// The ID of a session in lowercase, or null if this is something else.
pub fn sessionId(s: []const u8) ?[36]u8 {
    if (s.len != 36) return null;
    for (s, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return null,
        else => if (!std.ascii.isHex(c)) return null,
    };
    var id: [36]u8 = undefined;
    return std.ascii.lowerString(&id, s)[0..36].*;
}

/// Whether this looks like a jcode session ID, which becomes part of a path.
pub fn jcodeSessionId(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "session_")) return false;
    if (s.len < "session_x_x_x".len or s.len > 128) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

pub const Proc = struct { comm: []const u8, ppid: i64, session: i64, start: i64 };

/// Null if the process is gone.
pub const proc = process.get;

/// True if the recorded process still runs. The start time guards against pid reuse.
pub fn alive(ctx: Ctx, arena: std.mem.Allocator, pid: i64, start: i64) bool {
    const p = proc(ctx, arena, pid) orelse return false;
    return p.start == start;
}

/// Whether the agent with this process runs a command, also one in the background. Null
/// if that is unknown. Claude Code starts each command in a session of its own, unlike
/// helpers such as MCP servers, which run as long as the agent does.
pub fn runsCommand(ctx: Ctx, arena: std.mem.Allocator, pid: i64, start: i64) ?bool {
    const agent = proc(ctx, arena, pid) orelse return null;
    if (agent.start != start) return null;
    for (process.pids(ctx, arena) catch return null) |child| {
        const p = proc(ctx, arena, child) orelse continue;
        if (p.ppid == pid and p.session != agent.session and !process.isHelper(ctx, arena, child)) return true;
    }
    return false;
}

/// The path of a program on the PATH, or null.
pub fn findProgram(ctx: Ctx, arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, ctx.env.get("PATH") orelse "", ':');
    while (dirs.next()) |dir| {
        const path = try std.fs.path.join(arena, &.{ dir, name });
        std.Io.Dir.cwd().access(ctx.io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return null;
}

/// Null if the file is missing or looks different.
pub fn readJson(comptime T: type, ctx: Ctx, arena: std.mem.Allocator, path: []const u8) ?T {
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(16 << 20)) catch return null;
    return std.json.parseFromSliceLeaky(T, arena, data, .{ .ignore_unknown_fields = true }) catch null;
}

pub const Output = enum { inherit, ignore };

/// Runs the program and returns whether it succeeded.
pub fn succeeds(ctx: Ctx, argv: []const []const u8, output: Output) !bool {
    var child = try switch (output) {
        .inherit => std.process.spawn(ctx.io, .{ .argv = argv }),
        .ignore => std.process.spawn(ctx.io, .{ .argv = argv, .stdout = .ignore, .stderr = .ignore }),
    };
    const term = try child.wait(ctx.io);
    return term.success();
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

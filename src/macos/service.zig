//! The web server as a launchd agent.
//!
//! launchd starts everything in ~/Library/LaunchAgents at login. The service must not start before the user asks for it,
//! so its file is in another folder. A link in LaunchAgents makes it start at login.
const std = @import("std");
const util = @import("../util.zig");
const Ctx = util.Ctx;

const name = "aim";

/// The size of the log before this start.
pub const Started = struct { log_size: u64 };

/// Null if it could not start. The server may need a moment before it answers.
pub fn start(ctx: Ctx) !?Started {
    // A server that stopped after an error is still loaded.
    if (!try stop(ctx)) return null;
    const started: Started = .{ .log_size = logSize(ctx) };
    if (!try util.succeeds(ctx, &.{ "launchctl", "bootstrap", try domain(ctx), try file(ctx) }, .inherit)) return null;
    for (0..100) |_| {
        const job = try find(ctx) orelse break;
        if (job.pid != null or job.exited) break;
        try ctx.io.sleep(.fromMilliseconds(50), .awake);
    }
    return started;
}

pub fn stop(ctx: Ctx) !bool {
    if (try find(ctx) == null) return true;
    // It can report an error while the server is still stopping, so only the result counts.
    _ = try util.succeeds(ctx, &.{ "launchctl", "bootout", try target(ctx) }, .ignore);
    // launchd kills a server that does not stop within 20 seconds.
    for (0..500) |_| {
        if (try find(ctx) == null) return true;
        try ctx.io.sleep(.fromMilliseconds(50), .awake);
    }
    try ctx.print("launchd could not stop the server.\n", .{});
    return false;
}

/// Does not start or stop the server now.
pub fn setStartAtLogin(ctx: Ctx, on: bool) !bool {
    const cwd = std.Io.Dir.cwd();
    const folder = try std.fs.path.join(ctx.arena, &.{ try ctx.home(), "Library/LaunchAgents" });
    const link = try std.fs.path.join(ctx.arena, &.{ folder, name ++ ".plist" });
    cwd.deleteFile(ctx.io, link) catch |e| if (e != error.FileNotFound) return e;
    if (!on) return true;
    try cwd.createDirPath(ctx.io, folder);
    // Not a copy, so that the next `make install` also changes what starts at login.
    try cwd.symLink(ctx.io, try file(ctx), link, .{});
    return true;
}

pub fn isRunning(ctx: Ctx) !bool {
    const job = try find(ctx) orelse return false;
    return job.pid != null;
}

pub fn hasFailed(ctx: Ctx) !bool {
    const job = try find(ctx) orelse return false;
    return job.pid == null and job.exited;
}

/// When the running server started, for the user.
pub fn since(ctx: Ctx) ![]const u8 {
    const job = try find(ctx) orelse return "";
    const r = try std.process.run(ctx.arena, ctx.io, .{ .argv = &.{ "ps", "-o", "lstart=", "-p", job.pid orelse return "" } });
    return std.mem.trim(u8, r.stdout, " \n");
}

/// The installed command. Null if the service is not installed.
pub fn arguments(ctx: Ctx) !?[]const []const u8 {
    const path = try file(ctx);
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch return null;
    const r = try std.process.run(ctx.arena, ctx.io, .{
        .argv = &.{ "plutil", "-extract", "ProgramArguments", "json", "-o", "-", path },
    });
    if (!r.term.success()) return null;
    return std.json.parseFromSliceLeaky([]const []const u8, ctx.arena, r.stdout, .{}) catch null;
}

/// Prints the last messages since this start.
pub fn printMessages(ctx: Ctx, started: Started) !void {
    if (logSize(ctx) <= started.log_size) return;
    const from = try std.fmt.allocPrint(ctx.arena, "+{d}", .{started.log_size + 1});
    const r = try std.process.run(ctx.arena, ctx.io, .{ .argv = &.{ "tail", "-c", from, try logFile(ctx) } });
    const text = std.mem.trimEnd(u8, r.stdout, "\n");
    var at = text.len;
    for (0..15) |_| at = std.mem.lastIndexOfScalar(u8, text[0..at], '\n') orelse {
        at = 0;
        break;
    };
    try ctx.print("{s}\n", .{std.mem.trimStart(u8, text[at..], "\n")});
}

/// `args` are options for tail.
pub fn logs(ctx: Ctx, args: []const [:0]const u8) !void {
    const path = try logFile(ctx);
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch return ctx.print("No messages yet\n", .{});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, "tail");
    // tail refuses a second number of lines.
    const only_follows = for (args) |a| {
        if (!std.ascii.eqlIgnoreCase(a, "-f")) break false;
    } else true;
    if (only_follows) try argv.appendSlice(ctx.arena, &.{ "-n", "100" });
    for (args) |a| try argv.append(ctx.arena, a);
    try argv.append(ctx.arena, path);
    return std.process.replace(ctx.io, .{ .argv = argv.items });
}

/// What to put before a command that starts the tmux server. Nothing, because AbandonProcessGroup in the service's file
/// keeps launchd from stopping what the server started.
pub fn detach(_: Ctx) []const []const u8 {
    return &.{};
}

const Job = struct {
    pid: ?[]const u8 = null,
    exited: bool = false,
};

/// Null if the service is not loaded.
fn find(ctx: Ctx) !?Job {
    const r = try std.process.run(ctx.arena, ctx.io, .{ .argv = &.{ "launchctl", "print", try target(ctx) } });
    if (!r.term.success()) return null;
    var job: Job = .{};
    var lines = std.mem.tokenizeScalar(u8, r.stdout, '\n');
    while (lines.next()) |line| {
        // Lines with more tabs belong to a part of the service, such as a socket.
        if (std.mem.cutPrefix(u8, line, "\tpid = ")) |pid| job.pid = pid;
        if (std.mem.cutPrefix(u8, line, "\tlast exit code = ")) |code| {
            if (!std.mem.eql(u8, code, "(never exited)")) job.exited = true;
        }
        if (std.mem.startsWith(u8, line, "\tlast terminating signal = ")) job.exited = true;
    }
    return job;
}

/// The user's graphical login. Named in full, so that it is also found from SSH.
fn domain(ctx: Ctx) ![]const u8 {
    return std.fmt.allocPrint(ctx.arena, "gui/{d}", .{std.c.getuid()});
}

fn target(ctx: Ctx) ![]const u8 {
    return std.fmt.allocPrint(ctx.arena, "{s}/" ++ name, .{try domain(ctx)});
}

/// `make install` writes it.
fn file(ctx: Ctx) ![]const u8 {
    return std.fs.path.join(ctx.arena, &.{ try ctx.home(), "Library/Application Support/aim/aim.plist" });
}

/// The service's file has the same path.
fn logFile(ctx: Ctx) ![]const u8 {
    return std.fs.path.join(ctx.arena, &.{ try ctx.home(), "Library/Logs/aim.log" });
}

fn logSize(ctx: Ctx) u64 {
    const path = logFile(ctx) catch return 0;
    const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return 0;
    return stat.size;
}

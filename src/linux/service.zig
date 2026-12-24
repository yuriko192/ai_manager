//! The web server as a systemd user service.
const std = @import("std");
const util = @import("../util.zig");
const Ctx = util.Ctx;

const name = "aim";

pub const Started = struct {};

/// Null if it could not start. The server may need a moment before it answers.
pub fn start(ctx: Ctx) !?Started {
    // systemd refuses to start a service that failed too often. This clears the count.
    _ = try systemctl(ctx, &.{ "reset-failed", name }, .ignore);
    return if (try systemctl(ctx, &.{ "start", name }, .inherit)) .{} else null;
}

pub fn stop(ctx: Ctx) !bool {
    return systemctl(ctx, &.{ "stop", name }, .inherit);
}

/// Stays set after a reboot. Does not start or stop the server now.
pub fn setStartAtLogin(ctx: Ctx, on: bool) !bool {
    return systemctl(ctx, &.{ "--quiet", if (on) "enable" else "disable", name }, .inherit);
}

pub fn isRunning(ctx: Ctx) !bool {
    return systemctl(ctx, &.{ "--quiet", "is-active", name }, .ignore);
}

pub fn hasFailed(ctx: Ctx) !bool {
    return systemctl(ctx, &.{ "--quiet", "is-failed", name }, .ignore);
}

/// When the running server started, for the user.
pub fn since(ctx: Ctx) ![]const u8 {
    return property(ctx, "ActiveEnterTimestamp");
}

/// The installed command. Null if the service is not installed.
pub fn arguments(ctx: Ctx) !?[]const []const u8 {
    const command = try property(ctx, "ExecStart");
    if (command.len == 0) return null;
    var out: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, command, ' ');
    while (words.next()) |word| try out.append(ctx.arena, word);
    return out.items;
}

/// Prints the last messages since this start.
pub fn printMessages(ctx: Ctx, _: Started) !void {
    const this_start = try std.fmt.allocPrint(ctx.arena, "_SYSTEMD_INVOCATION_ID={s}", .{try property(ctx, "InvocationID")});
    _ = try util.succeeds(ctx, &.{ "journalctl", "--user", "--no-pager", "--output=cat", "--lines=15", this_start }, .inherit);
}

/// `args` are options for journalctl.
pub fn logs(ctx: Ctx, args: []const [:0]const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{ "journalctl", "--user", "--unit=" ++ name, "--no-pager", "--no-hostname", "--lines=100" });
    for (args) |a| try argv.append(ctx.arena, a);
    return std.process.replace(ctx.io, .{ .argv = argv.items });
}

/// What to put before a command that starts the tmux server.
///
/// tmux ties each pane to the systemd unit that the server started in. If that is the service of `aim serve`, `aim stop`
/// and `aim restart` also stop all agents, so the server gets a unit of its own.
pub fn detach(ctx: Ctx) []const []const u8 {
    if (!isService(ctx)) return &.{};
    return &.{
        "systemd-run",             "--user",                                   "--scope", "--quiet", "--collect",
        // Folders can contain a `$`.
        "--expand-environment=no", "--description=tmux server with AI agents", "--",
    };
}

/// Whether systemd started this process. Its children inherit the variable, but have another process ID.
fn isService(ctx: Ctx) bool {
    const pid = std.fmt.parseInt(i64, ctx.env.get("SYSTEMD_EXEC_PID") orelse return false, 10) catch return false;
    return pid == std.c.getpid();
}

fn property(ctx: Ctx, key: []const u8) ![]const u8 {
    const r = try std.process.run(ctx.arena, ctx.io, .{
        .argv = &.{ "systemctl", "--user", "show", name, "--value", "--property", key },
    });
    return std.mem.trim(u8, r.stdout, " \n");
}

fn systemctl(ctx: Ctx, args: []const []const u8, output: util.Output) !bool {
    return util.succeeds(ctx, try std.mem.concat(ctx.arena, []const u8, &.{ &.{ "systemctl", "--user" }, args }), output);
}

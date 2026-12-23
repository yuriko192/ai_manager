//! Starts Claude Code from a shell, in a tmux session, so that aim can show and control it.
const std = @import("std");
const settings = @import("settings.zig");
const tmux = @import("tmux.zig");
const util = @import("util.zig");
const vaxis = @import("vaxis");
const Ctx = util.Ctx;

/// The program on the PATH, or null.
pub fn find(ctx: Ctx, arena: std.mem.Allocator) !?[]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, ctx.env.get("PATH") orelse "", ':');
    while (dirs.next()) |dir| {
        const path = try std.fs.path.join(arena, &.{ dir, "claude" });
        std.Io.Dir.cwd().access(ctx.io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return null;
}

/// `args` are those of Claude Code.
pub fn run(ctx: Ctx, args: []const [:0]const u8) !void {
    const claude = try find(ctx, ctx.arena) orelse {
        try ctx.print("aim claude: `claude` was not found on your PATH.\n", .{});
        std.process.exit(127);
    };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, claude);
    for (args) |a| try argv.append(ctx.arena, a);

    if (!try isConversation(ctx, args)) return std.process.replace(ctx.io, .{ .argv = argv.items });
    if (!settings.installed(ctx)) try ctx.print("Hooks are not installed, so aim cannot see this agent. Run: aim hooks install\n", .{});

    const session = try tmux.newName(ctx, ctx.arena);
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.arena);
    const created = tmux.create(ctx, ctx.arena, session, cwd, argv.items, ctx.env) catch |err| switch (err) {
        // tmux is not installed.
        error.FileNotFound => return std.process.replace(ctx.io, .{ .argv = argv.items }),
        else => return err,
    };
    if (!created.ok) {
        try ctx.print("aim claude: tmux: {s}\n", .{created.err});
        std.process.exit(1);
    }

    // The agent changes the title of the terminal. This brings back the old one.
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(ctx.io, vaxis.ctlseqs.title_push);
    const target = try std.fmt.allocPrint(ctx.arena, "={s}", .{session});
    var child = try std.process.spawn(ctx.io, .{ .argv = &.{ "tmux", "attach-session", "-t", target } });
    _ = try child.wait(ctx.io);
    try stdout.writeStreamingAll(ctx.io, vaxis.ctlseqs.title_pop);

    if ((try tmux.run(ctx, ctx.arena, &.{ "has-session", "-t", target })).ok)
        try ctx.print("The agent keeps running. Run `aim` to open it again.\n", .{});
}

/// False for everything that must run without tmux, such as scripts and `claude mcp`.
fn isConversation(ctx: Ctx, args: []const [:0]const u8) !bool {
    if (!try std.Io.File.stdin().isTty(ctx.io) or !try std.Io.File.stdout().isTty(ctx.io)) return false;
    // It already runs in tmux, where aim can find it.
    if (ctx.env.get("TMUX") != null) return false;
    for (args) |arg| {
        for ([_][]const u8{ "-p", "--print", "-h", "--help", "-v", "--version", "--bg", "--background", "--tmux" }) |option|
            if (std.mem.eql(u8, arg, option)) return false;
    }
    // One plain word is a command, such as `mcp`. New versions of Claude Code add more, so there is no list here. A
    // prompt of one word also ends up here, and works.
    if (args.len == 0 or args[0].len == 0) return true;
    for (args[0]) |c| if (!std.ascii.isLower(c) and c != '-') return true;
    return args[0][0] == '-';
}

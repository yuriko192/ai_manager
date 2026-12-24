const std = @import("std");
const agent = @import("agent.zig");
const claude = @import("claude.zig");
const daemon = @import("daemon.zig");
const history = @import("history.zig");
const pair = @import("pair.zig");
const serve = @import("serve.zig");
const settings = @import("settings.zig");
const util = @import("util.zig");
const ui = @import("ui.zig");
const Db = @import("db.zig").Db;

pub const std_options: std.Options = .{ .log_level = .err };

const help =
    \\aim: find, open and start AI agents.
    \\
    \\  aim                    Open the TUI
    \\  aim scan               Open the agent of a printed card: scan its QR code with the camera (macOS)
    \\  aim history            Show the commits of the jj repository in this folder, and open the agents behind them
    \\  aim list               Print all agents
    \\  aim groups             Print existing groups
    \\
    \\  aim claude [...]       Start Claude Code so that aim and other devices can control it.
    \\                         Takes the options of Claude Code
    \\
    \\  aim start              Let other devices control the agents: start the web server in the background.
    \\                         On Linux it then also starts at every login, until aim stop
    \\  aim stop               Stop it
    \\  aim restart            Stop it and start it again
    \\  aim status             Show whether it is running
    \\  aim logs               Show its last messages. Add -f to follow them
    \\  aim serve [--host <IP address>] [--port <number>]
    \\                         Start the web server in this terminal
    \\  aim pair [--host <name or IP address>] [--port <number>]
    \\                         Show a QR code that lets an app on another device control the agents
    \\  aim devices            Print the paired devices
    \\  aim unpair <number>    Lock out a device. The number comes from aim devices
    \\
    \\  aim register --title <text> [--ticket <key>] [--group <name>] [--summary <text>] [--session <id>]
    \\                         Used by agents to say what they are working on. A Jira ticket becomes the
    \\                         group, and tprint prints its card if it is installed. Without a ticket,
    \\                         nothing is printed
    \\  aim hooks install      Add hooks to Claude Code's settings (shows the changes first)
    \\  aim hooks uninstall    Remove them
    \\  aim hook <event>       Used by the hooks
    \\  aim pick <client> <session>
    \\                         Used by the button for all agents in the tmux status bar
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cmd: []const u8 = if (args.len > 1) args[1] else "";
    if (std.mem.eql(u8, cmd, "hook")) {
        runHook(init, args) catch {};
        return;
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h"))
        return std.Io.File.stdout().writeStreamingAll(init.io, help);

    const ctx, const db = try open(init);
    defer db.close();
    const sub: []const u8 = if (args.len > 2) args[2] else "";

    if (cmd.len == 0) {
        try ui.run(ctx, db, .{});
    } else if (std.mem.eql(u8, cmd, "scan")) {
        try ui.run(ctx, db, .{ .scan = true });
    } else if (std.mem.eql(u8, cmd, "pick") and args.len == 4) {
        try ui.run(ctx, db, .{ .pick = .{ .client = args[2], .session = args[3] } });
    } else if (std.mem.eql(u8, cmd, "history")) {
        try history.run(ctx, db);
    } else if (std.mem.eql(u8, cmd, "register")) {
        try agent.register(ctx, db, args[2..]);
    } else if (std.mem.eql(u8, cmd, "groups")) {
        try agent.printGroups(ctx, db);
    } else if (std.mem.eql(u8, cmd, "list")) {
        try ui.printList(ctx, db);
    } else if (std.mem.eql(u8, cmd, "serve")) {
        try serve.run(ctx, args[2..]);
    } else if (std.mem.eql(u8, cmd, "claude")) {
        try claude.run(ctx, args[2..]);
    } else if (std.mem.eql(u8, cmd, "pair")) {
        try pair.run(ctx, db, args[2..]);
    } else if (std.mem.eql(u8, cmd, "devices")) {
        try pair.printDevices(ctx, db);
    } else if (std.mem.eql(u8, cmd, "unpair")) {
        try pair.unpair(ctx, db, args[2..]);
    } else if (std.meta.stringToEnum(daemon.Command, cmd)) |command| {
        try daemon.run(ctx, command, args[2..]);
    } else if (std.mem.eql(u8, cmd, "hooks") and std.mem.eql(u8, sub, "install")) {
        try settings.change(ctx, true, args.len > 3 and std.mem.eql(u8, args[3], "--yes"));
    } else if (std.mem.eql(u8, cmd, "hooks") and std.mem.eql(u8, sub, "uninstall")) {
        try settings.change(ctx, false, args.len > 3 and std.mem.eql(u8, args[3], "--yes"));
    } else {
        try std.Io.File.stdout().writeStreamingAll(init.io, help);
        std.process.exit(2);
    }
}

fn runHook(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len < 3) return;
    const ctx, const db = try open(init);
    defer db.close();
    try agent.hook(ctx, db, args[2]);
}

fn open(init: std.process.Init) !struct { util.Ctx, Db } {
    const arena = init.arena.allocator();
    const ctx: util.Ctx = .{
        .io = init.io,
        .gpa = init.gpa,
        .arena = arena,
        .env = init.environ_map,
        .data_dir = try util.dataDir(arena, init.environ_map),
    };
    // Prompts are stored here, so keep it private to the user.
    _ = try std.Io.Dir.cwd().createDirPathStatus(init.io, ctx.data_dir, .fromMode(0o700));
    return .{ ctx, try Db.open(try util.dbPath(arena, ctx.data_dir)) };
}

test {
    _ = @import("conversation.zig");
    _ = @import("folders.zig");
    _ = @import("regex.zig");
}

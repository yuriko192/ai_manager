const std = @import("std");
const agent = @import("agent.zig");
const daemon = @import("daemon.zig");
const history = @import("history.zig");
const pair = @import("pair.zig");
const program = @import("program.zig");
const serve = @import("serve.zig");
const settings = @import("settings.zig");
const tprint = @import("tprint.zig");
const util = @import("util.zig");
const ui = @import("ui.zig");
const Db = @import("db.zig").Db;
const Kind = @import("db.zig").Kind;

pub const std_options: std.Options = .{ .log_level = .err };

const help =
    \\aim: find, open and start AI agents.
    \\
    \\  aim                    Open the TUI
    \\  aim scan               Scan the QR code of an agent with the camera, and open that agent (macOS)
    \\  aim history            Show the commits of the jj repository in this folder, and open the agents behind them
    \\  aim list               Print all agents
    \\  aim groups             Print existing groups
    \\
    \\  aim claude [...]       Start Claude Code so that aim and other devices can control it.
    \\                         Takes the options of Claude Code
    \\  aim agy [...]          Start Antigravity CLI so that aim and other devices can control it.
    \\                         Takes the options of agy
    \\  aim jcode [...]        Start Jcode so that aim and other devices can control it.
    \\                         Takes the options of jcode
    \\  aim omp [...]          Start OMP so that aim and other devices can control it.
    \\                         Takes the options of omp
    \\
    \\  aim start              Let other devices control the agents: start the web server in the background.
    \\                         It then also starts at every login, until aim stop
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
    \\                         group
    \\  aim hooks install [claude|agy|jcode|omp] [--yes]
    \\                         Add hooks to Claude Code, Antigravity, Jcode and/or OMP (shows changes first)
    \\  aim hooks uninstall [claude|agy|jcode|omp] [--yes]
    \\                         Remove them
    \\  aim hook [claude|agy|jcode|omp] <event>
    \\                         Used by the hooks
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
        return printHelp(try context(init));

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
        try program.run(ctx, .claude, args[2..]);
    } else if (std.mem.eql(u8, cmd, "agy")) {
        try program.run(ctx, .agy, args[2..]);
    } else if (std.mem.eql(u8, cmd, "jcode")) {
        try program.run(ctx, .jcode, args[2..]);
    } else if (std.mem.eql(u8, cmd, "omp")) {
        try program.run(ctx, .omp, args[2..]);
    } else if (std.mem.eql(u8, cmd, "pair")) {
        try pair.run(ctx, db, args[2..]);
    } else if (std.mem.eql(u8, cmd, "devices")) {
        try pair.printDevices(ctx, db);
    } else if (std.mem.eql(u8, cmd, "unpair")) {
        try pair.unpair(ctx, db, args[2..]);
    } else if (std.meta.stringToEnum(daemon.Command, cmd)) |command| {
        try daemon.run(ctx, command, args[2..]);
    } else if (std.mem.eql(u8, cmd, "hooks") and (std.mem.eql(u8, sub, "install") or std.mem.eql(u8, sub, "uninstall"))) {
        var target: ?Kind = null;
        var yes = false;
        for (args[3..]) |a| {
            if (std.mem.eql(u8, a, "--yes")) {
                yes = true;
            } else if (Kind.parse(a)) |k| {
                if (target != null) {
                    try printHelp(ctx);
                    std.process.exit(2);
                }
                target = k;
            } else {
                try printHelp(ctx);
                std.process.exit(2);
            }
        }
        try settings.change(ctx, target, std.mem.eql(u8, sub, "install"), yes);
    } else {
        try printHelp(ctx);
        std.process.exit(2);
    }
}

fn printHelp(ctx: util.Ctx) !void {
    try ctx.print("{s}{s}", .{ help, if (tprint.available(ctx)) tprint.help else "" });
}

fn runHook(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len < 3) return;
    const ctx, const db = try open(init);
    defer db.close();
    if (args.len >= 4) if (Kind.parse(args[2])) |kind| {
        return agent.hook(ctx, db, kind, args[3], args[4..]);
    };
    try agent.hook(ctx, db, .claude, args[2], args[3..]);
}

fn context(init: std.process.Init) !util.Ctx {
    const arena = init.arena.allocator();
    return .{
        .io = init.io,
        .gpa = init.gpa,
        .arena = arena,
        .env = init.environ_map,
        .data_dir = try util.dataDir(arena, init.environ_map),
    };
}

fn open(init: std.process.Init) !struct { util.Ctx, Db } {
    const ctx = try context(init);
    // Prompts are stored here, so keep it private to the user.
    _ = try std.Io.Dir.cwd().createDirPathStatus(init.io, ctx.data_dir, .fromMode(0o700));
    return .{ ctx, try Db.open(try util.dbPath(ctx.arena, ctx.data_dir)) };
}

test {
    _ = @import("conversation.zig");
    _ = @import("folders.zig");
    _ = @import("pair.zig");
    _ = @import("regex.zig");
    _ = @import("tailscale.zig");
}

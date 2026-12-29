//! Starts an agent CLI from a shell, in a tmux session, so that aim can show and control it.
const std = @import("std");
const Kind = @import("db.zig").Kind;
const settings = @import("settings.zig");
const tmux = @import("tmux.zig");
const util = @import("util.zig");
const vaxis = @import("vaxis");
const Ctx = util.Ctx;

/// The program on the PATH, or null.
pub fn find(ctx: Ctx, arena: std.mem.Allocator, kind: Kind) !?[]const u8 {
    return util.findProgram(ctx, arena, kind.program());
}

/// `args` are those of the agent CLI.
pub fn run(ctx: Ctx, kind: Kind, args: []const [:0]const u8) !void {
    const bin = try find(ctx, ctx.arena, kind) orelse {
        try ctx.print("aim {s}: `{s}` was not found on your PATH.\n", .{ kind.program(), kind.program() });
        std.process.exit(127);
    };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, bin);
    if (!try isConversation(ctx, kind, args)) {
        for (args) |a| try argv.append(ctx.arena, a);
        return std.process.replace(ctx.io, .{ .argv = argv.items });
    }
    if (kind == .agy and !hasServerFlag(args)) try argv.append(ctx.arena, "--no-server");
    for (args) |a| try argv.append(ctx.arena, a);

    if (!settings.installed(ctx, kind))
        try ctx.print("Hooks are not installed, so aim cannot see this agent. Run: aim hooks install {s}\n", .{kind.program()});

    const session = try tmux.newName(ctx, ctx.arena);
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.arena);
    const created = tmux.create(ctx, ctx.arena, session, cwd, argv.items, ctx.env) catch |err| switch (err) {
        // tmux is not installed.
        error.FileNotFound => return std.process.replace(ctx.io, .{ .argv = argv.items }),
        else => return err,
    };
    if (!created.ok) {
        try ctx.print("aim {s}: tmux: {s}\n", .{ kind.program(), created.err });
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

fn hasServerFlag(args: []const [:0]const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--no-server") or std.mem.eql(u8, arg, "--server")) return true;
    }
    return false;
}

/// False for everything that must run without tmux, such as scripts and subcommands.
fn isConversation(ctx: Ctx, kind: Kind, args: []const [:0]const u8) !bool {
    if (!try std.Io.File.stdin().isTty(ctx.io) or !try std.Io.File.stdout().isTty(ctx.io)) return false;
    // It already runs in tmux, where aim can find it.
    if (ctx.env.get("TMUX") != null) return false;
    switch (kind) {
        .claude => {
            for (args) |arg| {
                for ([_][]const u8{ "-p", "--print", "-h", "--help", "-v", "--version", "--bg", "--background", "--tmux" }) |option|
                    if (std.mem.eql(u8, arg, option)) return false;
            }
            // One plain word is a command, such as `mcp`. New versions of Claude Code add more, so there is no list here. A
            // prompt of one word also ends up here, and works.
            if (args.len == 0 or args[0].len == 0) return true;
            for (args[0]) |c| if (!std.ascii.isLower(c) and c != '-') return true;
            return args[0][0] == '-';
        },
        .agy => {
            for (args) |arg| {
                for ([_][]const u8{
                    "-p",
                    "--print",
                    "--prompt",
                    "-h",
                    "--help",
                    "-v",
                    "--version",
                    "--hub",
                    "--remote-control",
                }) |option|
                    if (std.mem.eql(u8, arg, option)) return false;
            }
            if (args.len > 0) {
                for ([_][]const u8{
                    "acp",
                    "agent",
                    "agents",
                    "agentview",
                    "changelog",
                    "conversations",
                    "help",
                    "install",
                    "login",
                    "logout",
                    "mcp",
                    "mic-serve",
                    "models",
                    "plugin",
                    "plugins",
                    "remote-control",
                    "server",
                    "update",
                    "usage",
                }) |sub|
                    if (std.mem.eql(u8, args[0], sub)) return false;
            }
            return true;
        },
        .jcode => {
            for (args) |arg| {
                for ([_][]const u8{ "-h", "--help", "-V", "--version" }) |option|
                    if (std.mem.eql(u8, arg, option)) return false;
            }
            if (args.len > 0 and args[0].len > 0 and args[0][0] != '-') {
                for ([_][]const u8{
                    "account",      "acp",            "ambient",         "api-bridge",
                    "auth",         "auth-test",      "browser",         "cloud",
                    "companion",    "connect",        "debug",           "dictate",
                    "help",         "login",          "mcp",             "memory",
                    "menubar",      "mobile",         "model",           "pair",
                    "permissions",  "provider",       "provider-doctor", "provider-test-coverage",
                    "repl",         "replay",         "restart",         "run",
                    "self-dev",     "serve",          "server",          "session",
                    "setup-hotkey", "setup-launcher", "telemetry",       "transcript",
                    "update",       "usage",          "version",
                }) |sub|
                    if (std.mem.eql(u8, args[0], sub)) return false;
            }
            return true;
        },
        .omp => {
            for (args) |arg| {
                for ([_][]const u8{ "-p", "--print", "-h", "--help", "-v", "--version", "--export" }) |option|
                    if (std.mem.eql(u8, arg, option)) return false;
            }
            if (args.len > 0 and args[0].len > 0 and args[0][0] != '-') {
                for ([_][]const u8{
                    "acp",          "agents",     "anonymize",     "auth",          "auth-broker",
                    "auth-gateway", "bash",       "bench",         "browser-relay", "cleanse",
                    "clip",         "collab",     "commit",        "completions",   "compress",
                    "config",       "debug",      "dry-balance",   "find",          "gallery",
                    "gc",           "git",        "grep",          "grievances",    "if-bench",
                    "images",       "install",    "join",          "login",         "models",
                    "mv",           "play",       "plugin",        "predict",       "ps",
                    "read",         "render",     "render-system", "say",           "search",
                    "secrets",      "session",    "setup",         "sh",            "share",
                    "shell",        "size-bench", "skill",         "spot",          "ssh",
                    "stats",        "stream",     "tiny-models",   "token",         "toks",
                    "ttsr",         "update",     "usage",         "wm-bench",      "worktree",
                    "zsh",
                }) |sub|
                    if (std.mem.eql(u8, args[0], sub)) return false;
            }
            return true;
        },
    }
}

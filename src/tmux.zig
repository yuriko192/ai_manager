//! Agents run in the user's normal tmux server with their normal config. All
//! settings aim needs are applied at runtime, mostly to its own sessions.
const std = @import("std");
const util = @import("util.zig");
const Ctx = util.Ctx;

pub const table = "aim";

pub const Result = struct { ok: bool, out: []const u8, err: []const u8 };

pub fn run(ctx: Ctx, arena: std.mem.Allocator, args: []const []const u8) !Result {
    return runAfter(ctx, arena, &.{}, args);
}

/// Like `run`, for commands that start the tmux server if there is none.
///
/// tmux ties each pane to the systemd unit that the server started in. If that is the service of `aim serve`, `aim stop`
/// and `aim restart` also stop all agents, so the server gets a unit of its own.
fn runStartingServer(ctx: Ctx, arena: std.mem.Allocator, args: []const []const u8) !Result {
    if (!isService(ctx)) return run(ctx, arena, args);
    return runAfter(ctx, arena, &.{
        "systemd-run",             "--user",                                   "--scope", "--quiet", "--collect",
        // Folders can contain a `$`.
        "--expand-environment=no", "--description=tmux server with AI agents", "--",
    }, args);
}

/// Whether systemd started this process. Its children inherit the variable, but have another process ID.
fn isService(ctx: Ctx) bool {
    const pid = std.fmt.parseInt(i64, ctx.env.get("SYSTEMD_EXEC_PID") orelse return false, 10) catch return false;
    return pid == std.os.linux.getpid();
}

fn runAfter(ctx: Ctx, arena: std.mem.Allocator, prefix: []const []const u8, args: []const []const u8) !Result {
    const argv = try std.mem.concat(arena, []const u8, &.{ prefix, &.{"tmux"}, args });
    const r = try std.process.run(arena, ctx.io, .{ .argv = argv });
    return .{
        .ok = r.term.success(),
        .out = r.stdout,
        .err = std.mem.trim(u8, r.stderr, " \n"),
    };
}

pub const Pane = struct { session: []const u8, id: []const u8, dead: bool, pid: i64 };

/// All panes on the server. Empty when no server is running.
pub fn panes(ctx: Ctx, arena: std.mem.Allocator) []Pane {
    const r = run(ctx, arena, &.{ "list-panes", "-a", "-F", "#{pane_id} #{pane_dead} #{pane_pid} #{session_name}" }) catch return &.{};
    if (!r.ok) return &.{};
    var out: std.ArrayList(Pane) = .empty;
    var lines = std.mem.tokenizeScalar(u8, r.out, '\n');
    while (lines.next()) |line| {
        var it = std.mem.splitScalar(u8, line, ' ');
        const id = it.next() orelse continue;
        const dead = it.next() orelse continue;
        const pid = it.next() orelse continue;
        out.append(arena, .{
            .id = id,
            .dead = std.mem.eql(u8, dead, "1"),
            .pid = std.fmt.parseInt(i64, pid, 10) catch 0,
            .session = it.rest(),
        }) catch return out.items;
    }
    return out.items;
}

/// Makes a folder safe as a `-c` argument: tmux expands `#`, and takes a `;` at
/// the end of an argument as the end of the command.
fn folderArg(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const s = try std.mem.replaceOwned(u8, arena, path, "#", "##");
    if (!std.mem.endsWith(u8, s, ";")) return s;
    return std.fmt.allocPrint(arena, "{s}\\;", .{s[0 .. s.len - 1]});
}

pub fn newName(ctx: Ctx, arena: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(arena, "aim-{s}", .{(try util.uuid(ctx.io, arena))[0..8]});
}

/// Creates a detached session that runs `argv` directly. `env` holds variables for
/// it, because tmux otherwise uses those from when its server started.
pub fn create(
    ctx: Ctx,
    arena: std.mem.Allocator,
    name: []const u8,
    cwd: []const u8,
    argv: []const []const u8,
    env_map: ?*const std.process.Environ.Map,
) !Result {
    const target = try std.fmt.allocPrint(arena, "={s}:", .{name});
    const folder = try folderArg(arena, cwd);
    const env = try std.fmt.allocPrint(arena, "AIM_SESSION={s}", .{name});

    // The scrollback limit is read when a program starts in the pane, so the
    // session starts with a placeholder that is replaced once options are set.
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{
        "new-session", "-d",            "-s",         name,        "-c",         folder, "-x",             "200",         "-y",                              "50",    "-e",         env,  "sleep 60",   ";",
        "set-option",  "-t",            target,       "key-table", table,        ";",    "set-option",     "-t",          target,                            "mouse", "on",         ";",  "set-option", "-t",
        target,        "history-limit", "50000",      ";",         "set-option", "-t",   target,           "status-left", "#[reverse] < Back #[noreverse] ", ";",     "set-option", "-t", target,       "status-left-length",
        "20",          ";",
        // Keep the error visible if the agent fails to start.
                    "set-option", "-w",        "-t",         target, "remain-on-exit", "failed",
    });
    var r = try runStartingServer(ctx, arena, args.items);
    if (r.ok) {
        if (env_map) |map| try setEnvironment(ctx, arena, target, map);
        args.clearRetainingCapacity();
        try args.appendSlice(arena, &.{ "respawn-pane", "-k", "-t", target, "-c", folder, "--" });
        try args.appendSlice(arena, argv);
        r = try run(ctx, arena, args.items);
    }
    if (r.ok) {
        try applyKeys(ctx, arena);
    } else {
        _ = try run(ctx, arena, &.{ "kill-session", "-t", try std.fmt.allocPrint(arena, "={s}", .{name}) });
    }
    return r;
}

/// The status symbol that an agent puts before its own title, such as `✳ `.
/// Empty if the agent's title starts with a normal word.
const status_symbol = "#{?#{m/r:^[^[:alnum:] ][^[:alnum:] ]? ,#{pane_title}},#{s/ .*//:pane_title} ,}";

/// Alternates each second. Claude Code shows the same symbols while it works, but
/// not in tmux, where it leaves its title at `✳`. tmux replaces `%s` with the time.
const working_symbol = "#{?#{e|m:%s,2},◑,◐} ";

/// Shows `title` as the terminal's title while one of aim's sessions is open,
/// after an animation if the agent is working, or else the agent's own status symbol.
pub fn setTitle(ctx: Ctx, arena: std.mem.Allocator, session: []const u8, title: []const u8, working: bool) !void {
    const target = try std.fmt.allocPrint(arena, "={s}:", .{session});
    // The title goes through an option of its own, so that tmux does not expand
    // `#` in it. tmux reads a trailing `;` as the end of the command.
    const value = std.mem.trimEnd(u8, title, "; ");
    const format = if (working) working_symbol ++ "#{@aim_title}" else status_symbol ++ "#{@aim_title}";
    _ = try run(ctx, arena, &.{
        "set-option", "-t", target, "@aim_title",        value,  ";",
        "set-option", "-t", target, "set-titles-string", format, ";",
        "set-option", "-t", target, "set-titles",        "on",
    });
    // tmux updates the title together with the status line.
    _ = try run(ctx, arena, if (working)
        &.{ "set-option", "-t", target, "status-interval", "1" }
    else
        &.{ "set-option", "-u", "-t", target, "status-interval" });
}

/// Fills the `aim` key table. Sessions that use it skip the user's global
/// (root) key bindings, so keys such as Ctrl+h reach the agent. Mouse bindings
/// are copied over, because tmux keeps those in the root table too.
pub fn applyKeys(ctx: Ctx, arena: std.mem.Allocator) !void {
    const listed = try run(ctx, arena, &.{ "list-keys", "-T", "root" });
    var conf: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, listed.out, '\n');
    while (lines.next()) |line| {
        const marker = "-T root";
        const at = std.mem.indexOf(u8, line, marker) orelse continue;
        const rest = line[at + marker.len ..];
        var words = std.mem.tokenizeScalar(u8, rest, ' ');
        const key = words.next() orelse continue;
        if (std.mem.indexOf(u8, key, "Mouse") == null and
            std.mem.indexOf(u8, key, "Wheel") == null and
            std.mem.indexOf(u8, key, "Click") == null) continue;
        try conf.print(arena, "{s}-T {s}{s}\n", .{ line[0..at], table, rest });
    }
    // Back: return to the session the TUI runs in, or detach if it runs outside tmux.
    try conf.appendSlice(arena, "bind-key -T " ++ table ++
        " MouseDown1StatusLeft if-shell -F '#{@aim_return}' { run-shell -C \"switch-client -t '#{@aim_return}'\" } { detach-client }\n");

    // Shift+Enter and similar keys. tmux only has server-wide options for this.
    try conf.appendSlice(arena, "set-option -s extended-keys on\n");
    const term = ctx.env.get("TERM") orelse "";
    if (std.mem.startsWith(u8, term, "xterm")) {
        const features = try run(ctx, arena, &.{ "show-options", "-sv", "terminal-features" });
        const want = try std.fmt.allocPrint(arena, "{s}:extkeys", .{term});
        if (std.mem.indexOf(u8, features.out, want) == null)
            try conf.print(arena, "set-option -as terminal-features ',{s}'\n", .{want});
    }

    _ = try runWithInput(ctx, &.{ "source-file", "-" }, conf.items);
}

/// Returns whether the command succeeded.
fn runWithInput(ctx: Ctx, comptime args: []const []const u8, input: []const u8) !bool {
    var child = try std.process.spawn(ctx.io, .{
        .argv = &[_][]const u8{"tmux"} ++ args,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    child.stdin.?.writeStreamingAll(ctx.io, input) catch {};
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    const term = try child.wait(ctx.io);
    return term.success();
}

/// Sends the variables through a pipe, because other programs can read arguments
/// and the variables may hold secrets.
fn setEnvironment(ctx: Ctx, arena: std.mem.Allocator, target: []const u8, map: *const std.process.Environ.Map) !void {
    // These describe the terminal or the shell. tmux sets its own.
    const skip = [_][]const u8{ "AIM_SESSION", "COLUMNS", "LINES", "OLDPWD", "PWD", "SHLVL", "TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TMUX", "TMUX_PANE", "_" };
    var conf: std.ArrayList(u8) = .empty;
    outer: for (map.keys(), map.values()) |key, value| {
        for (skip) |s| if (std.mem.eql(u8, s, key)) continue :outer;
        for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') continue :outer;
        // Nothing is special between single quotes, except the quote itself.
        const quoted = try std.mem.replaceOwned(u8, arena, value, "'", "'\"'\"'");
        try conf.print(arena, "set-environment -t '{s}' {s} '{s}'\n", .{ target, key, quoted });
    }
    _ = try runWithInput(ctx, &.{ "source-file", "-" }, conf.items);
}

/// Pastes the text at once, so that its line breaks do not act as Enter. Only one
/// call at a time.
pub fn paste(ctx: Ctx, arena: std.mem.Allocator, target: []const u8, text: []const u8) !void {
    if (!try runWithInput(ctx, &.{ "load-buffer", "-b", "aim-input", "-" }, text)) return error.TmuxFailed;
    const r = try run(ctx, arena, &.{ "paste-buffer", "-p", "-d", "-b", "aim-input", "-t", target });
    if (!r.ok) return error.TmuxFailed;
}

/// The visible part of a pane with colours, scrolled back by `back` lines.
pub fn capture(ctx: Ctx, arena: std.mem.Allocator, target: []const u8, back: usize) ![]const u8 {
    if (back == 0) return (try run(ctx, arena, &.{ "capture-pane", "-e", "-p", "-t", target })).out;
    const start = try std.fmt.allocPrint(arena, "-{d}", .{back});
    return (try run(ctx, arena, &.{ "capture-pane", "-e", "-p", "-S", start, "-t", target })).out;
}

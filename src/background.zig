//! Claude Code sessions that run in the background, after `/background` or `claude --bg`.
//! Claude Code calls them jobs. They run under its daemon and not in tmux.
//!
//! The files read here are not a documented interface. When one is missing or looks
//! different, the session is treated as a normal one.
const std = @import("std");
const claude = @import("claude.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;
const Allocator = std.mem.Allocator;

pub const Job = struct {
    id: []const u8,
    /// Claude Code's own folder, such as `~/.claude`.
    claude_dir: []const u8,
};

pub const Origin = struct {
    /// The session that was sent to the background.
    id: []const u8,
    /// It was in the middle of a task, which the copy continues.
    busy: bool,
};

/// The job that this hook runs for, or null if its session is not in the background.
pub fn current(ctx: Ctx) !?Job {
    const dir = ctx.env.get("CLAUDE_JOB_DIR") orelse return null;
    const id = std.fs.path.basename(dir);
    if (!isId(id)) return null;
    const claude_dir = std.fs.path.dirname(std.fs.path.dirname(dir) orelse return null) orelse return null;

    // Programs that a job starts inherit the variable, and may be Claude Code too.
    const pid = std.fmt.parseInt(i64, ctx.env.get("CLAUDE_PID") orelse return null, 10) catch return null;
    const path = try std.fmt.allocPrint(ctx.arena, "{s}/sessions/{d}.json", .{ claude_dir, pid });
    const Session = struct { jobId: []const u8 = "" };
    const session = read(Session, ctx, path) orelse return null;
    if (!std.mem.eql(u8, session.jobId, id)) return null;
    return .{ .id = id, .claude_dir = claude_dir };
}

/// The session that `session` continues, or null if it did not start as a copy.
pub fn origin(ctx: Ctx, job: Job, session: []const u8) !?Origin {
    const Roster = struct {
        workers: std.json.ArrayHashMap(struct {
            dispatch: struct {
                sessionId: []const u8 = "",
                launch: struct {
                    /// An id, or the path of the transcript.
                    sessionId: []const u8 = "",
                    fork: bool = false,
                    flagArgs: []const []const u8 = &.{},
                } = .{},
            } = .{},
        }) = .{},
    };
    const path = try std.fs.path.join(ctx.arena, &.{ job.claude_dir, "daemon", "roster.json" });
    const roster = read(Roster, ctx, path) orelse return null;
    const dispatch = (roster.workers.map.get(job.id) orelse return null).dispatch;
    // After /clear the job holds a new conversation, which continues nothing.
    if (!dispatch.launch.fork or !std.mem.eql(u8, dispatch.sessionId, session)) return null;

    const id = std.fs.path.stem(dispatch.launch.sessionId);
    if (id.len == 0 or std.mem.eql(u8, id, session)) return null;
    for (dispatch.launch.flagArgs) |arg| {
        if (std.mem.eql(u8, arg, "--reply-on-resume")) return .{ .id = id, .busy = true };
    }
    return .{ .id = id, .busy = false };
}

/// Whether `claude attach` can open the job. It also starts a stopped one again.
pub fn exists(ctx: Ctx, arena: Allocator, job: []const u8) !bool {
    if (!isId(job)) return false;
    const path = try std.fs.path.join(arena, &.{ try ctx.claudeDir(arena), "jobs", job, "state.json" });
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch return false;
    return true;
}

/// Returns whether it worked. Claude Code's daemon may start a job again that is only killed.
pub fn stop(ctx: Ctx, arena: Allocator, job: []const u8) !bool {
    const program = try claude.find(ctx, arena) orelse return false;
    const r = try std.process.run(arena, ctx.io, .{ .argv = &.{ program, "stop", job } });
    return r.term.success();
}

/// The id becomes part of paths and commands.
fn isId(id: []const u8) bool {
    if (id.len == 0) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

fn read(comptime T: type, ctx: Ctx, path: []const u8) ?T {
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch return null;
    return std.json.parseFromSliceLeaky(T, ctx.arena, data, .{ .ignore_unknown_fields = true }) catch null;
}

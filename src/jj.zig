//! Reads the history of a jj repository. Never changes it, and leaves out changes that are not in a commit yet, so that
//! it cannot get in the way of agents that work there.
const std = @import("std");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;
const Ctx = util.Ctx;

/// The folder of the nearest repository, or null if that is not one of jj. A git worktree inside it is not.
pub fn repository(ctx: Ctx, arena: Allocator, folder: []const u8) !?[]const u8 {
    var dir: ?[]const u8 = folder;
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        if (exists(ctx, try std.fs.path.join(arena, &.{ d, ".jj" }))) return d;
        if (exists(ctx, try std.fs.path.join(arena, &.{ d, ".git" }))) return null;
    }
    return null;
}

fn exists(ctx: Ctx, path: []const u8) bool {
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch return false;
    return true;
}

pub const Commit = struct {
    /// Stays the same when the commit is changed.
    change: []const u8,
    id: []const u8,
    time: i64,
    date: []const u8,
    author: []const u8,
    bookmarks: []const u8,
    /// Sessions named in the message. The one that was added last comes first.
    agents: []const []const u8,
    message: []const u8,

    pub fn subject(c: Commit) []const u8 {
        const line = c.message[0 .. std.mem.indexOfScalar(u8, c.message, '\n') orelse c.message.len];
        return if (line.len > 0) line else "(no message)";
    }
};

fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        /// What jj says about it.
        failed: []const u8,
    };
}

fn run(ctx: Ctx, arena: Allocator, folder: []const u8, args: []const []const u8) !Result([]const u8) {
    const options = [_][]const u8{ "jj", "--repository", folder, "--ignore-working-copy", "--no-pager", "--color", "never" };
    const r = try std.process.run(arena, ctx.io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ &options, args }),
        // jj shows paths from the current folder.
        .cwd = .{ .path = folder },
    });
    if (r.term.success()) return .{ .ok = r.stdout };
    const first = std.mem.trim(u8, r.stderr, " \n");
    return .{ .failed = first[0 .. std.mem.indexOfScalar(u8, first, '\n') orelse first.len] };
}

/// Changes whenever the history does.
pub fn version(ctx: Ctx, arena: Allocator, folder: []const u8) ![]const u8 {
    return switch (try run(ctx, arena, folder, &.{ "operation", "log", "--no-graph", "--limit", "1", "--template", "id" })) {
        .ok => |id| id,
        .failed => "",
    };
}

/// All commits, newest first.
pub fn history(ctx: Ctx, arena: Allocator, folder: []const u8) !Result([]const Commit) {
    // Reading the trailers takes most of the time, so only where there is one.
    const template =
        \\change_id.short() ++ "\0" ++ commit_id ++ "\0"
        \\++ author.timestamp().format("%s") ++ "\0" ++ author.timestamp().local().format("%Y-%m-%d %H:%M") ++ "\0"
        \\++ author.name() ++ "\0" ++ bookmarks.map(|b| b.name()).join(" ") ++ "\0"
        \\++ if(description.contains("Agent-Id: "), trailers.filter(|t| t.key() == "Agent-Id").map(|t| t.value()).join(" "))
        \\++ "\0" ++ description ++ "\0"
    ;
    // The working copy only counts once it has a message.
    const revisions = "all() ~ root() ~ (working_copies() & description(exact:\"\"))";
    const out = switch (try run(ctx, arena, folder, &.{ "log", "--no-graph", "--revisions", revisions, "--template", template })) {
        .ok => |out| out,
        .failed => |why| return .{ .failed = why },
    };
    var commits: std.ArrayList(Commit) = .empty;
    var fields = std.mem.splitScalar(u8, out, 0);
    while (true) {
        const change = fields.next() orelse break;
        if (change.len == 0) break;
        const id = fields.next() orelse break;
        const time = fields.next() orelse break;
        const date = fields.next() orelse break;
        const author = fields.next() orelse break;
        const bookmarks = fields.next() orelse break;
        const names = fields.next() orelse break;
        const message = fields.next() orelse break;

        var agents: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitBackwardsScalar(u8, names, ' ');
        while (it.next()) |name| try addAgent(arena, &agents, name);
        try commits.append(arena, .{
            .change = change,
            .id = id,
            .time = std.fmt.parseInt(i64, time, 10) catch 0,
            .date = date,
            .author = author,
            .bookmarks = bookmarks,
            .agents = agents.items,
            .message = std.mem.trimEnd(u8, message, "\n"),
        });
    }
    return .{ .ok = commits.items };
}

/// Anyone can write a commit message, so only an ID passes.
fn addAgent(arena: Allocator, agents: *std.ArrayList([]const u8), name: []const u8) !void {
    const id = util.sessionId(name) orelse return;
    for (agents.items) |a| if (std.mem.eql(u8, a, &id)) return;
    try agents.append(arena, try arena.dupe(u8, &id));
}

/// The sessions that changed the commit, the last one first. Includes those that the message does not name, as long as
/// jj remembers them. It only does on the computer where they ran.
pub fn editors(ctx: Ctx, arena: Allocator, folder: []const u8, commit: Commit) ![]const []const u8 {
    // An agent also shows up when it only moved the commit, or looked at the repository while another one was
    // working. Those that count changed a commit with a message: its files, or the message itself.
    const template =
        \\if(self.commit().description() && (self.inter_diff().files()
        \\  || !self.predecessors().any(|c| c.description() == self.commit().description())),
        \\  self.operation().user() ++ "\n")
    ;
    var agents: std.ArrayList([]const u8) = .empty;
    switch (try run(ctx, arena, folder, &.{ "evolog", "--no-graph", "--revisions", commit.id, "--template", template })) {
        .ok => |out| {
            var lines = std.mem.tokenizeScalar(u8, out, '\n');
            // The user is followed by the name of the computer.
            while (lines.next()) |line| try addAgent(arena, &agents, line[0 .. std.mem.lastIndexOfScalar(u8, line, '@') orelse line.len]);
        },
        .failed => {},
    }
    for (commit.agents) |a| try addAgent(arena, &agents, a);
    return agents.items;
}

/// The changed files, one per line, after a letter for what happened to them.
pub fn files(ctx: Ctx, arena: Allocator, folder: []const u8, commit: Commit) ![]const u8 {
    return switch (try run(ctx, arena, folder, &.{ "diff", "--summary", "--revisions", commit.id })) {
        .ok => |out| out,
        .failed => |why| why,
    };
}

/// The changes in the files, in the format of git.
pub fn diff(ctx: Ctx, arena: Allocator, folder: []const u8, commit: Commit) ![]const u8 {
    return switch (try run(ctx, arena, folder, &.{ "diff", "--git", "--revisions", commit.id })) {
        .ok => |out| out,
        // `files` already shows why.
        .failed => "",
    };
}

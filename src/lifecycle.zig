//! Starts and stops agents, for the TUI and for other devices.
const std = @import("std");
const background = @import("background.zig");
const db_mod = @import("db.zig");
const program = @import("program.zig");
const tmux = @import("tmux.zig");
const util = @import("util.zig");
const Agent = db_mod.Agent;
const Allocator = std.mem.Allocator;
const Ctx = util.Ctx;
const Db = db_mod.Db;

/// Whether stopping the agent may interrupt work.
pub fn interrupts(ctx: Ctx, arena: Allocator, db: Db, a: Agent) !bool {
    // The list can be a second old.
    const latest = try db.get(arena, a.id) orelse return true;
    if (latest.status != .idle or latest.tasks > 0) return true;
    return util.runsCommand(ctx, arena, latest.pid, latest.pid_start) orelse true;
}

/// Returns false if the agent could not be stopped.
pub fn stop(ctx: Ctx, arena: Allocator, db: Db, a: Agent) !bool {
    // Closing the tmux session only closes the view of an agent in the background.
    if (a.kind == .claude and a.job.len > 0 and util.alive(ctx, arena, a.pid, a.pid_start)) {
        if (!try background.stop(ctx, arena, a.job)) return false;
    }
    if (a.tmux.len > 0) {
        const session = try std.fmt.allocPrint(arena, "={s}", .{a.tmux});
        _ = try tmux.run(ctx, arena, &.{ "kill-session", "-t", session });
    } else if ((a.kind == .claude or a.kind == .omp) and util.alive(ctx, arena, a.pid, a.pid_start)) {
        try std.posix.kill(@intCast(a.pid), .TERM);
    }
    try db.setStatus(a.id, .ended, ctx.now());
    return true;
}

pub const Stopped = struct {
    stopped: usize = 0,
    /// Those left running, because stopping them may interrupt work.
    busy: usize = 0,
    failed: usize = 0,
};

/// Stops all running agents. `interrupt` includes those whose work it may interrupt.
pub fn stopAll(ctx: Ctx, arena: Allocator, db: Db, agents: []const Agent, interrupt: bool) !Stopped {
    var out: Stopped = .{};
    for (agents) |a| {
        if (a.status == .ended) continue;
        if (!interrupt and try interrupts(ctx, arena, db, a)) {
            out.busy += 1;
            continue;
        }
        // One that cannot be stopped does not keep the others running.
        if (stop(ctx, arena, db, a) catch false) out.stopped += 1 else out.failed += 1;
    }
    return out;
}

pub const Start = union(enum) {
    /// `group` is empty to let the agent choose one.
    blank: struct { folder: []const u8, group: []const u8, kind: db_mod.Kind = .claude },
    resumed: Agent,
    forked: Agent,
    attached: Agent,
};

pub const Started = union(enum) {
    ok: struct { id: []const u8, session: []const u8 },
    /// Why it did not start, for the user.
    failed: []const u8,
};

/// How to open an agent that is not in tmux, or null if it runs in another terminal.
pub fn opening(ctx: Ctx, arena: Allocator, a: Agent) !?Start {
    if (a.kind == .claude and try background.exists(ctx, arena, a.job)) return .{ .attached = a };
    if (a.status == .ended) return .{ .resumed = a };
    // A Jcode session can be shown in tmux while another terminal keeps it.
    if (a.kind == .jcode) return .{ .resumed = a };
    return null;
}

/// Starts an agent in a new tmux session.
pub fn start(ctx: Ctx, arena: Allocator, db: Db, how: Start) !Started {
    const now = ctx.now();
    const kind: db_mod.Kind = switch (how) {
        .blank => |b| b.kind,
        .resumed, .forked, .attached => |a| a.kind,
    };
    if (how == .forked) switch (kind) {
        .agy => return .{ .failed = "Antigravity cannot open a copy of a running session." },
        .jcode => return .{ .failed = "Jcode cannot open a copy of a running session." },
        .claude, .omp => {},
    };

    const id = switch (how) {
        .resumed, .attached => |a| a.id,
        else => try util.uuid(ctx.io, arena),
    };
    const cwd = switch (how) {
        .blank => |b| b.folder,
        .resumed, .forked, .attached => |a| a.cwd,
    };
    std.Io.Dir.cwd().access(ctx.io, cwd, .{}) catch
        return .{ .failed = try std.fmt.allocPrint(arena, "The folder {s} no longer exists.", .{cwd}) };

    const bin = try program.find(ctx, arena, kind) orelse
        return .{ .failed = try std.fmt.allocPrint(arena, "`{s}` was not found on your PATH.", .{kind.program()}) };
    const argv: []const []const u8 = switch (kind) {
        .claude => switch (how) {
            .blank => &.{ bin, "--session-id", id },
            .resumed => &.{ bin, "--resume", id },
            .forked => |a| &.{ bin, "--resume", a.id, "--fork-session", "--session-id", id },
            .attached => |a| &.{ bin, "attach", a.job },
        },
        .agy => switch (how) {
            .blank => &.{ bin, "--no-server" },
            .resumed => &.{ bin, "--no-server", "--resume", id },
            .forked, .attached => unreachable,
        },
        .jcode => switch (how) {
            .blank => &.{bin},
            .resumed => &.{ bin, "--resume", id },
            .forked, .attached => unreachable,
        },
        .omp => switch (how) {
            .blank => &.{ bin, "--session-id", id },
            .resumed => &.{ bin, "--resume", id },
            .forked => |a| &.{ bin, "--fork", a.id },
            .attached => unreachable,
        },
    };
    const session = try tmux.newName(ctx, arena);

    try db.ensure(id, cwd, kind, now);
    switch (how) {
        .blank => |b| if (b.group.len > 0) try db.setGroup(id, b.group, false),
        .resumed, .attached => {},
        .forked => |a| {
            try db.exec("UPDATE agents SET title=?2, summary=?3, prompt=?4 WHERE id=?1", .{ id, a.title, a.summary, a.prompt });
            try db.setGroup(id, a.group, false);
        },
    }
    // An agent that runs in the background, or a Jcode session that already runs elsewhere, only gets a view.
    // Its process and status stay the same.
    const running = switch (how) {
        .attached => |a| a.status != .ended,
        .resumed => |a| a.kind == .jcode and a.status != .ended,
        else => false,
    };
    if (running)
        try db.exec("UPDATE agents SET tmux=?2, pane='' WHERE id=?1", .{ id, session })
    else
        try db.exec("UPDATE agents SET tmux=?2, pane='', pid=0, status='starting', updated=?3 WHERE id=?1", .{ id, session, now });

    const r = try tmux.create(ctx, arena, session, cwd, argv, null);
    if (!r.ok) {
        if (how == .blank or how == .forked) try db.remove(id);
        return .{ .failed = try std.fmt.allocPrint(arena, "tmux: {s}", .{r.err}) };
    }
    if (try db.get(arena, id)) |a| try tmux.show(ctx, arena, session, a.shown());
    return .{ .ok = .{ .id = id, .session = session } };
}

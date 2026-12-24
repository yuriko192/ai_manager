//! Shows an agent that runs in tmux, for the TUIs.
const std = @import("std");
const tmux = @import("tmux.zig");
const util = @import("util.zig");
const Db = @import("db.zig").Db;
const Allocator = std.mem.Allocator;
const Ctx = util.Ctx;

/// The TUI runs in a popup over an agent, and closes once another one is chosen.
pub const Pick = struct {
    /// The tmux client that shows the popup.
    client: []const u8,
    /// The session of the agent below it.
    session: []const u8,
};

pub const Shown = union(enum) {
    /// The TUI has to close and call `attach` with this, because tmux needs the terminal.
    attach: []const u8,
    /// tmux already shows the agent, because the TUI runs in tmux too.
    switched,
    /// What tmux says about it.
    failed: []const u8,
};

/// `session` is empty when aim did not create the session.
pub fn show(ctx: Ctx, arena: Allocator, db: Db, id: []const u8, target: []const u8, session: []const u8, pick: ?Pick) !Shown {
    const inside = ctx.env.get("TMUX") != null;
    if (session.len > 0) {
        if (try db.get(arena, id)) |a| try tmux.show(ctx, arena, session, a.shown());
        // The keys may be those of an older version of aim.
        try tmux.applyKeys(ctx, arena);
        // Tells the Back button where to go.
        const name = try std.fmt.allocPrint(arena, "={s}:", .{session});
        if (inside) {
            const here = try tmux.run(ctx, arena, if (pick) |p|
                // The popup closes, so go where the agent below it goes.
                &.{ "display-message", "-p", "-t", try std.fmt.allocPrint(arena, "={s}:", .{p.session}), "#{@aim_return}" }
            else
                &.{ "display-message", "-p", "#{session_name}" });
            _ = try tmux.run(ctx, arena, &.{ "set-option", "-t", name, "@aim_return", std.mem.trim(u8, here.out, "\n") });
        } else _ = try tmux.run(ctx, arena, &.{ "set-option", "-u", "-t", name, "@aim_return" });
    }
    if (!inside) return .{ .attach = target };
    const r = try tmux.run(ctx, arena, if (pick) |p|
        &.{ "switch-client", "-c", p.client, "-t", target }
    else
        &.{ "switch-client", "-t", target });
    return if (r.ok) .switched else .{ .failed = r.err };
}

/// Gives the terminal to tmux until the user leaves the agent. Returns whether tmux could open it.
pub fn attach(ctx: Ctx, target: []const u8) !bool {
    var child = try std.process.spawn(ctx.io, .{ .argv = &.{ "tmux", "attach-session", "-t", target } });
    const term = try child.wait(ctx.io);
    return term.success();
}

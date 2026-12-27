//! Optional: cards for tickets, printed by the separate program `tprint`. Without it on the `PATH`, aim does not mention
//! cards anywhere. Scanning is not part of this: it opens the QR code of any agent, also one that `tprint` did not print.
const std = @import("std");
const Kind = @import("db.zig").Kind;
const util = @import("util.zig");
const Ctx = util.Ctx;

const program = "tprint";

pub const help =
    \\
    \\With tprint, which is installed:
    \\  aim register --ticket <key> also prints a card for the ticket, once
    \\
;

pub fn available(ctx: Ctx) bool {
    return (util.findProgram(ctx, ctx.arena, program) catch null) != null;
}

/// Tells an agent about tickets and cards, at the start of its session.
pub fn remindText(ctx: Ctx, kind: Kind) ![]const u8 {
    return std.fmt.allocPrint(ctx.arena,
        \\If the task is a Jira issue, add --ticket <key>, such as --ticket PROJ-123, and leave out --group. aim then groups by ticket and prints its card.
        \\Any other task prints no card. Only if the user asks for one, run: tprint task --project "<group>" --summary "<title>" --note "<description>" --agent {s}
        \\That creates a personal project with a key such as PSNL-1. It is not a Jira issue, so never pass it to --ticket.
        \\
    , .{kind.shortLabel()});
}

pub const Card = struct { key: []const u8, summary: []const u8, note: []const u8, session: []const u8, kind: Kind = .claude };

/// Queues the card. `tprint` prints each ticket only once, so this can be repeated.
pub fn print(ctx: Ctx, card: Card) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{
        program,     "task",
        "--key",     card.key,
        "--summary", card.summary,
        "--agent",   card.kind.shortLabel(),
        "--session", card.session,
    });
    if (card.note.len > 0) try argv.appendSlice(ctx.arena, &.{ "--note", card.note });
    return util.succeeds(ctx, argv.items, .ignore);
}

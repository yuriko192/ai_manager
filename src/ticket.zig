//! Jira tickets, and the cards that `tprint` prints for them. `tprint` is optional.
const std = @import("std");
const db_mod = @import("db.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;

const program = "tprint";

pub fn available(ctx: Ctx) bool {
    return (util.findProgram(ctx, ctx.arena, program) catch null) != null;
}

/// The key in capitals, or null unless it looks like `PROJ-123`. `tprint` has the same rules.
pub fn normalize(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len > 32) return null;
    const dash = std.mem.lastIndexOfScalar(u8, trimmed, '-') orelse return null;
    const project = trimmed[0..dash];
    const number = trimmed[dash + 1 ..];
    if (project.len == 0 or number.len == 0 or !std.ascii.isAlphabetic(project[0])) return null;
    for (project) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    for (number) |c| if (!std.ascii.isDigit(c)) return null;
    return try std.ascii.allocUpperString(arena, trimmed);
}

/// The title without the key in front of it.
pub fn withoutKey(title: []const u8, key: []const u8) []const u8 {
    if (!std.ascii.startsWithIgnoreCase(title, key)) return title;
    const rest = title[key.len..];
    // PROJ-12 is not the key of "PROJ-123 Fix login".
    if (rest.len > 0 and std.ascii.isAlphanumeric(rest[0])) return title;
    return std.mem.trimStart(u8, rest, " :-");
}

pub const Card = struct { key: []const u8, summary: []const u8, note: []const u8, session: []const u8, kind: db_mod.Kind = .claude };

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

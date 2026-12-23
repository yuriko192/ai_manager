const std = @import("std");
const util = @import("util.zig");
const Db = @import("db.zig").Db;

pub const std_options: std.Options = .{ .log_level = .err };

pub fn main(init: std.process.Init) !void {
    _, const db = try open(init);
    defer db.close();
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
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/aim.db", .{ctx.data_dir}, 0);
    return .{ ctx, try Db.open(path) };
}

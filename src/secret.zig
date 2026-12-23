//! The secret that other devices must send to `aim serve`. The dashboard app gets it when it is built on this computer.
const std = @import("std");
const util = @import("util.zig");
const Ctx = util.Ctx;

/// The HTTP header that carries it.
pub const header = "aim-secret";
/// Random bytes, in hexadecimal.
pub const Secret = [64]u8;

pub fn path(ctx: Ctx) ![]const u8 {
    return std.fs.path.join(ctx.arena, &.{ ctx.data_dir, "secret" });
}

pub fn loadOrCreate(ctx: Ctx) !Secret {
    const file = try path(ctx);
    const cwd = std.Io.Dir.cwd();
    var bytes: [32]u8 = undefined;
    std.Io.random(ctx.io, &bytes);
    const fresh: Secret = std.fmt.bytesToHex(bytes, .lower);
    if (cwd.writeFile(ctx.io, .{
        .sub_path = file,
        .data = &fresh,
        .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) },
    })) |_| return fresh else |err| if (err != error.PathAlreadyExists) return err;

    const data = try cwd.readFileAlloc(ctx.io, file, ctx.arena, .limited(1024));
    const text = std.mem.trim(u8, data, " \r\n");
    if (text.len != @sizeOf(Secret)) return error.InvalidSecret;
    return text[0..@sizeOf(Secret)].*;
}

/// Takes the same time for each wrong secret, so that the time does not give it away.
pub fn matches(secret: Secret, sent: []const u8) bool {
    if (sent.len != secret.len) return false;
    return std.crypto.timing_safe.eql(Secret, secret, sent[0..@sizeOf(Secret)].*);
}

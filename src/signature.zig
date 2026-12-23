//! Checks that a request comes from a paired device. Each device has a secret, which it never sends after pairing.
//! It signs each request with that secret instead.
const std = @import("std");
const util = @import("util.zig");
const Ctx = util.Ctx;
const Db = @import("db.zig").Db;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const IpAddress = std.Io.net.IpAddress;

pub const Secret = [32]u8;

/// How far the clock of a device may be off, in seconds.
const max_clock_difference = 60;

pub const Request = struct {
    method: []const u8,
    /// The path with its query, exactly as sent.
    target: []const u8,
    /// Seconds since 1970, as sent.
    time: []const u8,
    nonce: []const u8,
    /// In hexadecimal.
    signature: []const u8,
    body: []const u8,
    /// Where the connection comes from.
    from: IpAddress,
};

pub const Verdict = enum {
    ok,
    /// Not signed with the secret of a paired device, or for another request or address.
    refused,
    /// The user has not yet agreed to pair the device.
    waiting,
    wrong_time,
};

pub fn check(ctx: Ctx, arena: std.mem.Allocator, db: Db, request: Request) !Verdict {
    var sent: [Hmac.mac_length]u8 = undefined;
    if (request.signature.len != 2 * sent.len) return .refused;
    _ = std.fmt.hexToBytes(&sent, request.signature) catch return .refused;
    if (request.nonce.len < 16 or request.nonce.len > 64) return .refused;
    const text = try signedText(arena, request);

    const device = for (try db.devices(arena)) |device| {
        var expected: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&expected, text, &device.secret);
        // Takes the same time for each wrong signature, so that the time does not give the right one away.
        if (std.crypto.timing_safe.eql([Hmac.mac_length]u8, expected, sent)) break device;
    } else return .refused;

    const time = std.fmt.parseInt(i64, request.time, 10) catch return .refused;
    if (@abs(@as(i128, time) - ctx.now()) > max_clock_difference) return .wrong_time;
    if (device.confirmed) return .ok;
    // When `aim pair` is gone, nobody can agree any more.
    const pairing = try db.pairingOf(arena, device.id) orelse return .refused;
    return if (util.alive(ctx, arena, pairing.pid, pairing.pid_start)) .waiting else .refused;
}

/// One value per line. No value can contain a line break, so two different requests never give the same text.
fn signedText(arena: std.mem.Allocator, request: Request) ![]const u8 {
    var body: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(request.body, &body, .{});
    return std.fmt.allocPrint(arena, "{s}\n{s}\n{s}\n{s}\n{s}\n{x}", .{
        request.method,
        request.target,
        try addressText(arena, request.from),
        request.time,
        request.nonce,
        &body,
    });
}

/// The bytes of the address in hexadecimal, because an IPv6 address can be written in several ways.
fn addressText(arena: std.mem.Allocator, address: IpAddress) ![]const u8 {
    const plain: IpAddress = switch (address) {
        .ip4 => address,
        .ip6 => |ip6| .fromIp6(ip6),
    };
    return switch (plain) {
        inline .ip4, .ip6 => |ip| std.fmt.allocPrint(arena, "{x}", .{&ip.bytes}),
    };
}

/// The number that both sides show while pairing, so that the user can see that they belong together.
pub fn checkNumber(secret: Secret) u32 {
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, "aim pair", &secret);
    return std.mem.readInt(u32, mac[0..4], .big) % 1_000_000;
}

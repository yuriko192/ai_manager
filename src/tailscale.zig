//! Finds the IPv4 address of this computer in the Tailscale network.
const std = @import("std");
const util = @import("util.zig");
const Ctx = util.Ctx;
const IpAddress = std.Io.net.IpAddress;

const IfAddrs = extern struct {
    next: ?*IfAddrs,
    name: ?[*:0]const u8,
    flags: c_uint,
    addr: ?*std.c.sockaddr,
    netmask: ?*std.c.sockaddr,
    dstaddr: ?*std.c.sockaddr,
    data: ?*anyopaque,
};

extern "c" fn getifaddrs(ifap: *?*IfAddrs) c_int;
extern "c" fn freeifaddrs(ifa: ?*IfAddrs) void;

const IFF_UP = 0x1;

/// The address of this computer in the Tailscale network (100.64.0.0/10), or null when Tailscale is not connected.
/// The interface is `utun*` on macOS and `tailscale0` on Linux.
pub fn address(port: u16) ?IpAddress {
    var list: ?*IfAddrs = null;
    if (getifaddrs(&list) != 0) return null;
    defer freeifaddrs(list);
    var it = list;
    while (it) |ifa| : (it = ifa.next) {
        if (ifa.flags & IFF_UP == 0) continue;
        const addr = ifa.addr orelse continue;
        if (addr.family != std.c.AF.INET) continue;
        const sin: *const std.c.sockaddr.in = @ptrCast(@alignCast(addr));
        const bytes: [4]u8 = @bitCast(sin.addr);
        if (!isTailscale(bytes)) continue;
        return .{ .ip4 = .{ .bytes = bytes, .port = port } };
    }
    return null;
}

/// 100.64.0.0 through 100.127.255.255.
pub fn isTailscale(bytes: [4]u8) bool {
    return bytes[0] == 100 and bytes[1] >= 64 and bytes[1] <= 127;
}

test "tailscale range" {
    try std.testing.expect(isTailscale(.{ 100, 64, 0, 1 }));
    try std.testing.expect(isTailscale(.{ 100, 127, 255, 255 }));
    try std.testing.expect(!isTailscale(.{ 100, 63, 255, 255 }));
    try std.testing.expect(!isTailscale(.{ 100, 128, 0, 0 }));
    try std.testing.expect(!isTailscale(.{ 192, 168, 0, 2 }));
}
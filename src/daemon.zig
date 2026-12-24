//! Runs `aim serve` in the background, as a service of the operating system.
const std = @import("std");
const serve = @import("serve.zig");
const service = @import("platform.zig").service;
const util = @import("util.zig");
const Ctx = util.Ctx;
const IpAddress = std.Io.net.IpAddress;

pub const Command = enum { start, stop, restart, status, logs };

/// `args` come after the command. Only `logs` uses them, as options for the program that shows them.
pub fn run(ctx: Ctx, command: Command, args: []const [:0]const u8) !void {
    const ok = switch (command) {
        .start => try start(ctx) and try service.setStartAtLogin(ctx, true),
        .stop => try stop(ctx) and try service.setStartAtLogin(ctx, false),
        // Does not change whether it starts at login.
        .restart => try stop(ctx) and try start(ctx),
        .status => {
            // The same exit code as systemctl.
            if (!try status(ctx)) std.process.exit(3);
            return;
        },
        .logs => return service.logs(ctx, args),
    };
    if (!ok) std.process.exit(1);
}

pub fn start(ctx: Ctx) !bool {
    const address = try serviceAddress(ctx) orelse {
        try ctx.print("The service is not installed. Run `make install` in the folder of aim.\n", .{});
        return false;
    };
    if (try isRunning(ctx)) {
        try ctx.print("Already running at https://{f}\n", .{address});
        return true;
    }
    if (serve.isAnswering(ctx, address)) {
        try ctx.print("Another server is running at https://{f}, such as `aim serve` or `make serve`. Stop it first.\n", .{address});
        return false;
    }
    const started = try service.start(ctx) orelse return false;

    for (0..100) |_| {
        if (!try isRunning(ctx)) break;
        if (serve.isAnswering(ctx, address)) {
            try ctx.print("Running at https://{f}\n", .{address});
            return true;
        }
        try ctx.io.sleep(.fromMilliseconds(50), .awake);
    }
    try ctx.print("The server does not answer. Its last messages:\n", .{});
    try service.printMessages(ctx, started);
    return false;
}

fn stop(ctx: Ctx) !bool {
    if (!try service.stop(ctx)) return false;
    try ctx.print("Stopped\n", .{});
    return true;
}

fn status(ctx: Ctx) !bool {
    const address = try serviceAddress(ctx) orelse try serve.parseAddress("127.0.0.1", serve.default_port);
    if (try isRunning(ctx)) {
        try ctx.print("Running at https://{f} since {s}\n", .{ address, try service.since(ctx) });
        return true;
    }
    if (serve.isAnswering(ctx, address)) {
        try ctx.print("Not running in the background, but another server is running at https://{f}, such as `aim serve`\n", .{address});
    } else if (try service.hasFailed(ctx)) {
        try ctx.print("Stopped after an error. Run `aim logs` to see it.\n", .{});
    } else {
        try ctx.print("Not running\n", .{});
    }
    return false;
}

pub const Endpoint = struct { host: []const u8 = serve.default_host, port: []const u8 = serve.default_port };

/// Where the installed service listens. Null if it is not installed.
pub fn endpoint(ctx: Ctx) !?Endpoint {
    const words = try service.arguments(ctx) orelse return null;
    var found: Endpoint = .{};
    for (words, 1..) |word, next| {
        if (next == words.len) break;
        if (std.mem.eql(u8, word, "--host")) found.host = words[next];
        if (std.mem.eql(u8, word, "--port")) found.port = words[next];
    }
    return found;
}

/// Where to reach the installed service from this computer. Null if it is not installed.
fn serviceAddress(ctx: Ctx) !?IpAddress {
    const found = try endpoint(ctx) orelse return null;
    // This one stands for all addresses of the computer.
    const host = if (std.mem.eql(u8, found.host, "0.0.0.0")) "127.0.0.1" else found.host;
    // With a wrong option the server does not start, and says so in its log.
    return serve.parseAddress(host, found.port) catch try serve.parseAddress("127.0.0.1", serve.default_port);
}

pub const isRunning = service.isRunning;

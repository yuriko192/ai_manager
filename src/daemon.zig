//! Runs `aim serve` in the background, as a systemd user service.
const std = @import("std");
const serve = @import("serve.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;
const IpAddress = std.Io.net.IpAddress;

const service = "aim";

pub const Command = enum { start, stop, restart, status, logs };

/// `args` come after the command. Only `logs` uses them, as options for journalctl.
pub fn run(ctx: Ctx, command: Command, args: []const [:0]const u8) !void {
    const ok = switch (command) {
        .start => try start(ctx),
        .stop => try stop(ctx),
        .restart => try stop(ctx) and try start(ctx),
        .status => {
            // The same exit code as systemctl.
            if (!try status(ctx)) std.process.exit(3);
            return;
        },
        .logs => return logs(ctx, args),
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
    // systemd refuses to start a service that failed too often. This clears the count.
    _ = try systemctl(ctx, &.{ "reset-failed", service }, .ignore);
    if (!try systemctl(ctx, &.{ "start", service }, .inherit)) return false;

    for (0..100) |_| {
        if (!try isRunning(ctx)) break;
        if (serve.isAnswering(ctx, address)) {
            try ctx.print("Running at https://{f}\n", .{address});
            return true;
        }
        try ctx.io.sleep(.fromMilliseconds(50), .awake);
    }
    try ctx.print("The server does not answer. Its last messages:\n", .{});
    const this_start = try std.fmt.allocPrint(ctx.arena, "_SYSTEMD_INVOCATION_ID={s}", .{try property(ctx, "InvocationID")});
    _ = try succeeds(ctx, &.{ "journalctl", "--user", "--no-pager", "--output=cat", "--lines=15", this_start }, .inherit);
    return false;
}

fn stop(ctx: Ctx) !bool {
    if (!try systemctl(ctx, &.{ "stop", service }, .inherit)) return false;
    try ctx.print("Stopped\n", .{});
    return true;
}

fn status(ctx: Ctx) !bool {
    const address = try serviceAddress(ctx) orelse try serve.parseAddress("127.0.0.1", serve.default_port);
    if (try isRunning(ctx)) {
        try ctx.print("Running at https://{f} since {s}\n", .{ address, try property(ctx, "ActiveEnterTimestamp") });
        return true;
    }
    if (serve.isAnswering(ctx, address)) {
        try ctx.print("Not running in the background, but another server is running at https://{f}, such as `aim serve`\n", .{address});
    } else if (try systemctl(ctx, &.{ "--quiet", "is-failed", service }, .ignore)) {
        try ctx.print("Stopped after an error. Run `aim logs` to see it.\n", .{});
    } else {
        try ctx.print("Not running\n", .{});
    }
    return false;
}

fn logs(ctx: Ctx, args: []const [:0]const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{ "journalctl", "--user", "--unit=" ++ service, "--no-pager", "--no-hostname", "--lines=100" });
    for (args) |a| try argv.append(ctx.arena, a);
    return std.process.replace(ctx.io, .{ .argv = argv.items });
}

pub const Endpoint = struct { host: []const u8 = serve.default_host, port: []const u8 = serve.default_port };

/// Where the installed service listens. Null if it is not installed.
pub fn endpoint(ctx: Ctx) !?Endpoint {
    const command = try property(ctx, "ExecStart");
    if (command.len == 0) return null;
    var found: Endpoint = .{};
    var words = std.mem.tokenizeScalar(u8, command, ' ');
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, "--host")) found.host = words.next() orelse break;
        if (std.mem.eql(u8, word, "--port")) found.port = words.next() orelse break;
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

pub fn isRunning(ctx: Ctx) !bool {
    return systemctl(ctx, &.{ "--quiet", "is-active", service }, .ignore);
}

fn property(ctx: Ctx, name: []const u8) ![]const u8 {
    const r = try std.process.run(ctx.arena, ctx.io, .{
        .argv = &.{ "systemctl", "--user", "show", service, "--value", "--property", name },
    });
    return std.mem.trim(u8, r.stdout, " \n");
}

const Output = enum { inherit, ignore };

fn systemctl(ctx: Ctx, args: []const []const u8, output: Output) !bool {
    return succeeds(ctx, try std.mem.concat(ctx.arena, []const u8, &.{ &.{ "systemctl", "--user" }, args }), output);
}

fn succeeds(ctx: Ctx, argv: []const []const u8, output: Output) !bool {
    var child = try switch (output) {
        .inherit => std.process.spawn(ctx.io, .{ .argv = argv }),
        .ignore => std.process.spawn(ctx.io, .{ .argv = argv, .stdout = .ignore, .stderr = .ignore }),
    };
    const term = try child.wait(ctx.io);
    return term.success();
}

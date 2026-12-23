//! A read-only web server, so that other devices can show the agents.
const std = @import("std");
const ui = @import("ui.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;
const Db = @import("db.zig").Db;
const Status = @import("db.zig").Status;
const IpAddress = std.Io.net.IpAddress;

pub const default_host = "0.0.0.0";
pub const default_port = "6969";
/// For one connection, so that a client that never finishes cannot hold a thread.
const time_limit: std.Io.Duration = .fromSeconds(5);

/// What other devices get to see. Prompts stay on this computer.
const PublicAgent = struct {
    id: []const u8,
    /// Empty for an agent that did not register, because its title is the start of its prompt.
    title: []const u8,
    group: []const u8,
    summary: []const u8,
    status: Status,
    /// The only one that aim supports so far.
    program: []const u8 = "Claude Code",
    /// Continues the session. Only works in its folder.
    resume_command: []const u8,
    folder: []const u8,
    /// In seconds since 1970.
    created: i64,
    updated: i64,
};

pub fn run(ctx: Ctx, args: []const [:0]const u8) !void {
    var host: []const u8 = default_host;
    var port: []const u8 = default_port;
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return usage(ctx, "missing value for the last option");
        if (std.mem.eql(u8, args[i], "--host")) {
            host = args[i + 1];
        } else if (std.mem.eql(u8, args[i], "--port")) {
            port = args[i + 1];
        } else return usage(ctx, "unknown option");
    }
    const address = parseAddress(host, port) catch |err| return usage(ctx, switch (err) {
        error.InvalidHost => "the host must be an IP address",
        error.InvalidPort => "the port must be a number up to 65535",
    });
    if (isTaken(ctx, address)) return cannotListen(ctx, address, error.AddressInUse);
    // Without this, the port stays blocked for a minute after a restart.
    var server = address.listen(ctx.io, .{ .reuse_address = true }) catch |err| return cannotListen(ctx, address, err);
    defer server.deinit(ctx.io);
    try ctx.print("Serving the agents on http://{f}/api/agents\n", .{address});

    var connections: std.Io.Group = .init;
    defer connections.cancel(ctx.io);
    while (true) {
        const stream = server.accept(ctx.io) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                // Such as too many open files. Wait, so that this does not use all of a processor.
                try ctx.io.sleep(.fromMilliseconds(200), .awake);
                continue;
            },
        };
        connections.concurrent(ctx.io, handle, .{ ctx, stream }) catch stream.close(ctx.io);
    }
}

pub fn parseAddress(host: []const u8, port: []const u8) error{ InvalidHost, InvalidPort }!IpAddress {
    const number = std.fmt.parseInt(u16, port, 10) catch return error.InvalidPort;
    return IpAddress.parse(host, number) catch error.InvalidHost;
}

/// `reuse_address` also lets two servers share a port without an error, so look for another one first.
fn isTaken(ctx: Ctx, address: IpAddress) bool {
    var alone = address.listen(ctx.io, .{}) catch |err| {
        // Old connections of a stopped server block the port too, but then nothing answers.
        return err == error.AddressInUse and isAnswering(ctx, address);
    };
    alone.deinit(ctx.io);
    return false;
}

pub fn isAnswering(ctx: Ctx, address: IpAddress) bool {
    const stream = address.connect(ctx.io, .{ .mode = .stream }) catch return false;
    stream.close(ctx.io);
    return true;
}

fn cannotListen(ctx: Ctx, address: IpAddress, err: anyerror) !void {
    if (err == error.AddressInUse) {
        try ctx.print("aim serve: {f} is already in use. Run `aim status` to see whether the server runs in the background.\n", .{address});
    } else {
        try ctx.print("aim serve: cannot listen on {f}: {s}\n", .{ address, @errorName(err) });
    }
    std.process.exit(1);
}

fn usage(ctx: Ctx, msg: []const u8) !void {
    try ctx.print("aim serve: {s}\nUsage: aim serve [--host <IP address>] [--port <number>]\n", .{msg});
    std.process.exit(2);
}

fn handle(ctx: Ctx, stream: std.Io.net.Stream) std.Io.Cancelable!void {
    defer stream.close(ctx.io);
    const Done = union(enum) { answered: void, too_slow: std.Io.Cancelable!void };
    var buf: [2]Done = undefined;
    var first: std.Io.Select(Done) = .init(ctx.io, &buf);
    defer first.cancelDiscard();
    first.concurrent(.too_slow, std.Io.sleep, .{ ctx.io, time_limit, .awake }) catch return;
    first.concurrent(.answered, answer, .{ ctx, stream }) catch return;
    _ = try first.await();
}

/// Errors only end this connection. The client may be gone, or not speak HTTP.
fn answer(ctx: Ctx, stream: std.Io.net.Stream) void {
    var in_buf: [8192]u8 = undefined;
    var out_buf: [8192]u8 = undefined;
    var reader = stream.reader(ctx.io, &in_buf);
    var writer = stream.writer(ctx.io, &out_buf);
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;

    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const path = std.mem.sliceTo(request.head.target, '?');
    var status: std.http.Status = .ok;
    var body: []const u8 = undefined;
    if (!std.mem.eql(u8, path, "/api/agents")) {
        status = .not_found;
        body = "{\"error\":\"not found\"}";
    } else if (request.head.method != .GET and request.head.method != .HEAD) {
        status = .method_not_allowed;
        body = "{\"error\":\"only GET is allowed\"}";
    } else {
        body = agentsJson(ctx, arena.allocator()) catch |err| blk: {
            std.log.err("cannot read the agents: {s}", .{@errorName(err)});
            status = .internal_server_error;
            break :blk "{\"error\":\"cannot read the agents\"}";
        };
    }
    request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    }) catch {};
}

fn agentsJson(ctx: Ctx, arena: std.mem.Allocator) ![]const u8 {
    // Each request opens the database again, because connections run at the same time.
    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    const home = ctx.env.get("HOME") orelse "";
    var out: std.ArrayList(PublicAgent) = .empty;
    for (try ui.load(ctx, db, arena)) |a| {
        try out.append(arena, .{
            .id = a.id,
            .title = if (a.registered) a.title else "",
            .group = a.group,
            .summary = a.summary,
            .status = a.status,
            .resume_command = try std.fmt.allocPrint(arena, "claude --resume {s}", .{a.id}),
            .folder = try shortFolder(arena, a.cwd, home),
            .created = a.created,
            .updated = a.updated,
        });
    }
    return std.json.Stringify.valueAlloc(arena, .{ .agents = out.items }, .{});
}

/// Writes the home folder as `~`.
fn shortFolder(arena: std.mem.Allocator, path: []const u8, home: []const u8) ![]const u8 {
    if (home.len == 0 or !std.mem.startsWith(u8, path, home)) return path;
    const rest = path[home.len..];
    if (rest.len > 0 and rest[0] != '/') return path;
    return std.fmt.allocPrint(arena, "~{s}", .{rest});
}

//! A web server, so that other devices can show and control the agents. All traffic is encrypted, and each request
//! must be signed by a paired device.
const std = @import("std");
const folders = @import("folders.zig");
const lifecycle = @import("lifecycle.zig");
const pair = @import("pair.zig");
const remote = @import("remote.zig");
const signature = @import("signature.zig");
const tailscale = @import("tailscale.zig");
const tls = @import("tls.zig");
const ui = @import("ui.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;
const background = @import("background.zig");
const Agent = @import("db.zig").Agent;
const Db = @import("db.zig").Db;
const Kind = @import("db.zig").Kind;
const Status = @import("db.zig").Status;
const IpAddress = std.Io.net.IpAddress;

pub const default_host = "0.0.0.0";
pub const default_port = "6969";
/// For one connection, so that a client that never finishes cannot hold a thread.
const time_limit: std.Io.Duration = .fromSeconds(5);
const max_input = 64 * 1024;
/// Keeps two requests from resuming the same agent twice.
var changing: std.Io.Mutex = .init;

/// What other devices get to see. Prompts stay on this computer.
const PublicAgent = struct {
    id: []const u8,
    /// Empty for an agent that did not register, because its title is the start of its prompt.
    title: []const u8,
    group: []const u8,
    summary: []const u8,
    status: Status,
    /// Whether it runs a shell command, also one in the background.
    shell: bool,
    /// The agent program that owns this session.
    program: []const u8,
    /// Continues the session. Only works in its folder.
    resume_command: []const u8,
    folder: []const u8,
    /// Whether the agent runs in tmux, so that its screen can be shown and typed into.
    controllable: bool,
    /// How another device can get a terminal for an agent that has none.
    open_with: OpenWith,
    /// In seconds since 1970.
    created: i64,
    updated: i64,
};

const OpenWith = enum {
    none,
    @"resume",
    /// It runs in another terminal, so only a copy of the conversation can be opened.
    fork,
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
    const secure = tls.Server.init(ctx) catch |err| {
        try ctx.print("aim serve: cannot use the key in {s}: {s}\n", .{ try tls.keyPath(ctx), @errorName(err) });
        std.process.exit(1);
    };
    defer secure.deinit();
    if (isTaken(ctx, address)) return cannotListen(ctx, address, error.AddressInUse);
    // Without this, the port stays blocked for a minute after a restart.
    var server = address.listen(ctx.io, .{ .reuse_address = true }) catch |err| return cannotListen(ctx, address, err);
    defer server.deinit(ctx.io);
    try ctx.print("Serving the agents on https://{f}/api/agents\n", .{address});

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
        connections.concurrent(ctx.io, handle, .{ ctx, secure, stream, address.getPort() }) catch stream.close(ctx.io);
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

fn handle(ctx: Ctx, secure: tls.Server, stream: std.Io.net.Stream, port: u16) std.Io.Cancelable!void {
    defer stream.close(ctx.io);
    const Done = union(enum) { answered: void, too_slow: std.Io.Cancelable!void };
    var buf: [2]Done = undefined;
    var first: std.Io.Select(Done) = .init(ctx.io, &buf);
    defer first.cancelDiscard();
    first.concurrent(.too_slow, std.Io.sleep, .{ ctx.io, time_limit, .awake }) catch return;
    first.concurrent(.answered, answer, .{ ctx, secure, stream, port }) catch return;
    _ = try first.await();
}

/// Errors only end this connection. The client may be gone, not trust the key, or not speak TLS or HTTP.
fn answer(ctx: Ctx, secure: tls.Server, stream: std.Io.net.Stream, port: u16) void {
    var socket_in: [8192]u8 = undefined;
    var socket_out: [8192]u8 = undefined;
    var reader = stream.reader(ctx.io, &socket_in);
    var writer = stream.writer(ctx.io, &socket_out);
    var in_buf: [8192]u8 = undefined;
    var out_buf: [8192]u8 = undefined;
    var connection: tls.Connection = undefined;
    connection.accept(secure, &reader.interface, &writer.interface, &in_buf, &out_buf) catch return;
    defer connection.deinit();
    defer connection.close();
    var server: std.http.Server = .init(&connection.reader, &connection.writer);
    var request = server.receiveHead() catch return;

    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const reply = respond(ctx, arena.allocator(), &request, stream.socket.address, port) catch |err| blk: {
        std.log.err("cannot answer {s}", .{@errorName(err)});
        break :blk failure(.internal_server_error, "internal error");
    };
    request.respond(reply.body, .{
        .status = reply.status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    }) catch {};
}

const Reply = struct { status: std.http.Status = .ok, body: []const u8 };

fn failure(status: std.http.Status, comptime message: []const u8) Reply {
    return .{ .status = status, .body = "{\"error\":\"" ++ message ++ "\"}" };
}

fn respond(ctx: Ctx, arena: std.mem.Allocator, request: *std.http.Server.Request, from: IpAddress, port: u16) !Reply {
    // Reading the body reuses the memory of the head, so copy what is needed from it.
    const path_and_query = try arena.dupe(u8, request.head.target);
    const path = std.mem.sliceTo(path_and_query, '?');
    const method = request.head.method;
    var signed: signature.Request = .{
        .method = @tagName(method),
        .target = path_and_query,
        .time = "",
        .nonce = "",
        .signature = "",
        .body = "",
        .from = from,
    };
    var headers = request.iterateHeaders();
    while (headers.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "aim-time")) signed.time = try arena.dupe(u8, h.value);
        if (std.ascii.eqlIgnoreCase(h.name, "aim-nonce")) signed.nonce = try arena.dupe(u8, h.value);
        if (std.ascii.eqlIgnoreCase(h.name, "aim-signature")) signed.signature = try arena.dupe(u8, h.value);
    }
    const pairs = std.mem.eql(u8, path, "/api/pair");
    // Before reading the body, so that strangers cannot send much.
    if (!pairs and signed.signature.len == 0) return refused;
    const body = try readBody(arena, request) orelse return bad_input;
    if (pairs) {
        if (method != .POST) return failure(.method_not_allowed, "only POST is allowed");
        return pairDevice(ctx, arena, parseInput(PairInput, arena, body) orelse return bad_input);
    }

    signed.body = body;
    switch (try checkSignature(ctx, arena, signed)) {
        .ok => {},
        .refused => return refused,
        .wrong_time => return failure(.unauthorized, "wrong time"),
        .waiting => return failure(.forbidden, "not confirmed yet"),
    }
    const reads = method == .GET or method == .HEAD;
    if (std.mem.eql(u8, path, "/api/agents")) {
        if (reads) return .{ .body = try agentsJson(ctx, arena, port) };
        if (method != .POST) return failure(.method_not_allowed, "only GET and POST are allowed");
        const input = parseInput(FolderInput, arena, body) orelse return bad_input;
        return startAgent(ctx, arena, input);
    }
    if (std.mem.eql(u8, path, "/api/agents/stop")) {
        if (method != .POST) return failure(.method_not_allowed, "only POST is allowed");
        const input = parseInput(StopInput, arena, body) orelse return bad_input;
        return stopAgents(ctx, arena, input);
    }

    if (std.mem.eql(u8, path, "/api/folders")) {
        if (method == .POST) {
            const input = parseInput(FolderInput, arena, body) orelse return bad_input;
            return createFolder(ctx, arena, input.folder);
        }
        if (!reads) return failure(.method_not_allowed, "only GET and POST are allowed");
        const typed = try queryValue(arena, path_and_query, "path") orelse "~";
        return listFolders(ctx, arena, typed);
    }

    const prefix = "/api/agents/";
    if (!std.mem.startsWith(u8, path, prefix)) return failure(.not_found, "not found");
    var parts = std.mem.splitScalar(u8, path[prefix.len..], '/');
    const id = parts.first();
    const action = std.meta.stringToEnum(enum { screen, input, @"resume", fork, stop }, parts.rest()) orelse return failure(.not_found, "not found");
    switch (action) {
        .screen => {
            if (!reads) return failure(.method_not_allowed, "only GET is allowed");
            const target = try findTarget(ctx, arena, id) orelse return not_in_tmux;
            const screen = remote.look(ctx, arena, target) catch |err| return remoteFailure(err);
            return .{ .body = try std.json.Stringify.valueAlloc(arena, screen, .{}) };
        },
        .input => {
            if (method != .POST) return failure(.method_not_allowed, "only POST is allowed");
            const input = parseInput(remote.Input, arena, body) orelse return bad_input;
            const target = try findTarget(ctx, arena, id) orelse return not_in_tmux;
            remote.send(ctx, arena, target, input) catch |err| return remoteFailure(err);
            return done;
        },
        .@"resume" => {
            if (method != .POST) return failure(.method_not_allowed, "only POST is allowed");
            return resumeAgent(ctx, arena, id);
        },
        .fork => {
            if (method != .POST) return failure(.method_not_allowed, "only POST is allowed");
            return forkAgent(ctx, arena, id);
        },
        .stop => {
            if (method != .POST) return failure(.method_not_allowed, "only POST is allowed");
            const input = parseInput(StopInput, arena, body) orelse return bad_input;
            return stopAgent(ctx, arena, id, input);
        },
    }
}

/// Null if the body is too long or did not arrive.
fn readBody(arena: std.mem.Allocator, request: *std.http.Server.Request) !?[]const u8 {
    // Without a length, reading would wait until the client closes the connection.
    if (request.head.content_length == null and request.head.transfer_encoding == .none) return "";
    var buf: [1024]u8 = undefined;
    return (try request.readerExpectContinue(&buf)).allocRemaining(arena, .limited(max_input)) catch null;
}

/// Null if the body is not a `T` in JSON. A request without a body counts as an empty object.
fn parseInput(comptime T: type, arena: std.mem.Allocator, body: []const u8) ?T {
    return std.json.parseFromSliceLeaky(T, arena, if (body.len == 0) "{}" else body, .{}) catch null;
}

/// The decoded value of `name` in the query, or null if it is not there.
fn queryValue(arena: std.mem.Allocator, path_and_query: []const u8, name: []const u8) !?[]const u8 {
    const start = std.mem.indexOfScalar(u8, path_and_query, '?') orelse return null;
    var parts = std.mem.splitScalar(u8, path_and_query[start + 1 ..], '&');
    while (parts.next()) |part| {
        const key, const value = std.mem.cutScalar(u8, part, '=') orelse .{ part, "" };
        if (!std.mem.eql(u8, key, name)) continue;
        const text = try arena.dupe(u8, value);
        std.mem.replaceScalar(u8, text, '+', ' ');
        return std.Uri.percentDecodeInPlace(text);
    }
    return null;
}

fn checkSignature(ctx: Ctx, arena: std.mem.Allocator, signed: signature.Request) !signature.Verdict {
    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    return signature.check(ctx, arena, db, signed);
}

const PairInput = struct {
    /// From the QR code.
    code: []const u8,
    /// Shown to the user, who decides whether to pair the device.
    name: []const u8,
};

/// Gives a new device its secret. It only works once the user agrees in the terminal with `aim pair`.
fn pairDevice(ctx: Ctx, arena: std.mem.Allocator, input: PairInput) !Reply {
    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    const wrong_code = failure(.forbidden, "wrong or expired code");
    const code_hash = pair.hashCode(input.code);
    const pairing = try db.pairing(arena, &code_hash) orelse return wrong_code;
    if (!util.alive(ctx, arena, pairing.pid, pairing.pid_start)) return wrong_code;

    var fresh: signature.Secret = undefined;
    try ctx.io.randomSecure(&fresh);
    if (!try db.claimPairing(&code_hash, try pair.cleanName(arena, input.name), fresh, ctx.now())) return wrong_code;
    return .{ .body = try std.fmt.allocPrint(arena, "{{\"secret\":\"{x}\"}}", .{&fresh}) };
}

const FolderInput = struct {
    /// An absolute path. It may start with `~`.
    folder: []const u8,
    /// Agent program to start: "claude" (default), "agy", "jcode" or "omp".
    program: []const u8 = "",
};

/// Starts a new agent in tmux.
fn startAgent(ctx: Ctx, arena: std.mem.Allocator, input: FolderInput) !Reply {
    const folder = try absoluteFolder(ctx, arena, input.folder) orelse return bad_input;
    const kind: Kind = if (input.program.len > 0) Kind.parse(input.program) orelse return bad_input else .claude;
    if (!folders.isFolder(ctx, folder)) return no_folder;
    std.Io.Dir.cwd().access(ctx.io, folder, .{ .execute = true }) catch return no_folder;

    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    switch (try lifecycle.start(ctx, arena, db, .{ .blank = .{ .folder = folder, .group = "", .kind = kind } })) {
        .ok => |started| return .{ .body = try std.json.Stringify.valueAlloc(arena, .{ .id = started.id }, .{}) },
        .failed => |why| {
            std.log.err("cannot start an agent: {s}", .{why});
            return failure(.internal_server_error, "cannot start");
        },
    }
}

/// The full path of a folder that another device sent, or null if it does not start with `/` or `~`.
fn absoluteFolder(ctx: Ctx, arena: std.mem.Allocator, typed: []const u8) !?[]const u8 {
    const absolute = std.mem.startsWith(u8, typed, "/") or std.mem.eql(u8, typed, "~") or std.mem.startsWith(u8, typed, "~/");
    // A path ends at a zero byte, so the rest would be ignored.
    if (!absolute or std.mem.indexOfScalar(u8, typed, 0) != null) return null;
    return try folders.resolve(ctx, arena, typed);
}

/// Lists the subfolders of a folder, so that the user can pick one for a new agent.
fn listFolders(ctx: Ctx, arena: std.mem.Allocator, typed: []const u8) !Reply {
    // JSON can only hold a path in UTF-8.
    if (!std.unicode.utf8ValidateSlice(typed)) return bad_input;
    const path = try absoluteFolder(ctx, arena, typed) orelse return bad_input;
    const names = folders.list(ctx, arena, path, null, false) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return failure(.forbidden, "cannot read this folder"),
        error.FileNotFound, error.NotDir, error.NameTooLong, error.SymLinkLoop, error.BadPathName => return no_folder,
        else => return err,
    };
    const home = ctx.env.get("HOME") orelse "";
    const parent = std.fs.path.dirname(path);
    return .{ .body = try std.json.Stringify.valueAlloc(arena, .{
        .path = try shortFolder(arena, path, home),
        .parent = if (parent) |p| try shortFolder(arena, p, home) else null,
        .folders = names,
    }, .{}) };
}

/// Creates a folder and the missing ones above it. Does nothing if it is there already. Answers like `listFolders`.
fn createFolder(ctx: Ctx, arena: std.mem.Allocator, typed: []const u8) !Reply {
    // The list leaves out names with control characters, so the user could not find the folder again.
    if (!folders.printable(typed)) return bad_input;
    const path = try absoluteFolder(ctx, arena, typed) orelse return bad_input;
    folders.create(ctx, path) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem, error.FileNotFound => return failure(.forbidden, "cannot create this folder"),
        error.NotDir, error.PathAlreadyExists => return failure(.conflict, "a file is in the way"),
        error.NameTooLong, error.BadPathName => return bad_input,
        else => return err,
    };
    return listFolders(ctx, arena, typed);
}

/// Continues an ended agent in tmux. Does nothing if it is there already.
fn resumeAgent(ctx: Ctx, arena: std.mem.Allocator, id: []const u8) !Reply {
    try changing.lock(ctx.io);
    defer changing.unlock(ctx.io);
    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    const a = try find(ctx, db, arena, id) orelse return no_agent;
    if (try a.target(arena) != null) return done;
    const how = try lifecycle.opening(ctx, arena, a) orelse return failure(.conflict, "still running outside tmux");
    switch (try lifecycle.start(ctx, arena, db, how)) {
        .ok => return done,
        .failed => |why| {
            std.log.err("cannot resume an agent: {s}", .{why});
            return failure(.internal_server_error, "cannot resume");
        },
    }
}

/// Opens a copy of the conversation in tmux. The original keeps running.
fn forkAgent(ctx: Ctx, arena: std.mem.Allocator, id: []const u8) !Reply {
    try changing.lock(ctx.io);
    defer changing.unlock(ctx.io);
    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    const a = try find(ctx, db, arena, id) orelse return no_agent;
    if (a.kind == .agy or a.kind == .jcode) return failure(.conflict, "cannot copy");
    switch (try lifecycle.start(ctx, arena, db, .{ .forked = a })) {
        .ok => |started| return .{ .body = try std.json.Stringify.valueAlloc(arena, .{ .id = started.id }, .{}) },
        .failed => |why| {
            std.log.err("cannot copy an agent: {s}", .{why});
            return failure(.internal_server_error, "cannot copy");
        },
    }
}

const StopInput = struct {
    /// The user agreed to interrupt work.
    interrupt: bool = false,
};

fn stopAgent(ctx: Ctx, arena: std.mem.Allocator, id: []const u8, input: StopInput) !Reply {
    try changing.lock(ctx.io);
    defer changing.unlock(ctx.io);
    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    const a = try find(ctx, db, arena, id) orelse return no_agent;
    if (a.status == .ended) return done;
    if (!input.interrupt and try lifecycle.interrupts(ctx, arena, db, a)) return failure(.conflict, "may interrupt work");
    if (try lifecycle.stop(ctx, arena, db, a)) return done;
    std.log.err("could not stop an agent in the background", .{});
    return failure(.internal_server_error, "cannot stop");
}

fn stopAgents(ctx: Ctx, arena: std.mem.Allocator, input: StopInput) !Reply {
    try changing.lock(ctx.io);
    defer changing.unlock(ctx.io);
    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    const result = try lifecycle.stopAll(ctx, arena, db, try ui.load(ctx, db, arena), input.interrupt);
    return .{ .body = try std.json.Stringify.valueAlloc(arena, result, .{}) };
}

const done: Reply = .{ .body = "{}" };
const bad_input = failure(.bad_request, "bad input");
const refused = failure(.unauthorized, "not a paired device");
const no_folder = failure(.not_found, "no such folder");
const no_agent = failure(.not_found, "no such agent");

const not_in_tmux = failure(.not_found, "no such agent in tmux");

fn remoteFailure(err: anyerror) !Reply {
    return switch (err) {
        error.BadInput => bad_input,
        error.ScreenChanged => failure(.conflict, "screen changed"),
        error.NotAccepted => failure(.conflict, "not accepted"),
        // The agent has just ended.
        error.TmuxFailed => not_in_tmux,
        else => err,
    };
}

/// The tmux target of an agent, or null if it does not run in tmux.
fn findTarget(ctx: Ctx, arena: std.mem.Allocator, id: []const u8) !?[]const u8 {
    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    const a = try find(ctx, db, arena, id) orelse return null;
    return a.target(arena);
}

fn find(ctx: Ctx, db: Db, arena: std.mem.Allocator, id: []const u8) !?Agent {
    for (try ui.load(ctx, db, arena)) |a| if (std.mem.eql(u8, a.id, id)) return a;
    return null;
}

fn agentsJson(ctx: Ctx, arena: std.mem.Allocator, port: u16) ![]const u8 {
    // Each request opens the database again, because connections run at the same time.
    const db = try Db.open(try util.dbPath(arena, ctx.data_dir));
    defer db.close();
    const home = ctx.env.get("HOME") orelse "";
    var out: std.ArrayList(PublicAgent) = .empty;
    for (try ui.load(ctx, db, arena)) |a| {
        const controllable = try a.target(arena) != null;
        const in_background = a.kind == .claude and try background.exists(ctx, arena, a.job);
        try out.append(arena, .{
            .id = a.id,
            .title = if (a.registered) a.title else "",
            .group = a.group,
            .summary = a.summary,
            .status = a.status,
            .shell = a.status != .ended and (util.runsCommand(ctx, arena, a.pid, a.pid_start) orelse false),
            .program = a.kind.label(),
            .resume_command = if (in_background)
                try std.fmt.allocPrint(arena, "claude attach {s}", .{a.job})
            else
                try std.fmt.allocPrint(arena, "{s} --resume {s}", .{ a.kind.program(), a.id }),
            .folder = try shortFolder(arena, a.cwd, home),
            .controllable = controllable,
            .open_with = if (controllable)
                .none
            else if (in_background or a.status == .ended or a.kind == .jcode)
                .@"resume"
            else if (a.kind == .claude or a.kind == .omp)
                .fork
            else
                .none,
            .created = a.created,
            .updated = a.updated,
        });
    }
    const alternate = if (tailscale.address(port)) |a| try std.fmt.allocPrint(arena, "{f}", .{a}) else "";
    const hostname = util.hostName(arena) orelse "";
    return std.json.Stringify.valueAlloc(arena, .{ .agents = out.items, .alternate = alternate, .hostname = hostname }, .{});
}

/// Writes the home folder as `~`.
fn shortFolder(arena: std.mem.Allocator, path: []const u8, home: []const u8) ![]const u8 {
    if (home.len == 0 or !std.mem.startsWith(u8, path, home)) return path;
    const rest = path[home.len..];
    if (rest.len > 0 and rest[0] != '/') return path;
    return std.fmt.allocPrint(arena, "~{s}", .{rest});
}

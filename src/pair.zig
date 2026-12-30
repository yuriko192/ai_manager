//! Pairs other devices with this computer, so that their apps can control the agents.
const std = @import("std");
const daemon = @import("daemon.zig");
const qr = @import("qr.zig");
const serve = @import("serve.zig");
const signature = @import("signature.zig");
const tailscale = @import("tailscale.zig");
const tls = @import("tls.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;
const Db = @import("db.zig").Db;
const IpAddress = std.Io.net.IpAddress;
const base64 = std.base64.url_safe_no_pad.Encoder;

/// How long the code works, in seconds.
const time_limit = 5 * 60;
const max_name = 40;

pub fn run(ctx: Ctx, db: Db, args: []const [:0]const u8) !void {
    if (!try pair(ctx, db, args)) std.process.exit(1);
}

/// False if no device was paired.
fn pair(ctx: Ctx, db: Db, args: []const [:0]const u8) !bool {
    var host: ?[]const u8 = null;
    var port: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return usage(ctx, "missing value for the last option");
        if (std.mem.eql(u8, args[i], "--host")) {
            host = args[i + 1];
        } else if (std.mem.eql(u8, args[i], "--port")) {
            port = args[i + 1];
        } else return usage(ctx, "unknown option");
    }
    // Only the user may agree to a new device, not an agent that runs this command.
    if (!try std.Io.File.stdin().isTty(ctx.io) or !try std.Io.File.stdout().isTty(ctx.io)) {
        try ctx.print("aim pair: run this in a terminal, because it asks a question.\n", .{});
        return false;
    }

    const endpoints = try findServer(ctx, host, port) orelse return false;
    try removeOldPairings(ctx, db);
    try hideDatabase(ctx);
    var bytes: [16]u8 = undefined;
    try ctx.io.randomSecure(&bytes);
    var code_buf: [base64.calcSize(bytes.len)]u8 = undefined;
    const code = base64.encode(&code_buf, &bytes);
    const code_hash = hashCode(code);
    const pid = std.c.getpid();
    const process = util.proc(ctx, ctx.arena, pid) orelse return error.NoProcess;
    const expires = ctx.now() + time_limit;
    try db.addPairing(.{ .code_hash = &code_hash, .expires = expires, .pid = pid, .pid_start = process.start, .device = 0 });
    defer db.removePairing(&code_hash) catch {};

    const scanned = scan: {
        const screen = try CodeScreen.open(ctx);
        defer screen.close(ctx);
        try showCode(ctx, endpoints, code);
        break :scan try waitForDevice(ctx, db, &code_hash, expires);
    };
    const id = scanned orelse {
        try ctx.print("The code has expired. Run `aim pair` again for a new one.\n", .{});
        return false;
    };
    const device = for (try db.devices(ctx.arena)) |d| {
        if (d.id == id) break d;
    } else return error.NoSuchDevice;
    const number = signature.checkNumber(device.secret);
    try ctx.print("Pair with {s}, which shows {d:0>3} {d:0>3}? [y/N] ", .{ device.name, number / 1000, number % 1000 });
    if (!try userAgrees(ctx)) {
        try ctx.print("Not paired\n", .{});
        return false;
    }
    try db.confirmDevice(id);
    try ctx.print("Paired with {s}\n", .{device.name});
    return true;
}

fn usage(ctx: Ctx, msg: []const u8) !bool {
    try ctx.print("aim pair: {s}\nUsage: aim pair [--host <name or IP address>] [--port <number>]\n", .{msg});
    return false;
}

const Endpoints = struct {
    /// Tried first. The local network address when the computer has one that answers.
    primary: []const u8,
    /// The Tailscale address, when Tailscale is connected and the server answers there too.
    tailscale: ?[]const u8,
};

/// Where other devices reach the server, such as `192.168.0.2:6969`. Starts the server if needed. Null after telling
/// the user what is wrong.
fn findServer(ctx: Ctx, wanted_host: ?[]const u8, wanted_port: ?[]const u8) !?Endpoints {
    const service = try daemon.endpoint(ctx);
    const port = wanted_port orelse if (service) |s| s.port else serve.default_port;
    const here = serve.parseAddress("127.0.0.1", port) catch {
        _ = try usage(ctx, "the port must be a number up to 65535");
        return null;
    };
    // A server on another port than that of the service was started by the user.
    if (wanted_port == null) {
        if (service != null) {
            if (!try daemon.isRunning(ctx) and !serve.isAnswering(ctx, here) and !try daemon.start(ctx)) return null;
        } else if (!serve.isAnswering(ctx, here)) {
            try ctx.print("The server is not running. Run `make install` in the folder of aim, or `aim serve`.\n", .{});
            return null;
        }
    }

    if (wanted_host) |host| {
        if (!isHost(host)) {
            _ = try usage(ctx, "the host must be a name or an IP address");
            return null;
        }
        return .{ .primary = try hostAndPort(ctx, host, port), .tailscale = null };
    }
    const port_number = here.getPort();
    const lan = lanAddress(ctx, port_number);
    const ts = tailscale.address(port_number);
    var primary: ?[]const u8 = null;
    var extra: ?[]const u8 = null;
    if (lan) |a| {
        if (serve.isAnswering(ctx, a)) primary = try std.fmt.allocPrint(ctx.arena, "{f}", .{a});
    }
    if (ts) |a| {
        if (serve.isAnswering(ctx, a)) {
            const text = try std.fmt.allocPrint(ctx.arena, "{f}", .{a});
            if (primary) |p| {
                if (!std.mem.eql(u8, p, text)) extra = text;
            } else primary = text;
        }
    }
    if (primary) |p| return .{ .primary = p, .tailscale = extra };
    if (serve.isAnswering(ctx, here)) {
        try ctx.print("The server only listens on this computer, so other devices cannot reach it. Run `make install` without a HOST in the folder of aim.\n", .{});
        return null;
    }
    if (lan orelse ts) |address| {
        try ctx.print("No server answers at https://{f}. If it uses another address, give it with --host and --port.\n", .{address});
    } else {
        try ctx.print("This computer has no network address. Connect it, or give one with --host.\n", .{});
    }
    if (ts != null) try ctx.print("Tailscale is connected, but the server does not answer there. Allow TCP port {s} on this computer.\n", .{port});
    return null;
}

/// Keeps characters out of the link that have a meaning there.
fn isHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 253) return false;
    for (host) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".-:", c) == null) return false;
    return true;
}

fn hostAndPort(ctx: Ctx, host: []const u8, port: []const u8) ![]const u8 {
    // An IPv6 address needs brackets.
    if (std.mem.indexOfScalar(u8, host, ':') != null) return std.fmt.allocPrint(ctx.arena, "[{s}]:{s}", .{ host, port });
    return std.fmt.allocPrint(ctx.arena, "{s}:{s}", .{ host, port });
}

/// The address that this computer uses in its network. Connecting with UDP only looks up the route, and sends nothing.
fn lanAddress(ctx: Ctx, port: u16) ?IpAddress {
    // Reserved for documentation, so it is never in the local network.
    const outside: IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 9 } };
    const stream = outside.connect(ctx.io, .{ .mode = .dgram }) catch return null;
    defer stream.close(ctx.io);
    var address: std.c.sockaddr.in = undefined;
    var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
    if (std.c.getsockname(stream.socket.handle, @ptrCast(&address), &len) != 0) return null;
    return .{ .ip4 = .{ .bytes = @bitCast(address.addr), .port = port } };
}

/// The database is about to hold secrets. Its folder is private already, unless the user chose an existing one.
fn hideDatabase(ctx: Ctx) !void {
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        const path = try std.fmt.allocPrintSentinel(ctx.arena, "{s}{s}", .{ try util.dbPath(ctx.arena, ctx.data_dir), suffix }, 0);
        if (std.c.chmod(path, 0o600) != 0 and suffix.len == 0) return error.CannotHideDatabase;
    }
}

/// Those whose `aim pair` was closed before it could clean up.
fn removeOldPairings(ctx: Ctx, db: Db) !void {
    for (try db.pairings(ctx.arena)) |p| {
        if (!util.alive(ctx, ctx.arena, p.pid, p.pid_start)) try db.removePairing(p.code_hash);
    }
}

/// The terminal's second screen, which is gone after closing it. So the code disappears once a device has used it,
/// and does not stay in the scrollback.
const CodeScreen = struct {
    const enter = "\x1b[?1049h\x1b[H";
    const leave = "\x1b[?1049l";
    /// These would end aim while the terminal still shows the second screen.
    const ending = [_]std.posix.SIG{ .INT, .TERM, .HUP, .QUIT };

    old: [ending.len]std.posix.Sigaction,
    old_pause: std.posix.Sigaction,

    fn open(ctx: Ctx) !CodeScreen {
        var screen: CodeScreen = undefined;
        // With RESETHAND, the second signal has its normal effect.
        const end: std.posix.Sigaction = .{
            .handler = .{ .handler = leaveAndEnd },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESETHAND,
        };
        for (ending, &screen.old) |sig, *old| std.posix.sigaction(sig, &end, old);
        const ignore: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.TSTP, &ignore, &screen.old_pause);
        errdefer screen.close(ctx);
        try ctx.print(enter, .{});
        return screen;
    }

    fn close(screen: CodeScreen, ctx: Ctx) void {
        ctx.print(leave, .{}) catch {};
        for (ending, &screen.old) |sig, *old| std.posix.sigaction(sig, old, null);
        std.posix.sigaction(.TSTP, &screen.old_pause, null);
    }

    fn leaveAndEnd(sig: std.posix.SIG) callconv(.c) void {
        _ = std.c.write(std.posix.STDOUT_FILENO, leave, leave.len);
        std.posix.raise(sig) catch {};
    }
};

fn pairLink(arena: std.mem.Allocator, endpoints: Endpoints, key: []const u8, code: []const u8, hostname: ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "aim://pair?server=");
    try out.appendSlice(arena, endpoints.primary);
    if (endpoints.tailscale) |extra| {
        try out.appendSlice(arena, "&tailscale=");
        try out.appendSlice(arena, extra);
    }
    if (hostname) |name| {
        try out.appendSlice(arena, "&hostname=");
        try out.appendSlice(arena, name);
    }
    try out.print(arena, "&key={s}&code={s}", .{ key, code });
    return out.items;
}

fn showCode(ctx: Ctx, endpoints: Endpoints, code: []const u8) !void {
    const print = try tls.fingerprint(ctx);
    var key_buf: [base64.calcSize(print.len)]u8 = undefined;
    const hostname = util.hostName(ctx.arena);
    const link = try pairLink(ctx.arena, endpoints, base64.encode(&key_buf, &print), code, if (hostname) |name| if (isHost(name)) name else null else null);
    const drawing = try qr.draw(ctx.arena, link);
    try ctx.print("{s}\n", .{drawing.text});
    if (terminalSize()) |size| {
        // The rows below the code are for the text.
        if (size.col < drawing.columns or size.row < drawing.rows + 6)
            try ctx.print("This window is too small for the code. Make it at least {d} by {d} and run `aim pair` again, or use the link.\n", .{ drawing.columns, drawing.rows + 6 });
    }
    try ctx.print("Scan this in the app, or paste this link there:\n{s}\nIt works once, for {d} minutes, while this command runs. Anyone who sees it can ask to pair.", .{ link, time_limit / 60 });
    if (endpoints.tailscale != null) try ctx.print("\nThe link works on the local network and over Tailscale.", .{});
}

fn terminalSize() ?std.posix.winsize {
    var size: std.posix.winsize = undefined;
    if (std.c.ioctl(std.posix.STDOUT_FILENO, std.c.T.IOCGWINSZ, &size) != 0) return null;
    return if (size.col == 0 or size.row == 0) null else size;
}

/// The ID of the device that used the code. Null if none did in time.
fn waitForDevice(ctx: Ctx, db: Db, code_hash: []const u8, expires: i64) !?i64 {
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    while (true) : (_ = arena.reset(.retain_capacity)) {
        // First, because a device may use the code in the last moment.
        const expired = ctx.now() >= expires;
        const pairing = try db.pairing(arena.allocator(), code_hash) orelse return null;
        if (pairing.device != 0) return pairing.device;
        if (expired) return null;
        try ctx.io.sleep(.fromMilliseconds(300), .awake);
    }
}

fn userAgrees(ctx: Ctx) !bool {
    // Drops what was typed before the question, because it was not meant as the answer.
    const stdin = std.posix.STDIN_FILENO;
    try std.posix.tcsetattr(stdin, .FLUSH, try std.posix.tcgetattr(stdin));
    var buf: [256]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
    const line = reader.interface.takeDelimiterExclusive('\n') catch return false;
    const answer = std.mem.trim(u8, line, " \r\t");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

/// The database only has this, so that nobody can take a code from it.
pub fn hashCode(code: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(code, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

/// The name comes from the device, so it must not be able to control the terminal.
pub fn cleanName(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const short = try arena.dupe(u8, name[0..@min(name.len, max_name)]);
    for (short) |*c| if (!std.ascii.isPrint(c.*)) {
        c.* = '?';
    };
    const trimmed = std.mem.trim(u8, short, " ");
    return if (trimmed.len == 0) "a device without a name" else trimmed;
}

pub fn printDevices(ctx: Ctx, db: Db) !void {
    var found = false;
    for (try db.devices(ctx.arena)) |device| {
        if (!device.confirmed) continue;
        found = true;
        const date = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(device.created, 0)) };
        const day = date.getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        try ctx.print("{d}  {s}  since {d}-{d:0>2}-{d:0>2}\n", .{ device.id, device.name, day.year, month.month.numeric(), month.day_index + 1 });
    }
    if (!found) try ctx.print("No paired devices. Add one with `aim pair`.\n", .{});
}

test "pair link has the tailscale address and hostname when present" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "aim://pair?server=192.168.0.2:6969&tailscale=100.64.0.2:6969&hostname=my-mac&key=k&code=c",
        try pairLink(arena, .{ .primary = "192.168.0.2:6969", .tailscale = "100.64.0.2:6969" }, "k", "c", "my-mac"),
    );
    try std.testing.expectEqualStrings(
        "aim://pair?server=192.168.0.2:6969&key=k&code=c",
        try pairLink(arena, .{ .primary = "192.168.0.2:6969", .tailscale = null }, "k", "c", null),
    );
}

pub fn unpair(ctx: Ctx, db: Db, args: []const [:0]const u8) !void {
    const id = if (args.len == 1) std.fmt.parseInt(i64, args[0], 10) catch null else null;
    if (id == null) {
        try ctx.print("Usage: aim unpair <number>\n`aim devices` shows the numbers.\n", .{});
        std.process.exit(2);
    }
    if (!try db.removeDevice(id.?)) {
        try ctx.print("There is no device {d}. `aim devices` shows the numbers.\n", .{id.?});
        std.process.exit(1);
    }
    try ctx.print("Unpaired. The device is locked out from its next request.\n", .{});
}

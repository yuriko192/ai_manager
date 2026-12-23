//! Encrypted connections for `aim serve`, with OpenSSL, because Zig's standard library only has a TLS client.
//! The C API is declared by hand because only a handful of functions are needed.
const std = @import("std");
const util = @import("util.zig");
const Ctx = util.Ctx;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

const SslCtx = opaque {};
const Ssl = opaque {};
const Method = opaque {};
const Bio = opaque {};
const BioMethod = opaque {};
const Key = opaque {};
const Cert = opaque {};
const Name = opaque {};
const Time = opaque {};
const Integer = opaque {};
const Digest = opaque {};

extern fn TLS_server_method() *const Method;
extern fn SSL_CTX_new(method: *const Method) ?*SslCtx;
extern fn SSL_CTX_free(ctx: *SslCtx) void;
extern fn SSL_CTX_ctrl(ctx: *SslCtx, cmd: c_int, arg: c_long, ptr: ?*anyopaque) c_long;
extern fn SSL_CTX_set_options(ctx: *SslCtx, options: u64) u64;
extern fn SSL_CTX_set_num_tickets(ctx: *SslCtx, count: usize) c_int;
extern fn SSL_CTX_use_certificate(ctx: *SslCtx, cert: *Cert) c_int;
extern fn SSL_CTX_use_PrivateKey(ctx: *SslCtx, key: *Key) c_int;
extern fn SSL_new(ctx: *SslCtx) ?*Ssl;
extern fn SSL_free(ssl: *Ssl) void;
extern fn SSL_set_bio(ssl: *Ssl, in: *Bio, out: *Bio) void;
extern fn SSL_set_accept_state(ssl: *Ssl) void;
extern fn SSL_do_handshake(ssl: *Ssl) c_int;
extern fn SSL_read(ssl: *Ssl, buf: [*]u8, len: c_int) c_int;
extern fn SSL_write(ssl: *Ssl, buf: [*]const u8, len: c_int) c_int;
extern fn SSL_shutdown(ssl: *Ssl) c_int;
extern fn SSL_get_error(ssl: *const Ssl, result: c_int) c_int;
extern fn ERR_clear_error() void;
extern fn BIO_s_mem() *const BioMethod;
extern fn BIO_new(method: *const BioMethod) ?*Bio;
extern fn BIO_free(bio: *Bio) c_int;
extern fn BIO_read(bio: *Bio, buf: [*]u8, len: c_int) c_int;
extern fn BIO_write(bio: *Bio, buf: [*]const u8, len: c_int) c_int;
extern fn EVP_PKEY_Q_keygen(lib: ?*anyopaque, properties: ?[*:0]const u8, kind: [*:0]const u8, ...) ?*Key;
extern fn EVP_PKEY_free(key: *Key) void;
extern fn EVP_sha256() *const Digest;
extern fn PEM_write_bio_PrivateKey(bio: *Bio, key: *const Key, cipher: ?*anyopaque, pass: ?[*]const u8, len: c_int, ask: ?*anyopaque, arg: ?*anyopaque) c_int;
extern fn PEM_read_bio_PrivateKey(bio: *Bio, key: ?*?*Key, ask: ?*anyopaque, arg: ?*anyopaque) ?*Key;
extern fn i2d_PUBKEY(key: *const Key, out: ?*[*]u8) c_int;
extern fn X509_new() ?*Cert;
extern fn X509_free(cert: *Cert) void;
extern fn X509_set_version(cert: *Cert, version: c_long) c_int;
extern fn X509_get_serialNumber(cert: *Cert) *Integer;
extern fn ASN1_INTEGER_set(integer: *Integer, value: c_long) c_int;
extern fn X509_getm_notBefore(cert: *Cert) *Time;
extern fn X509_getm_notAfter(cert: *Cert) *Time;
extern fn X509_time_adj_ex(time: *Time, days: c_int, seconds: c_long, from: ?*anyopaque) ?*Time;
extern fn X509_NAME_new() ?*Name;
extern fn X509_NAME_free(name: *Name) void;
extern fn X509_NAME_add_entry_by_txt(name: *Name, field: [*:0]const u8, kind: c_int, bytes: [*]const u8, len: c_int, loc: c_int, set: c_int) c_int;
extern fn X509_set_subject_name(cert: *Cert, name: *const Name) c_int;
extern fn X509_set_issuer_name(cert: *Cert, name: *const Name) c_int;
extern fn X509_set_pubkey(cert: *Cert, key: *Key) c_int;
extern fn X509_sign(cert: *Cert, key: *Key, digest: *const Digest) c_int;

const SSL_CTRL_SET_SESS_CACHE_MODE = 44;
const SSL_CTRL_SET_MIN_PROTO_VERSION = 123;
const SSL_SESS_CACHE_OFF = 0;
const SSL_OP_NO_TICKET = 1 << 14;
const TLS1_2_VERSION = 0x0303;
const SSL_ERROR_WANT_READ = 2;
const SSL_ERROR_ZERO_RETURN = 6;
const MBSTRING_ASC = 0x1000 | 1;

/// SHA-256 of the public key in its standard form (SubjectPublicKeyInfo), as in `curl --pinnedpubkey`.
pub const Fingerprint = [32]u8;

pub fn keyPath(ctx: Ctx) ![]const u8 {
    return std.fs.path.join(ctx.arena, &.{ ctx.data_dir, "tls-key.pem" });
}

/// Creates the key of this computer if there is none yet. Devices only trust this one, so it must stay the same.
fn loadOrCreateKey(ctx: Ctx) !*Key {
    const path = try keyPath(ctx);
    const cwd = std.Io.Dir.cwd();
    const data = cwd.readFileAlloc(ctx.io, path, ctx.arena, .limited(16 * 1024)) catch |err| switch (err) {
        error.FileNotFound => blk: {
            const pem = try newKey(ctx.arena);
            // Written in one step, so that nobody reads half a key. Fails if another `aim` was faster.
            var file = try cwd.createFileAtomic(ctx.io, path, .{ .permissions = .fromMode(0o600) });
            defer file.deinit(ctx.io);
            try file.file.writeStreamingAll(ctx.io, pem);
            file.link(ctx.io) catch |link_err| if (link_err != error.PathAlreadyExists) return link_err;
            break :blk try cwd.readFileAlloc(ctx.io, path, ctx.arena, .limited(16 * 1024));
        },
        else => return err,
    };
    const bio = BIO_new(BIO_s_mem()) orelse return error.OutOfMemory;
    defer _ = BIO_free(bio);
    if (BIO_write(bio, data.ptr, @intCast(data.len)) != data.len) return error.InvalidKey;
    return PEM_read_bio_PrivateKey(bio, null, null, null) orelse error.InvalidKey;
}

fn newKey(arena: std.mem.Allocator) ![]const u8 {
    const key = EVP_PKEY_Q_keygen(null, null, "EC", @as([*:0]const u8, "P-256")) orelse return error.Tls;
    defer EVP_PKEY_free(key);
    const bio = BIO_new(BIO_s_mem()) orelse return error.OutOfMemory;
    defer _ = BIO_free(bio);
    if (PEM_write_bio_PrivateKey(bio, key, null, null, 0, null, null) != 1) return error.Tls;
    var buf: [4096]u8 = undefined;
    const len = BIO_read(bio, &buf, buf.len);
    if (len <= 0) return error.Tls;
    return arena.dupe(u8, buf[0..@intCast(len)]);
}

fn fingerprintOf(key: *Key) !Fingerprint {
    var der: [512]u8 = undefined;
    const len = i2d_PUBKEY(key, null);
    if (len <= 0 or len > der.len) return error.Tls;
    var end: [*]u8 = &der;
    if (i2d_PUBKEY(key, &end) != len) return error.Tls;
    var out: Fingerprint = undefined;
    std.crypto.hash.sha2.Sha256.hash(der[0..@intCast(len)], &out, .{});
    return out;
}

pub fn fingerprint(ctx: Ctx) !Fingerprint {
    const key = try loadOrCreateKey(ctx);
    defer EVP_PKEY_free(key);
    return fingerprintOf(key);
}

/// TLS cannot do without a certificate. Devices ignore everything in it except the key, so it needs no fixed content.
fn certify(key: *Key) !*Cert {
    const cert = X509_new() orelse return error.OutOfMemory;
    errdefer X509_free(cert);
    const name = X509_NAME_new() orelse return error.OutOfMemory;
    defer X509_NAME_free(name);
    const ok = X509_set_version(cert, 2) == 1 and
        ASN1_INTEGER_set(X509_get_serialNumber(cert), 1) == 1 and
        X509_time_adj_ex(X509_getm_notBefore(cert), -1, 0, null) != null and
        X509_time_adj_ex(X509_getm_notAfter(cert), 3650, 0, null) != null and
        X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, "aim", 3, -1, 0) == 1 and
        X509_set_subject_name(cert, name) == 1 and
        X509_set_issuer_name(cert, name) == 1 and
        X509_set_pubkey(cert, key) == 1 and
        X509_sign(cert, key, EVP_sha256()) > 0;
    return if (ok) cert else error.Tls;
}

/// The key and settings that all connections share.
pub const Server = struct {
    ctx: *SslCtx,

    pub fn init(ctx: Ctx) !Server {
        const key = try loadOrCreateKey(ctx);
        defer EVP_PKEY_free(key);
        const cert = try certify(key);
        defer X509_free(cert);
        const ssl_ctx = SSL_CTX_new(TLS_server_method()) orelse return error.Tls;
        errdefer SSL_CTX_free(ssl_ctx);
        _ = SSL_CTX_set_options(ssl_ctx, SSL_OP_NO_TICKET);
        _ = SSL_CTX_ctrl(ssl_ctx, SSL_CTRL_SET_SESS_CACHE_MODE, SSL_SESS_CACHE_OFF, null);
        const ok = SSL_CTX_ctrl(ssl_ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, null) == 1 and
            SSL_CTX_set_num_tickets(ssl_ctx, 0) == 1 and
            SSL_CTX_use_certificate(ssl_ctx, cert) == 1 and
            SSL_CTX_use_PrivateKey(ssl_ctx, key) == 1;
        return if (ok) .{ .ctx = ssl_ctx } else error.Tls;
    }

    pub fn deinit(s: Server) void {
        SSL_CTX_free(s.ctx);
    }
};

/// Encrypts one connection. OpenSSL only sees memory, and the bytes go through `std.Io`, so that a connection that
/// takes too long can still be canceled.
pub const Connection = struct {
    ssl: *Ssl,
    /// Encrypted bytes from the client, for OpenSSL. `ssl` owns it.
    received: *Bio,
    /// Encrypted bytes from OpenSSL, for the client. `ssl` owns it.
    unsent: *Bio,
    socket_reader: *Reader,
    socket_writer: *Writer,
    reader: Reader,
    writer: Writer,

    /// Must not move after this, because the reader and writer find the connection by their own address.
    pub fn accept(c: *Connection, server: Server, socket_reader: *Reader, socket_writer: *Writer, in: []u8, out: []u8) !void {
        const ssl = SSL_new(server.ctx) orelse return error.OutOfMemory;
        errdefer SSL_free(ssl);
        const received = BIO_new(BIO_s_mem()) orelse return error.OutOfMemory;
        const unsent = BIO_new(BIO_s_mem()) orelse {
            _ = BIO_free(received);
            return error.OutOfMemory;
        };
        SSL_set_bio(ssl, received, unsent);
        SSL_set_accept_state(ssl);
        c.* = .{
            .ssl = ssl,
            .received = received,
            .unsent = unsent,
            .socket_reader = socket_reader,
            .socket_writer = socket_writer,
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = in, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = out },
        };
        while (true) {
            ERR_clear_error();
            const result = SSL_do_handshake(ssl);
            if (result == 1) return c.send();
            if (!try c.proceed(result)) return error.EndOfStream;
        }
    }

    /// Tells the client that nothing was cut off.
    pub fn close(c: *Connection) void {
        ERR_clear_error();
        _ = SSL_shutdown(c.ssl);
        c.send() catch {};
    }

    pub fn deinit(c: *Connection) void {
        SSL_free(c.ssl);
    }

    /// Gives OpenSSL what it needs to try again. False if the client closed the connection.
    fn proceed(c: *Connection, result: c_int) !bool {
        const reason = SSL_get_error(c.ssl, result);
        // Also tells the client why the connection fails.
        try c.send();
        switch (reason) {
            SSL_ERROR_WANT_READ => {},
            SSL_ERROR_ZERO_RETURN => return false,
            else => return error.Tls,
        }
        const data = try c.socket_reader.peekGreedy(1);
        const taken = BIO_write(c.received, data.ptr, @intCast(data.len));
        if (taken <= 0) return error.OutOfMemory;
        c.socket_reader.toss(@intCast(taken));
        return true;
    }

    fn send(c: *Connection) !void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const len = BIO_read(c.unsent, &buf, buf.len);
            if (len <= 0) break;
            try c.socket_writer.writeAll(buf[0..@intCast(len)]);
        }
        try c.socket_writer.flush();
    }

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const c: *Connection = @alignCast(@fieldParentPtr("reader", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        if (dest.len == 0) return 0;
        while (true) {
            ERR_clear_error();
            const result = SSL_read(c.ssl, dest.ptr, std.math.lossyCast(c_int, dest.len));
            if (result > 0) {
                w.advance(@intCast(result));
                return @intCast(result);
            }
            if (!(c.proceed(result) catch return error.ReadFailed)) return error.EndOfStream;
        }
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const c: *Connection = @alignCast(@fieldParentPtr("writer", w));
        try c.encrypt(w.buffered());
        w.end = 0;
        var len: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try c.encrypt(bytes);
            len += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try c.encrypt(last);
            len += last.len;
        }
        c.send() catch return error.WriteFailed;
        return len;
    }

    /// Always takes everything, because it only writes to memory.
    fn encrypt(c: *Connection, bytes: []const u8) Writer.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            ERR_clear_error();
            const result = SSL_write(c.ssl, rest.ptr, std.math.lossyCast(c_int, rest.len));
            if (result <= 0) return error.WriteFailed;
            rest = rest[@intCast(result)..];
        }
    }
};

//! SQLite store for agents. The C API is declared by hand because only a
//! handful of functions are needed.
const std = @import("std");
const signature = @import("signature.zig");
const tmux = @import("tmux.zig");

const Sqlite = opaque {};
const CStmt = opaque {};

extern fn sqlite3_open(path: [*:0]const u8, db: *?*Sqlite) c_int;
extern fn sqlite3_close(db: *Sqlite) c_int;
extern fn sqlite3_busy_timeout(db: *Sqlite, ms: c_int) c_int;
extern fn sqlite3_exec(db: *Sqlite, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, err: ?*?[*:0]u8) c_int;
extern fn sqlite3_prepare_v2(db: *Sqlite, sql: [*]const u8, len: c_int, stmt: *?*CStmt, tail: ?*?[*]const u8) c_int;
/// The destructor is declared as an integer so that SQLITE_TRANSIENT (-1) can be passed.
extern fn sqlite3_bind_text(stmt: *CStmt, idx: c_int, text: [*]const u8, len: c_int, destructor: isize) c_int;
extern fn sqlite3_bind_int64(stmt: *CStmt, idx: c_int, value: i64) c_int;
extern fn sqlite3_changes(db: *Sqlite) c_int;
extern fn sqlite3_last_insert_rowid(db: *Sqlite) i64;
extern fn sqlite3_step(stmt: *CStmt) c_int;
extern fn sqlite3_finalize(stmt: *CStmt) c_int;
extern fn sqlite3_column_text(stmt: *CStmt, col: c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(stmt: *CStmt, col: c_int) c_int;
extern fn sqlite3_column_int64(stmt: *CStmt, col: c_int) i64;

const ROW = 100;
const DONE = 101;

pub const Error = error{Sqlite};

pub const Status = enum {
    /// Started by aim; no hook has reported yet.
    starting,
    working,
    needs_input,
    idle,
    ended,

    pub fn label(s: Status) []const u8 {
        return switch (s) {
            .starting => "running",
            .working => "working",
            .needs_input => "needs input",
            .idle => "idle",
            .ended => "ended",
        };
    }
};

pub const Kind = enum {
    claude,
    agy,
    jcode,
    omp,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .claude => "Claude Code",
            .agy => "Antigravity",
            .jcode => "Jcode",
            .omp => "OMP",
        };
    }

    pub fn shortLabel(k: Kind) []const u8 {
        return switch (k) {
            .claude => "Claude",
            .agy => "Antigravity",
            .jcode => "Jcode",
            .omp => "OMP",
        };
    }

    pub fn program(k: Kind) []const u8 {
        return switch (k) {
            .claude => "claude",
            .agy => "agy",
            .jcode => "jcode",
            .omp => "omp",
        };
    }

    pub fn parse(s: []const u8) ?Kind {
        if (std.ascii.eqlIgnoreCase(s, "claude") or std.ascii.eqlIgnoreCase(s, "claude code")) return .claude;
        if (std.ascii.eqlIgnoreCase(s, "agy") or std.ascii.eqlIgnoreCase(s, "antigravity")) return .agy;
        if (std.ascii.eqlIgnoreCase(s, "jcode")) return .jcode;
        if (std.ascii.eqlIgnoreCase(s, "omp") or std.ascii.eqlIgnoreCase(s, "oh my pi")) return .omp;
        return null;
    }
};

pub const Agent = struct {
    id: []const u8,
    cwd: []const u8,
    title: []const u8,
    group: []const u8,
    summary: []const u8,
    prompt: []const u8,
    status: Status,
    registered: bool,
    /// tmux session created by aim, or empty.
    tmux: []const u8,
    /// tmux pane id when the agent runs in a session aim did not create, or empty.
    pane: []const u8,
    /// Claude Code's id for a session in the background, for `claude attach`, or empty.
    job: []const u8,
    pid: i64,
    pid_start: i64,
    created: i64,
    updated: i64,
    /// Subagents and other tasks without a process of their own that still ran when the agent became idle.
    tasks: i64,
    kind: Kind = .claude,

    pub fn displayTitle(a: Agent) []const u8 {
        return if (a.title.len > 0) a.title else "New agent";
    }

    pub fn shown(a: Agent) tmux.Shown {
        return .{ .title = a.displayTitle(), .working = a.status == .working };
    }

    /// The tmux target of a running agent, or null if it is not in tmux.
    pub fn target(a: Agent, arena: std.mem.Allocator) !?[]const u8 {
        if (a.tmux.len > 0) return try std.fmt.allocPrint(arena, "={s}:", .{a.tmux});
        if (a.pane.len > 0) return a.pane;
        return null;
    }
};

const columns = "id,cwd,title,grp,summary,prompt,status,registered,tmux,pane,pid,pid_start,created,updated,job,tasks,kind";

pub const Db = struct {
    handle: *Sqlite,

    pub fn open(path: [:0]const u8) Error!Db {
        var handle: ?*Sqlite = null;
        const rc = sqlite3_open(path.ptr, &handle);
        const h = handle orelse return error.Sqlite;
        errdefer _ = sqlite3_close(h);
        if (rc != 0) return error.Sqlite;
        _ = sqlite3_busy_timeout(h, 2000);
        const schema =
            \\PRAGMA journal_mode=WAL;
            \\CREATE TABLE IF NOT EXISTS agents(
            \\  id TEXT PRIMARY KEY,
            \\  cwd TEXT NOT NULL DEFAULT '',
            \\  title TEXT NOT NULL DEFAULT '',
            \\  grp TEXT NOT NULL DEFAULT '',
            \\  grp_locked INTEGER NOT NULL DEFAULT 0,
            \\  summary TEXT NOT NULL DEFAULT '',
            \\  prompt TEXT NOT NULL DEFAULT '',
            \\  status TEXT NOT NULL DEFAULT 'starting',
            \\  registered INTEGER NOT NULL DEFAULT 0,
            \\  tmux TEXT NOT NULL DEFAULT '',
            \\  pane TEXT NOT NULL DEFAULT '',
            \\  pid INTEGER NOT NULL DEFAULT 0,
            \\  pid_start INTEGER NOT NULL DEFAULT 0,
            \\  created INTEGER NOT NULL DEFAULT 0,
            \\  updated INTEGER NOT NULL DEFAULT 0,
            \\  job TEXT NOT NULL DEFAULT '',
            \\  tasks INTEGER NOT NULL DEFAULT 0,
            \\  kind TEXT NOT NULL DEFAULT 'claude'
            \\);
            \\CREATE TABLE IF NOT EXISTS continued(
            \\  id TEXT PRIMARY KEY,
            \\  by TEXT NOT NULL
            \\);
            \\CREATE TABLE IF NOT EXISTS devices(
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  name TEXT NOT NULL,
            \\  secret TEXT NOT NULL,
            \\  confirmed INTEGER NOT NULL DEFAULT 0,
            \\  created INTEGER NOT NULL
            \\);
            \\CREATE TABLE IF NOT EXISTS pairings(
            \\  code_hash TEXT PRIMARY KEY,
            \\  expires INTEGER NOT NULL,
            \\  pid INTEGER NOT NULL,
            \\  pid_start INTEGER NOT NULL,
            \\  device INTEGER NOT NULL DEFAULT 0
            \\);
        ;
        if (sqlite3_exec(h, schema, null, null, null) != 0) return error.Sqlite;
        // For databases from before these columns. Fails when they are already there.
        _ = sqlite3_exec(h, "ALTER TABLE agents ADD COLUMN job TEXT NOT NULL DEFAULT ''", null, null, null);
        _ = sqlite3_exec(h, "ALTER TABLE agents ADD COLUMN tasks INTEGER NOT NULL DEFAULT 0", null, null, null);
        _ = sqlite3_exec(h, "ALTER TABLE agents ADD COLUMN kind TEXT NOT NULL DEFAULT 'claude'", null, null, null);
        return .{ .handle = h };
    }

    pub fn close(db: Db) void {
        _ = sqlite3_close(db.handle);
    }

    fn prepare(db: Db, sql: []const u8, args: anytype) Error!*CStmt {
        var stmt: ?*CStmt = null;
        if (sqlite3_prepare_v2(db.handle, sql.ptr, @intCast(sql.len), &stmt, null) != 0) return error.Sqlite;
        const s = stmt orelse return error.Sqlite;
        errdefer _ = sqlite3_finalize(s);
        inline for (args, 1..) |arg, i| {
            const rc = switch (@TypeOf(arg)) {
                i64 => sqlite3_bind_int64(s, i, arg),
                else => blk: {
                    const bytes: []const u8 = arg;
                    break :blk sqlite3_bind_text(s, i, bytes.ptr, @intCast(bytes.len), -1);
                },
            };
            if (rc != 0) return error.Sqlite;
        }
        return s;
    }

    /// Runs a statement that returns no rows.
    pub fn exec(db: Db, sql: []const u8, args: anytype) Error!void {
        const s = try db.prepare(sql, args);
        defer _ = sqlite3_finalize(s);
        if (sqlite3_step(s) != DONE) return error.Sqlite;
    }

    fn text(arena: std.mem.Allocator, s: *CStmt, col: c_int) ![]const u8 {
        const ptr = sqlite3_column_text(s, col) orelse return "";
        const len: usize = @intCast(sqlite3_column_bytes(s, col));
        return arena.dupe(u8, ptr[0..len]);
    }

    fn query(db: Db, arena: std.mem.Allocator, comptime tail: []const u8, args: anytype) ![]Agent {
        const s = try db.prepare("SELECT " ++ columns ++ " FROM agents " ++ tail, args);
        defer _ = sqlite3_finalize(s);
        var out: std.ArrayList(Agent) = .empty;
        while (true) {
            switch (sqlite3_step(s)) {
                ROW => {},
                DONE => break,
                else => return error.Sqlite,
            }
            try out.append(arena, .{
                .id = try text(arena, s, 0),
                .cwd = try text(arena, s, 1),
                .title = try text(arena, s, 2),
                .group = try text(arena, s, 3),
                .summary = try text(arena, s, 4),
                .prompt = try text(arena, s, 5),
                .status = std.meta.stringToEnum(Status, try text(arena, s, 6)) orelse .idle,
                .registered = sqlite3_column_int64(s, 7) != 0,
                .tmux = try text(arena, s, 8),
                .pane = try text(arena, s, 9),
                .pid = sqlite3_column_int64(s, 10),
                .pid_start = sqlite3_column_int64(s, 11),
                .created = sqlite3_column_int64(s, 12),
                .updated = sqlite3_column_int64(s, 13),
                .job = try text(arena, s, 14),
                .tasks = sqlite3_column_int64(s, 15),
                .kind = std.meta.stringToEnum(Kind, try text(arena, s, 16)) orelse .claude,
            });
        }
        return out.items;
    }

    /// Newest first. Ordered by creation so that rows do not jump while the user clicks.
    pub fn list(db: Db, arena: std.mem.Allocator) ![]Agent {
        return db.query(arena, "ORDER BY created DESC, id LIMIT 1000", .{});
    }

    pub fn get(db: Db, arena: std.mem.Allocator, id: []const u8) !?Agent {
        const rows = try db.query(arena, "WHERE id=?1", .{id});
        return if (rows.len == 0) null else rows[0];
    }

    /// Creates the row if it is missing. The directory is only set once, because
    /// a session can only be resumed from the directory it started in.
    pub fn ensure(db: Db, id: []const u8, cwd: []const u8, kind: Kind, now: i64) !void {
        try db.exec("INSERT OR IGNORE INTO agents(id,cwd,kind,created,updated) VALUES(?1,?2,?3,?4,?4)", .{ id, cwd, @tagName(kind), now });
    }

    pub fn byPid(db: Db, arena: std.mem.Allocator, pid: i64, pid_start: i64) !?Agent {
        const rows = try db.query(arena, "WHERE pid=?1 AND pid_start=?2 AND status<>'ended' ORDER BY updated DESC LIMIT 1", .{ pid, pid_start });
        return if (rows.len == 0) null else rows[0];
    }

    pub fn setStatus(db: Db, id: []const u8, status: Status, now: i64) !void {
        try db.exec("UPDATE agents SET status=?2, updated=?3 WHERE id=?1", .{ id, @tagName(status), now });
    }

    pub fn setTasks(db: Db, id: []const u8, tasks: i64) !void {
        try db.exec("UPDATE agents SET tasks=?2 WHERE id=?1", .{ id, tasks });
    }

    pub fn setGroup(db: Db, id: []const u8, group: []const u8, locked: bool) !void {
        try db.exec("UPDATE agents SET grp=?2, grp_locked=?3 WHERE id=?1", .{ id, group, @as(i64, @intFromBool(locked)) });
    }

    /// Records that the session runs in the background. After /clear the job holds a new
    /// conversation, which also gets the tmux session that shows the job.
    pub fn setJob(db: Db, id: []const u8, job: []const u8, pid: i64, pid_start: i64) !void {
        try db.exec(
            \\UPDATE agents SET pid=?3, pid_start=?4, pane='', job=?2,
            \\  tmux=coalesce((SELECT tmux FROM agents WHERE job=?2 AND tmux<>'' LIMIT 1),'') WHERE id=?1
        , .{ id, job, pid, pid_start });
        try db.exec("UPDATE agents SET tmux='', job='' WHERE job=?1 AND id<>?2", .{ job, id });
    }

    /// Copies what is known about `origin` to the session that continues it, except what
    /// that session already registered itself. `replace` also removes `origin`.
    pub fn takeOver(db: Db, id: []const u8, origin: []const u8, replace: bool) !void {
        try db.exec(
            \\UPDATE agents SET
            \\  title=iif(agents.registered,agents.title,o.title),
            \\  summary=iif(agents.registered,agents.summary,o.summary),
            \\  grp=iif(agents.grp_locked OR (agents.registered AND NOT o.grp_locked),agents.grp,o.grp),
            \\  grp_locked=max(agents.grp_locked,o.grp_locked),
            \\  prompt=iif(o.prompt='',agents.prompt,o.prompt),
            \\  registered=max(agents.registered,o.registered)
            \\FROM agents o WHERE agents.id=?1 AND o.id=?2
        , .{ id, origin });
        if (!replace) return;
        try db.exec("UPDATE agents SET created=o.created FROM agents o WHERE agents.id=?1 AND o.id=?2", .{ id, origin });
        try db.exec("INSERT OR REPLACE INTO continued(id,by) VALUES(?1,?2)", .{ origin, id });
        try db.remove(origin);
    }

    /// The sessions that were replaced by another one, which continues their conversation.
    pub fn continued(db: Db, arena: std.mem.Allocator) !std.StringHashMapUnmanaged([]const u8) {
        const s = try db.prepare("SELECT id, by FROM continued", .{});
        defer _ = sqlite3_finalize(s);
        var out: std.StringHashMapUnmanaged([]const u8) = .empty;
        while (true) switch (sqlite3_step(s)) {
            ROW => try out.put(arena, try text(arena, s, 0), try text(arena, s, 1)),
            DONE => return out,
            else => return error.Sqlite,
        };
    }

    pub fn remove(db: Db, id: []const u8) !void {
        try db.exec("DELETE FROM agents WHERE id=?1", .{id});
    }

    /// A device that the user pairs with `aim pair`.
    pub const Device = struct {
        id: i64,
        name: []const u8,
        secret: signature.Secret,
        /// False until the user agrees.
        confirmed: bool,
        created: i64,
    };

    pub fn devices(db: Db, arena: std.mem.Allocator) ![]Device {
        const s = try db.prepare("SELECT id,name,secret,confirmed,created FROM devices ORDER BY id", .{});
        defer _ = sqlite3_finalize(s);
        var out: std.ArrayList(Device) = .empty;
        while (true) {
            switch (sqlite3_step(s)) {
                ROW => {},
                DONE => break,
                else => return error.Sqlite,
            }
            var secret: signature.Secret = undefined;
            const hex = try text(arena, s, 2);
            if (hex.len != 2 * secret.len) return error.InvalidSecret;
            _ = try std.fmt.hexToBytes(&secret, hex);
            try out.append(arena, .{
                .id = sqlite3_column_int64(s, 0),
                .name = try text(arena, s, 1),
                .secret = secret,
                .confirmed = sqlite3_column_int64(s, 3) != 0,
                .created = sqlite3_column_int64(s, 4),
            });
        }
        return out.items;
    }

    pub fn confirmDevice(db: Db, id: i64) !void {
        try db.exec("UPDATE devices SET confirmed=1 WHERE id=?1", .{id});
        if (sqlite3_changes(db.handle) == 0) return error.NoSuchDevice;
    }

    /// False if there is no such device.
    pub fn removeDevice(db: Db, id: i64) !bool {
        try db.exec("DELETE FROM devices WHERE id=?1", .{id});
        return sqlite3_changes(db.handle) > 0;
    }

    /// A run of `aim pair`.
    pub const Pairing = struct {
        code_hash: []const u8,
        expires: i64,
        /// The process of `aim pair`. The code only works while it runs.
        pid: i64,
        pid_start: i64,
        /// The device that used the code, or 0.
        device: i64,
    };

    pub fn addPairing(db: Db, p: Pairing) !void {
        try db.exec("INSERT INTO pairings(code_hash,expires,pid,pid_start) VALUES(?1,?2,?3,?4)", .{ p.code_hash, p.expires, p.pid, p.pid_start });
    }

    /// The device stays, if the user agreed to it.
    pub fn removePairing(db: Db, code_hash: []const u8) !void {
        try db.exec("DELETE FROM devices WHERE confirmed=0 AND id=(SELECT device FROM pairings WHERE code_hash=?1)", .{code_hash});
        try db.exec("DELETE FROM pairings WHERE code_hash=?1", .{code_hash});
    }

    pub fn pairings(db: Db, arena: std.mem.Allocator) ![]Pairing {
        const s = try db.prepare("SELECT code_hash,expires,pid,pid_start,device FROM pairings", .{});
        defer _ = sqlite3_finalize(s);
        var out: std.ArrayList(Pairing) = .empty;
        while (true) {
            switch (sqlite3_step(s)) {
                ROW => {},
                DONE => break,
                else => return error.Sqlite,
            }
            try out.append(arena, .{
                .code_hash = try text(arena, s, 0),
                .expires = sqlite3_column_int64(s, 1),
                .pid = sqlite3_column_int64(s, 2),
                .pid_start = sqlite3_column_int64(s, 3),
                .device = sqlite3_column_int64(s, 4),
            });
        }
        return out.items;
    }

    pub fn pairing(db: Db, arena: std.mem.Allocator, code_hash: []const u8) !?Pairing {
        for (try db.pairings(arena)) |p| if (std.mem.eql(u8, p.code_hash, code_hash)) return p;
        return null;
    }

    pub fn pairingOf(db: Db, arena: std.mem.Allocator, device: i64) !?Pairing {
        for (try db.pairings(arena)) |p| if (p.device == device) return p;
        return null;
    }

    /// Uses up the code and adds the device, in one step, so that a code never works twice. False if the code does
    /// not work any more.
    pub fn claimPairing(db: Db, code_hash: []const u8, name: []const u8, secret: signature.Secret, now: i64) !bool {
        try db.exec("BEGIN IMMEDIATE", .{});
        errdefer db.exec("ROLLBACK", .{}) catch {};
        const hex = std.fmt.bytesToHex(secret, .lower);
        try db.exec("INSERT INTO devices(name,secret,created) VALUES(?1,?2,?3)", .{ name, &hex, now });
        const id = sqlite3_last_insert_rowid(db.handle);
        try db.exec("UPDATE pairings SET device=?2 WHERE code_hash=?1 AND device=0 AND expires>?3", .{ code_hash, id, now });
        const claimed = sqlite3_changes(db.handle) == 1;
        try db.exec(if (claimed) "COMMIT" else "ROLLBACK", .{});
        return claimed;
    }

    pub const Group = struct { name: []const u8, titles: []const u8, folders: []const u8 };

    /// Recently used groups with a few of their titles and folders.
    pub fn groups(db: Db, arena: std.mem.Allocator, limit: i64) ![]Group {
        const s = try db.prepare(
            \\SELECT grp, substr(group_concat(title, '; '),1,160), substr(group_concat(DISTINCT cwd),1,160) FROM (SELECT grp,title,cwd,updated FROM agents WHERE grp<>'' ORDER BY updated DESC)
            \\GROUP BY grp ORDER BY max(updated) DESC LIMIT ?1
        , .{limit});
        defer _ = sqlite3_finalize(s);
        var out: std.ArrayList(Group) = .empty;
        while (sqlite3_step(s) == ROW)
            try out.append(arena, .{ .name = try text(arena, s, 0), .titles = try text(arena, s, 1), .folders = try text(arena, s, 2) });
        return out.items;
    }
};

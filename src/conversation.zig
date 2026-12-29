//! Finds conversations of Claude Code, Antigravity, Jcode and OMP that never reported to aim, for example from before hooks were installed.
//!
//! The files read here are not a documented interface. When they look different, the conversation counts as missing.
const std = @import("std");
const db_mod = @import("db.zig");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;
const Ctx = util.Ctx;
const Db = db_mod.Db;

const part_size = 64 << 10;

const Conversation = struct {
    kind: db_mod.Kind = .claude,
    /// Where it must be resumed.
    folder: []const u8,
    title: []const u8,
    prompt: []const u8,
    updated: i64,
};

/// Adds the conversation to aim. False if it is not on this computer. `id` must be a valid session ID, because it
/// becomes part of a path.
pub fn import(ctx: Ctx, arena: Allocator, db: Db, id: []const u8) !bool {
    const c = try find(ctx, arena, id) orelse return false;
    try db.ensure(id, c.folder, c.kind, c.updated);
    try db.exec("UPDATE agents SET title=?2, prompt=?3, status='ended' WHERE id=?1", .{ id, c.title, c.prompt });

    if (c.kind == .omp) return true;
    if (c.kind == .jcode) {
        if (try jcodeClients(ctx, arena, id)) |clients| for (clients) |pid| {
            const p = util.proc(ctx, arena, pid) orelse continue;
            try db.exec("UPDATE agents SET pid=?2, pid_start=?3, status='idle' WHERE id=?1", .{ id, pid, p.start });
            break;
        };
        return true;
    }
    if (c.kind != .claude) return true;
    const run = try running(ctx, arena, id) orelse return true;
    const start = (util.proc(ctx, arena, run.pid) orelse return true).start;
    try db.exec("UPDATE agents SET pid=?2, pid_start=?3, status='idle' WHERE id=?1", .{ id, run.pid, start });
    if (run.jobId) |job| if (job.len > 0) try db.setJob(id, job, run.pid, start);
    return true;
}

/// Null if it is not on this computer.
pub fn find(ctx: Ctx, arena: Allocator, id: []const u8) !?Conversation {
    return try findClaude(ctx, arena, id) orelse try findAgy(ctx, arena, id) orelse try jcodeMeta(ctx, arena, id) orelse try ompMeta(ctx, arena, id);
}

/// The title, start of the first prompt and folder of a Jcode session, from its file.
pub fn jcodeMeta(ctx: Ctx, arena: Allocator, id: []const u8) !?Conversation {
    // The ID becomes part of a path.
    if (!util.jcodeSessionId(id)) return null;
    const dir = ctx.jcodeDir(arena) catch return null;
    const path = try std.fmt.allocPrint(arena, "{s}/sessions/{s}.json", .{ dir, id });
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(16 << 20)) catch return null;
    const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return null;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{ .allocate = .alloc_always }) catch return null;
    if (root != .object) return null;

    const folder = jsonString(root, "working_dir");
    var prompt: []const u8 = "";
    if (root.object.get("messages")) |messages| if (messages == .array) {
        for (messages.array.items) |message| {
            if (!std.mem.eql(u8, jsonString(message, "role"), "user")) continue;
            // Jcode adds context messages, which it marks as system.
            if (std.mem.eql(u8, jsonString(message, "display_role"), "system")) continue;
            if (message != .object) continue;
            const content = message.object.get("content") orelse continue;
            if (content != .array) continue;
            for (content.array.items) |part| {
                if (!std.mem.eql(u8, jsonString(part, "type"), "text")) continue;
                const text = try stripReminders(arena, jsonString(part, "text"));
                if (text.len > 0) {
                    prompt = text;
                    break;
                }
            }
            if (prompt.len > 0) break;
        }
    };
    var title = jsonString(root, "title");
    if (title.len == 0) title = prompt;
    return .{
        .kind = .jcode,
        .folder = if (folder.len > 0) folder else std.process.currentPathAlloc(ctx.io, arena) catch return null,
        .title = try util.clean(arena, title, 120),
        .prompt = try util.clean(arena, prompt, 2000),
        .updated = stat.mtime.toSeconds(),
    };
}

/// The title, start of the first prompt and folder of an OMP session, from its file.
pub fn ompMeta(ctx: Ctx, arena: Allocator, id: []const u8) !?Conversation {
    if (util.sessionId(id) == null) return null;
    const root = std.fs.path.join(arena, &.{ ctx.ompDir(arena) catch return null, "sessions" }) catch return null;
    var dir = std.Io.Dir.cwd().openDir(ctx.io, root, .{ .iterate = true }) catch return null;
    defer dir.close(ctx.io);
    const suffix = try std.fmt.allocPrint(arena, "{s}.jsonl", .{id});
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .directory) continue;
        const sub_path = try std.fs.path.join(arena, &.{ root, entry.name });
        var sub = std.Io.Dir.cwd().openDir(ctx.io, sub_path, .{ .iterate = true }) catch continue;
        defer sub.close(ctx.io);
        var files = sub.iterate();
        while (try files.next(ctx.io)) |file| {
            if (!std.mem.endsWith(u8, file.name, suffix)) continue;
            if (file.name.len > suffix.len and file.name[file.name.len - suffix.len - 1] != '_') continue;
            const path = try std.fs.path.join(arena, &.{ sub_path, file.name });
            if (try ompMetaFromFile(ctx, arena, id, path)) |c| return c;
        }
    }
    return null;
}

/// Reads the title, folder and first prompt of an OMP session file. Null if it is not the session `id`.
pub fn ompMetaFromFile(ctx: Ctx, arena: Allocator, id: []const u8, path: []const u8) !?Conversation {
    var file = std.Io.Dir.cwd().openFile(ctx.io, path, .{}) catch return null;
    defer file.close(ctx.io);
    const stat = try file.stat(ctx.io);
    const buf = try arena.alloc(u8, part_size);
    const part = buf[0..try file.readPositionalAll(ctx.io, buf, 0)];
    var folder: []const u8 = "";
    var title: []const u8 = "";
    var prompt: []const u8 = "";
    var found_session = false;
    var lines = std.mem.splitScalar(u8, part, '\n');
    while (lines.next()) |line| {
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{ .allocate = .alloc_always }) catch continue;
        if (root != .object) continue;
        const entry_type = jsonString(root, "type");
        if (std.mem.eql(u8, entry_type, "session")) {
            const session_id = jsonString(root, "id");
            if (!std.mem.eql(u8, session_id, id)) return null;
            found_session = true;
            folder = jsonString(root, "cwd");
            continue;
        }
        if (std.mem.eql(u8, entry_type, "title") or std.mem.eql(u8, entry_type, "title_change")) {
            const t = jsonString(root, "title");
            if (t.len > 0) title = t;
            continue;
        }
        if (prompt.len > 0 or !std.mem.eql(u8, entry_type, "message")) continue;
        const message = root.object.get("message") orelse continue;
        if (!std.mem.eql(u8, jsonString(message, "role"), "user")) continue;
        const content = if (message == .object) message.object.get("content") orelse continue else continue;
        if (content != .array) continue;
        for (content.array.items) |part_value| {
            if (!std.mem.eql(u8, jsonString(part_value, "type"), "text")) continue;
            const text = try stripReminders(arena, jsonString(part_value, "text"));
            if (text.len > 0) {
                prompt = text;
                break;
            }
        }
    }
    if (!found_session) return null;
    if (title.len == 0) title = prompt;
    return .{
        .kind = .omp,
        .folder = if (folder.len > 0) folder else std.process.currentPathAlloc(ctx.io, arena) catch return null,
        .title = try util.clean(arena, title, 120),
        .prompt = try util.clean(arena, prompt, 2000),
        .updated = stat.mtime.toSeconds(),
    };
}

/// The processes whose Jcode client shows this session, if any.
pub fn jcodeClients(ctx: Ctx, arena: Allocator, id: []const u8) !?[]const i64 {
    const dir_path = std.fs.path.join(arena, &.{ ctx.jcodeDir(arena) catch return null, "client_sessions" }) catch return null;
    var dir = std.Io.Dir.cwd().openDir(ctx.io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(ctx.io);
    var out: std.ArrayList(i64) = .empty;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        const pid = std.fmt.parseInt(i64, entry.name, 10) catch continue;
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.name });
        const content = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(4096)) catch continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, content, " \t\r\n"), id)) continue;
        const p = util.proc(ctx, arena, pid) orelse continue;
        // Guards against a stale file whose PID now belongs to another program.
        if (std.mem.indexOf(u8, p.comm, "jcode") == null) continue;
        try out.append(arena, pid);
    }
    return if (out.items.len == 0) null else out.items;
}

fn jsonString(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const field = v.object.get(key) orelse return "";
    return if (field == .string) field.string else "";
}

fn stripReminders(arena: Allocator, text: []const u8) ![]const u8 {
    const open = "<system-reminder>";
    const close = "</system-reminder>";
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, open)) |start| {
        try out.appendSlice(arena, rest[0..start]);
        const after = rest[start..];
        const end = std.mem.indexOf(u8, after, close) orelse break;
        rest = after[end + close.len ..];
    }
    try out.appendSlice(arena, rest);
    return std.mem.trim(u8, out.items, " \t\r\n");
}

fn findClaude(ctx: Ctx, arena: Allocator, id: []const u8) !?Conversation {
    const root = try std.fs.path.join(arena, &.{ try ctx.claudeDir(arena), "projects" });
    var projects = std.Io.Dir.cwd().openDir(ctx.io, root, .{ .iterate = true }) catch return null;
    defer projects.close(ctx.io);
    var it = projects.iterate();
    while (try it.next(ctx.io)) |project| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}.jsonl", .{ project.name, id });
        var file = projects.openFile(ctx.io, path, .{}) catch continue;
        defer file.close(ctx.io);
        if (try parse(ctx, arena, file, project.name)) |c| return c;
    }
    return null;
}

fn findAgy(ctx: Ctx, arena: Allocator, id: []const u8) !?Conversation {
    const cli_dir = ctx.agyCliDir(arena) catch return null;
    const path = try std.fs.path.join(arena, &.{
        cli_dir,
        "brain",
        id,
        ".system_generated",
        "logs",
        "transcript.jsonl",
    });
    var file = std.Io.Dir.cwd().openFile(ctx.io, path, .{}) catch return null;
    defer file.close(ctx.io);
    const stat = try file.stat(ctx.io);
    const buf = try arena.alloc(u8, part_size);
    const part = buf[0..try file.readPositionalAll(ctx.io, buf, 0)];
    var prompt: []const u8 = "";
    var lines = std.mem.splitScalar(u8, part, '\n');
    while (lines.next()) |line| {
        const Line = struct { type: ?[]const u8 = null, content: ?[]const u8 = null };
        const l = std.json.parseFromSliceLeaky(Line, arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        if (l.type) |t| if (std.mem.eql(u8, t, "USER_INPUT")) {
            if (l.content) |content| if (content.len > 0) {
                prompt = extractUserRequest(content);
                break;
            };
        };
    }
    const folder = std.process.currentPathAlloc(ctx.io, arena) catch (ctx.home() catch return null);
    return .{
        .kind = .agy,
        .folder = folder,
        .title = try util.clean(arena, prompt, 120),
        .prompt = try util.clean(arena, prompt, 2000),
        .updated = stat.mtime.toSeconds(),
    };
}

fn extractUserRequest(content: []const u8) []const u8 {
    const open = "<USER_REQUEST>";
    const close = "</USER_REQUEST>";
    const start = std.mem.indexOf(u8, content, open) orelse return content;
    const body = content[start + open.len ..];
    const end = std.mem.indexOf(u8, body, close) orelse return body;
    return body[0..end];
}

/// Reads only the start and the end, because a conversation can be very long.
fn parse(ctx: Ctx, arena: Allocator, file: std.Io.File, project: []const u8) !?Conversation {
    const stat = try file.stat(ctx.io);
    const buf = try arena.alloc(u8, part_size);
    var folder: []const u8 = "";
    var fits = false;
    var title: []const u8 = "";
    var chosen_title: []const u8 = "";
    var prompt: []const u8 = "";
    for ([_]u64{ 0, stat.size -| part_size }) |offset| {
        const part = buf[0..try file.readPositionalAll(ctx.io, buf, offset)];
        var lines = std.mem.splitScalar(u8, part, '\n');
        while (lines.next()) |line| {
            const Line = struct {
                cwd: ?[]const u8 = null,
                aiTitle: ?[]const u8 = null,
                customTitle: ?[]const u8 = null,
                lastPrompt: ?[]const u8 = null,
            };
            // Also skips lines that the part cuts off.
            const l = std.json.parseFromSliceLeaky(Line, arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            // The agent may have moved to other folders. Claude Code only finds it from the one it is stored under.
            if (l.cwd) |cwd| if (!fits and cwd.len > 0) {
                fits = isProjectOf(project, cwd);
                if (fits or folder.len == 0) folder = cwd;
            };
            if (l.aiTitle) |t| title = t;
            if (l.customTitle) |t| chosen_title = t;
            if (l.lastPrompt) |p| prompt = p;
        }
    }
    if (folder.len == 0) return null;
    if (chosen_title.len > 0) title = chosen_title;
    if (title.len == 0) title = prompt;
    return .{
        .folder = folder,
        .title = try util.clean(arena, title, 120),
        .prompt = try util.clean(arena, prompt, 2000),
        .updated = stat.mtime.toSeconds(),
    };
}

/// Claude Code names the folder of a project after its path, with `-` for everything but letters and digits.
fn isProjectOf(project: []const u8, folder: []const u8) bool {
    if (project.len != folder.len) return false;
    for (project, folder) |p, f| if (p != if (std.ascii.isAlphanumeric(f)) f else '-') return false;
    return true;
}

const Running = struct { pid: i64, sessionId: []const u8, jobId: ?[]const u8 = null };

/// The process that has the conversation open, or null. It must not be resumed a second time.
fn running(ctx: Ctx, arena: Allocator, id: []const u8) !?Running {
    const root = try std.fs.path.join(arena, &.{ try ctx.claudeDir(arena), "sessions" });
    var sessions = std.Io.Dir.cwd().openDir(ctx.io, root, .{ .iterate = true }) catch return null;
    defer sessions.close(ctx.io);
    var it = sessions.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        const r = util.readJson(Running, ctx, arena, try std.fs.path.join(arena, &.{ root, entry.name })) orelse continue;
        if (std.mem.eql(u8, r.sessionId, id) and util.proc(ctx, arena, r.pid) != null) return r;
    }
    return null;
}

test "import finds the folder, title and process of a conversation" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var env: std.process.Environ.Map = .init(arena);
    try env.put("CLAUDE_CONFIG_DIR", root);
    const ctx: Ctx = .{ .io = io, .gpa = testing.allocator, .arena = arena, .env = &env, .data_dir = root };
    const db = try Db.open(try util.dbPath(arena, root));
    defer db.close();

    const moved = "11111111-1111-4111-8111-111111111111";
    const open = "22222222-2222-4222-8222-222222222222";
    const closed = "33333333-3333-4333-8333-333333333333";
    const missing = "44444444-4444-4444-8444-444444444444";
    try tmp.dir.createDirPath(io, "projects/-other");
    try tmp.dir.createDirPath(io, "projects/-my-shop-1");
    try tmp.dir.createDirPath(io, "sessions");

    // Longer than what is read, so the title is only in the last part.
    const filler = try arena.alloc(u8, 3 * part_size);
    @memset(filler, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "projects/-my-shop-1/" ++ moved ++ ".jsonl", .data = try std.mem.concat(arena, u8, &.{
        "{\"type\":\"mode\"}\n{\"cwd\":\"/elsewhere\"}\n{\"cwd\":\"/my/shop.1\"}\n{\"cwd\":\"/later\"}\n{\"text\":\"",
        filler,
        "\"}\n{\"aiTitle\":\"Old\"}\n{\"customTitle\":\"Mine\"}\n{\"aiTitle\":\"New\"}\n{\"lastPrompt\":\"do\\nit\"}\n",
    }) });
    for ([_][]const u8{ open, closed }) |id| {
        const path = try std.fmt.allocPrint(arena, "projects/-my-shop-1/{s}.jsonl", .{id});
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "{\"cwd\":\"/my/shop.1\"}\n{\"lastPrompt\":\"Hello\"}\n" });
    }
    const pid = std.c.getpid();
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/1.json", .data = try std.fmt.allocPrint(arena, "{{\"pid\":{d},\"sessionId\":\"{s}\",\"jobId\":null,\"more\":1}}", .{ pid, open }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/2.json", .data = "{\"pid\":999999999,\"sessionId\":\"" ++ closed ++ "\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/3.json", .data = "not json" });

    try testing.expect(try import(ctx, arena, db, moved));
    const a = (try db.get(arena, moved)).?;
    try testing.expectEqualStrings("/my/shop.1", a.cwd);
    try testing.expectEqualStrings("Mine", a.title);
    try testing.expectEqualStrings("do it", a.prompt);
    try testing.expectEqual(db_mod.Status.ended, a.status);

    try testing.expect(try import(ctx, arena, db, open));
    const b = (try db.get(arena, open)).?;
    try testing.expectEqualStrings("Hello", b.title);
    try testing.expectEqual(@as(i64, pid), b.pid);
    try testing.expectEqual(db_mod.Status.idle, b.status);
    try testing.expect(util.alive(ctx, arena, b.pid, b.pid_start));

    try testing.expect(try import(ctx, arena, db, closed));
    try testing.expectEqual(db_mod.Status.ended, (try db.get(arena, closed)).?.status);

    try testing.expect(!try import(ctx, arena, db, missing));
    try testing.expectEqual(null, try db.get(arena, missing));
}

test "ompMeta reads folder, title and first prompt from a session file" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", root);
    try env.put("PI_CODING_AGENT_DIR", root);
    const ctx: Ctx = .{ .io = io, .gpa = testing.allocator, .arena = arena, .env = &env, .data_dir = root };

    const id = "01a2c2be-62ee-7296-bf0d-c94900009ff4";
    try tmp.dir.createDirPath(io, "sessions/-shop");
    const path = "sessions/-shop/2026-12-29T16-59-46-798Z_" ++ id ++ ".jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data =
        \\{"type":"title","v":1,"title":"","updatedAt":"2026-12-29T16:59:46.798Z"}
        \\{"type":"session","version":3,"id":"01a2c2be-62ee-7296-bf0d-c94900009ff4","cwd":"/my/shop"}
        \\{"type":"message","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>context</system-reminder>add support for omp"}]}}
        \\{"type":"title_change","title":"Add support for omp"}
        \\
    });
    const meta = (try ompMeta(ctx, arena, id)).?;
    try testing.expectEqual(db_mod.Kind.omp, meta.kind);
    try testing.expectEqualStrings("/my/shop", meta.folder);
    try testing.expectEqualStrings("Add support for omp", meta.title);
    try testing.expectEqualStrings("add support for omp", meta.prompt);
}

test "jcodeMeta reads folder, title and the first real prompt from a session" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", root);
    try env.put("JCODE_HOME", root);
    const ctx: Ctx = .{ .io = io, .gpa = testing.allocator, .arena = arena, .env = &env, .data_dir = root };

    const id = "session_t-rex_1798558184615_0099b58adf8b6de6";
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/" ++ id ++ ".json", .data =
        \\{"id":"session_t-rex_1798558184615_0099b58adf8b6de6","title":"add support for jcode",
        \\"working_dir":"/Users/me/shop","messages":[
        \\{"role":"user","display_role":"system","content":[{"type":"text","text":"<system-reminder>context</system-reminder>"}]},
        \\{"role":"user","content":[{"type":"text","text":"<system-reminder>more</system-reminder>add support for jcode"}]}
        \\]}
    });
    const meta = (try jcodeMeta(ctx, arena, id)).?;
    try testing.expectEqual(db_mod.Kind.jcode, meta.kind);
    try testing.expectEqualStrings("/Users/me/shop", meta.folder);
    try testing.expectEqualStrings("add support for jcode", meta.title);
    try testing.expectEqualStrings("add support for jcode", meta.prompt);
}

//! Picking a folder: resolving a typed path and browsing subfolders.
const std = @import("std");
const util = @import("util.zig");
const Regex = @import("regex.zig").Regex;
const Ctx = util.Ctx;
const Dir = std.Io.Dir;

/// Turns typed text into a clean absolute path. `~` is the home folder, and
/// relative paths start where aim was started.
pub fn resolve(ctx: Ctx, arena: std.mem.Allocator, typed: []const u8) ![]const u8 {
    if (std.mem.eql(u8, typed, "~") or std.mem.startsWith(u8, typed, "~/"))
        return std.fs.path.resolveAlloc(arena, &.{ try ctx.home(), std.mem.trimStart(u8, typed[1..], "/") });
    return std.fs.path.resolveAlloc(arena, &.{ try std.process.currentPathAlloc(ctx.io, arena), typed });
}

pub fn isFolder(ctx: Ctx, path: []const u8) bool {
    return isFolderIn(ctx, .cwd(), path);
}

fn isFolderIn(ctx: Ctx, dir: Dir, path: []const u8) bool {
    const stat = dir.statFile(ctx.io, path, .{}) catch return false;
    return stat.kind == .directory;
}

/// Creates a folder and the missing ones above it, unless it is there already.
///
/// Unlike `createDirPath`, this ends where folders cannot be created and Linux says that the path does not exist, such
/// as in `/proc`.
pub fn create(ctx: Ctx, path: []const u8) Dir.CreateDirError!void {
    return createOne(ctx, path) catch |err| {
        if (err != error.FileNotFound) return err;
        try create(ctx, std.fs.path.dirname(path) orelse return err);
        return createOne(ctx, path);
    };
}

fn createOne(ctx: Ctx, path: []const u8) Dir.CreateDirError!void {
    Dir.cwd().createDir(ctx.io, path, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists or !isFolder(ctx, path)) return err;
    };
}

/// The subfolders of one folder, with at most one highlighted.
pub const Browser = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8 = "",
    names: []const []const u8 = &.{},
    /// Why the folder could not be read, or empty.
    problem: []const u8 = "",
    highlighted: ?usize = null,
    scroll: usize = 0,
    /// Rows on screen, set when drawing.
    height: usize = 1,
    hidden: bool = false,

    pub fn init(gpa: std.mem.Allocator) Browser {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(b: *Browser) void {
        b.arena.deinit();
    }

    /// Lists `path` and highlights the subfolder named `name`, even a hidden one.
    pub fn show(b: *Browser, ctx: Ctx, path: []const u8, name: ?[]const u8) !void {
        // The arguments may be in the old arena, so that is freed last.
        var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
        errdefer arena.deinit();
        const new_path = try arena.allocator().dupe(u8, path);
        var problem: []const u8 = "";
        const names = list(ctx, arena.allocator(), path, name, b.hidden) catch |e| blk: {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            problem = switch (e) {
                error.AccessDenied, error.PermissionDenied => "You are not allowed to read this folder.",
                error.FileNotFound => "This folder does not exist.",
                else => "This folder cannot be read.",
            };
            break :blk &.{};
        };
        const found: ?usize = if (name) |n| for (names, 0..) |x, i| {
            if (std.mem.eql(u8, x, n)) break i;
        } else null else null;

        b.arena.deinit();
        b.arena = arena;
        b.path = new_path;
        b.names = names;
        b.problem = problem;
        b.scroll = 0;
        b.highlight(found);
    }

    pub fn highlight(b: *Browser, i: ?usize) void {
        b.highlighted = i;
        const at = i orelse 0;
        if (at < b.scroll) b.scroll = at;
        if (at >= b.scroll + b.height) b.scroll = at + 1 - b.height;
    }

    /// The closest match after `from`, or before it if `back`. Continues at the other end, and tries `from` last.
    pub fn match(b: Browser, re: Regex, from: ?usize, back: bool) ?usize {
        const n = b.names.len;
        for (0..n) |step| {
            const i = if (back) ((from orelse 0) + n - 1 - step) % n else ((if (from) |f| f + 1 else 0) + step) % n;
            if (re.find(b.names[i]) != null) return i;
        }
        return null;
    }

    /// The highlighted subfolder, or the listed folder itself.
    pub fn chosen(b: Browser, arena: std.mem.Allocator) ![]const u8 {
        const i = b.highlighted orelse return b.path;
        return std.fs.path.join(arena, &.{ b.path, b.names[i] });
    }

    /// Goes to the parent folder and highlights the one it came from.
    pub fn up(b: *Browser, ctx: Ctx) !void {
        const parent = std.fs.path.dirname(b.path) orelse return;
        try b.show(ctx, parent, std.fs.path.basename(b.path));
    }

    pub fn toggleHidden(b: *Browser, ctx: Ctx) !void {
        b.hidden = !b.hidden;
        try b.show(ctx, b.path, if (b.highlighted) |i| b.names[i] else null);
    }
};

/// The names of the subfolders of `path`, sorted. Skips hidden ones unless `hidden` is true, but never the one named `keep`.
pub fn list(ctx: Ctx, arena: std.mem.Allocator, path: []const u8, keep: ?[]const u8, hidden: bool) ![]const []const u8 {
    var dir = try Dir.cwd().openDir(ctx.io, path, .{ .iterate = true });
    defer dir.close(ctx.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |e| {
        const kept = if (keep) |k| std.mem.eql(u8, k, e.name) else false;
        if (e.name[0] == '.' and !hidden and !kept) continue;
        if (!printable(e.name)) continue;
        switch (e.kind) {
            .directory => {},
            .sym_link, .unknown => if (!isFolderIn(ctx, dir, e.name)) continue,
            else => continue,
        }
        try names.append(arena, try arena.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
    return names.items;
}

/// Names with control characters could change the terminal when drawn.
pub fn printable(name: []const u8) bool {
    for (name) |c| if (c < ' ' or c == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(name);
}

test "searching wraps around in both directions" {
    var b: Browser = .init(std.testing.allocator);
    defer b.deinit();
    b.names = &.{ "api", "docs", "api-old", "web" };
    const re = (try Regex.compile(std.testing.allocator, "^api")).?;
    defer re.deinit();
    try std.testing.expectEqual(0, b.match(re, null, false));
    try std.testing.expectEqual(2, b.match(re, 0, false));
    try std.testing.expectEqual(0, b.match(re, 2, false));
    try std.testing.expectEqual(2, b.match(re, 0, true));
    try std.testing.expectEqual(2, b.match(re, null, true));
    const web = (try Regex.compile(std.testing.allocator, "web")).?;
    defer web.deinit();
    try std.testing.expectEqual(3, b.match(web, 3, false));
    b.names = &.{};
    try std.testing.expectEqual(null, b.match(re, null, false));
}

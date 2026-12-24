//! Adds aim's hooks to Claude Code's settings.json, and removes them.
const std = @import("std");
const agent = @import("agent.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;
const Value = std.json.Value;

const allow_rule = "Bash(aim register:*)";
const marker = "aim hook ";

pub fn installed(ctx: Ctx) bool {
    const path = settingsPath(ctx) catch return false;
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch return false;
    return std.mem.indexOf(u8, data, marker) != null;
}

fn settingsPath(ctx: Ctx) ![]const u8 {
    return std.fs.path.join(ctx.arena, &.{ try ctx.claudeDir(ctx.arena), "settings.json" });
}

pub fn change(ctx: Ctx, add: bool, yes: bool) !void {
    const cwd = std.Io.Dir.cwd();
    const exe = try std.process.executablePathAlloc(ctx.io, ctx.arena);
    if (add and std.mem.indexOf(u8, exe, "zig-out") != null) {
        try ctx.print("Run `make install` first, then `aim hooks install`. Hooks must point to the installed binary, not the build folder.\n", .{});
        std.process.exit(1);
    }

    const path = try settingsPath(ctx);
    const old: ?[]const u8 = cwd.readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
    var root: Value = if (old) |o|
        std.json.parseFromSliceLeaky(Value, ctx.arena, o, .{}) catch {
            try ctx.print("{s} is not valid JSON. Nothing was changed.\n", .{path});
            std.process.exit(1);
        }
    else
        .{ .object = .empty };
    if (root != .object) return error.UnexpectedSettings;

    try removeOurs(ctx, &root);
    if (add) try addOurs(ctx, &root, exe);

    const new = try std.fmt.allocPrint(ctx.arena, "{s}\n", .{try std.json.Stringify.valueAlloc(ctx.arena, root, .{ .whitespace = .indent_2 })});
    if (old) |o| if (std.mem.eql(u8, std.mem.trimEnd(u8, o, "\n"), std.mem.trimEnd(u8, new, "\n")))
        return ctx.print("Nothing to change in {s}.\n", .{path});

    const tmp = try std.fmt.allocPrint(ctx.arena, "{s}/settings.new.json", .{ctx.data_dir});
    try cwd.writeFile(ctx.io, .{ .sub_path = tmp, .data = new, .flags = .{ .permissions = .fromMode(0o600) } });
    defer cwd.deleteFile(ctx.io, tmp) catch {};
    const diff = try std.process.run(ctx.arena, ctx.io, .{
        .argv = &.{ "diff", "-u", "--label", path, "--label", "new", if (old == null) "/dev/null" else path, tmp },
    });
    try ctx.print("{s}\n", .{diff.stdout});

    if (!yes) {
        try ctx.print("Write these changes to {s}? [y/N] ", .{path});
        var buf: [64]u8 = undefined;
        var in = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
        const line = (in.interface.takeDelimiter('\n') catch null) orelse "";
        const answer = std.mem.trim(u8, line, " \r");
        if (!std.ascii.eqlIgnoreCase(answer, "y") and !std.ascii.eqlIgnoreCase(answer, "yes"))
            return ctx.print("Nothing was changed.\n", .{});
    }
    if (old) |o| {
        const backup = try std.fmt.allocPrint(ctx.arena, "{s}.aim-{d}.bak", .{ path, std.Io.Timestamp.now(ctx.io, .real).toMilliseconds() });
        try cwd.writeFile(ctx.io, .{ .sub_path = backup, .data = o, .flags = .{ .permissions = .fromMode(0o600) } });
        try ctx.print("Backup: {s}\n", .{backup});
    }
    try cwd.writeFile(ctx.io, .{ .sub_path = path, .data = new });
    try ctx.print("Done. {s}\n", .{if (add) "New Claude sessions will report to aim." else "aim's hooks are removed."});
}

/// Takes out only entries aim added, and containers that end up empty because of that.
fn removeOurs(ctx: Ctx, root: *Value) !void {
    if (root.object.getPtr("hooks")) |hooks| if (hooks.* == .object) {
        for (agent.hook_events) |event| {
            const list = hooks.object.getPtr(event) orelse continue;
            if (list.* != .array) continue;
            var keep: std.json.Array = .init(ctx.arena);
            for (list.array.items) |entry| if (!isOurs(entry)) try keep.append(entry);
            if (keep.items.len == list.array.items.len) continue;
            if (keep.items.len == 0) _ = hooks.object.orderedRemove(event) else list.* = .{ .array = keep };
        }
        if (hooks.object.count() == 0) _ = root.object.orderedRemove("hooks");
    };
    const perms = root.object.getPtr("permissions") orelse return;
    if (perms.* != .object) return;
    const allow = perms.object.getPtr("allow") orelse return;
    if (allow.* != .array) return;
    var keep: std.json.Array = .init(ctx.arena);
    for (allow.array.items) |rule| {
        if (rule == .string and std.mem.eql(u8, rule.string, allow_rule)) continue;
        try keep.append(rule);
    }
    if (keep.items.len == allow.array.items.len) return;
    if (keep.items.len > 0) {
        allow.* = .{ .array = keep };
        return;
    }
    _ = perms.object.orderedRemove("allow");
    if (perms.object.count() == 0) _ = root.object.orderedRemove("permissions");
}

fn isOurs(entry: Value) bool {
    if (entry != .object) return false;
    const hooks = entry.object.get("hooks") orelse return false;
    if (hooks != .array) return false;
    for (hooks.array.items) |h| {
        if (h != .object) continue;
        const cmd = h.object.get("command") orelse continue;
        if (cmd == .string and std.mem.indexOf(u8, cmd.string, marker) != null) return true;
    }
    return false;
}

fn addOurs(ctx: Ctx, root: *Value, exe: []const u8) !void {
    const a = ctx.arena;
    const hooks = try child(a, root, "hooks", .{ .object = .empty });
    if (hooks.* != .object) return error.UnexpectedSettings;
    for (agent.hook_events) |event| {
        var cmd: std.json.ObjectMap = .empty;
        try cmd.put(a, "type", .{ .string = "command" });
        try cmd.put(a, "command", .{ .string = try std.fmt.allocPrint(a, "{s} hook {s}", .{ exe, event }) });
        try cmd.put(a, "timeout", .{ .integer = 5 });
        var list: std.json.Array = .init(a);
        try list.append(.{ .object = cmd });
        var entry: std.json.ObjectMap = .empty;
        if (std.mem.eql(u8, event, "PreToolUse")) try entry.put(a, "matcher", .{ .string = "Bash" });
        try entry.put(a, "hooks", .{ .array = list });
        const target = try child(a, hooks, event, .{ .array = .init(a) });
        if (target.* != .array) return error.UnexpectedSettings;
        try target.array.append(.{ .object = entry });
    }
    const perms = try child(a, root, "permissions", .{ .object = .empty });
    if (perms.* != .object) return error.UnexpectedSettings;
    const allow = try child(a, perms, "allow", .{ .array = .init(a) });
    if (allow.* != .array) return error.UnexpectedSettings;
    try allow.array.append(.{ .string = allow_rule });
}

fn child(a: std.mem.Allocator, parent: *Value, key: []const u8, default: Value) !*Value {
    const slot = try parent.object.getOrPut(a, key);
    if (!slot.found_existing) slot.value_ptr.* = default;
    return slot.value_ptr;
}

//! Adds aim's hooks to Claude Code's settings.json and Antigravity's hooks.json / settings.json, and removes them.
const std = @import("std");
const agent = @import("agent.zig");
const Kind = @import("db.zig").Kind;
const program = @import("program.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;
const Value = std.json.Value;

const claude_allow_rule = "Bash(aim register:*)";
const agy_allow_rule = "command(regex:^aim register\\b.*)";
const marker = "aim hook ";

pub fn installed(ctx: Ctx, kind: Kind) bool {
    const path = hooksPath(ctx, kind) catch return false;
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch return false;
    return std.mem.indexOf(u8, data, marker) != null;
}

pub fn anyInstalled(ctx: Ctx) bool {
    return installed(ctx, .claude) or installed(ctx, .agy);
}

fn hooksPath(ctx: Ctx, kind: Kind) ![]const u8 {
    return switch (kind) {
        .claude => std.fs.path.join(ctx.arena, &.{ try ctx.claudeDir(ctx.arena), "settings.json" }),
        .agy => std.fs.path.join(ctx.arena, &.{ try ctx.agyConfigDir(ctx.arena), "hooks.json" }),
    };
}

fn agySettingsPath(ctx: Ctx) ![]const u8 {
    return std.fs.path.join(ctx.arena, &.{ try ctx.agyCliDir(ctx.arena), "settings.json" });
}

fn isPresent(ctx: Ctx, kind: Kind) bool {
    if ((program.find(ctx, ctx.arena, kind) catch null) != null) return true;
    if (installed(ctx, kind)) return true;
    const dir = switch (kind) {
        .claude => ctx.claudeDir(ctx.arena) catch return false,
        .agy => ctx.agyConfigDir(ctx.arena) catch return false,
    };
    std.Io.Dir.cwd().access(ctx.io, dir, .{}) catch return false;
    return true;
}

pub fn change(ctx: Ctx, target: ?Kind, add: bool, yes: bool) !void {
    const exe = try std.process.executablePathAlloc(ctx.io, ctx.arena);
    if (add and std.mem.indexOf(u8, exe, "zig-out") != null) {
        try ctx.print("Run `make install` first, then `aim hooks install`. Hooks must point to the installed binary, not the build folder.\n", .{});
        std.process.exit(1);
    }

    if (target) |kind| return changeOne(ctx, kind, add, yes, exe);

    const has_claude = isPresent(ctx, .claude);
    const has_agy = isPresent(ctx, .agy);
    if (!has_claude and !has_agy) return changeOne(ctx, .claude, add, yes, exe);
    if (has_claude) try changeOne(ctx, .claude, add, yes, exe);
    if (has_agy) try changeOne(ctx, .agy, add, yes, exe);
}

fn changeOne(ctx: Ctx, kind: Kind, add: bool, yes: bool, exe: []const u8) !void {
    switch (kind) {
        .claude => try changeClaude(ctx, add, yes, exe),
        .agy => {
            try changeAgyHooks(ctx, add, yes, exe);
            try changeAgySettings(ctx, add, yes);
        },
    }
}

fn changeClaude(ctx: Ctx, add: bool, yes: bool, exe: []const u8) !void {
    const path = try hooksPath(ctx, .claude);
    var root, const old = try loadJsonObject(ctx, path);
    try removeClaude(ctx, &root);
    if (add) try addClaude(ctx, &root, exe);
    const done_msg = if (add) "New Claude Code sessions will report to aim." else "aim's Claude Code hooks are removed.";
    try writeJsonWithDiff(ctx, path, old, root, add, yes, done_msg);
}

fn changeAgyHooks(ctx: Ctx, add: bool, yes: bool, exe: []const u8) !void {
    const path = try hooksPath(ctx, .agy);
    var root, const old = try loadJsonObject(ctx, path);
    try removeAgyHooks(ctx, &root);
    if (add) try addAgyHooks(ctx, &root, exe);
    const done_msg = if (add) "New Antigravity sessions will report to aim." else "aim's Antigravity hooks are removed.";
    try writeJsonWithDiff(ctx, path, old, root, add, yes, done_msg);
}

fn changeAgySettings(ctx: Ctx, add: bool, yes: bool) !void {
    const path = try agySettingsPath(ctx);
    var root, const old = try loadJsonObject(ctx, path);
    try removeAllowRule(ctx, &root, agy_allow_rule);
    if (add) try addAllowRule(ctx, &root, agy_allow_rule);
    const done_msg = if (add) "Added `aim register` permission rule for Antigravity CLI." else "Removed `aim register` permission rule for Antigravity CLI.";
    try writeJsonWithDiff(ctx, path, old, root, add, yes, done_msg);
}

fn loadJsonObject(ctx: Ctx, path: []const u8) !struct { Value, ?[]const u8 } {
    const old: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
    const root: Value = if (old) |o|
        std.json.parseFromSliceLeaky(Value, ctx.arena, o, .{}) catch {
            try ctx.print("{s} is not valid JSON. Nothing was changed.\n", .{path});
            std.process.exit(1);
        }
    else
        .{ .object = .empty };
    if (root != .object) return error.UnexpectedSettings;
    return .{ root, old };
}

fn writeJsonWithDiff(ctx: Ctx, path: []const u8, old: ?[]const u8, root: Value, create_dir: bool, yes: bool, done_msg: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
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
    if (create_dir) {
        if (std.fs.path.dirname(path)) |dir| _ = try cwd.createDirPathStatus(ctx.io, dir, .default_dir);
    }
    if (old) |o| {
        const backup = try std.fmt.allocPrint(ctx.arena, "{s}.aim-{d}.bak", .{ path, std.Io.Timestamp.now(ctx.io, .real).toMilliseconds() });
        try cwd.writeFile(ctx.io, .{ .sub_path = backup, .data = o, .flags = .{ .permissions = .fromMode(0o600) } });
        try ctx.print("Backup: {s}\n", .{backup});
    }
    try cwd.writeFile(ctx.io, .{ .sub_path = path, .data = new });
    try ctx.print("Done. {s}\n", .{done_msg});
}

/// Takes out only entries aim added, and containers that end up empty because of that.
fn removeClaude(ctx: Ctx, root: *Value) !void {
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
    try removeAllowRule(ctx, root, claude_allow_rule);
}

fn removeAgyHooks(ctx: Ctx, root: *Value) !void {
    _ = root.object.orderedRemove("aim");
    var remove_keys: std.ArrayList([]const u8) = .empty;
    var it = root.object.iterator();
    while (it.next()) |kv| {
        if (isOursAgyGroup(kv.value_ptr.*)) try remove_keys.append(ctx.arena, kv.key_ptr.*);
    }
    for (remove_keys.items) |k| _ = root.object.orderedRemove(k);
}

fn isOursAgyGroup(group: Value) bool {
    if (group != .object) return false;
    for (agent.agy_hook_events) |event| {
        const list = group.object.get(event) orelse continue;
        if (list != .array) continue;
        for (list.array.items) |entry| {
            if (isOurHandler(entry) or isOurs(entry)) return true;
        }
    }
    return false;
}

fn isOurHandler(v: Value) bool {
    if (v != .object) return false;
    const cmd = v.object.get("command") orelse return false;
    return cmd == .string and std.mem.indexOf(u8, cmd.string, marker) != null;
}

fn isOurs(entry: Value) bool {
    if (entry != .object) return false;
    const hooks = entry.object.get("hooks") orelse return false;
    if (hooks != .array) return false;
    for (hooks.array.items) |h| {
        if (isOurHandler(h)) return true;
    }
    return false;
}

fn addClaude(ctx: Ctx, root: *Value, exe: []const u8) !void {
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
    try addAllowRule(ctx, root, claude_allow_rule);
}

fn addAgyHooks(ctx: Ctx, root: *Value, exe: []const u8) !void {
    const a = ctx.arena;
    var spec: std.json.ObjectMap = .empty;
    try spec.put(a, "enabled", .{ .bool = true });
    for (agent.agy_hook_events) |event| {
        var handler: std.json.ObjectMap = .empty;
        try handler.put(a, "type", .{ .string = "command" });
        try handler.put(a, "command", .{ .string = try std.fmt.allocPrint(a, "{s} hook agy {s}", .{ exe, event }) });
        try handler.put(a, "timeout", .{ .integer = 5 });

        var list: std.json.Array = .init(a);
        if (std.mem.eql(u8, event, "PreToolUse") or std.mem.eql(u8, event, "PostToolUse")) {
            var handlers: std.json.Array = .init(a);
            try handlers.append(.{ .object = handler });
            var group: std.json.ObjectMap = .empty;
            const matcher = if (std.mem.eql(u8, event, "PreToolUse")) "run_command" else "*";
            try group.put(a, "matcher", .{ .string = matcher });
            try group.put(a, "hooks", .{ .array = handlers });
            try list.append(.{ .object = group });
        } else {
            try list.append(.{ .object = handler });
        }
        try spec.put(a, event, .{ .array = list });
    }
    try root.object.put(a, "aim", .{ .object = spec });
}

fn addAllowRule(ctx: Ctx, root: *Value, rule: []const u8) !void {
    const a = ctx.arena;
    const perms = try child(a, root, "permissions", .{ .object = .empty });
    if (perms.* != .object) return error.UnexpectedSettings;
    const allow = try child(a, perms, "allow", .{ .array = .init(a) });
    if (allow.* != .array) return error.UnexpectedSettings;
    try allow.array.append(.{ .string = rule });
}

fn removeAllowRule(ctx: Ctx, root: *Value, target_rule: []const u8) !void {
    const perms = root.object.getPtr("permissions") orelse return;
    if (perms.* != .object) return;
    const allow = perms.object.getPtr("allow") orelse return;
    if (allow.* != .array) return;
    var keep: std.json.Array = .init(ctx.arena);
    for (allow.array.items) |rule| {
        if (rule == .string and std.mem.eql(u8, rule.string, target_rule)) continue;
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

fn child(a: std.mem.Allocator, parent: *Value, key: []const u8, default: Value) !*Value {
    const slot = try parent.object.getOrPut(a, key);
    if (!slot.found_existing) slot.value_ptr.* = default;
    return slot.value_ptr;
}

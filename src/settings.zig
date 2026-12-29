//! Adds aim's hooks to Claude Code's settings.json, Antigravity's hooks.json / settings.json,
//! Jcode's config.toml and OMP's extensions folder, and removes them.
const std = @import("std");
const agent = @import("agent.zig");
const Kind = @import("db.zig").Kind;
const program = @import("program.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const claude_allow_rule = "Bash(aim register:*)";
const agy_allow_rule = "command(regex:^aim register\\b.*)";
const marker = "aim hook ";
const jcode_marker = "aim hook jcode ";
const omp_marker = "aim hook omp";
/// The `[hooks]` keys in Jcode's config.toml that aim uses.
const jcode_events = [_][]const u8{ "session_start", "session_end", "turn_start", "turn_end", "pre_tool" };

pub fn installed(ctx: Ctx, kind: Kind) bool {
    const path = hooksPath(ctx, kind) catch return false;
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch return false;
    return switch (kind) {
        .claude => std.mem.indexOf(u8, data, marker) != null,
        .agy => std.mem.indexOf(u8, data, "aim hook agy ") != null,
        .jcode => std.mem.indexOf(u8, data, jcode_marker) != null,
        .omp => std.mem.indexOf(u8, data, omp_marker) != null,
    };
}

pub fn anyInstalled(ctx: Ctx) bool {
    return installed(ctx, .claude) or installed(ctx, .agy) or installed(ctx, .jcode) or installed(ctx, .omp);
}

fn hooksPath(ctx: Ctx, kind: Kind) ![]const u8 {
    return switch (kind) {
        .claude => std.fs.path.join(ctx.arena, &.{ try ctx.claudeDir(ctx.arena), "settings.json" }),
        .agy => std.fs.path.join(ctx.arena, &.{ try ctx.agyConfigDir(ctx.arena), "hooks.json" }),
        .jcode => std.fs.path.join(ctx.arena, &.{ try ctx.jcodeDir(ctx.arena), "config.toml" }),
        .omp => std.fs.path.join(ctx.arena, &.{ try ctx.ompDir(ctx.arena), "extensions", "aim.js" }),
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
        .jcode => ctx.jcodeDir(ctx.arena) catch return false,
        .omp => ctx.ompDir(ctx.arena) catch return false,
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
    const has_jcode = isPresent(ctx, .jcode);
    const has_omp = isPresent(ctx, .omp);
    if (!has_claude and !has_agy and !has_jcode and !has_omp) return changeOne(ctx, .claude, add, yes, exe);
    if (has_claude) try changeOne(ctx, .claude, add, yes, exe);
    if (has_agy) try changeOne(ctx, .agy, add, yes, exe);
    if (has_jcode) try changeOne(ctx, .jcode, add, yes, exe);
    if (has_omp) try changeOne(ctx, .omp, add, yes, exe);
}

fn changeOne(ctx: Ctx, kind: Kind, add: bool, yes: bool, exe: []const u8) !void {
    switch (kind) {
        .claude => try changeClaude(ctx, add, yes, exe),
        .agy => {
            try changeAgyHooks(ctx, add, yes, exe);
            try changeAgySettings(ctx, add, yes);
        },
        .jcode => try changeJcode(ctx, add, yes, exe),
        .omp => try changeOmp(ctx, add, yes, exe),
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
    const new = try std.fmt.allocPrint(ctx.arena, "{s}\n", .{try std.json.Stringify.valueAlloc(ctx.arena, root, .{ .whitespace = .indent_2 })});
    return writeTextWithDiff(ctx, path, old, new, create_dir, yes, done_msg);
}

fn writeTextWithDiff(ctx: Ctx, path: []const u8, old: ?[]const u8, new: []const u8, create_dir: bool, yes: bool, done_msg: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (old) |o| if (std.mem.eql(u8, std.mem.trimEnd(u8, o, "\n"), std.mem.trimEnd(u8, new, "\n")))
        return ctx.print("Nothing to change in {s}.\n", .{path});

    const tmp = try std.fmt.allocPrint(ctx.arena, "{s}/settings.new.tmp", .{ctx.data_dir});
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

fn changeOmp(ctx: Ctx, add: bool, yes: bool, exe: []const u8) !void {
    const path = try hooksPath(ctx, .omp);
    const old: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
    if (!add) {
        const text = old orelse return ctx.print("Nothing to change in {s}.\n", .{path});
        if (std.mem.indexOf(u8, text, omp_marker) == null)
            return ctx.print("{s} was not created by aim. Nothing was changed.\n", .{path});
        return removeOmp(ctx, path, text, yes);
    }
    const new = try ompExtension(ctx.arena, exe);
    const done_msg = "New OMP sessions will report to aim.";
    try writeTextWithDiff(ctx, path, old, new, true, yes, done_msg);
}

/// Deletes the extension file that `aim hooks install omp` created.
fn removeOmp(ctx: Ctx, path: []const u8, old: []const u8, yes: bool) !void {
    const cwd = std.Io.Dir.cwd();
    const diff = try std.process.run(ctx.arena, ctx.io, .{
        .argv = &.{ "diff", "-u", "--label", path, "--label", "new", path, "/dev/null" },
    });
    try ctx.print("{s}\n", .{diff.stdout});
    if (!yes) {
        try ctx.print("Delete {s}? [y/N] ", .{path});
        var buf: [64]u8 = undefined;
        var in = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
        const line = (in.interface.takeDelimiter('\n') catch null) orelse "";
        const answer = std.mem.trim(u8, line, " \r");
        if (!std.ascii.eqlIgnoreCase(answer, "y") and !std.ascii.eqlIgnoreCase(answer, "yes"))
            return ctx.print("Nothing was changed.\n", .{});
    }
    const backup = try std.fmt.allocPrint(ctx.arena, "{s}.aim-{d}.bak", .{ path, std.Io.Timestamp.now(ctx.io, .real).toMilliseconds() });
    try cwd.writeFile(ctx.io, .{ .sub_path = backup, .data = old, .flags = .{ .permissions = .fromMode(0o600) } });
    try ctx.print("Backup: {s}\n", .{backup});
    cwd.deleteFile(ctx.io, path) catch |err| {
        try ctx.print("Cannot delete {s}: {s}\n", .{ path, @errorName(err) });
        std.process.exit(1);
    };
    try ctx.print("Done. aim's OMP hooks are removed.\n", .{});
}

/// The OMP extension that reports this session to aim.
fn ompExtension(arena: Allocator, exe: []const u8) ![]const u8 {
    const quoted_exe = try std.json.Stringify.valueAlloc(arena, exe, .{});
    return std.mem.concat(arena, u8, &.{
        \\// aim hook omp: reports this session to aim. Added by `aim hooks install omp`.
        \\export default function (pi) {
        \\  const exe = 
        ,
        quoted_exe,
        \\;
        \\  const run = (ctx, id, event, ...args) =>
        \\    Promise.resolve()
        \\      .then(() => pi.exec(exe, ["hook", "omp", event, id, ctx.cwd, ctx.sessionManager.getSessionFile() ?? "", ...args], { cwd: ctx.cwd, timeout: 5000 }))
        \\      .catch(() => ({ code: -1, stdout: "" }));
        \\  const id = ctx => ctx.sessionManager.getSessionId();
        \\  const tracked = ctx => ctx.agent.kind === "main" && ctx.mode !== "print" && ctx.mode !== "json";
        \\  let current = "";
        \\  pi.on("session_start", async (_e, ctx) => {
        \\    if (!tracked(ctx)) return;
        \\    current = id(ctx);
        \\    await run(ctx, current, "session_start");
        \\  });
        \\  for (const name of ["session_switch", "session_branch"]) pi.on(name, async (_e, ctx) => {
        \\    if (!tracked(ctx)) return;
        \\    const next = id(ctx);
        \\    if (current && current !== next) await run(ctx, current, "session_end");
        \\    current = next;
        \\    await run(ctx, next, "session_start");
        \\  });
        \\  pi.on("before_agent_start", async (e, ctx) => {
        \\    if (!tracked(ctx) || e.reason !== "prompt") return;
        \\    const r = await run(ctx, current || id(ctx), "before_agent_start", String(e.prompt ?? "").slice(0, 2000));
        \\    const text = r.stdout.trim();
        \\    return text ? { message: { customType: "aim-reminder", content: text, display: false } } : undefined;
        \\  });
        \\  pi.on("agent_start", async (_e, ctx) => {
        \\    if (tracked(ctx)) await run(ctx, current || id(ctx), "agent_start");
        \\  });
        \\  pi.on("agent_end", async (e, ctx) => {
        \\    if (tracked(ctx)) await run(ctx, current || id(ctx), "agent_end", e.willContinue || e.awaitingAsyncWork ? "1" : "0");
        \\  });
        \\  pi.on("tool_approval_requested", async (_e, ctx) => {
        \\    if (tracked(ctx)) await run(ctx, current || id(ctx), "needs_input");
        \\  });
        \\  pi.on("tool_approval_resolved", async (_e, ctx) => {
        \\    if (tracked(ctx)) await run(ctx, current || id(ctx), "working");
        \\  });
        \\  pi.on("tool_call", async (e, ctx) => {
        \\    if (e.toolName !== "bash") return;
        \\    const r = await run(ctx, current || id(ctx), "tool_call", ctx.agent.kind === "sub" ? "1" : "0", String(e.input.command ?? ""));
        \\    if (r.code !== 0) return;
        \\    try {
        \\      const out = JSON.parse(r.stdout.trim());
        \\      if (out.block) return { block: true, reason: out.reason };
        \\      if (out.command) return { input: { ...e.input, command: out.command } };
        \\    } catch {}
        \\  });
        \\  pi.on("session_shutdown", async (e, ctx) => {
        \\    if (e.reason === "reload" || !tracked(ctx)) return;
        \\    await run(ctx, current || id(ctx), "session_end");
        \\  });
        \\}
        \\
    });
}

fn changeJcode(ctx: Ctx, add: bool, yes: bool, exe: []const u8) !void {
    const path = try hooksPath(ctx, .jcode);
    const old: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
    if (!add and old == null) return ctx.print("Nothing to change in {s}.\n", .{path});
    const new = editJcodeConfig(ctx.arena, old orelse "", add, exe) catch |e| switch (e) {
        error.TomlUnsupported => {
            try ctx.print("The [hooks] table of {s} uses TOML that aim cannot edit. No change was made.\n", .{path});
            return;
        },
        else => return e,
    };
    const done_msg = if (add) "New Jcode sessions will report to aim." else "aim's Jcode hooks are removed.";
    try writeTextWithDiff(ctx, path, old, new, add, yes, done_msg);
}

/// The command that Jcode runs for a hook. Jcode parses it shell-like but runs it directly.
fn jcodeHookCommand(arena: Allocator, exe: []const u8, event: []const u8) ![]const u8 {
    const program_path = if (std.mem.indexOfAny(u8, exe, " \t") != null)
        try std.fmt.allocPrint(arena, "\"{s}\"", .{exe})
    else
        exe;
    return std.fmt.allocPrint(arena, "{s} hook jcode {s}", .{ program_path, event });
}

/// Adds or removes aim's hooks in the `[hooks]` table of Jcode's config.toml. Other hooks are kept.
fn editJcodeConfig(arena: Allocator, text: []const u8, add: bool, exe: []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    // A trailing newline leaves an empty piece at the end.
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();

    var start: ?usize = null;
    var end: usize = lines.items.len;
    for (lines.items, 0..) |line, i| {
        switch (tomlHeader(line)) {
            .none => {},
            .hooks => if (start == null) {
                start = i;
            },
            .other => if (start != null) {
                end = i;
                break;
            },
        }
    }

    var out: std.ArrayList(u8) = .empty;
    if (start == null) {
        if (!add) return text;
        try out.appendSlice(arena, text);
        if (out.items.len > 0) {
            if (out.items[out.items.len - 1] != '\n') try out.append(arena, '\n');
            try out.append(arena, '\n');
        }
        try out.appendSlice(arena, "[hooks]\n");
        for (jcode_events) |event| {
            const command = try tomlQuote(arena, try jcodeHookCommand(arena, exe, event));
            try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{s} = {s}\n", .{ event, command }));
        }
        return out.items;
    }

    const section = start.?;
    for (lines.items[0..section]) |line| try appendLine(arena, &out, line);
    try appendLine(arena, &out, lines.items[section]);

    var found: [jcode_events.len]bool = @splat(false);
    var i = section + 1;
    while (i < end) {
        const line = lines.items[i];
        const eq = assignmentKey(line) orelse {
            try appendLine(arena, &out, line);
            i += 1;
            continue;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t\r");
        // Gather the lines of a value that continues over several lines, such as an array.
        var last = i;
        var value = try arena.dupe(u8, line[eq + 1 ..]);
        while (!tomlValueDone(value) and last + 1 < end) {
            last += 1;
            value = try std.fmt.allocPrint(arena, "{s}\n{s}", .{ value, lines.items[last] });
        }

        const event_index = for (jcode_events, 0..) |event, n| {
            if (std.mem.eql(u8, key, event)) break n;
        } else null;
        if (event_index) |n| {
            found[n] = true;
            const entries = try tomlStrings(arena, value);
            var keep: std.ArrayList([]const u8) = .empty;
            for (entries) |entry| {
                if (std.mem.indexOf(u8, entry, jcode_marker) == null) try keep.append(arena, entry);
            }
            if (add) try keep.append(arena, try tomlQuote(arena, try jcodeHookCommand(arena, exe, key)));
            switch (keep.items.len) {
                0 => {},
                1 => try appendLine(arena, &out, try std.fmt.allocPrint(arena, "{s} = {s}", .{ key, keep.items[0] })),
                else => {
                    var joined: std.ArrayList(u8) = .empty;
                    for (keep.items, 0..) |entry, index| {
                        if (index > 0) try joined.appendSlice(arena, ", ");
                        try joined.appendSlice(arena, entry);
                    }
                    try appendLine(arena, &out, try std.fmt.allocPrint(arena, "{s} = [{s}]", .{ key, joined.items }));
                },
            }
            i = last + 1;
            continue;
        }
        var copy_line = i;
        while (copy_line <= last) : (copy_line += 1) try appendLine(arena, &out, lines.items[copy_line]);
        i = last + 1;
    }

    if (add) {
        var added = false;
        for (jcode_events, 0..) |event, n| {
            if (found[n]) continue;
            const command = try tomlQuote(arena, try jcodeHookCommand(arena, exe, event));
            try appendLine(arena, &out, try std.fmt.allocPrint(arena, "{s} = {s}", .{ event, command }));
            added = true;
        }
        if (added and end < lines.items.len and tomlHeader(lines.items[end]) != .none) try appendLine(arena, &out, "");
    }
    for (lines.items[end..]) |line| try appendLine(arena, &out, line);

    // An empty table that only held aim's hooks is removed. Comments keep it.
    if (!add) {
        var body_empty = true;
        var k = section + 1;
        while (k < end) : (k += 1) {
            const trimmed = std.mem.trim(u8, lines.items[k], " \t\r");
            if (trimmed.len > 0) {
                body_empty = false;
                break;
            }
        }
        if (body_empty) {
            out.clearRetainingCapacity();
            for (lines.items[0..section]) |line| try appendLine(arena, &out, line);
            for (lines.items[end..]) |line| try appendLine(arena, &out, line);
        }
    }
    while (out.items.len > 1 and out.items[out.items.len - 1] == '\n' and out.items[out.items.len - 2] == '\n')
        _ = out.pop();
    return out.items;
}

fn appendLine(arena: Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    try out.appendSlice(arena, line);
    try out.append(arena, '\n');
}

const Header = enum { none, hooks, other };

fn tomlHeader(line: []const u8) Header {
    const t = std.mem.trim(u8, line, " \t\r");
    if (t.len == 0 or t[0] != '[' or std.mem.startsWith(u8, t, "[[")) return .none;
    const close = std.mem.indexOfScalar(u8, t, ']') orelse return .none;
    const rest = std.mem.trim(u8, t[close + 1 ..], " \t\r");
    if (rest.len > 0 and rest[0] != '#') return .none;
    const name = std.mem.trim(u8, t[1..close], " \t");
    if (name.len == 0) return .none;
    if (std.mem.eql(u8, name, "hooks")) return .hooks;
    return .other;
}

/// The index of `=` of a `key = value` line, or null if this is not one.
fn assignmentKey(line: []const u8) ?usize {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    const key = std.mem.trim(u8, line[0..eq], " \t\r");
    if (key.len == 0) return null;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return null;
    const before = std.mem.trimStart(u8, line, " \t\r");
    if (before.len == 0 or before[0] == '#') return null;
    return eq;
}

/// False while a TOML value, such as an array, continues on the next line.
fn tomlValueDone(value: []const u8) bool {
    const t = std.mem.trimStart(u8, value, " \t\r");
    if (t.len == 0) return false;
    if (t[0] == '[') {
        var depth: usize = 0;
        var i: usize = 0;
        while (i < t.len) {
            const c = t[i];
            if (c == '#') {
                while (i < t.len and t[i] != '\n') i += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                i = tomlStringEnd(t, i) catch return false;
                continue;
            }
            if (c == '[') depth += 1;
            if (c == ']') {
                depth -= 1;
                if (depth == 0) return true;
            }
            i += 1;
        }
        return false;
    }
    if (t[0] == '"' or t[0] == '\'') {
        const after = tomlStringEnd(t, 0) catch return false;
        const rest = std.mem.trim(u8, t[after..], " \t\r\n");
        return rest.len == 0 or rest[0] == '#';
    }
    return true;
}

/// The index after the TOML string that starts at `start`.
fn tomlStringEnd(s: []const u8, start: usize) !usize {
    const quote = s[start];
    const triple = start + 2 < s.len and s[start + 1] == quote and s[start + 2] == quote;
    var i = start + if (triple) @as(usize, 3) else 1;
    while (i < s.len) {
        if (quote == '"' and s[i] == '\\' and i + 1 < s.len) {
            i += 2;
            continue;
        }
        if (s[i] != quote) {
            i += 1;
            continue;
        }
        if (triple) {
            if (i + 2 < s.len and s[i + 1] == quote and s[i + 2] == quote) return i + 3;
            i += 1;
            continue;
        }
        return i + 1;
    }
    return error.TomlUnsupported;
}

fn skipTomlSpace(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) {
        if (s[i] == ' ' or s[i] == '\t' or s[i] == '\r' or s[i] == '\n') {
            i += 1;
            continue;
        }
        if (s[i] == '#') {
            while (i < s.len and s[i] != '\n') i += 1;
            continue;
        }
        break;
    }
    return i;
}

/// The string literals of a TOML value that is one string or an array of strings, as they are written.
fn tomlStrings(arena: Allocator, value: []const u8) ![]const []const u8 {
    const v = std.mem.trim(u8, value, " \t\r\n");
    if (v.len == 0) return error.TomlUnsupported;
    if (v[0] == '[') {
        var out: std.ArrayList([]const u8) = .empty;
        var i: usize = 1;
        while (i < v.len) {
            i = skipTomlSpace(v, i);
            if (i >= v.len) return error.TomlUnsupported;
            if (v[i] == ']') return out.items;
            if (v[i] == ',') {
                i += 1;
                continue;
            }
            if (v[i] != '"' and v[i] != '\'') return error.TomlUnsupported;
            const after = try tomlStringEnd(v, i);
            try out.append(arena, std.mem.trim(u8, v[i..after], " \t\r\n"));
            i = after;
        }
        return error.TomlUnsupported;
    }
    if (v[0] != '"' and v[0] != '\'') return error.TomlUnsupported;
    const after = try tomlStringEnd(v, 0);
    const rest = std.mem.trim(u8, v[after..], " \t\r\n");
    if (rest.len > 0 and rest[0] != '#') return error.TomlUnsupported;
    const one = try arena.alloc([]const u8, 1);
    one[0] = std.mem.trim(u8, v[0..after], " \t\r\n");
    return one;
}

fn tomlQuote(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (s) |c| switch (c) {
        '\\' => try out.appendSlice(arena, "\\\\"),
        '"' => try out.appendSlice(arena, "\\\""),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '\t' => try out.appendSlice(arena, "\\t"),
        else => try out.append(arena, c),
    };
    try out.append(arena, '"');
    return out.items;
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

test "omp extension adds a marker and the expected events" {
    const arena = std.testing.allocator;
    const script = try ompExtension(arena, "/opt/aim");
    defer arena.free(script);
    try std.testing.expect(std.mem.indexOf(u8, script, omp_marker) != null);
    for ([_][]const u8{
        "session_start",           "before_agent_start",     "agent_start", "agent_end",
        "tool_approval_requested", "tool_approval_resolved", "tool_call",   "session_shutdown",
    }) |event| try std.testing.expect(std.mem.indexOf(u8, script, event) != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "\"/opt/aim\"") != null);
}

test "jcode hooks keep other hooks and are removed cleanly" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = "/opt/aim";

    const start =
        \\[display]
        \\theme = "dark"
        \\
        \\[hooks]
        \\turn_end = "~/bin/notify"
        \\pre_tool = [
        \\  "~/bin/policy", # keep me
        \\  "~/bin/audit",
        \\]
        \\session_start = ''
        \\
        \\[ambient]
        \\enabled = false
        \\
    ;
    const added = try editJcodeConfig(arena, start, true, exe);
    try testing.expect(std.mem.indexOf(u8, added, "[display]") != null);
    try testing.expect(std.mem.indexOf(u8, added, "\"~/bin/notify\"") != null);
    try testing.expect(std.mem.indexOf(u8, added, "\"~/bin/policy\"") != null);
    try testing.expect(std.mem.indexOf(u8, added, "\"~/bin/audit\"") != null);
    try testing.expect(std.mem.indexOf(u8, added, "[ambient]") != null);
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, added, "aim hook jcode "));
    const again = try editJcodeConfig(arena, added, true, exe);
    try testing.expectEqualStrings(added, again);

    const removed = try editJcodeConfig(arena, added, false, exe);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, removed, "aim hook jcode "));
    try testing.expect(std.mem.indexOf(u8, removed, "\"~/bin/notify\"") != null);
    try testing.expect(std.mem.indexOf(u8, removed, "\"~/bin/policy\"") != null);
    try testing.expect(std.mem.indexOf(u8, removed, "\"~/bin/audit\"") != null);
    try testing.expect(std.mem.indexOf(u8, removed, "session_start = ''") != null);
}

test "jcode hooks add a hooks table when missing and remove it again" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const start = "[display]\ntheme = \"dark\"\n";
    const added = try editJcodeConfig(arena, start, true, "/opt/aim");
    try testing.expect(std.mem.startsWith(u8, added, start));
    try testing.expect(std.mem.indexOf(u8, added, "[hooks]\nturn_start = ") != null);
    const removed = try editJcodeConfig(arena, added, false, "/opt/aim");
    try testing.expectEqualStrings(start, removed);
}

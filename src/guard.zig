//! Keeps agents that share a jj repository from committing each other's work, and from committing with git, which
//! would leave out the ID of the agent. Repositories without jj are left alone, also a git worktree of one with jj.
//!
//! This is a reminder for agents that forget the rules, not a barrier: a command that is too unusual to understand
//! is allowed.
const std = @import("std");
const jj = @import("jj.zig");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;
const Ctx = util.Ctx;
const Words = []const []const u8;

const own_work =
    \\Commit only your own changes, because other agents may be working in this folder too:
    \\- Nobody else changed these files: jj commit -m "<message>" <files>
    \\- Others changed them too: save `jj diff --git <files>` to a file outside the repository, remove the hunks that are not yours, and run: OWN_HUNKS=<that file> jj commit -m "<message>" --tool own-hunks
    \\- To add to a commit of an agent, use `jj squash --into <commit>` instead of `jj commit -m "<message>"`, in the same two ways.
    \\If others changed the same lines as you, stop and ask the user.
;

/// Tells the agent at session start that this folder is a jj repository, before it tries git.
pub fn intro(ctx: Ctx, folder: []const u8) !?[]const u8 {
    if (folder.len == 0 or try jj.repository(ctx, ctx.arena, folder) == null) return null;
    return "This folder is a jj repository, so use `jj` for commits, not `git`. A git commit leaves out the ID of the agent.\n" ++ own_work ++ "\n";
}

test "intro tells agents about jj, including colocated repositories" {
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
    const ctx: Ctx = .{ .io = io, .gpa = testing.allocator, .arena = arena, .env = &env, .data_dir = root };

    try tmp.dir.createDirPath(io, "git");
    try tmp.dir.createDirPath(io, "git/.git");
    try testing.expect((try intro(ctx, try std.fs.path.join(arena, &.{ root, "git" }))) == null);

    try tmp.dir.createDirPath(io, "jj/.jj");
    try tmp.dir.createDirPath(io, "jj/sub");
    try testing.expect((try intro(ctx, try std.fs.path.join(arena, &.{ root, "jj" }))) != null);
    try testing.expect((try intro(ctx, try std.fs.path.join(arena, &.{ root, "jj", "sub" }))) != null);

    try tmp.dir.createDirPath(io, "colocated/.jj");
    try tmp.dir.createDirPath(io, "colocated/.git");
    try testing.expect((try intro(ctx, try std.fs.path.join(arena, &.{ root, "colocated" }))) != null);

    try testing.expect((try intro(ctx, "")) == null);
}

/// Why the agent must not run this shell command, or null if it may.
pub fn objection(ctx: Ctx, command: []const u8, cwd: []const u8, subagent: bool) !?[]const u8 {
    // Most commands are neither, so do not look at them any further.
    if (std.mem.indexOf(u8, command, "jj") == null and std.mem.indexOf(u8, command, "git") == null) return null;
    var folder = cwd;
    var lexer: Lexer = .{ .arena = ctx.arena, .text = command };
    while (try lexer.next()) |all| {
        const words = withoutPrefix(all);
        if (words.len == 0) continue;
        const program = std.fs.path.basename(words[0]);
        if (std.mem.eql(u8, program, "cd")) {
            if (words.len == 2) folder = try resolve(ctx, folder, words[1]);
        } else if (std.mem.eql(u8, program, "git")) {
            if (try gitObjection(ctx, words[1..], folder, subagent)) |reason| return reason;
        } else if (std.mem.eql(u8, program, "jj")) {
            if (try jjObjection(ctx, words[1..], folder, subagent)) |reason| return reason;
        }
    }
    return null;
}

const no_subagents = "Subagents do not commit in a jj repository. Leave your changes in the folder, and name the files that you changed in your report. The agent that started you commits them.";

fn gitObjection(ctx: Ctx, words: Words, cwd: []const u8, subagent: bool) !?[]const u8 {
    var folder = cwd;
    var i: usize = 0;
    while (i < words.len and std.mem.startsWith(u8, words[i], "-")) : (i += 1) {
        if (!isOneOf(words[i], &.{ "-C", "-c", "--git-dir", "--work-tree", "--namespace" })) continue;
        i += 1;
        if (i < words.len and std.mem.eql(u8, words[i - 1], "-C")) folder = try resolve(ctx, folder, words[i]);
    }
    if (i >= words.len or !std.mem.eql(u8, words[i], "commit")) return null;
    if (try jj.repository(ctx, ctx.arena, folder) == null) return null;
    if (subagent) return no_subagents;
    return "This is a jj repository, so do not use `git commit`. It leaves out the ID of the agent.\n" ++ own_work;
}

fn jjObjection(ctx: Ctx, words: Words, cwd: []const u8, subagent: bool) !?[]const u8 {
    const args = try Args.parse(ctx.arena, words);
    const folder = if (args.repository) |r| try resolve(ctx, cwd, r) else cwd;
    if (try jj.repository(ctx, ctx.arena, folder) == null) return null;
    if (args.ignore_immutable)
        return "Do not use --ignore-immutable. The commit belongs to the user or is already pushed. Make a new commit instead, or ask the user.";
    if (args.positional.len == 0) return null;

    const command = args.positional[0];
    const rest = args.positional[1..];
    const describes = isOneOf(command, &.{ "describe", "desc" });
    if (!describes and !isOneOf(command, &.{ "commit", "ci", "squash", "split", "absorb" })) return null;
    if (subagent) return no_subagents;

    if (describes) {
        // Describing the working copy turns everything in it into a commit.
        var working_copy = rest.len == 0 and args.from == null;
        for (rest) |r| working_copy = working_copy or std.mem.eql(u8, r, "@");
        if (args.from) |r| working_copy = working_copy or std.mem.eql(u8, r, "@");
        return if (working_copy) "This makes a commit of all changes in the folder.\n" ++ own_work else null;
    }
    // Changes that are already in a commit are not work in progress of somebody else.
    if (args.from) |from| if (!std.mem.eql(u8, from, "@")) return null;
    if (args.own_hunks) return null;
    var everything = rest.len == 0;
    for (rest) |f| everything = everything or isOneOf(f, &.{ ".", "./", "*", "**", "all()", "root:.", "glob:*", "glob:**" });
    return if (everything) "This takes all changes in the folder.\n" ++ own_work else null;
}

/// The arguments of jj that matter here.
const Args = struct {
    /// The command, and its files or revisions.
    positional: Words,
    repository: ?[]const u8 = null,
    from: ?[]const u8 = null,
    own_hunks: bool = false,
    ignore_immutable: bool = false,

    /// The options that take a value.
    const with_value = [_][]const u8{
        "-m",           "--message",      "--tool",  "-r",      "--revision",      "-f",            "--from",
        "-t",           "--into",         "--to",    "-o",      "--onto",          "-d",            "--destination",
        "-A",           "--insert-after", "--after", "-B",      "--insert-before", "--before",      "-R",
        "--repository", "--at-operation", "--at-op", "--color", "--config",        "--config-file",
    };

    fn parse(arena: Allocator, words: Words) !Args {
        var positional: std.ArrayList([]const u8) = .empty;
        var args: Args = .{ .positional = &.{} };
        var i: usize = 0;
        while (i < words.len) : (i += 1) {
            const word = words[i];
            if (std.mem.eql(u8, word, "--")) {
                try positional.appendSlice(arena, words[i + 1 ..]);
                break;
            }
            if (word.len < 2 or word[0] != '-') {
                try positional.append(arena, word);
                continue;
            }
            var name = word;
            var value: []const u8 = "";
            if (word[1] != '-' and word.len > 2) {
                name = word[0..2];
                value = std.mem.trimStart(u8, word[2..], "=");
            } else if (std.mem.indexOfScalar(u8, word, '=')) |at| {
                name = word[0..at];
                value = word[at + 1 ..];
            } else if (isOneOf(word, &with_value)) {
                i += 1;
                if (i < words.len) value = words[i];
            }
            if (isOneOf(name, &.{ "-R", "--repository" })) args.repository = value;
            if (isOneOf(name, &.{ "-r", "--revision", "-f", "--from" })) args.from = value;
            if (std.mem.eql(u8, name, "--tool") and std.mem.eql(u8, value, "own-hunks")) args.own_hunks = true;
            if (std.mem.eql(u8, name, "--ignore-immutable")) args.ignore_immutable = true;
        }
        args.positional = positional.items;
        return args;
    }
};

fn resolve(ctx: Ctx, folder: []const u8, path: []const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "~")) return ctx.home();
    if (std.mem.startsWith(u8, path, "~/")) return std.fs.path.join(ctx.arena, &.{ try ctx.home(), path[2..] });
    return std.fs.path.resolve(ctx.arena, &.{ folder, path });
}

fn isOneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |l| if (std.mem.eql(u8, word, l)) return true;
    return false;
}

/// Leaves out what may stand before the name of a program.
fn withoutPrefix(words: Words) Words {
    for (words, 0..) |word, i| {
        if (isOneOf(word, &.{ "{", "!", "if", "then", "elif", "else", "while", "until", "do", "time", "env", "command", "exec", "nohup", "sudo", "rtk", "bypass" })) continue;
        const equals = std.mem.indexOfScalar(u8, word, '=') orelse return words[i..];
        for (word[0..equals]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return words[i..];
    }
    return &.{};
}

/// Splits a shell script into its commands, and those into words. The contents of `$(…)` and of here-documents are
/// skipped, because commit messages are often written in one.
const Lexer = struct {
    arena: Allocator,
    text: []const u8,
    i: usize = 0,
    /// The ends of the here-documents that start on the next line.
    ends: std.ArrayList([]const u8) = .empty,

    fn next(l: *Lexer) Allocator.Error!?Words {
        var words: std.ArrayList([]const u8) = .empty;
        while (l.peek(0)) |c| {
            switch (c) {
                ' ', '\t', '\r' => l.i += 1,
                '\n' => {
                    l.newline();
                    if (words.items.len > 0) return words.items;
                },
                '#' => l.i = std.mem.indexOfScalarPos(u8, l.text, l.i, '\n') orelse l.text.len,
                '<', '>' => try l.redirect(),
                '&' => if (l.peek(1) == '>') try l.redirect() else {
                    l.i += 1;
                    if (words.items.len > 0) return words.items;
                },
                ';', '|', '(', ')' => {
                    l.i += 1;
                    if (words.items.len > 0) return words.items;
                },
                else => {
                    const start = l.i;
                    const w = try l.word();
                    // The number in `2>file` is not an argument.
                    const redirects = l.peek(0) == '>' or l.peek(0) == '<';
                    if (!redirects or std.mem.indexOfNone(u8, l.text[start..l.i], "0123456789") != null)
                        try words.append(l.arena, w);
                },
            }
        }
        return if (words.items.len > 0) words.items else null;
    }

    fn peek(l: *Lexer, ahead: usize) ?u8 {
        return if (l.i + ahead < l.text.len) l.text[l.i + ahead] else null;
    }

    fn redirect(l: *Lexer) Allocator.Error!void {
        if (std.mem.startsWith(u8, l.text[l.i..], "<<") and l.peek(2) != '<') return l.hereDocument();
        while (l.peek(0)) |c| : (l.i += 1) if (c != '<' and c != '>' and c != '&' and c != '|') break;
        l.blanks();
        _ = try l.word();
    }

    fn hereDocument(l: *Lexer) Allocator.Error!void {
        l.i += 2;
        if (l.peek(0) == '-') l.i += 1;
        l.blanks();
        const end = try l.word();
        if (end.len > 0) try l.ends.append(l.arena, end);
    }

    fn blanks(l: *Lexer) void {
        while (l.peek(0)) |c| : (l.i += 1) if (c != ' ' and c != '\t') break;
    }

    /// Goes to the next line, after the here-documents that start there.
    fn newline(l: *Lexer) void {
        l.i += 1;
        for (l.ends.items) |end| {
            while (l.i < l.text.len) {
                const stop = std.mem.indexOfScalarPos(u8, l.text, l.i, '\n') orelse l.text.len;
                const line = std.mem.trim(u8, l.text[l.i..stop], "\t\r");
                l.i = @min(stop + 1, l.text.len);
                if (std.mem.eql(u8, line, end)) break;
            }
        }
        l.ends.clearRetainingCapacity();
    }

    fn word(l: *Lexer) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        while (l.peek(0)) |c| switch (c) {
            ' ', '\t', '\r', '\n', ';', '&', '|', '(', ')', '<', '>' => break,
            '\'' => {
                const start = l.i + 1;
                const stop = std.mem.indexOfScalarPos(u8, l.text, start, '\'') orelse l.text.len;
                try out.appendSlice(l.arena, l.text[@min(start, stop)..stop]);
                l.i = @min(stop + 1, l.text.len);
            },
            '"' => try l.quoted(&out),
            else => try l.character(&out),
        };
        return out.items;
    }

    fn quoted(l: *Lexer, out: *std.ArrayList(u8)) Allocator.Error!void {
        l.i += 1;
        while (l.peek(0)) |c| {
            if (c == '"') {
                l.i += 1;
                return;
            }
            try l.character(out);
        }
    }

    /// One character, or a `$(…)`, which only leaves a `$`.
    fn character(l: *Lexer, out: *std.ArrayList(u8)) Allocator.Error!void {
        const c = l.text[l.i];
        l.i += 1;
        if (c == '\\') {
            const escaped = l.peek(0) orelse return;
            l.i += 1;
            if (escaped != '\n') try out.append(l.arena, escaped);
            return;
        }
        if (c == '`') {
            l.i = if (std.mem.indexOfScalarPos(u8, l.text, l.i, '`')) |stop| stop + 1 else l.text.len;
            return;
        }
        try out.append(l.arena, c);
        if (c == '$' and l.peek(0) == '(') try l.substitution();
    }

    fn substitution(l: *Lexer) Allocator.Error!void {
        l.i += 1;
        var depth: usize = 1;
        while (l.peek(0)) |c| switch (c) {
            '(' => {
                l.i += 1;
                depth += 1;
            },
            ')' => {
                l.i += 1;
                depth -= 1;
                if (depth == 0) return;
            },
            '\n' => l.newline(),
            '<' => if (l.peek(1) == '<') try l.redirect() else {
                l.i += 1;
            },
            ' ', '\t', '\r', ';', '&', '|', '>' => l.i += 1,
            else => _ = try l.word(),
        };
    }
};

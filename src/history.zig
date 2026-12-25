//! A TUI with the history of a jj repository, which opens the agents that made the commits.
const std = @import("std");
const vaxis = @import("vaxis");
const background = @import("background.zig");
const conversation = @import("conversation.zig");
const jj = @import("jj.zig");
const lifecycle = @import("lifecycle.zig");
const look = @import("look.zig");
const open = @import("open.zig");
const tmux = @import("tmux.zig");
const ui = @import("ui.zig");
const util = @import("util.zig");
const db_mod = @import("db.zig");
const Agent = db_mod.Agent;
const Ctx = util.Ctx;
const Db = db_mod.Db;
const Key = vaxis.Key;
const TextInput = vaxis.widgets.TextInput;
const text = look.text;

const Event = union(enum) { key_press: Key, mouse: vaxis.Mouse, winsize: vaxis.Winsize, tick, frame };
const Loop = vaxis.Loop(Event);

/// How fast a title that does not fit scrolls, by one character at a time.
const frame_ms = 200;
/// How many frames it stands still at its start, so that it can be read.
const pause_frames = 6;
const title_gap = "   ";
/// Nobody reads more than this here, and it keeps scrolling fast.
const max_diff_lines = 20_000;

const Action = enum { open, search, copy_id, fold, quit, confirm, cancel };
const Target = union(enum) { action: Action, row: usize, editor: usize, details, file: usize, agent: usize };
/// What a mouse press on a part of the screen does.
const Hit = struct { x: u16, y: u16, w: u16, h: u16, target: Target };

const Dialog = union(enum) {
    none,
    /// Choose one of the agents of the commit.
    editors,
    /// Whether to open a copy of the agent with this ID.
    fork: [36]u8,
};

/// The part of the screen that gets the keys.
const Section = enum { commits, details };

const Line = struct {
    text: []const u8,
    style: vaxis.Style = .{},
    icon: []const u8 = "",
    icon_style: vaxis.Style = .{},
    /// Keep words whole where the text continues on the next line.
    whole: bool = true,
};

/// A file that the selected commit changed.
const File = struct {
    name: []const u8,
    /// Added, modified, deleted, renamed or copied: the first letter.
    kind: u8 = 'M',
    added: usize = 0,
    removed: usize = 0,
    changes: std.ArrayList(Line) = .empty,
    folded: bool = false,

    /// How many lines it has on the screen, with its name.
    fn height(f: File) usize {
        return if (f.folded) 1 else 1 + f.changes.items.len;
    }
};

const Next = union(enum) { quit, opened, attach: []const u8 };

/// An agent that changed the selected commit.
const Editor = struct {
    id: []const u8,
    /// The title of its conversation, or null if that is not on this computer any more.
    title: ?[]const u8,
};

/// Shows the history of the current folder.
pub fn run(ctx: Ctx, db: Db) !void {
    switch (try show(ctx, db, try std.process.currentPathAlloc(ctx.io, ctx.arena), null)) {
        .closed, .opened => {},
        .failed => |why| {
            try ctx.print("aim history: {s}\n", .{why});
            std.process.exit(1);
        },
    }
}

pub const Outcome = union(enum) {
    /// The user went back.
    closed,
    /// An agent was opened from a popup, which has to close now.
    opened,
    /// Why there is no history to show.
    failed: []const u8,
};

pub fn show(ctx: Ctx, db: Db, here: []const u8, pick: ?open.Pick) !Outcome {
    const folder = try jj.repository(ctx, ctx.arena, here) orelse
        return .{ .failed = try std.fmt.allocPrint(ctx.arena, "{s} is not in a jj repository, so there is no history to show.", .{here}) };
    if (try util.findProgram(ctx, ctx.arena, "jj") == null) return .{ .failed = "`jj` was not found on your PATH." };

    var app: App = .{
        .ctx = ctx,
        .db = db,
        .folder = folder,
        .pick = pick,
        .history = .init(ctx.gpa),
        .data = .init(ctx.gpa),
        .details = .init(ctx.gpa),
        .frame = .init(ctx.gpa),
        .search = .init(ctx.gpa),
    };
    defer app.deinit();
    if (try app.loadHistory()) |why| return .{ .failed = try ctx.arena.dupe(u8, why) };

    // Bring back the terminal's own title on exit, because agents change it.
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(ctx.io, vaxis.ctlseqs.title_push);
    defer stdout.writeStreamingAll(ctx.io, vaxis.ctlseqs.title_pop) catch {};
    while (true) switch (try app.screen()) {
        .quit => return .closed,
        .opened => return .opened,
        .attach => |target| {
            defer ctx.gpa.free(target);
            if (!try open.attach(ctx, target)) app.say("tmux could not open this agent.", .{});
        },
    };
}

const App = struct {
    ctx: Ctx,
    db: Db,
    folder: []const u8,
    pick: ?open.Pick,

    /// Holds the commits until the history changes.
    history: std.heap.ArenaAllocator,
    /// Holds agents and rows until the next reload.
    data: std.heap.ArenaAllocator,
    /// Holds what is only read for the selected commit.
    details: std.heap.ArenaAllocator,
    /// Holds text drawn in the current frame.
    frame: std.heap.ArenaAllocator,

    commits: []const jj.Commit = &.{},
    version: []const u8 = "",
    agents: std.StringHashMapUnmanaged(Agent) = .empty,
    /// The sessions that another one continues.
    continued: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The commits that match the search.
    rows: []const usize = &.{},

    section: Section = .commits,
    /// The commit that `editors` and `files` belong to.
    detailed: ?usize = null,
    editors: []const Editor = &.{},
    files: []File = &.{},
    /// The line of the details that the keys are at.
    cursor: usize = 0,
    /// The first line that is visible of the details.
    details_scroll: usize = 0,
    /// What drawing has to do: scroll so that the cursor is in the middle, or move the cursor to the middle, or nothing.
    align_details: enum { view, cursor, none } = .view,
    details_height: usize = 1,
    /// The line of the first agent.
    agents_top: usize = 0,
    /// How many lines there are above the first file.
    details_top: usize = 0,

    /// When the selected title started to scroll, and which commit it belongs to.
    title_start_ms: i64 = 0,
    title_of: ?usize = null,
    /// Whether the selected title does not fit, so that it has to be drawn again and again.
    title_scrolls: bool = false,

    selected: usize = 0,
    /// The selected change, to keep it selected after a reload.
    selected_key: std.ArrayList(u8) = .empty,
    scroll: usize = 0,
    height: usize = 1,
    split: u16 = 0,

    dialog: Dialog = .none,
    /// The agent chosen in the dialog.
    chosen: usize = 0,

    search: TextInput,
    /// The search box stays visible as long as it has text.
    search_open: bool = false,
    /// True while typed keys go to the search box.
    searching: bool = false,

    message: std.ArrayList(u8) = .empty,
    /// Text for the terminal's clipboard, sent before the next frame.
    copied: std.ArrayList(u8) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    last_click_ms: i64 = 0,
    last_click: ?Target = null,
    next: ?Next = null,

    fn deinit(app: *App) void {
        const gpa = app.ctx.gpa;
        app.history.deinit();
        app.data.deinit();
        app.details.deinit();
        app.frame.deinit();
        app.search.deinit();
        app.selected_key.deinit(gpa);
        app.message.deinit(gpa);
        app.copied.deinit(gpa);
        app.hits.deinit(gpa);
    }

    fn say(app: *App, comptime fmt: []const u8, args: anytype) void {
        app.message.clearRetainingCapacity();
        app.message.print(app.ctx.gpa, fmt, args) catch {};
    }

    /// Runs until the user quits or opens an agent. The terminal is fully restored on return, so tmux can take it over.
    fn screen(app: *App) !Next {
        const ctx = app.ctx;
        var buffer: [4096]u8 = undefined;
        var tty = try vaxis.Tty.init(ctx.io, &buffer);
        defer tty.deinit();
        const writer = tty.writer();
        var vx = try vaxis.init(ctx.io, ctx.gpa, ctx.env, .{});
        defer vx.deinit(ctx.gpa, writer);
        var loop: Loop = .init(ctx.io, &tty, &vx);
        try loop.installResizeHandler();
        defer loop.uninstallResizeHandler();
        try loop.start();
        defer loop.stop();
        try vx.enterAltScreen(writer);
        try writer.flush();
        try vx.queryTerminal(writer, .fromSeconds(1));
        // After the queries: tmux takes one of them for a title.
        try vx.setTitle(writer, "aim history");
        try vx.setMouseMode(writer, true);

        var ticker = try ctx.io.concurrent(repeat, .{ ctx.io, &loop, .tick, 1000 });
        defer ticker.cancel(ctx.io);
        var frames = try ctx.io.concurrent(repeat, .{ ctx.io, &loop, .frame, frame_ms });
        defer frames.cancel(ctx.io);

        app.next = null;
        try app.reload();
        while (true) {
            var event = try loop.nextEvent();
            var redraw = false;
            // Handle everything that is queued before drawing once.
            while (true) {
                switch (event) {
                    .winsize => |ws| {
                        try vx.resize(ctx.gpa, writer, ws);
                        app.align_details = .view;
                    },
                    .tick => app.reload() catch |e| app.say("That did not work: {t}", .{e}),
                    .key_press => |key| try app.onKey(key),
                    .mouse => |m| if (m.type == .press) try app.onMouse(m),
                    .frame => {},
                }
                redraw = redraw or event != .frame or app.title_scrolls;
                if (app.next) |next| return next;
                // Keys for the details need those of the selected commit, which drawing reads.
                if (app.section == .details and app.rows.len > 0 and app.detailed != app.rows[app.selected]) break;
                event = (try loop.tryEvent()) orelse break;
            }
            if (!redraw) continue;
            if (app.copied.items.len > 0) {
                try vx.copyToSystemClipboard(writer, null, .{ .text = app.copied.items });
                app.copied.clearRetainingCapacity();
            }
            app.draw(vx.window()) catch |e| app.say("Drawing failed: {t}", .{e});
            try vx.render(writer);
            try writer.flush();
        }
    }

    fn repeat(io: std.Io, loop: *Loop, event: Event, ms: i64) void {
        while (true) {
            std.Io.sleep(io, .fromMilliseconds(ms), .awake) catch return;
            _ = loop.tryPostEvent(event) catch return;
        }
    }

    // ---- data ----

    /// Reads the commits if they changed. Returns why it could not.
    fn loadHistory(app: *App) !?[]const u8 {
        const version = try jj.version(app.ctx, app.data.allocator(), app.folder);
        if (app.version.len > 0 and std.mem.eql(u8, version, app.version)) return null;
        var fresh: std.heap.ArenaAllocator = .init(app.ctx.gpa);
        errdefer fresh.deinit();
        switch (try jj.history(app.ctx, fresh.allocator(), app.folder)) {
            .failed => |why| {
                const reason = try app.data.allocator().dupe(u8, why);
                fresh.deinit();
                return reason;
            },
            .ok => |commits| {
                app.version = try fresh.allocator().dupe(u8, version);
                app.commits = commits;
                app.rows = &.{};
                app.detailed = null;
                app.history.deinit();
                app.history = fresh;
                return null;
            },
        }
    }

    fn reload(app: *App) !void {
        app.rows = &.{};
        app.agents = .empty;
        app.continued = .empty;
        _ = app.data.reset(.retain_capacity);
        const arena = app.data.allocator();
        if (try app.loadHistory()) |why| app.say("jj: {s}", .{why});
        app.continued = try app.db.continued(arena);
        for (try ui.load(app.ctx, app.db, arena)) |a| try app.agents.put(arena, a.id, a);
        try app.filter();
    }

    /// The session that holds the conversation now. After `/background` that is not the one named in older commits.
    fn latest(app: *App, id: []const u8) []const u8 {
        var now = id;
        // Limited, in case they ever form a circle.
        for (0..100) |_| now = app.continued.get(now) orelse break;
        return now;
    }

    fn filter(app: *App) !void {
        const arena = app.data.allocator();
        const query = try app.search.toOwnedContents(arena);
        var rows: std.ArrayList(usize) = .empty;
        for (app.commits, 0..) |c, i| if (app.matches(c, query)) try rows.append(arena, i);
        app.rows = rows.items;
        for (app.rows, 0..) |c, i| if (std.mem.eql(u8, app.commits[c].change, app.selected_key.items)) {
            app.selected = i;
            return;
        };
        app.selected = if (query.len > 0) 0 else @min(app.selected, app.rows.len -| 1);
        try app.rememberSelection();
    }

    fn matches(app: *App, c: jj.Commit, query: []const u8) bool {
        var terms = std.mem.tokenizeScalar(u8, query, ' ');
        terms: while (terms.next()) |t| {
            if (std.ascii.startsWithIgnoreCase(c.change, t) or std.ascii.startsWithIgnoreCase(c.id, t)) continue;
            for ([_][]const u8{ c.message, c.author, c.bookmarks }) |f| if (util.containsIgnoreCase(f, t)) continue :terms;
            for (c.agents) |id| if (app.agents.get(app.latest(id))) |a| if (util.containsIgnoreCase(a.displayTitle(), t)) continue :terms;
            return false;
        }
        return true;
    }

    fn rememberSelection(app: *App) !void {
        app.selected_key.clearRetainingCapacity();
        if (app.rows.len > 0) try app.selected_key.appendSlice(app.ctx.gpa, app.commits[app.rows[app.selected]].change);
    }

    fn select(app: *App, i: usize) !void {
        if (app.rows.len == 0) return;
        app.selected = @min(i, app.rows.len - 1);
        try app.rememberSelection();
        app.showSelected();
    }

    fn showSelected(app: *App) void {
        if (app.selected < app.scroll) app.scroll = app.selected;
        if (app.selected >= app.scroll + app.height) app.scroll = app.selected + 1 - app.height;
    }

    /// Reads the rest about the selected commit. Not for all of them, because each one takes a moment.
    fn loadDetails(app: *App) !void {
        const i = if (app.rows.len > 0) app.rows[app.selected] else null;
        if (app.detailed == i and i != null) return;
        app.detailed = null;
        app.editors = &.{};
        app.files = &.{};
        app.cursor = 0;
        app.details_scroll = 0;
        app.align_details = .view;
        _ = app.details.reset(.retain_capacity);
        const commit = app.commits[i orelse return];
        const arena = app.details.allocator();
        var editors: std.ArrayList(Editor) = .empty;
        editors: for (try jj.editors(app.ctx, arena, app.folder, commit)) |named| {
            const id = try arena.dupe(u8, app.latest(named));
            for (editors.items) |e| if (std.mem.eql(u8, e.id, id)) continue :editors;
            const c = try conversation.find(app.ctx, arena, id);
            try editors.append(arena, .{ .id = id, .title = if (c) |found| found.title else null });
        }
        app.editors = editors.items;
        app.files = try readFiles(arena, try jj.diff(app.ctx, arena, app.folder, commit));
        app.detailed = i;
    }

    /// Reads a diff in the format of git, and leaves out what only programs need.
    fn readFiles(arena: std.mem.Allocator, diff: []const u8) ![]File {
        const first = "diff --git ";
        var files: std.ArrayList(File) = .empty;
        // Between the name of a file and its first change.
        var header = true;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, diff, '\n');
        while (it.next()) |raw| {
            if (raw.len == 0) continue;
            if (std.mem.startsWith(u8, raw, first)) {
                header = true;
                const line = try plain(arena, raw);
                // `a/<name> b/<name>`. When a file was renamed, its new name follows on a line of its own.
                const names = line[first.len..];
                try files.append(arena, .{ .name = if (names.len > 5) names[names.len - (names.len - 5) / 2 ..] else names });
                continue;
            }
            if (files.items.len == 0) continue;
            const f = &files.items[files.items.len - 1];
            if (std.mem.startsWith(u8, raw, "@@")) header = false;
            if (header) {
                const kinds = [_]struct { []const u8, u8 }{
                    .{ "new file", 'A' }, .{ "deleted file", 'D' }, .{ "rename from", 'R' }, .{ "copy from", 'C' },
                };
                for (kinds) |k| if (std.mem.startsWith(u8, raw, k[0])) {
                    f.kind = k[1];
                };
                for ([_][]const u8{ "rename to ", "copy to " }) |to| if (std.mem.startsWith(u8, raw, to)) {
                    f.name = try plain(arena, raw[to.len..]);
                };
                const useful = for ([_][]const u8{ "rename from", "copy from", "old mode", "new mode", "Binary files" }) |u| {
                    if (std.mem.startsWith(u8, raw, u)) break true;
                } else false;
                if (useful) try f.changes.append(arena, .{ .text = try plain(arena, raw), .style = look.dim, .whole = false });
                continue;
            }
            const style: vaxis.Style = switch (raw[0]) {
                '+' => .{ .fg = .{ .index = 2 } },
                '-' => .{ .fg = .{ .index = 1 } },
                '@' => .{ .fg = look.accent, .dim = true },
                else => .{},
            };
            if (raw[0] == '+') f.added += 1;
            if (raw[0] == '-') f.removed += 1;
            count += 1;
            if (count < max_diff_lines) {
                try f.changes.append(arena, .{ .text = try plain(arena, raw), .style = style, .whole = false });
            } else if (count == max_diff_lines) {
                try f.changes.append(arena, .{ .text = "The other changes are too long to show. Use `jj show <commit>`.", .style = look.dim });
            }
        }
        // Space before the next file.
        for (files.items) |*f| if (f.changes.items.len > 0) try f.changes.append(arena, .{ .text = "" });
        return files.items;
    }

    /// Text that keeps its indentation, unlike `util.clean`, but cannot confuse the terminal.
    fn plain(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const valid = std.unicode.utf8ValidateSlice(line);
        for (line) |c| {
            // A character is never cut in half.
            if (out.items.len >= 2000 and (c < 0x80 or c >= 0xC0)) {
                try out.appendSlice(arena, "…");
                break;
            }
            if (c == '\t') {
                try out.appendSlice(arena, "    ");
            } else if (c >= ' ' and c != 0x7f) {
                try out.append(arena, if (!valid and c >= 0x80) '?' else c);
            }
        }
        return out.items;
    }

    // ---- input ----

    fn onKey(app: *App, key: Key) !void {
        if (key.isModifier()) return;
        const escape = key.matches(Key.escape, .{});
        const enter = key.matches(Key.enter, .{});
        const down = key.matches(Key.down, .{});
        const up = key.matches(Key.up, .{});
        if (app.dialog != .none) {
            if (escape or key.matches('c', .{ .ctrl = true }) or key.matches('q', .{})) return app.act(.cancel);
            if (enter) return app.act(.confirm);
            switch (app.dialog) {
                .none => {},
                .fork => {
                    if (key.matches('y', .{})) return app.act(.confirm);
                    if (key.matches('n', .{})) return app.act(.cancel);
                },
                .editors => {
                    if (down or key.matches('j', .{})) app.chosen = @min(app.chosen + 1, app.editors.len -| 1);
                    if (up or key.matches('k', .{})) app.chosen -|= 1;
                    if (key.matches('l', .{})) return app.act(.confirm);
                    if (key.matches('h', .{})) return app.act(.cancel);
                    if (key.matches('y', .{})) return app.act(.copy_id);
                },
            }
            return;
        }
        app.message.clearRetainingCapacity();
        if (key.matches('c', .{ .ctrl = true })) return app.act(.quit);
        if (app.section == .details) return app.onDetailsKey(key);
        if (up) return app.select(app.selected -| 1);
        if (down) return app.select(app.selected + 1);
        if (key.matches('f', .{ .ctrl = true }) and !app.searching) return app.scrollDetails(true, app.details_height -| 2);
        if (key.matches('b', .{ .ctrl = true }) and !app.searching) return app.scrollDetails(false, app.details_height -| 2);
        if (key.matches(Key.page_up, .{})) return app.select(app.selected -| app.height);
        if (key.matches(Key.page_down, .{})) return app.select(app.selected + app.height);
        if (escape) {
            app.searching = false;
            app.search_open = false;
            app.search.clearRetainingCapacity();
            return app.searchChanged();
        }
        if (app.searching) {
            // Keep the matches and go back to moving around in them.
            if (enter) {
                app.searching = false;
                app.search_open = app.search.buf.realLength() > 0;
                return;
            }
            try app.search.update(.{ .key_press = key });
            return app.searchChanged();
        }
        const half = @max(app.height / 2, 1);
        if (key.matches('j', .{})) return app.select(app.selected + 1);
        if (key.matches('k', .{})) return app.select(app.selected -| 1);
        if (key.matches('d', .{ .ctrl = true })) return app.select(app.selected + half);
        if (key.matches('u', .{ .ctrl = true })) return app.select(app.selected -| half);
        if (key.matches('g', .{})) return app.select(0);
        if (key.matches('G', .{})) return app.select(app.rows.len -| 1);
        if (key.matches('o', .{})) return app.act(.open);
        if (enter or key.matches('l', .{}) or key.matches(Key.right, .{})) {
            if (app.rows.len > 0) app.section = .details;
            return;
        }
        if (key.matches('s', .{}) or key.matches('/', .{})) return app.act(.search);
        if (key.matches('y', .{})) return app.act(.copy_id);
        if (key.matches('q', .{})) return app.act(.quit);
    }

    fn onDetailsKey(app: *App, key: Key) !void {
        const half = @max(app.details_height / 2, 1);
        if (key.matches('h', .{}) or key.matches(Key.left, .{}) or key.matches(Key.escape, .{})) {
            app.section = .commits;
            return;
        }
        const page = @max(app.details_height -| 2, 1);
        if (key.matches('j', .{}) or key.matches(Key.down, .{})) return app.moveTo(app.cursor + 1);
        if (key.matches('k', .{}) or key.matches(Key.up, .{})) return app.moveTo(app.cursor -| 1);
        if (key.matches('d', .{ .ctrl = true })) return app.moveTo(app.cursor + half);
        if (key.matches('u', .{ .ctrl = true })) return app.moveTo(app.cursor -| half);
        if (key.matches('f', .{ .ctrl = true }) or key.matches(Key.page_down, .{})) return app.moveTo(app.cursor + page);
        if (key.matches('b', .{ .ctrl = true }) or key.matches(Key.page_up, .{})) return app.moveTo(app.cursor -| page);
        if (key.matches('g', .{})) return app.moveTo(0);
        if (key.matches('G', .{})) return app.moveTo(app.detailsLength());
        if (key.matches('J', .{})) return app.nextFile();
        if (key.matches('K', .{})) return app.previousFile();
        if (key.matches(Key.enter, .{})) return app.act(if (app.currentEditor() != null) .open else .fold);
        if (key.matches(Key.tab, .{}) or key.matches(Key.space, .{})) return app.act(.fold);
        if (key.matches('z', .{})) return app.foldAll();
        if (key.matches('o', .{})) return app.act(.open);
        if (key.matches('s', .{}) or key.matches('/', .{})) return app.act(.search);
        if (key.matches('y', .{})) return app.act(.copy_id);
        if (key.matches('q', .{})) return app.act(.quit);
    }

    fn detailsLength(app: *App) usize {
        var n = app.details_top;
        for (app.files) |f| n += f.height();
        return n;
    }

    /// The line with the name of the file.
    fn fileLine(app: *App, file: usize) usize {
        var n = app.details_top;
        for (app.files[0..file]) |f| n += f.height();
        return n;
    }

    /// The file whose name or changes the cursor is at, or null above the first one.
    fn currentFile(app: *App) ?usize {
        if (app.files.len == 0 or app.cursor < app.details_top) return null;
        var end = app.details_top;
        for (app.files, 0..) |f, i| {
            end += f.height();
            if (app.cursor < end) return i;
        }
        return app.files.len - 1;
    }

    /// The agent in `editors` that the cursor is at.
    fn currentEditor(app: *App) ?usize {
        if (app.section != .details or app.cursor < app.agents_top) return null;
        const i = app.cursor - app.agents_top;
        return if (i < app.editors.len) i else null;
    }

    fn moveTo(app: *App, line: usize) void {
        app.cursor = @min(line, app.detailsLength() -| 1);
        app.align_details = .view;
    }

    /// Scrolls without the keys of the details, so the cursor follows the view and not the other way around.
    fn scrollDetails(app: *App, down: bool, lines: usize) void {
        // Drawing limits it to what there is.
        if (down) app.details_scroll += lines else app.details_scroll -|= lines;
        app.align_details = .cursor;
    }

    fn nextFile(app: *App) void {
        for (0..app.files.len) |i| if (app.fileLine(i) > app.cursor) return app.moveTo(app.fileLine(i));
    }

    fn previousFile(app: *App) void {
        var i = app.files.len;
        while (i > 0) {
            i -= 1;
            if (app.fileLine(i) < app.cursor) return app.moveTo(app.fileLine(i));
        }
    }

    /// Unfolds all files if they are all folded.
    fn foldAll(app: *App) void {
        const file = app.currentFile();
        const fold = for (app.files) |f| {
            if (!f.folded) break true;
        } else false;
        for (app.files) |*f| f.folded = fold;
        app.moveTo(if (file) |i| app.fileLine(i) else app.cursor);
    }

    fn searchChanged(app: *App) !void {
        try app.filter();
        app.showSelected();
    }

    fn onMouse(app: *App, m: vaxis.Mouse) !void {
        if (m.col < 0 or m.row < 0) return;
        const x: u16 = @intCast(m.col);
        const y: u16 = @intCast(m.row);
        switch (m.button) {
            .wheel_up, .wheel_down => {
                if (app.dialog != .none) return;
                const down = m.button == .wheel_down;
                if (x >= app.split) return app.scrollDetails(down, 3);
                // Drawing limits it to what there is.
                if (down) app.scroll += 3 else app.scroll -|= 3;
            },
            .left => {
                // Later hits are drawn on top.
                var i = app.hits.items.len;
                const target = while (i > 0) {
                    i -= 1;
                    const h = app.hits.items[i];
                    if (x >= h.x and y >= h.y and x < h.x + h.w and y < h.y + h.h) break h.target;
                } else return;
                const now = app.ctx.nowMs();
                const double = if (app.last_click) |last| std.meta.eql(last, target) and now - app.last_click_ms < look.double_click_ms else false;
                app.last_click = if (double) null else target;
                app.last_click_ms = now;
                switch (target) {
                    .action => |a| return app.act(a),
                    .row => |r| {
                        app.message.clearRetainingCapacity();
                        app.searching = false;
                        app.section = .commits;
                        try app.select(r);
                        if (double) try app.act(.open);
                    },
                    .agent => |a| {
                        app.message.clearRetainingCapacity();
                        app.searching = false;
                        app.section = .details;
                        app.cursor = app.agents_top + a;
                        app.align_details = .none;
                        if (double) try app.act(.open);
                    },
                    .details, .file => {
                        app.searching = false;
                        if (app.rows.len > 0) app.section = .details;
                        if (target != .file or target.file >= app.files.len) return;
                        app.cursor = app.fileLine(target.file);
                        try app.act(.fold);
                        // The name stays below the mouse.
                        app.align_details = .none;
                    },
                    .editor => |e| {
                        app.chosen = e;
                        if (double) try app.act(.confirm);
                    },
                }
            },
            else => {},
        }
    }

    // ---- actions ----

    fn act(app: *App, action: Action) !void {
        app.perform(action) catch |e| {
            app.dialog = .none;
            app.say("That did not work: {t}", .{e});
        };
    }

    fn perform(app: *App, action: Action) !void {
        switch (action) {
            .quit => app.next = .quit,
            .cancel => app.dialog = .none,
            .search => {
                app.section = .commits;
                app.search_open = true;
                app.searching = true;
            },
            .fold => {
                const i = app.currentFile() orelse return;
                app.files[i].folded = !app.files[i].folded;
                // The line of the cursor may be gone now.
                app.moveTo(app.fileLine(i));
            },
            .open => {
                try app.loadDetails();
                if (app.currentEditor()) |i| return app.openAgent(app.editors[i]);
                switch (app.editors.len) {
                    0 => app.say("{s}", .{if (app.rows.len == 0) "Select a commit first." else "This commit does not name an agent."}),
                    1 => try app.openAgent(app.editors[0]),
                    else => {
                        app.chosen = 0;
                        app.dialog = .editors;
                    },
                }
            },
            .confirm => {
                const dialog = app.dialog;
                app.dialog = .none;
                switch (dialog) {
                    .none => {},
                    // The history may have changed while the dialog was open.
                    .editors => if (app.chosen < app.editors.len) try app.openAgent(app.editors[app.chosen]),
                    .fork => |id| try app.start(.{ .forked = app.agents.get(&id) orelse return }),
                }
            },
            .copy_id => {
                try app.loadDetails();
                const i = if (app.dialog == .editors) app.chosen else app.currentEditor() orelse 0;
                if (i >= app.editors.len) return app.say("This commit does not name an agent.", .{});
                const id = app.editors[i].id;
                if (app.ctx.env.get("TMUX") != null) {
                    const r = try tmux.copy(app.ctx, app.data.allocator(), id);
                    if (!r.ok) return app.say("tmux: {s}", .{r.err});
                } else {
                    app.copied.clearRetainingCapacity();
                    try app.copied.appendSlice(app.ctx.gpa, id);
                }
                app.say("Copied the agent ID: {s}", .{id});
            },
        }
    }

    fn openAgent(app: *App, editor: Editor) !void {
        const arena = app.data.allocator();
        const a = app.agents.get(editor.id) orelse blk: {
            if (!try conversation.import(app.ctx, arena, app.db, editor.id)) return app.sayGone();
            const added = (try app.db.get(arena, editor.id)).?;
            try app.agents.put(arena, added.id, added);
            break :blk added;
        };
        if (try a.target(arena)) |target| return app.enterAgent(a.id, target, a.tmux);
        const how = try lifecycle.opening(app.ctx, arena, a) orelse {
            if (a.kind == .agy) return app.say("This Antigravity agent runs outside tmux and cannot be forked.", .{});
            app.dialog = .{ .fork = util.sessionId(editor.id).? };
            return;
        };
        // Claude Code would only show an error.
        if (how == .resumed and editor.title == null) return app.sayGone();
        try app.start(how);
    }

    fn sayGone(app: *App) void {
        app.say("The conversation of this agent is gone. It may have been deleted, or it ran on another computer.", .{});
    }

    /// Starts Claude in a new tmux session and opens it.
    fn start(app: *App, how: lifecycle.Start) !void {
        const arena = app.data.allocator();
        switch (try lifecycle.start(app.ctx, arena, app.db, how)) {
            .ok => |ok| try app.enterAgent(ok.id, try std.fmt.allocPrint(arena, "={s}:", .{ok.session}), ok.session),
            .failed => |why| app.say("{s}", .{why}),
        }
    }

    fn enterAgent(app: *App, id: []const u8, target: []const u8, session: []const u8) !void {
        switch (try open.show(app.ctx, app.data.allocator(), app.db, id, target, session, app.pick)) {
            .attach => |t| app.next = .{ .attach = try app.ctx.gpa.dupe(u8, t) },
            .switched => if (app.pick != null) {
                app.next = .opened;
            } else try app.reload(),
            .failed => |why| app.say("tmux: {s}", .{why}),
        }
    }

    // ---- drawing ----

    fn hit(app: *App, win: vaxis.Window, target: Target) !void {
        try app.hits.append(app.ctx.gpa, .{
            .x = @intCast(@max(win.x_off, 0)),
            .y = @intCast(@max(win.y_off, 0)),
            .w = win.width,
            .h = win.height,
            .target = target,
        });
    }

    fn draw(app: *App, win: vaxis.Window) !void {
        _ = app.frame.reset(.retain_capacity);
        app.hits.clearRetainingCapacity();
        win.clear();
        win.hideCursor();
        if (win.width < 50 or win.height < 12) {
            _ = text(win, 0, 0, "Make the window larger.", .{});
            return;
        }
        try app.loadDetails();
        app.title_scrolls = false;
        const top: u16 = if (app.search_open) 3 else 0;
        if (app.search_open) {
            const edge: vaxis.Style = if (app.searching) .{ .fg = look.accent } else look.dim;
            const search = win.child(.{ .width = win.width, .height = top, .border = .{ .where = .all, .style = edge } });
            _ = text(win, 0, 2, " Search (s) ", .{ .fg = look.accent, .bold = true });
            app.search.draw(search);
            if (!app.searching) win.hideCursor();
            try app.hit(win.child(.{ .width = win.width, .height = top }), .{ .action = .search });
        }

        const body = win.height - top - 2;
        app.split = std.math.clamp(win.width * 3 / 10, 24, 56);
        const list = win.child(.{ .y_off = top, .width = app.split, .height = body, .border = .{ .where = .all, .style = app.border(.commits) } });
        try app.drawList(list);
        const count = if (app.rows.len == app.commits.len)
            try std.fmt.allocPrint(app.frame.allocator(), " {d} {s} ", .{ app.commits.len, if (app.commits.len == 1) "commit" else "commits" })
        else
            try std.fmt.allocPrint(app.frame.allocator(), " {d} of {d} commits ", .{ app.rows.len, app.commits.len });
        const title = win.child(.{ .x_off = 2, .y_off = top, .width = app.split - 3, .height = 1 });
        const name = try std.fmt.allocPrint(app.frame.allocator(), " {s}", .{std.fs.path.basename(app.folder)});
        _ = text(title, 0, text(title, 0, 0, name, .{ .fg = look.accent, .bold = true }), count, look.dim);
        const side = win.child(.{ .x_off = app.split, .y_off = top, .height = body });
        try app.hit(side, .details);
        try app.drawDetails(side.child(.{ .border = .{ .where = .all, .style = app.border(.details) } }));

        const buttons = win.child(.{ .y_off = win.height - 2, .height = 1 });
        var x: u16 = 1;
        x = try app.button(buttons, x, 0, "Open agent (o)", .open, true);
        x = try app.button(buttons, x, 0, "Search (s)", .search, false);
        if (app.section == .details) if (app.currentFile()) |i| {
            x = try app.button(buttons, x, 0, if (app.files[i].folded) "Unfold (Enter)" else "Fold (Enter)", .fold, false);
        };
        x = try app.button(buttons, x, 0, "Quit (q)", .quit, false);
        if (app.editors.len > 0) _ = try app.button(buttons, x, 0, "Copy ID (y)", .copy_id, false);

        const hint = switch (app.dialog) {
            .editors => "j/k select   Enter open   y copy ID   Esc cancel",
            .fork => "y or Enter open a copy   n or Esc cancel",
            .none => if (app.searching)
                "type to filter   Enter keep matches   Esc clear   ↑↓ select"
            else if (app.currentEditor() != null)
                "h commits   j/k move   Enter or o open this agent   y copy its ID   J next file"
            else if (app.section == .details)
                "h commits   j/k move   J/K next, previous file   Enter fold   z fold all   g/G top, bottom   o open the agent"
            else
                "j/k move   l or Enter details   o open the agent   g/G top, bottom   ^f/^b scroll the details   s search",
        };
        if (app.message.items.len > 0) {
            _ = text(win, win.height - 1, 1, app.message.items, .{ .fg = .{ .index = 3 } });
        } else _ = text(win, win.height - 1, 1, hint, look.dim);
        try app.drawDialog(win);
    }

    /// The section that gets the keys has a bright border.
    fn border(app: *App, section: Section) vaxis.Style {
        return if (app.section == section and !app.searching) .{ .fg = look.accent, .bold = true } else look.dim;
    }

    fn drawList(app: *App, win: vaxis.Window) !void {
        const arena = app.frame.allocator();
        app.height = @max(win.height, 1);
        app.scroll = @min(app.scroll, app.rows.len -| app.height);
        if (app.rows.len == 0) {
            const why = if (app.commits.len == 0) "No commits yet." else "No commits match your search.";
            _ = text(win, 0, 1, why, look.dim);
            return;
        }
        const now = app.ctx.now();
        const chosen: vaxis.Style = if (app.section == .commits) look.selected else .{ .fg = look.accent, .bold = true };
        var y: u16 = 0;
        while (y < win.height and app.scroll + y < app.rows.len) : (y += 1) {
            const i = app.scroll + y;
            const c = app.commits[app.rows[i]];
            const line = win.child(.{ .y_off = y, .height = 1 });
            try app.hit(line, .{ .row = i });
            const on = i == app.selected;
            if (on) line.fill(.{ .style = chosen });
            const quiet: vaxis.Style = if (on) chosen else look.dim;

            const age = try look.ageText(arena, now - c.time);
            _ = text(line, 0, 5 -| @as(u16, @intCast(age.len)), age, quiet);

            // The title gets all the space that the agents do not need. Their names are in the details.
            var end = line.width;
            if (c.agents.len > 0) {
                const status: db_mod.Status = if (app.agents.get(app.latest(c.agents[0]))) |a| a.status else .ended;
                const more = if (c.agents.len > 1) try std.fmt.allocPrint(arena, "+{d}", .{c.agents.len - 1}) else "";
                end = line.width -| (2 + line.gwidth(more));
                const col = text(line, 0, end, look.statusIcon(status), if (on) chosen else look.statusStyle(status));
                _ = text(line, 0, col, more, quiet);
                end -|= 1;
            }
            const area = line.child(.{ .x_off = 6, .width = end -| 6 });
            const title = try util.clean(arena, c.subject(), 300);
            _ = text(area, 0, 0, if (on) try app.scrolled(area, title, app.rows[i]) else title, if (c.agents.len > 0 and !on) .{} else quiet);
        }
    }

    /// The part of the selected title to show now. One that does not fit moves to the left, and starts again.
    fn scrolled(app: *App, win: vaxis.Window, title: []const u8, commit: usize) ![]const u8 {
        const now = app.ctx.nowMs();
        if (app.title_of != commit) {
            app.title_of = commit;
            app.title_start_ms = now;
        }
        app.title_scrolls = win.gwidth(title) > win.width;
        if (!app.title_scrolls) return title;

        // The title follows itself, so that the end runs into the start.
        const twice = try std.mem.concat(app.frame.allocator(), u8, &.{ title, title_gap, title });
        var length: usize = title_gap.len;
        var count = vaxis.unicode.graphemeIterator(title);
        while (count.next()) |_| length += 1;
        const frame: usize = @intCast(@divTrunc(now - app.title_start_ms, frame_ms));
        const skip = (frame % (length + pause_frames)) -| pause_frames;
        var it = vaxis.unicode.graphemeIterator(twice);
        for (0..skip) |_| _ = it.next();
        return if (it.next()) |first| twice[first.start..] else title;
    }

    fn drawDetails(app: *App, win: vaxis.Window) !void {
        const c = app.commits[app.detailed orelse return];
        const arena = app.frame.allocator();
        const heading: vaxis.Style = .{ .fg = look.accent, .bold = true };
        var lines: std.ArrayList(Line) = .empty;
        try lines.append(arena, .{ .text = try util.clean(arena, c.subject(), 4000), .style = .{ .bold = true } });
        try lines.append(arena, .{
            .text = try std.fmt.allocPrint(arena, "{s}  {s}  {s}  {s}", .{ c.change, c.date, try util.clean(arena, c.author, 80), c.bookmarks }),
            .style = look.dim,
        });

        try lines.append(arena, .{ .text = "" });
        try lines.append(arena, .{ .text = "Agents", .style = heading });
        if (app.editors.len == 0) try lines.append(arena, .{ .text = "This commit does not name an agent.", .style = look.dim });
        app.agents_top = lines.items.len;
        for (app.editors) |e| {
            const status = app.statusOf(e);
            try lines.append(arena, .{
                .icon = if (status) |s| look.statusIcon(s) else "✕",
                .icon_style = if (status) |s| look.statusStyle(s) else look.dim,
                .text = try app.describe(arena, e),
                .style = if (status == null) look.dim else .{},
            });
        }

        var message = std.mem.splitScalar(u8, c.message, '\n');
        _ = message.next();
        const message_start = lines.items.len;
        while (message.next()) |line| {
            // The agents are listed above.
            if (!std.mem.startsWith(u8, line, "Agent-Id: ")) try lines.append(arena, .{ .text = try util.clean(arena, line, 4000) });
        }
        while (lines.items.len > message_start and lines.items[lines.items.len - 1].text.len == 0) _ = lines.pop();
        if (lines.items.len > message_start) {
            try lines.insert(arena, message_start, .{ .text = "Message", .style = heading });
            // An empty line usually follows the first line of the message.
            if (lines.items[message_start + 1].text.len > 0) {
                try lines.insert(arena, message_start, .{ .text = "" });
            } else std.mem.swap(Line, &lines.items[message_start], &lines.items[message_start + 1]);
        }

        try lines.append(arena, .{ .text = "" });
        try lines.append(arena, .{ .text = "Files", .style = heading });
        if (app.files.len == 0) try lines.append(arena, .{ .text = "This commit changes no files.", .style = look.dim });
        app.details_top = lines.items.len;
        app.details_height = @max(win.height, 1);

        const length = app.detailsLength();
        app.cursor = @min(app.cursor, length -| 1);
        if (app.align_details == .view) {
            var above: usize = 0;
            app.details_scroll = app.cursor;
            while (app.details_scroll > 0) : (app.details_scroll -= 1) {
                above += app.rowsOf(win, lines.items, app.details_scroll - 1);
                if (above > win.height / 2) break;
            }
        }
        // Scroll until the last line is at the bottom.
        var last = length;
        var below: usize = 0;
        while (last > 0) : (last -= 1) {
            below += app.rowsOf(win, lines.items, last - 1);
            if (below > win.height) break;
        }
        app.details_scroll = @min(app.details_scroll, last);
        if (app.align_details == .cursor) {
            var above: usize = 0;
            app.cursor = app.details_scroll;
            while (app.cursor + 1 < length) : (app.cursor += 1) {
                above += app.rowsOf(win, lines.items, app.cursor);
                if (above > win.height / 2) break;
            }
        }
        app.align_details = .none;

        var row: u16 = 0;
        for (app.details_scroll..length) |i| {
            if (row >= win.height) break;
            if (app.section == .details and i == app.cursor) _ = text(win, row, 0, "▌", .{ .fg = look.accent });
            const end = switch (app.lineAt(lines.items, i)) {
                .file => |f| try app.drawFile(win.child(.{ .x_off = 1, .y_off = row, .width = win.width -| 2 }), f),
                .line => |line| blk: {
                    const agent = if (i >= app.agents_top and i < app.agents_top + app.editors.len) i - app.agents_top else null;
                    const on = agent != null and app.currentEditor() == agent;
                    if (agent) |n| {
                        const rows = win.child(.{ .x_off = 1, .y_off = row, .width = win.width -| 2, .height = @intCast(app.rowsOf(win, lines.items, i)) });
                        if (on) rows.fill(.{ .style = look.selected });
                        try app.hit(rows, .{ .agent = n });
                    }
                    var x: u16 = 1;
                    if (line.icon.len > 0) x = text(win, row, x, line.icon, if (on) look.selected else line.icon_style) + 1;
                    const area = win.child(.{ .x_off = x, .y_off = row, .width = win.width -| (x + 1) });
                    break :blk area.print(&.{.{ .text = line.text, .style = if (on) look.selected else line.style }}, .{ .wrap = if (line.whole) .word else .grapheme });
                },
            };
            // After a line that exactly fills the width, it is already at the next one.
            row += if (end.col == 0 and end.row > 0) end.row else end.row + 1;
        }
    }

    /// How many rows a line takes. Long ones continue on the next row.
    fn rowsOf(app: *App, win: vaxis.Window, top: []const Line, i: usize) usize {
        const line = switch (app.lineAt(top, i)) {
            .line => |l| l.text,
            .file => |f| app.files[f].name,
        };
        return win.gwidth(line) / @max(win.width -| 2, 1) + 1;
    }

    /// The line of the details at this place: one of `top`, the name of a file, or one of its changes.
    fn lineAt(app: *App, top: []const Line, i: usize) union(enum) { line: Line, file: usize } {
        if (i < top.len) return .{ .line = top[i] };
        var rest = i - top.len;
        for (app.files, 0..) |f, n| {
            if (rest == 0) return .{ .file = n };
            if (rest < f.height()) return .{ .line = f.changes.items[rest - 1] };
            rest -= f.height();
        }
        unreachable;
    }

    fn drawFile(app: *App, win: vaxis.Window, i: usize) !vaxis.Window.PrintResult {
        const f = app.files[i];
        const arena = app.frame.allocator();
        const on = app.section == .details and app.cursor == app.fileLine(i);
        const line = win.child(.{ .height = 1 });
        if (on) line.fill(.{ .style = look.selected });
        const name: vaxis.Style = if (on) look.selected else .{ .bold = true };
        const end = win.print(&.{
            .{ .text = if (f.folded) "▸ " else "▾ ", .style = if (on) look.selected else .{ .fg = look.accent } },
            .{ .text = try std.fmt.allocPrint(arena, "{c} {s}", .{ f.kind, f.name }), .style = name },
            .{ .text = try std.fmt.allocPrint(arena, "  +{d}", .{f.added}), .style = if (on) look.selected else .{ .fg = .{ .index = 2 } } },
            .{ .text = try std.fmt.allocPrint(arena, " -{d}", .{f.removed}), .style = if (on) look.selected else .{ .fg = .{ .index = 1 } } },
        }, .{ .wrap = .grapheme });
        try app.hit(line, .{ .file = i });
        return end;
    }

    /// Null if the agent cannot be opened any more.
    fn statusOf(app: *App, e: Editor) ?db_mod.Status {
        const a = app.agents.get(e.id) orelse return if (e.title != null) .ended else null;
        return if (a.status == .ended and e.title == null) null else a.status;
    }

    fn describe(app: *App, arena: std.mem.Allocator, e: Editor) ![]const u8 {
        const a = app.agents.get(e.id);
        const title = if (a) |known| known.displayTitle() else e.title orelse e.id;
        const status = app.statusOf(e) orelse return std.fmt.allocPrint(arena, "{s}  conversation is gone", .{title});
        if (a) |known| return std.fmt.allocPrint(arena, "{s}  {s}, {s}", .{ title, status.label(), try look.ageText(arena, app.ctx.now() - known.updated) });
        return std.fmt.allocPrint(arena, "{s}  {s}", .{ title, status.label() });
    }

    fn button(app: *App, win: vaxis.Window, x: u16, y: u16, label: []const u8, action: Action, main: bool) !u16 {
        const w = win.gwidth(label) + 2;
        const b = win.child(.{ .x_off = x, .y_off = y, .width = w, .height = 1 });
        const style: vaxis.Style = if (main) look.selected else .{ .fg = look.accent };
        b.fill(.{ .style = style });
        _ = text(b, 0, 1, label, style);
        try app.hit(b, .{ .action = action });
        return x + w + 1;
    }

    fn drawDialog(app: *App, win: vaxis.Window) !void {
        if (app.dialog == .none) return;
        // Only the dialog can be clicked while it is open.
        app.hits.clearRetainingCapacity();
        win.hideCursor();
        const choosing = app.dialog == .editors;
        const w: u16 = @min(@as(u16, if (choosing) 76 else 60), win.width - 4);
        const h: u16 = if (choosing) @intCast(@min(app.editors.len + 6, win.height - 2)) else 9;
        const outer = win.child(.{ .x_off = (win.width - w) / 2, .y_off = (win.height - h) / 2, .width = w, .height = h });
        outer.clear();
        const box = outer.child(.{ .border = .{ .where = .all, .style = .{ .fg = look.accent } } });
        const inner = box.child(.{ .x_off = 1, .width = box.width - 2 });
        const bottom = inner.height - 1;
        if (!choosing) {
            const question = "This agent is still running in another terminal, which cannot be moved into tmux. Continue in a copy of the conversation? The original keeps running.";
            _ = inner.child(.{ .y_off = 1 }).print(&.{.{ .text = question }}, .{ .wrap = .word });
            const x = try app.button(inner, 0, bottom, "Open a copy", .confirm, true);
            _ = try app.button(inner, x, bottom, "Cancel", .cancel, false);
            return;
        }
        _ = text(inner, 0, 0, "Which agent do you want to open? The last editor is first.", .{});
        app.chosen = @min(app.chosen, app.editors.len -| 1);
        const list = inner.child(.{ .y_off = 2, .height = inner.height -| 4 });
        const first = (app.chosen + 1) -| list.height;
        for (app.editors[first..], first..) |e, i| {
            const y: u16 = @intCast(i - first);
            if (y >= list.height) break;
            const line = list.child(.{ .y_off = y, .height = 1 });
            const on = i == app.chosen;
            if (on) line.fill(.{ .style = look.selected });
            const status = app.statusOf(e);
            const icon_style = if (on) look.selected else if (status) |s| look.statusStyle(s) else look.dim;
            const col = text(line, 0, 1, if (status) |s| look.statusIcon(s) else "✕", icon_style);
            const style: vaxis.Style = if (on) look.selected else if (status == null) look.dim else .{};
            _ = text(line, 0, col + 1, try app.describe(app.frame.allocator(), e), style);
            try app.hit(line, .{ .editor = i });
        }
        const x = try app.button(inner, 0, bottom, "Open", .confirm, true);
        _ = try app.button(inner, x, bottom, "Cancel", .cancel, false);
    }
};

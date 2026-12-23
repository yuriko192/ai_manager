const std = @import("std");
const vaxis = @import("vaxis");
const ansi = @import("ansi.zig");
const background = @import("background.zig");
const db_mod = @import("db.zig");
const folders = @import("folders.zig");
const settings = @import("settings.zig");
const claude_program = @import("claude.zig");
const tmux = @import("tmux.zig");
const util = @import("util.zig");
const Agent = db_mod.Agent;
const Ctx = util.Ctx;
const Db = db_mod.Db;
const Key = vaxis.Key;
const TextInput = vaxis.widgets.TextInput;

const Event = union(enum) {
    key_press: Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    tick,
};
const Loop = vaxis.Loop(Event);

const Action = enum { search, open, new, regroup, stop, stop_idle, quit, confirm, cancel, folder_text, folder_up };

/// What a mouse press on a part of the screen does.
const Hit = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    target: union(enum) { action: Action, row: usize, folder: usize },
};

const Row = union(enum) { group: usize, agent: usize };

const Group = struct { name: []const u8, members: std.ArrayList(usize), live: usize, waiting: usize };

const Dialog = enum { none, stop, remove, fork, regroup, new };

/// Why the screen was closed.
const Next = union(enum) { quit, attach: []const u8 };

const accent: vaxis.Color = .{ .index = 6 };
const dim: vaxis.Style = .{ .dim = true };
const double_click_ms = 400;
/// Nerd Font icons. Ghostty has them built in; other terminals need such a font.
const folder_icon = "\u{f07b} ";
const open_folder_icon = "\u{f07c} ";

/// Loads all agents and corrects the status of those whose process is gone.
pub fn load(ctx: Ctx, db: Db, arena: std.mem.Allocator) ![]Agent {
    const agents = try db.list(arena);
    const panes = tmux.panes(ctx, arena);
    for (agents) |*a| {
        var in_session = false;
        var in_pane = false;
        for (panes) |p| {
            if (p.dead) continue;
            if (a.tmux.len > 0 and std.mem.eql(u8, p.session, a.tmux)) in_session = true;
            if (a.pane.len > 0 and std.mem.eql(u8, p.id, a.pane)) in_pane = true;
        }
        if (!in_session) a.tmux = "";
        const running = util.alive(ctx, arena, a.pid, a.pid_start);
        if (!in_pane or !running) a.pane = "";
        if (!in_session and !running) a.status = .ended;
    }
    return agents;
}

pub fn printList(ctx: Ctx, db: Db) !void {
    for (try load(ctx, db, ctx.arena)) |a|
        try ctx.print("{s}\t{s}\t{s}\t{s}\t{s}\n", .{ a.id, a.status.label(), a.group, a.displayTitle(), a.cwd });
}

pub fn run(ctx: Ctx, db: Db) !void {
    var app: App = .{
        .ctx = ctx,
        .db = db,
        .data = .init(ctx.gpa),
        .frame = .init(ctx.gpa),
        .preview = .init(ctx.gpa),
        .search = .init(ctx.gpa),
        .name = .init(ctx.gpa),
        .folder = .init(ctx.gpa),
        .browser = .init(ctx.gpa),
    };
    defer app.deinit();
    if (!settings.installed(ctx)) app.say("Hooks are not installed, so agents cannot report. Run: aim hooks install", .{});
    // Bring back the terminal's own title on exit. Saved once here, because
    // agents change the title each time one is opened.
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(ctx.io, vaxis.ctlseqs.title_push);
    defer stdout.writeStreamingAll(ctx.io, vaxis.ctlseqs.title_pop) catch {};
    while (true) {
        const next = try app.screen();
        switch (next) {
            .quit => return,
            .attach => |target| {
                defer ctx.gpa.free(target);
                var child = try std.process.spawn(ctx.io, .{ .argv = &.{ "tmux", "attach-session", "-t", target } });
                const term = try child.wait(ctx.io);
                if (!term.success()) app.say("tmux could not open this agent.", .{});
            },
        }
    }
}

const App = struct {
    ctx: Ctx,
    db: Db,

    /// Holds agents and rows until the next reload.
    data: std.heap.ArenaAllocator,
    /// Holds text drawn in the current frame.
    frame: std.heap.ArenaAllocator,
    preview: std.heap.ArenaAllocator,

    agents: []Agent = &.{},
    groups: []Group = &.{},
    rows: []Row = &.{},
    preview_text: []const u8 = "",
    preview_back: usize = 0,

    search: TextInput,
    name: TextInput,
    /// The folder for a new agent. The browser and the text follow each other.
    folder: TextInput,
    browser: folders.Browser,
    /// True while keys go to the browser and not to the text.
    browsing: bool = false,
    collapsed: std.StringHashMapUnmanaged(void) = .empty,

    selected: usize = 0,
    /// Agent id or group name of the selected row, to keep it selected after a reload.
    selected_key: std.ArrayList(u8) = .empty,
    scroll: usize = 0,
    list_height: usize = 1,
    split: u16 = 0,

    dialog: Dialog = .none,
    /// True while typed keys go to the search box.
    searching: bool = false,
    message: std.ArrayList(u8) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    last_click_ms: i64 = 0,
    last_click_row: usize = std.math.maxInt(usize),
    last_folder_click_ms: i64 = 0,
    last_folder_click: ?usize = null,
    next: ?Next = null,

    fn deinit(app: *App) void {
        const gpa = app.ctx.gpa;
        app.data.deinit();
        app.frame.deinit();
        app.preview.deinit();
        app.search.deinit();
        app.name.deinit();
        app.folder.deinit();
        app.browser.deinit();
        var it = app.collapsed.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        app.collapsed.deinit(gpa);
        app.selected_key.deinit(gpa);
        app.message.deinit(gpa);
        app.hits.deinit(gpa);
    }

    fn say(app: *App, comptime fmt: []const u8, args: anytype) void {
        app.message.clearRetainingCapacity();
        app.message.print(app.ctx.gpa, fmt, args) catch {};
    }

    /// Runs the TUI until the user quits or opens an agent. The terminal is
    /// fully restored on return, so tmux can take it over.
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
        try vx.setTitle(writer, "aim");
        try vx.setMouseMode(writer, true);

        var ticker = try ctx.io.concurrent(tick, .{ ctx.io, &loop });
        defer ticker.cancel(ctx.io);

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
                        redraw = true;
                    },
                    .tick => {
                        try app.reload();
                        redraw = true;
                    },
                    .key_press => |key| {
                        try app.onKey(key);
                        redraw = true;
                    },
                    .mouse => |m| if (m.type == .press) {
                        // The loop has already turned pixels into cells.
                        try app.onMouse(m);
                        redraw = true;
                    },
                }
                if (app.next) |next| return next;
                event = (try loop.tryEvent()) orelse break;
            }
            if (!redraw) continue;
            app.draw(vx.window()) catch |e| app.say("Drawing failed: {t}", .{e});
            try vx.render(writer);
            try writer.flush();
        }
    }

    fn tick(io: std.Io, loop: *Loop) void {
        while (true) {
            std.Io.sleep(io, .fromMilliseconds(1000), .awake) catch return;
            _ = loop.tryPostEvent(.tick) catch return;
        }
    }

    // ---- data ----

    fn reload(app: *App) !void {
        _ = app.data.reset(.retain_capacity);
        app.agents = &.{};
        app.groups = &.{};
        app.rows = &.{};
        app.agents = try load(app.ctx, app.db, app.data.allocator());
        try app.filter();
        app.refreshPreview();
    }

    /// Builds the visible rows from the search text and collapsed groups.
    fn filter(app: *App) !void {
        const arena = app.data.allocator();
        const query = try app.search.toOwnedContents(arena);
        var groups: std.ArrayList(Group) = .empty;
        for (app.agents, 0..) |a, i| {
            if (!matches(a, query)) continue;
            const name = if (a.group.len > 0) a.group else "ungrouped";
            const g = for (groups.items) |*g| {
                if (std.mem.eql(u8, g.name, name)) break g;
            } else blk: {
                try groups.append(arena, .{ .name = name, .members = .empty, .live = 0, .waiting = 0 });
                break :blk &groups.items[groups.items.len - 1];
            };
            // Agents that still run come first.
            if (a.status != .ended) {
                try g.members.insert(arena, g.live, i);
                g.live += 1;
                if (a.status == .needs_input) g.waiting += 1;
            } else try g.members.append(arena, i);
        }
        var rows: std.ArrayList(Row) = .empty;
        for (groups.items, 0..) |g, gi| {
            try rows.append(arena, .{ .group = gi });
            // While searching, show every match.
            if (query.len == 0 and app.collapsed.contains(g.name)) continue;
            for (g.members.items) |ai| try rows.append(arena, .{ .agent = ai });
        }
        app.groups = groups.items;
        app.rows = rows.items;

        for (app.rows, 0..) |r, i| {
            if (std.mem.eql(u8, app.rowKey(r), app.selected_key.items)) {
                app.selected = i;
                return;
            }
        }
        // The first row is a group header; prefer the agent below it.
        const fallback = if (app.selected_key.items.len == 0 or query.len > 0) 1 else app.selected;
        app.selected = @min(fallback, app.rows.len -| 1);
        try app.rememberSelection();
    }

    fn matches(a: Agent, query: []const u8) bool {
        var terms = std.mem.tokenizeScalar(u8, query, ' ');
        while (terms.next()) |t| {
            const fields = [_][]const u8{ a.displayTitle(), a.group, a.summary, a.prompt, a.cwd, a.status.label() };
            for (fields) |f| {
                if (util.containsIgnoreCase(f, t)) break;
            } else return false;
        }
        return true;
    }

    fn rowKey(app: *App, r: Row) []const u8 {
        return switch (r) {
            .group => |g| app.groups[g].name,
            .agent => |a| app.agents[a].id,
        };
    }

    fn rememberSelection(app: *App) !void {
        app.selected_key.clearRetainingCapacity();
        if (app.rows.len > 0)
            try app.selected_key.appendSlice(app.ctx.gpa, app.rowKey(app.rows[app.selected]));
    }

    fn select(app: *App, i: usize) !void {
        if (app.rows.len == 0) return;
        app.selected = @min(i, app.rows.len - 1);
        app.preview_back = 0;
        try app.rememberSelection();
        if (app.selected < app.scroll) app.scroll = app.selected;
        if (app.selected >= app.scroll + app.list_height) app.scroll = app.selected + 1 - app.list_height;
        app.refreshPreview();
    }

    fn current(app: *App) ?Agent {
        if (app.rows.len == 0) return null;
        return switch (app.rows[app.selected]) {
            .agent => |a| app.agents[a],
            .group => null,
        };
    }

    fn currentGroup(app: *App) ?Group {
        if (app.rows.len == 0) return null;
        return switch (app.rows[app.selected]) {
            .group => |g| app.groups[g],
            .agent => null,
        };
    }

    fn refreshPreview(app: *App) void {
        _ = app.preview.reset(.retain_capacity);
        app.preview_text = "";
        const arena = app.preview.allocator();
        const a = app.current() orelse return;
        const target = (a.target(arena) catch return) orelse return;
        app.preview_text = tmux.capture(app.ctx, arena, target, app.preview_back) catch "";
    }

    // ---- input ----

    fn onKey(app: *App, key: Key) !void {
        if (key.isModifier()) return;
        if (app.dialog != .none) {
            if (key.matches(Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) return app.act(.cancel);
            if (key.matches(Key.enter, .{})) return app.act(.confirm);
            if (app.dialog == .new) {
                app.message.clearRetainingCapacity();
                return app.onFolderKey(key);
            }
            if (app.dialog == .regroup) return app.name.update(.{ .key_press = key });
            if (key.matches('y', .{})) return app.act(.confirm);
            if (key.matches('n', .{})) return app.act(.cancel);
            return;
        }
        app.message.clearRetainingCapacity();
        if (key.matches('c', .{ .ctrl = true })) return app.act(.quit);
        // These work the same while searching.
        if (key.matches('x', .{ .ctrl = true })) return app.act(.stop_idle);
        if (key.matches(Key.up, .{})) return app.select(app.selected -| 1);
        if (key.matches(Key.down, .{})) return app.select(app.selected + 1);
        if (key.matches(Key.page_up, .{})) return app.select(app.selected -| app.list_height);
        if (key.matches(Key.page_down, .{})) return app.select(app.selected + app.list_height);
        if (key.matches(Key.escape, .{})) {
            app.searching = false;
            app.search.clearRetainingCapacity();
            return app.searchChanged();
        }
        if (app.searching) {
            // Keep the matches and go back to moving around in them.
            if (key.matches(Key.enter, .{})) {
                app.searching = false;
                return;
            }
            try app.search.update(.{ .key_press = key });
            return app.searchChanged();
        }

        const half = @max(app.list_height / 2, 1);
        if (key.matches('j', .{})) return app.select(app.selected + 1);
        if (key.matches('k', .{})) return app.select(app.selected -| 1);
        if (key.matches('d', .{ .ctrl = true })) return app.select(app.selected + half);
        if (key.matches('u', .{ .ctrl = true })) return app.select(app.selected -| half);
        if (key.matches('g', .{})) return app.select(0);
        if (key.matches('G', .{})) return app.select(app.rows.len -| 1);
        if (key.matches('h', .{}) or key.matches(Key.left, .{})) return app.goLeft();
        if (key.matches('l', .{}) or key.matches(Key.right, .{})) return app.goRight();
        if (key.matches(Key.tab, .{})) return app.toggleGroup();
        if (key.matches(Key.enter, .{})) return app.act(.open);
        if (key.matches('s', .{}) or key.matches('/', .{})) return app.act(.search);
        if (key.matches('n', .{})) return app.act(.new);
        if (key.matches('r', .{})) return app.act(.regroup);
        if (key.matches('x', .{})) return app.act(.stop);
        if (key.matches('q', .{})) return app.act(.quit);
    }

    fn onFolderKey(app: *App, key: Key) !void {
        const b = &app.browser;
        if (key.matches(Key.tab, .{})) {
            app.browsing = !app.browsing;
            return;
        }
        // The browser is below the text, so these move down and up.
        if (key.matches('j', .{ .ctrl = true })) {
            app.browsing = true;
            return;
        }
        if (key.matches('k', .{ .ctrl = true })) {
            app.browsing = false;
            return;
        }
        if (!app.browsing) {
            if (key.matches(Key.down, .{})) {
                app.browsing = true;
                return;
            }
            try app.folder.update(.{ .key_press = key });
            const arena = app.frame.allocator();
            const path = try folders.resolve(app.ctx, arena, try app.folder.toOwnedContents(arena));
            if (folders.isFolder(app.ctx, path)) try b.show(app.ctx, path, null);
            return;
        }
        if (key.matches('j', .{}) or key.matches(Key.down, .{})) {
            if (b.names.len == 0) return;
            return app.highlightFolder(if (b.highlighted) |i| @min(i + 1, b.names.len - 1) else 0);
        }
        // Up from the first one selects the listed folder itself.
        if (key.matches('k', .{}) or key.matches(Key.up, .{}))
            return app.highlightFolder(if (b.highlighted) |i| if (i > 0) i - 1 else null else null);
        if (key.matches(Key.page_down, .{})) {
            if (b.names.len == 0) return;
            return app.highlightFolder(@min((b.highlighted orelse 0) + b.height, b.names.len - 1));
        }
        if (key.matches(Key.page_up, .{})) {
            if (b.names.len == 0) return;
            return app.highlightFolder((b.highlighted orelse 0) -| b.height);
        }
        if (key.matches('l', .{}) or key.matches(Key.right, .{})) return app.enterFolder();
        if (key.matches('h', .{}) or key.matches(Key.left, .{})) return app.act(.folder_up);
        if (key.matches('.', .{})) {
            try b.toggleHidden(app.ctx);
            return app.folderChanged();
        }
    }

    fn highlightFolder(app: *App, i: ?usize) !void {
        app.browser.highlight(i);
        try app.folderChanged();
    }

    fn enterFolder(app: *App) !void {
        if (app.browser.highlighted == null) return;
        try app.browser.show(app.ctx, try app.browser.chosen(app.frame.allocator()), null);
        try app.folderChanged();
    }

    /// Puts the folder chosen in the browser in the text.
    fn folderChanged(app: *App) !void {
        app.folder.clearRetainingCapacity();
        try app.folder.insertSliceAtCursor(try app.browser.chosen(app.frame.allocator()));
    }

    fn clickFolder(app: *App, i: usize) !void {
        if (i >= app.browser.names.len) return;
        const now = app.ctx.nowMs();
        const double = app.last_folder_click == i and now - app.last_folder_click_ms < double_click_ms;
        // A third click must not count as another double click.
        app.last_folder_click = if (double) null else i;
        app.last_folder_click_ms = now;
        app.message.clearRetainingCapacity();
        app.browsing = true;
        try app.highlightFolder(i);
        if (double) try app.enterFolder();
    }

    fn searchChanged(app: *App) !void {
        app.scroll = 0;
        try app.filter();
        app.refreshPreview();
    }

    /// Folds are ignored while a search is active, so that every match is visible.
    fn isFolded(app: *App, group: []const u8) bool {
        return app.search.buf.realLength() == 0 and app.collapsed.contains(group);
    }

    /// From an agent to its group header; on a header, fold it.
    fn goLeft(app: *App) !void {
        if (app.rows.len == 0) return;
        switch (app.rows[app.selected]) {
            .agent => {
                var i = app.selected;
                while (i > 0 and app.rows[i] == .agent) i -= 1;
                try app.select(i);
            },
            .group => |g| if (app.search.buf.realLength() == 0 and !app.isFolded(app.groups[g].name)) try app.toggleGroup(),
        }
    }

    /// On a header, unfold it or go to its first agent; on an agent, open it.
    fn goRight(app: *App) !void {
        if (app.rows.len == 0) return;
        switch (app.rows[app.selected]) {
            .agent => try app.act(.open),
            .group => |g| if (app.isFolded(app.groups[g].name)) try app.toggleGroup() else try app.select(app.selected + 1),
        }
    }

    fn onMouse(app: *App, m: vaxis.Mouse) !void {
        if (m.col < 0 or m.row < 0) return;
        const x: u16 = @intCast(m.col);
        const y: u16 = @intCast(m.row);
        switch (m.button) {
            .wheel_up, .wheel_down => {
                const up = m.button == .wheel_up;
                if (app.dialog == .new) {
                    const b = &app.browser;
                    b.scroll = if (up) b.scroll -| 3 else @min(b.scroll + 3, b.names.len -| b.height);
                    return;
                }
                if (app.dialog != .none) return;
                if (x >= app.split) {
                    app.preview_back = if (up) app.preview_back + 3 else app.preview_back -| 3;
                    app.refreshPreview();
                } else if (up) {
                    app.scroll -|= 3;
                } else {
                    app.scroll = @min(app.scroll + 3, app.rows.len -| app.list_height);
                }
            },
            .left => {
                // Later hits are drawn on top.
                var i = app.hits.items.len;
                while (i > 0) {
                    i -= 1;
                    const h = app.hits.items[i];
                    if (x < h.x or y < h.y or x >= h.x + h.w or y >= h.y + h.h) continue;
                    switch (h.target) {
                        .action => |a| return app.act(a),
                        .row => |r| return app.clickRow(r),
                        .folder => |f| return app.clickFolder(f),
                    }
                }
            },
            else => {},
        }
    }

    fn clickRow(app: *App, row: usize) !void {
        if (row >= app.rows.len) return;
        const now = app.ctx.nowMs();
        const double = row == app.last_click_row and now - app.last_click_ms < double_click_ms;
        app.last_click_row = row;
        app.searching = false;
        app.last_click_ms = now;
        app.message.clearRetainingCapacity();
        try app.select(row);
        switch (app.rows[row]) {
            .group => try app.toggleGroup(),
            .agent => if (double) try app.act(.open),
        }
    }

    fn toggleGroup(app: *App) !void {
        const gpa = app.ctx.gpa;
        if (app.rows.len == 0) return;
        const name = switch (app.rows[app.selected]) {
            .group => |g| app.groups[g].name,
            .agent => |i| if (app.agents[i].group.len > 0) app.agents[i].group else "ungrouped",
        };
        if (app.collapsed.fetchRemove(name)) |kv| {
            gpa.free(kv.key);
        } else try app.collapsed.put(gpa, try gpa.dupe(u8, name), {});
        app.selected_key.clearRetainingCapacity();
        try app.selected_key.appendSlice(gpa, name);
        try app.filter();
        app.refreshPreview();
    }

    // ---- actions ----

    fn act(app: *App, action: Action) !void {
        app.perform(action) catch |e| {
            app.dialog = .none;
            app.say("That did not work: {t}", .{e});
        };
    }

    fn perform(app: *App, action: Action) !void {
        const dialog = app.dialog;
        switch (action) {
            .quit => app.next = .quit,
            .search => app.searching = true,
            .cancel => app.dialog = .none,
            .open => {
                const a = app.current() orelse return app.toggleGroup();
                if (try a.target(app.data.allocator())) |target| return app.enter(target, a.tmux);
                if (try background.exists(app.ctx, app.data.allocator(), a.job)) return app.start(.{ .attached = a });
                if (a.status != .ended) {
                    app.dialog = .fork;
                    return;
                }
                try app.start(.{ .resumed = a });
            },
            .new => {
                const arena = app.data.allocator();
                const path = if (app.near()) |a| a.cwd else try std.process.currentPathAlloc(app.ctx.io, arena);
                try app.browser.show(app.ctx, path, null);
                try app.folderChanged();
                app.browsing = false;
                app.last_folder_click = null;
                app.dialog = .new;
            },
            .folder_text => app.browsing = false,
            .folder_up => {
                app.browsing = true;
                app.last_folder_click = null;
                try app.browser.up(app.ctx);
                try app.folderChanged();
            },
            .regroup => {
                if (app.rows.len == 0) return;
                const name = if (app.current()) |a| a.group else app.currentGroup().?.name;
                app.name.clearRetainingCapacity();
                try app.name.insertSliceAtCursor(name);
                app.dialog = .regroup;
            },
            .stop => {
                const a = app.current() orelse return app.say("Select an agent first.", .{});
                if (a.status == .ended) {
                    app.dialog = .remove;
                } else if (try app.interrupts(a)) {
                    app.dialog = .stop;
                } else try app.stop(a);
            },
            .stop_idle => try app.stopIdle(),
            .confirm => {
                app.dialog = .none;
                switch (dialog) {
                    .none => {},
                    .fork => try app.start(.{ .forked = app.current() orelse return }),
                    .remove => {
                        try app.db.remove((app.current() orelse return).id);
                        try app.reload();
                    },
                    .stop => try app.stop(app.current() orelse return),
                    .regroup => try app.regroup(),
                    .new => {
                        const arena = app.data.allocator();
                        const typed = try app.folder.toOwnedContents(arena);
                        const path = try folders.resolve(app.ctx, arena, typed);
                        const problem = if (typed.len == 0)
                            "Type or select a folder first."
                        else if (!folders.isFolder(app.ctx, path))
                            try std.fmt.allocPrint(arena, "There is no folder {s}", .{path})
                        else if (std.Io.Dir.cwd().access(app.ctx.io, path, .{ .execute = true })) |_|
                            return app.start(.{ .blank = path })
                        else |_|
                            try std.fmt.allocPrint(arena, "You are not allowed to use {s}", .{path});
                        app.say("{s}", .{problem});
                        app.dialog = .new;
                    },
                }
            },
        }
    }

    fn regroup(app: *App) !void {
        const arena = app.data.allocator();
        const name = try util.clean(arena, try app.name.toOwnedContents(arena), 40);
        if (name.len == 0) return;
        if (app.current()) |a| {
            try app.db.setGroup(a.id, name, true);
        } else if (app.currentGroup()) |g| {
            for (g.members.items) |i| try app.db.setGroup(app.agents[i].id, name, true);
            app.selected_key.clearRetainingCapacity();
            try app.selected_key.appendSlice(app.ctx.gpa, name);
        }
        try app.reload();
    }

    /// Whether stopping the agent may interrupt work.
    fn interrupts(app: *App, a: Agent) !bool {
        const arena = app.data.allocator();
        // The list can be a second old.
        const latest = try app.db.get(arena, a.id) orelse return true;
        if (latest.status != .idle or latest.tasks > 0) return true;
        return util.runsCommand(app.ctx, arena, latest.pid, latest.pid_start);
    }

    fn stop(app: *App, a: Agent) !void {
        if (!try app.end(a)) return app.say("Claude Code could not stop this agent.", .{});
        app.say("Stopped. Open it again to resume the conversation.", .{});
        try app.reload();
    }

    /// Stops every agent whose work is not interrupted by it, also those that are not
    /// visible because of the search or a folded group.
    fn stopIdle(app: *App) !void {
        var stopped: usize = 0;
        var failed: usize = 0;
        for (app.agents) |a| {
            if (a.status == .ended or try app.interrupts(a)) continue;
            // One that cannot be stopped does not keep the others running.
            if (app.end(a) catch false) stopped += 1 else failed += 1;
        }
        if (failed > 0) {
            app.say("Stopped idle agents: {d}. Could not stop: {d}.", .{ stopped, failed });
        } else if (stopped > 0) {
            app.say("Stopped idle agents: {d}. Open one again to resume its conversation.", .{stopped});
        } else app.say("There are no idle agents to stop.", .{});
        try app.reload();
    }

    /// Returns false if Claude Code could not stop an agent in the background.
    fn end(app: *App, a: Agent) !bool {
        // Closing the tmux session only closes the view of an agent in the background.
        if (a.job.len > 0 and util.alive(app.ctx, app.data.allocator(), a.pid, a.pid_start)) {
            if (!try background.stop(app.ctx, app.data.allocator(), a.job)) return false;
        }
        if (a.tmux.len > 0) {
            const session = try std.fmt.allocPrint(app.data.allocator(), "={s}", .{a.tmux});
            _ = try tmux.run(app.ctx, app.data.allocator(), &.{ "kill-session", "-t", session });
        } else if (util.alive(app.ctx, app.data.allocator(), a.pid, a.pid_start)) {
            try std.posix.kill(@intCast(a.pid), .TERM);
        }
        try app.db.setStatus(a.id, .ended, app.ctx.now());
        return true;
    }

    const Start = union(enum) { blank: []const u8, resumed: Agent, forked: Agent, attached: Agent };

    /// The selected agent, or the first one of the selected group.
    fn near(app: *App) ?Agent {
        return app.current() orelse if (app.currentGroup()) |g| app.agents[g.members.items[0]] else null;
    }

    /// Starts Claude in a new tmux session and opens it.
    fn start(app: *App, how: Start) !void {
        const ctx = app.ctx;
        const arena = app.data.allocator();
        const now = ctx.now();
        const fresh = try util.uuid(ctx.io, arena);

        const id = switch (how) {
            .resumed, .attached => |a| a.id,
            else => fresh,
        };
        const cwd = switch (how) {
            .blank => |path| path,
            .resumed, .forked, .attached => |a| a.cwd,
        };
        std.Io.Dir.cwd().access(ctx.io, cwd, .{}) catch
            return app.say("The folder {s} no longer exists.", .{cwd});

        const claude = try claude_program.find(ctx, arena) orelse return app.say("`claude` was not found on your PATH.", .{});
        const argv: []const []const u8 = switch (how) {
            .blank => &.{ claude, "--session-id", id },
            .resumed => &.{ claude, "--resume", id },
            .forked => |a| &.{ claude, "--resume", a.id, "--fork-session", "--session-id", id },
            .attached => |a| &.{ claude, "attach", a.job },
        };
        const session = try tmux.newName(ctx, arena);

        try app.db.ensure(id, cwd, now);
        switch (how) {
            .blank => if (app.near()) |a| if (a.group.len > 0) try app.db.setGroup(id, a.group, true),
            .resumed, .attached => {},
            .forked => |a| {
                try app.db.exec("UPDATE agents SET title=?2, summary=?3, prompt=?4 WHERE id=?1", .{ id, a.title, a.summary, a.prompt });
                try app.db.setGroup(id, a.group, false);
            },
        }
        // An agent that runs in the background only gets a view. Its process and status stay the same.
        const running = how == .attached and how.attached.status != .ended;
        if (running)
            try app.db.exec("UPDATE agents SET tmux=?2, pane='' WHERE id=?1", .{ id, session })
        else
            try app.db.exec("UPDATE agents SET tmux=?2, pane='', pid=0, status='starting', updated=?3 WHERE id=?1", .{ id, session, now });

        const r = try tmux.create(ctx, arena, session, cwd, argv, null);
        if (!r.ok) {
            if (how == .blank or how == .forked) try app.db.remove(id);
            return app.say("tmux: {s}", .{r.err});
        }
        app.selected_key.clearRetainingCapacity();
        try app.selected_key.appendSlice(ctx.gpa, id);
        try app.enter(try std.fmt.allocPrint(arena, "={s}:", .{session}), session);
    }

    /// Shows an agent: attaches to it, or switches to it if aim runs in tmux.
    /// `session` is empty when aim did not create the session.
    fn enter(app: *App, target: []const u8, session: []const u8) !void {
        const ctx = app.ctx;
        const arena = app.data.allocator();
        const inside = ctx.env.get("TMUX") != null;
        if (session.len > 0) {
            if (try app.db.get(arena, app.selected_key.items)) |a|
                try tmux.setTitle(ctx, arena, session, a.displayTitle(), a.status == .working)
            else
                try tmux.setTitle(ctx, arena, session, "New agent", false);
            // Tells the Back button where to go.
            const name = try std.fmt.allocPrint(arena, "={s}:", .{session});
            if (inside) {
                const here = try tmux.run(ctx, arena, &.{ "display-message", "-p", "#{session_name}" });
                _ = try tmux.run(ctx, arena, &.{ "set-option", "-t", name, "@aim_return", std.mem.trim(u8, here.out, "\n") });
            } else _ = try tmux.run(ctx, arena, &.{ "set-option", "-u", "-t", name, "@aim_return" });
        }
        if (!inside) {
            app.next = .{ .attach = try ctx.gpa.dupe(u8, target) };
            return;
        }
        const r = try tmux.run(ctx, arena, &.{ "switch-client", "-t", target });
        if (!r.ok) app.say("tmux: {s}", .{r.err});
        try app.reload();
    }

    // ---- drawing ----

    fn hit(app: *App, win: vaxis.Window, target: @FieldType(Hit, "target")) !void {
        try app.hits.append(app.ctx.gpa, .{
            .x = @intCast(@max(win.x_off, 0)),
            .y = @intCast(@max(win.y_off, 0)),
            .w = win.width,
            .h = win.height,
            .target = target,
        });
    }

    fn text(win: vaxis.Window, row: u16, col: u16, s: []const u8, style: vaxis.Style) u16 {
        if (row >= win.height) return col;
        return win.print(&.{.{ .text = s, .style = style }}, .{ .row_offset = row, .col_offset = col, .wrap = .none }).col;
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
        const edge: vaxis.Style = if (app.searching) .{ .fg = accent } else dim;
        const search = win.child(.{ .width = win.width, .height = 3, .border = .{ .where = .all, .style = edge } });
        _ = text(win, 0, 2, " Search (s) ", .{ .fg = accent, .bold = true });
        app.search.draw(search);
        if (!app.searching) win.hideCursor();
        try app.hit(win.child(.{ .width = win.width, .height = 3 }), .{ .action = .search });

        const body = win.height - 5;
        app.split = std.math.clamp(win.width * 2 / 5, 30, 70);
        const list = win.child(.{ .y_off = 3, .width = app.split, .height = body, .border = .{ .where = .all, .style = dim } });
        try app.drawList(list);
        const side = win.child(.{ .x_off = app.split, .y_off = 3, .height = body, .border = .{ .where = .all, .style = dim } });
        try app.drawDetails(side);

        try app.drawButtons(win.child(.{ .y_off = win.height - 2, .height = 1 }));
        const hint = if (app.dialog == .new)
            if (app.browsing)
                "^j/^k change section   j/k select   l open   h go up   . hidden folders   Enter start"
            else
                "^j/^k change section   type a path   Enter start   Esc cancel"
        else if (app.searching)
            "type to filter   Enter keep matches   Esc clear   ↑↓ select"
        else
            "j/k move   h/l fold, unfold or open   g/G top, bottom   ^d/^u half page   Esc clear search";
        if (app.message.items.len > 0) {
            _ = text(win, win.height - 1, 1, app.message.items, .{ .fg = .{ .index = 3 } });
        } else _ = text(win, win.height - 1, 1, hint, dim);

        if (app.dialog != .none) try app.drawDialog(win);
    }

    fn drawList(app: *App, win: vaxis.Window) !void {
        const arena = app.frame.allocator();
        app.list_height = @max(win.height, 1);
        app.scroll = @min(app.scroll, app.rows.len -| app.list_height);
        if (app.rows.len == 0) {
            const empty = if (app.agents.len == 0) "No agents yet. Press n to start one." else "No agents match your search.";
            _ = win.print(&.{.{ .text = empty, .style = dim }}, .{ .wrap = .word });
            return;
        }
        const now = app.ctx.now();
        var y: u16 = 0;
        while (y < win.height and app.scroll + y < app.rows.len) : (y += 1) {
            const i = app.scroll + y;
            const line = win.child(.{ .y_off = y, .height = 1 });
            try app.hit(line, .{ .row = i });
            const on = i == app.selected;
            if (on) line.fill(.{ .style = .{ .reverse = true } });
            switch (app.rows[i]) {
                .group => |gi| {
                    const g = app.groups[gi];
                    const folded = app.isFolded(g.name);
                    const col = text(line, 0, 0, if (folded) "▸ " else "▾ ", .{ .fg = accent, .reverse = on });
                    const after = text(line, 0, col, g.name, .{ .fg = accent, .bold = true, .reverse = on });
                    const count = if (g.waiting > 0)
                        try std.fmt.allocPrint(arena, "  {d}/{d} running, {d} waiting", .{ g.live, g.members.items.len, g.waiting })
                    else
                        try std.fmt.allocPrint(arena, "  {d}/{d} running", .{ g.live, g.members.items.len });
                    _ = text(line, 0, after, count, .{ .dim = !on, .reverse = on });
                },
                .agent => |ai| {
                    const a = app.agents[ai];
                    var icon = statusStyle(a.status);
                    icon.reverse = on;
                    const col = text(line, 0, 2, statusIcon(a.status), icon);
                    const age = try ageText(arena, now - a.updated);
                    const age_col = line.width -| @as(u16, @intCast(age.len)) -| 1;
                    const title = line.child(.{ .x_off = col + 1, .width = age_col -| (col + 2) });
                    _ = text(title, 0, 0, a.displayTitle(), .{ .dim = a.status == .ended and !on, .reverse = on });
                    _ = text(line, 0, age_col, age, .{ .dim = !on, .reverse = on });
                },
            }
        }
    }

    fn statusIcon(s: db_mod.Status) []const u8 {
        return switch (s) {
            .starting, .working => "●",
            .needs_input => "◆",
            .idle => "○",
            .ended => "·",
        };
    }

    fn statusStyle(s: db_mod.Status) vaxis.Style {
        return switch (s) {
            .starting, .working => .{ .fg = .{ .index = 2 } },
            .needs_input => .{ .fg = .{ .index = 3 }, .bold = true },
            .idle => .{ .fg = .{ .index = 4 } },
            .ended => dim,
        };
    }

    fn ageText(arena: std.mem.Allocator, secs: i64) ![]const u8 {
        if (secs < 60) return "now";
        if (secs < 3600) return std.fmt.allocPrint(arena, "{d}m", .{@divTrunc(secs, 60)});
        if (secs < 86400) return std.fmt.allocPrint(arena, "{d}h", .{@divTrunc(secs, 3600)});
        return std.fmt.allocPrint(arena, "{d}d", .{@divTrunc(secs, 86400)});
    }

    fn drawDetails(app: *App, win: vaxis.Window) !void {
        const a = app.current() orelse {
            const g = app.currentGroup() orelse return;
            _ = text(win, 0, 1, g.name, .{ .bold = true, .fg = accent });
            _ = text(win, 1, 1, "Select an agent to see it, or start a new one in this group.", dim);
            return;
        };
        var row: u16 = 0;
        _ = text(win, row, 1, a.displayTitle(), .{ .bold = true });
        row += 1;
        const col = text(win, row, 1, a.status.label(), statusStyle(a.status));
        _ = text(win, row, text(win, row, col, "  ", .{}), a.cwd, dim);
        row += 1;
        const about = if (a.summary.len > 0) a.summary else a.prompt;
        if (about.len > 0) {
            const area = win.child(.{ .x_off = 1, .y_off = row, .width = win.width -| 2, .height = 3 });
            const r = area.print(&.{.{ .text = about }}, .{ .wrap = .word });
            row += @min(r.row + 1, 3);
        }
        var x: u16 = 0;
        while (x < win.width) : (x += 1) win.writeCell(x, row, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = dim });
        row += 1;
        const view = win.child(.{ .y_off = row });
        if (app.preview_text.len > 0) {
            // Show the bottom of the pane, where the agent is working, unless scrolled back.
            const trimmed = std.mem.trimEnd(u8, app.preview_text, "\n ");
            const lines = std.mem.count(u8, trimmed, "\n") + 1;
            var skip = if (app.preview_back == 0) lines -| view.height else 0;
            var rest = trimmed;
            while (skip > 0) : (skip -= 1) rest = rest[(std.mem.indexOfScalar(u8, rest, '\n') orelse break) + 1 ..];
            ansi.draw(view, rest);
            return;
        }
        const why = if (a.status == .ended)
            "This agent has ended. Open it to resume the conversation."
        else if (a.job.len > 0)
            "This agent runs in the background, so there is no preview yet. Open it to show it."
        else
            "This agent runs outside tmux, so there is no preview. Open it to continue in a copy.";
        _ = view.print(&.{.{ .text = why, .style = dim }}, .{ .wrap = .word });
    }

    fn button(app: *App, win: vaxis.Window, x: u16, y: u16, label: []const u8, action: Action, main: bool) !u16 {
        const w = win.gwidth(label) + 2;
        const b = win.child(.{ .x_off = x, .y_off = y, .width = w, .height = 1 });
        const style: vaxis.Style = .{ .reverse = true, .bold = main, .fg = if (main) accent else .default };
        b.fill(.{ .style = style });
        _ = text(b, 0, 1, label, style);
        try app.hit(b, .{ .action = action });
        return x + w + 1;
    }

    fn drawButtons(app: *App, win: vaxis.Window) !void {
        const ended = if (app.current()) |a| a.status == .ended else false;
        var x: u16 = 1;
        x = try app.button(win, x, 0, "Open (l)", .open, true);
        x = try app.button(win, x, 0, "New (n)", .new, false);
        x = try app.button(win, x, 0, "Regroup (r)", .regroup, false);
        x = try app.button(win, x, 0, if (ended) "Remove (x)" else "Stop (x)", .stop, false);
        _ = try app.button(win, x, 0, "Quit (q)", .quit, false);
    }

    fn drawDialog(app: *App, win: vaxis.Window) !void {
        // Only the dialog's buttons can be clicked while it is open.
        app.hits.clearRetainingCapacity();
        if (app.dialog == .new) return app.drawFolderDialog(win);
        const question, const yes = switch (app.dialog) {
            .none, .new => return,
            .stop => .{ "Stop this agent? Work in progress is interrupted. You can resume the conversation later.", "Stop" },
            .remove => .{ "Remove this agent from the list? The conversation itself is not deleted.", "Remove" },
            .fork => .{ "This agent is still running in another terminal, which cannot be moved into tmux. Continue in a copy of the conversation? The original keeps running.", "Open a copy" },
            .regroup => .{ if (app.current() != null) "Move this agent to group:" else "Rename this group to:", "Save" },
        };
        const w: u16 = @min(60, win.width - 4);
        const h: u16 = 9;
        const outer = win.child(.{ .x_off = (win.width - w) / 2, .y_off = (win.height - h) / 2, .width = w, .height = h });
        outer.clear();
        const box = outer.child(.{ .border = .{ .where = .all, .style = .{ .fg = accent } } });
        const inner = box.child(.{ .x_off = 1, .y_off = 1, .width = box.width - 2 });
        _ = inner.print(&.{.{ .text = question }}, .{ .wrap = .word });
        win.hideCursor();
        if (app.dialog == .regroup) app.name.draw(inner.child(.{ .y_off = 2, .height = 1 }));
        const x = try app.button(inner, 0, 5, yes, .confirm, true);
        _ = try app.button(inner, x, 5, "Cancel", .cancel, false);
    }

    fn drawFolderDialog(app: *App, win: vaxis.Window) !void {
        const b = &app.browser;
        const w: u16 = @min(76, win.width - 4);
        const h: u16 = @min(22, win.height - 1);
        const outer = win.child(.{ .x_off = (win.width - w) / 2, .y_off = (win.height - h) / 2, .width = w, .height = h });
        outer.clear();
        const inner = outer.child(.{ .border = .{ .where = .all, .style = .{ .fg = accent } } });
        _ = text(outer, 0, 2, " Start a new agent ", .{ .fg = accent, .bold = true });

        // The part that gets the keys has a bright border.
        const on: vaxis.Style = .{ .fg = accent, .bold = true };
        const path_area = inner.child(.{ .height = 3 });
        const field = path_area.child(.{ .border = .{ .where = .all, .style = if (app.browsing) dim else on } });
        _ = text(path_area, 0, 2, " Path ", if (app.browsing) dim else on);
        app.folder.draw(field);
        if (app.browsing) win.hideCursor();
        try app.hit(path_area, .{ .action = .folder_text });

        const browser_area = inner.child(.{ .y_off = 3, .height = inner.height - 4 });
        const pane = browser_area.child(.{ .border = .{ .where = .all, .style = if (app.browsing) on else dim } });
        _ = text(browser_area, 0, 2, " Folders ", if (app.browsing) on else dim);

        const parent = pane.child(.{ .height = 1 });
        _ = text(parent, 0, text(parent, 0, 0, "↑ ..  " ++ open_folder_icon, .{ .fg = accent }), b.path, dim);
        try app.hit(parent, .{ .action = .folder_up });

        const list = pane.child(.{ .y_off = 1 });
        b.height = @max(list.height, 1);
        b.scroll = @min(b.scroll, b.names.len -| b.height);
        if (b.names.len == 0) {
            const why = if (b.problem.len > 0) b.problem else "No folders in here.";
            _ = text(list, 0, 2, why, dim);
        }
        var y: u16 = 0;
        while (y < list.height and b.scroll + y < b.names.len) : (y += 1) {
            const i = b.scroll + y;
            const line = list.child(.{ .y_off = y, .height = 1 });
            const style: vaxis.Style = .{ .reverse = b.highlighted == i, .dim = !app.browsing and b.highlighted != i };
            line.fill(.{ .style = style });
            var icon_style = style;
            icon_style.fg = accent;
            const after = text(line, 0, 2, if (b.highlighted == i) open_folder_icon else folder_icon, icon_style);
            _ = text(line, 0, text(line, 0, after, b.names[i], style), "/", style);
            try app.hit(line, .{ .folder = i });
        }

        const x = try app.button(inner, 0, inner.height - 1, "Start", .confirm, true);
        _ = try app.button(inner, x, inner.height - 1, "Cancel", .cancel, false);
    }
};

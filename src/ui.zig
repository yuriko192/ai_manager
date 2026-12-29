const std = @import("std");
const vaxis = @import("vaxis");
const ansi = @import("ansi.zig");
const conversation = @import("conversation.zig");
const db_mod = @import("db.zig");
const folders = @import("folders.zig");
const history = @import("history.zig");
const Regex = @import("regex.zig").Regex;
const lifecycle = @import("lifecycle.zig");
const look = @import("look.zig");
const open = @import("open.zig");
const camera = @import("platform.zig").camera;
const program = @import("program.zig");
const settings = @import("settings.zig");
const tmux = @import("tmux.zig");
const util = @import("util.zig");
const Agent = db_mod.Agent;
const Kind = db_mod.Kind;
const Ctx = util.Ctx;
const Db = db_mod.Db;
const Key = vaxis.Key;
const TextInput = vaxis.widgets.TextInput;

const Event = union(enum) {
    key_press: Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    tick,
    scanned: Scanned,
};
const Loop = vaxis.Loop(Event);

const Scanned = struct {
    /// Tells the result of a canceled scan from that of the current one.
    number: usize,
    text: anyerror![]const u8,
};

const Action = enum { search, open, history, new, regroup, copy_id, scan, stop, stop_idle, quit, confirm, cancel, folder_text, folder_up };

/// What a mouse press on a part of the screen does.
const Hit = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    target: union(enum) { action: Action, list: List, row: usize, folder: usize, kind: Kind },
};

/// The lists of agents, in the order in which `[` and `]` go through them.
const List = enum {
    all,
    active,
    /// Those that have ended.
    inactive,
};

const Row = union(enum) { group: usize, agent: usize };

const Group = struct { name: []const u8, members: std.ArrayList(usize), live: usize, waiting: usize };

const Dialog = enum { none, stop, remove, fork, regroup, new, scan };

/// Why the screen was closed.
const Next = union(enum) {
    quit,
    attach: []const u8,
    /// Show the commits of the project in this folder.
    history: []const u8,
};

const accent = look.accent;
const selected_style = look.selected;
const dim = look.dim;
const text = look.text;
const statusIcon = look.statusIcon;
const statusStyle = look.statusStyle;
const ageText = look.ageText;
const double_click_ms = look.double_click_ms;
const scan_timeout_s = 30;
const resume_prefixes = [_][]const u8{ "claude --resume ", "agy --resume ", "agy --conversation ", "jcode --resume ", "omp --resume " };
/// Nerd Font icons. Ghostty has them built in; other terminals need such a font.
const folder_icon = "\u{f07b} ";

fn nextKind(k: Kind) Kind {
    return switch (k) {
        .claude => .agy,
        .agy => .jcode,
        .jcode => .omp,
        .omp => .claude,
    };
}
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

pub const Options = struct {
    pick: ?open.Pick = null,
    /// Start by scanning a QR code.
    scan: bool = false,
};

pub fn run(ctx: Ctx, db: Db, options: Options) !void {
    const pick = options.pick;
    var app: App = .{
        .ctx = ctx,
        .db = db,
        .pick = pick,
        .scan_first = options.scan,
        .data = .init(ctx.gpa),
        .frame = .init(ctx.gpa),
        .preview = .init(ctx.gpa),
        .search = .init(ctx.gpa),
        .name = .init(ctx.gpa),
        .folder = .init(ctx.gpa),
        .browser = .init(ctx.gpa),
        .find = .init(ctx.gpa),
    };
    defer app.deinit();
    if (!settings.anyInstalled(ctx)) app.say("Hooks are not installed, so agents cannot report. Run: aim hooks install", .{});
    // Start at the agent below the popup.
    if (pick) |p| for (try load(ctx, db, app.data.allocator())) |a| {
        if (std.mem.eql(u8, a.tmux, p.session)) try app.selected_key.appendSlice(ctx.gpa, a.id);
    };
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
                if (!try open.attach(ctx, target)) app.say("tmux could not open this agent.", .{});
            },
            .history => |folder| {
                defer ctx.gpa.free(folder);
                switch (try history.show(ctx, db, folder, pick)) {
                    .closed => {},
                    .opened => return,
                    .failed => |why| app.say("{s}", .{why}),
                }
            },
        }
    }
}

const App = struct {
    ctx: Ctx,
    db: Db,
    pick: ?open.Pick,

    /// Holds agents and rows until the next reload.
    data: std.heap.ArenaAllocator,
    /// Holds text drawn in the current frame.
    frame: std.heap.ArenaAllocator,
    preview: std.heap.ArenaAllocator,

    agents: []Agent = &.{},
    groups: []Group = &.{},
    rows: []Row = &.{},
    list: List = .active,
    /// How many agents are active and inactive. While searching, only the matches.
    active_count: usize = 0,
    inactive_count: usize = 0,
    preview_text: []const u8 = "",
    preview_back: usize = 0,

    search: TextInput,
    name: TextInput,
    /// The folder for a new agent. The browser and the text follow each other.
    folder: TextInput,
    new_kind: Kind = .claude,
    browser: folders.Browser,
    /// True while keys go to the browser and not to the text.
    browsing: bool = false,
    /// The pattern being typed to find a folder in the browser.
    find: TextInput,
    /// True while typed keys go to `find`.
    finding: bool = false,
    /// What was highlighted and the scroll position before typing, for when the search is canceled.
    find_from: ?usize = null,
    find_scroll: usize = 0,
    /// The last pattern that was confirmed.
    found: std.ArrayList(u8) = .empty,
    /// The pattern that is typed, or else the last confirmed one. Null if there is none or it is not valid.
    pattern: ?Regex = null,
    collapsed: std.StringHashMapUnmanaged(void) = .empty,

    selected: usize = 0,
    /// Agent id or group name of the selected row, to keep it selected after a reload.
    selected_key: std.ArrayList(u8) = .empty,
    scroll: usize = 0,
    list_height: usize = 1,
    split: u16 = 0,

    dialog: Dialog = .none,
    /// True while the search box is visible. It stays visible as long as it has text, so that
    /// a shortened list is never a surprise.
    search_open: bool = false,
    /// True while typed keys go to the search box.
    searching: bool = false,
    message: std.ArrayList(u8) = .empty,
    /// Text for the terminal's clipboard, sent before the next frame.
    copied: std.ArrayList(u8) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    last_click_ms: i64 = 0,
    last_click_row: usize = std.math.maxInt(usize),
    last_folder_click_ms: i64 = 0,
    last_folder_click: ?usize = null,
    next: ?Next = null,

    /// Only set while the screen is open.
    loop: ?*Loop = null,
    scan_first: bool,
    scan: ?std.Io.Future(void) = null,
    scan_number: usize = 0,
    scan_buf: [1024]u8 = undefined,

    fn deinit(app: *App) void {
        const gpa = app.ctx.gpa;
        app.data.deinit();
        app.frame.deinit();
        app.preview.deinit();
        app.search.deinit();
        app.name.deinit();
        app.folder.deinit();
        app.browser.deinit();
        app.find.deinit();
        app.found.deinit(gpa);
        if (app.pattern) |re| re.deinit();
        var it = app.collapsed.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        app.collapsed.deinit(gpa);
        app.selected_key.deinit(gpa);
        app.message.deinit(gpa);
        app.copied.deinit(gpa);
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
        app.loop = &loop;
        defer app.loop = null;
        defer app.stopScan();

        app.next = null;
        try app.reload();
        // An agent that was just started or resumed can be anywhere in the list.
        try app.select(app.selected);
        if (app.scan_first) {
            app.scan_first = false;
            try app.act(.scan);
        }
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
                    .scanned => |s| {
                        if (s.number == app.scan_number and app.dialog == .scan) try app.onScanned(s.text);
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
            if (app.copied.items.len > 0) {
                try vx.copyToSystemClipboard(writer, null, .{ .text = app.copied.items });
                app.copied.clearRetainingCapacity();
            }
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

    /// Builds the visible rows from the chosen list, the search text and collapsed groups.
    fn filter(app: *App) !void {
        const arena = app.data.allocator();
        const query = try app.search.toOwnedContents(arena);
        var groups: std.ArrayList(Group) = .empty;
        app.active_count = 0;
        app.inactive_count = 0;
        for (try order(arena, app.agents)) |i| {
            const a = app.agents[i];
            if (!matches(a, query)) continue;
            const ended = a.status == .ended;
            if (ended) app.inactive_count += 1 else app.active_count += 1;
            if (app.list == if (ended) List.active else List.inactive) continue;
            const name = groupName(a);
            const g = for (groups.items) |*g| {
                if (std.mem.eql(u8, g.name, name)) break g;
            } else blk: {
                try groups.append(arena, .{ .name = name, .members = .empty, .live = 0, .waiting = 0 });
                break :blk &groups.items[groups.items.len - 1];
            };
            try g.members.append(arena, i);
            if (!ended) g.live += 1;
            if (a.status == .needs_input) g.waiting += 1;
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

    /// The order in which to show the agents, as indexes. Groups follow the order of their first agent.
    /// Active agents come first and keep their order, so that rows do not jump while they work.
    /// Those that have ended follow, the last active one first.
    fn order(arena: std.mem.Allocator, agents: []const Agent) ![]usize {
        const out = try arena.alloc(usize, agents.len);
        for (out, 0..) |*o, i| o.* = i;
        std.mem.sort(usize, out, agents, struct {
            fn lessThan(all: []const Agent, a: usize, b: usize) bool {
                const a_ended = all[a].status == .ended;
                const b_ended = all[b].status == .ended;
                if (a_ended != b_ended) return b_ended;
                return a_ended and all[a].updated > all[b].updated;
            }
        }.lessThan);
        return out;
    }

    fn groupName(a: Agent) []const u8 {
        return if (a.group.len > 0) a.group else "ungrouped";
    }

    fn matches(a: Agent, query: []const u8) bool {
        var terms = std.mem.tokenizeScalar(u8, query, ' ');
        while (terms.next()) |t| {
            const fields = [_][]const u8{ a.displayTitle(), a.group, a.summary, a.prompt, a.cwd, a.status.label(), a.kind.label() };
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

    fn showList(app: *App, list: List) !void {
        if (app.list == list) return;
        app.list = list;
        app.scroll = 0;
        // The selected agent or group stays selected if the new list has it too. Otherwise
        // start at the first agent, which is below its group.
        app.selected = 1;
        try app.filter();
        try app.select(app.selected);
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
            if (app.dialog == .new) {
                if (key.matches('y', .{ .ctrl = true })) return app.act(.confirm);
                if (app.finding) return app.onFindKey(key);
                if (key.matches('t', .{ .ctrl = true })) {
                    app.new_kind = nextKind(app.new_kind);
                    return;
                }
            }
            if (key.matches(Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) return app.act(.cancel);
            if (app.dialog == .scan) return;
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
            if (app.pick != null and !app.search_open) return app.act(.quit);
            app.searching = false;
            app.search_open = false;
            app.search.clearRetainingCapacity();
            return app.searchChanged();
        }
        if (app.searching) {
            // Keep the matches and go back to moving around in them.
            if (key.matches(Key.enter, .{})) {
                app.searching = false;
                app.search_open = app.search.buf.realLength() > 0;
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
        if (key.matches('[', .{})) return app.showList(switch (app.list) {
            .all => .inactive,
            .active => .all,
            .inactive => .active,
        });
        if (key.matches(']', .{})) return app.showList(switch (app.list) {
            .all => .active,
            .active => .inactive,
            .inactive => .all,
        });
        if (key.matches('n', .{})) return app.act(.new);
        if (key.matches('r', .{})) return app.act(.regroup);
        if (key.matches('H', .{})) return app.act(.history);
        if (key.matches('y', .{})) return app.act(.copy_id);
        if (key.matches('c', .{})) return app.act(.scan);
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
        if (key.matches('/', .{})) {
            app.find.clearRetainingCapacity();
            app.finding = true;
            app.find_from = b.highlighted;
            app.find_scroll = b.scroll;
            return app.setPattern("");
        }
        if (key.matches('n', .{})) return app.findNext(false);
        if (key.matches('N', .{})) return app.findNext(true);
        if (key.matches('a', .{})) {
            app.new_kind = nextKind(app.new_kind);
        }
    }

    fn onFindKey(app: *App, key: Key) !void {
        app.message.clearRetainingCapacity();
        const empty = app.find.buf.realLength() == 0;
        if (key.matches(Key.escape, .{}) or key.matches('c', .{ .ctrl = true }) or
            (empty and key.matches(Key.backspace, .{}))) return app.cancelFind();
        if (key.matches(Key.enter, .{})) {
            // Without a pattern, this repeats the last one, as in Neovim.
            if (try app.confirmFind() and empty and app.pattern != null) try app.findNext(false);
            return;
        }
        try app.find.update(.{ .key_press = key });
        try app.setPattern(try app.find.toOwnedContents(app.frame.allocator()));
        const match = if (app.pattern) |re| app.browser.match(re, app.find_from, false) else null;
        app.browser.scroll = app.find_scroll;
        try app.highlightFolder(match orelse app.find_from);
    }

    fn setPattern(app: *App, pattern: []const u8) !void {
        const re = if (pattern.len > 0) try Regex.compile(app.ctx.gpa, pattern) else null;
        if (app.pattern) |old| old.deinit();
        app.pattern = re;
    }

    /// Goes back to the folder and the pattern from before typing.
    fn cancelFind(app: *App) !void {
        app.finding = false;
        try app.setPattern(app.found.items);
        app.browser.scroll = app.find_scroll;
        try app.highlightFolder(app.find_from);
    }

    /// Keeps the match and the pattern. Returns false, and cancels the search, if nothing matches.
    fn confirmFind(app: *App) !bool {
        const typed = try app.find.toOwnedContents(app.frame.allocator());
        if (typed.len == 0) {
            try app.cancelFind();
            return true;
        }
        const valid = app.pattern != null;
        if (valid and app.browser.match(app.pattern.?, app.find_from, false) != null) {
            app.finding = false;
            app.found.clearRetainingCapacity();
            try app.found.appendSlice(app.ctx.gpa, typed);
            return true;
        }
        try app.cancelFind();
        app.say("{s}: {s}", .{ if (valid) "Pattern not found" else "This pattern is not valid", typed });
        return false;
    }

    fn findNext(app: *App, back: bool) !void {
        const re = app.pattern orelse return app.say("Press / to search first.", .{});
        const i = app.browser.match(re, app.browser.highlighted, back) orelse
            return app.say("Pattern not found: {s}", .{app.found.items});
        try app.highlightFolder(i);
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
        if (app.finding) try app.cancelFind();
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
                        .list => |l| return app.showList(l),
                        .row => |r| return app.clickRow(r),
                        .folder => |f| return app.clickFolder(f),
                        .kind => |k| {
                            app.new_kind = k;
                            return;
                        },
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
            .agent => |i| groupName(app.agents[i]),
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
            .search => {
                app.search_open = true;
                app.searching = true;
            },
            .cancel => {
                app.stopScan();
                app.dialog = .none;
            },
            .scan => {
                app.stopScan();
                app.scan_number += 1;
                app.scan = try app.ctx.io.concurrent(scanQr, .{ app, app.loop.?, app.scan_number });
                app.dialog = .scan;
            },
            .open => {
                const a = app.current() orelse return app.toggleGroup();
                if (try a.target(app.data.allocator())) |target| return app.enter(target, a.tmux);
                const how = try lifecycle.opening(app.ctx, app.data.allocator(), a) orelse {
                    if (a.kind == .agy) return app.say("This Antigravity agent runs outside tmux and cannot be forked. Start it with `aim agy`.", .{});
                    if (a.kind == .jcode) return app.say("This Jcode agent runs outside tmux and cannot be forked. Start it with `aim jcode`.", .{});
                    app.dialog = .fork;
                    return;
                };
                try app.start(how);
            },
            .new => {
                const arena = app.data.allocator();
                const path = if (app.near()) |a| a.cwd else try std.process.currentPathAlloc(app.ctx.io, arena);
                try app.browser.show(app.ctx, path, null);
                try app.folderChanged();
                app.browsing = true;
                app.finding = false;
                app.found.clearRetainingCapacity();
                try app.setPattern("");
                app.last_folder_click = null;
                app.new_kind = blk: {
                    if (app.near()) |a| if ((program.find(app.ctx, arena, a.kind) catch null) != null) break :blk a.kind;
                    if ((program.find(app.ctx, arena, .claude) catch null) != null) break :blk .claude;
                    if ((program.find(app.ctx, arena, .agy) catch null) != null) break :blk .agy;
                    if ((program.find(app.ctx, arena, .jcode) catch null) != null) break :blk .jcode;
                    if ((program.find(app.ctx, arena, .omp) catch null) != null) break :blk .omp;
                    break :blk .claude;
                };
                app.dialog = .new;
            },
            .folder_text => {
                if (app.finding) try app.cancelFind();
                app.browsing = false;
            },
            .folder_up => {
                if (app.finding) try app.cancelFind();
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
            .history => {
                const a = app.near() orelse return app.say("Select an agent first.", .{});
                app.next = .{ .history = try app.ctx.gpa.dupe(u8, a.cwd) };
            },
            .copy_id => try app.copyId(),
            .stop_idle => try app.stopIdle(),
            .confirm => {
                // Without a match, the highlighted folder is not the one that the user looked for.
                if (dialog == .new and app.finding and !try app.confirmFind()) return;
                app.dialog = .none;
                switch (dialog) {
                    .none, .scan => {},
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
                            return app.start(.{ .blank = .{ .folder = path, .group = app.groupFor(path), .kind = app.new_kind } })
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
            try app.setGroup(a, name);
        } else if (app.currentGroup()) |g| {
            // Also those that this list leaves out, so that the group stays together.
            const query = try app.search.toOwnedContents(arena);
            for (app.agents) |a| {
                if (std.mem.eql(u8, groupName(a), g.name) and matches(a, query)) try app.setGroup(a, name);
            }
            app.selected_key.clearRetainingCapacity();
            try app.selected_key.appendSlice(app.ctx.gpa, name);
        }
        try app.reload();
    }

    fn setGroup(app: *App, a: Agent, name: []const u8) !void {
        try app.db.setGroup(a.id, name, true);
    }

    fn copyId(app: *App) !void {
        const a = app.current() orelse return app.say("Select an agent first.", .{});
        if (app.ctx.env.get("TMUX") != null) {
            const r = try tmux.copy(app.ctx, app.data.allocator(), a.id);
            if (!r.ok) return app.say("tmux: {s}", .{r.err});
        } else {
            app.copied.clearRetainingCapacity();
            try app.copied.appendSlice(app.ctx.gpa, a.id);
        }
        app.say("Copied the agent ID: {s}", .{a.id});
    }

    // ---- scanning ----

    fn scanQr(app: *App, loop: *Loop, number: usize) void {
        const text_or_error: anyerror![]const u8 = camera.scanQr(app.ctx.io, &app.scan_buf, scan_timeout_s);
        loop.postEvent(.{ .scanned = .{ .number = number, .text = text_or_error } }) catch {};
    }

    /// Turns the camera off. Waits until it is.
    fn stopScan(app: *App) void {
        if (app.scan) |*scan| scan.cancel(app.ctx.io);
        app.scan = null;
    }

    fn onScanned(app: *App, result: anyerror![]const u8) !void {
        app.stopScan();
        app.dialog = .none;
        const scanned = result catch |err| return switch (err) {
            error.NoQrCode => app.say("No QR code seen in {d} seconds.", .{scan_timeout_s}),
            error.CameraDenied => app.say("No access to the camera. Allow it for your terminal in System Settings > Privacy & Security > Camera.", .{}),
            error.NoCamera => app.say("No camera found.", .{}),
            error.Unsupported => app.say("aim can only scan on macOS.", .{}),
            error.QrTooLong => app.say("This QR code is not of an agent.", .{}),
            else => app.say("Scanning failed: {t}", .{err}),
        };
        const arena = app.data.allocator();
        const id = try sessionId(arena, scanned) orelse return app.say("This QR code is not of an agent.", .{});
        const a = try app.db.get(arena, id) orelse blk: {
            if (!try conversation.import(app.ctx, arena, app.db, id))
                return app.say("The agent {s} does not exist on this computer.", .{id});
            break :blk (try app.db.get(arena, id)).?;
        };

        // It may be hidden by the search, the list or a folded group.
        app.search.clearRetainingCapacity();
        app.search_open = false;
        app.searching = false;
        app.list = .all;
        if (app.collapsed.fetchRemove(groupName(a))) |kv| app.ctx.gpa.free(kv.key);
        app.selected_key.clearRetainingCapacity();
        try app.selected_key.appendSlice(app.ctx.gpa, id);
        try app.reload();
        try app.select(app.selected);
        try app.act(.open);
    }

    /// The session ID in the QR code, e.g. `claude --resume <id>` or `jcode --resume <id>`.
    fn sessionId(arena: std.mem.Allocator, code: []const u8) !?[]const u8 {
        var s = std.mem.trim(u8, code, " \t\r\n");
        for (resume_prefixes) |prefix| {
            if (std.mem.startsWith(u8, s, prefix)) {
                s = std.mem.trim(u8, s[prefix.len..], " ");
                break;
            }
        }
        if (util.sessionId(s)) |id| return try arena.dupe(u8, &id);
        if (util.jcodeSessionId(s)) return s;
        return null;
    }

    fn interrupts(app: *App, a: Agent) !bool {
        return lifecycle.interrupts(app.ctx, app.data.allocator(), app.db, a);
    }

    fn stop(app: *App, a: Agent) !void {
        if (!try lifecycle.stop(app.ctx, app.data.allocator(), app.db, a)) return app.say("{s} could not stop this agent.", .{a.kind.label()});
        app.say("Stopped. To resume the conversation, open it from the inactive agents.", .{});
        try app.reload();
    }

    /// Stops every agent whose work is not interrupted by it, also those that are not
    /// visible because of the search or a folded group.
    fn stopIdle(app: *App) !void {
        const r = try lifecycle.stopAll(app.ctx, app.data.allocator(), app.db, app.agents, false);
        if (r.failed > 0) {
            app.say("Stopped idle agents: {d}. Could not stop: {d}.", .{ r.stopped, r.failed });
        } else if (r.stopped > 0) {
            app.say("Stopped idle agents: {d}. To resume one, open it from the inactive agents.", .{r.stopped});
        } else app.say("There are no idle agents to stop.", .{});
        try app.reload();
    }

    /// The group near the selection, but only for the same folder: another folder is another project.
    fn groupFor(app: *App, folder: []const u8) []const u8 {
        const a = app.near() orelse return "";
        return if (std.mem.eql(u8, a.cwd, folder)) a.group else "";
    }

    /// The selected agent, or the first one of the selected group.
    fn near(app: *App) ?Agent {
        return app.current() orelse if (app.currentGroup()) |g| app.agents[g.members.items[0]] else null;
    }

    /// Starts Claude in a new tmux session and opens it.
    fn start(app: *App, how: lifecycle.Start) !void {
        const arena = app.data.allocator();
        const started = switch (try lifecycle.start(app.ctx, arena, app.db, how)) {
            .ok => |ok| ok,
            .failed => |why| return app.say("{s}", .{why}),
        };
        // It runs now, so the inactive list no longer has it.
        if (app.list == .inactive) app.list = .active;
        app.selected_key.clearRetainingCapacity();
        try app.selected_key.appendSlice(app.ctx.gpa, started.id);
        try app.enter(try std.fmt.allocPrint(arena, "={s}:", .{started.session}), started.session);
    }

    /// Shows the selected agent: attaches to it, or switches to it if aim runs in tmux.
    /// `session` is empty when aim did not create the session.
    fn enter(app: *App, target: []const u8, session: []const u8) !void {
        const id = app.selected_key.items;
        switch (try open.show(app.ctx, app.data.allocator(), app.db, id, target, session, app.pick)) {
            .attach => |t| {
                app.next = .{ .attach = try app.ctx.gpa.dupe(u8, t) };
                return;
            },
            .switched => if (app.pick != null) {
                app.next = .quit;
                return;
            },
            .failed => |why| app.say("tmux: {s}", .{why}),
        }
        try app.reload();
        try app.select(app.selected);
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

    fn draw(app: *App, win: vaxis.Window) !void {
        _ = app.frame.reset(.retain_capacity);
        app.hits.clearRetainingCapacity();
        win.clear();
        win.hideCursor();
        if (win.width < 50 or win.height < 12) {
            _ = text(win, 0, 0, "Make the window larger.", .{});
            return;
        }
        const top: u16 = if (app.search_open) 3 else 0;
        if (app.search_open) {
            const edge: vaxis.Style = if (app.searching) .{ .fg = accent } else dim;
            const search = win.child(.{ .width = win.width, .height = top, .border = .{ .where = .all, .style = edge } });
            _ = text(win, 0, 2, " Search (s) ", .{ .fg = accent, .bold = true });
            app.search.draw(search);
            if (!app.searching) win.hideCursor();
            try app.hit(win.child(.{ .width = win.width, .height = top }), .{ .action = .search });
        }

        const body = win.height - top - 2;
        app.split = std.math.clamp(win.width * 2 / 5, 30, 70);
        const list = win.child(.{ .y_off = top, .width = app.split, .height = body, .border = .{ .where = .all, .style = dim } });
        try app.drawList(list);
        try app.drawListNames(win.child(.{ .x_off = 2, .y_off = top, .width = app.split - 3, .height = 1 }));
        const side = win.child(.{ .x_off = app.split, .y_off = top, .height = body, .border = .{ .where = .all, .style = dim } });
        try app.drawDetails(side);

        try app.drawButtons(win.child(.{ .y_off = win.height - 2, .height = 1 }));
        const hint = if (app.dialog == .new)
            if (app.finding)
                "type a pattern   Enter keep match   Esc cancel search   ^y start"
            else if (app.browsing)
                "^j/^k change section   ^t agent   j/k select   l open   h go up   / search   n/N next, previous   . hidden folders   ^y or Enter start"
            else
                "^j/^k change section   ^t agent   type a path   ^y or Enter start   Esc cancel"
        else if (app.searching)
            "type to filter   Enter keep matches   Esc clear   ↑↓ select"
        else if (app.search_open)
            "Esc clear search   s edit search   [/] change list   j/k move   h/l fold, unfold or open"
        else
            "[/] change list   j/k move   h/l fold, unfold or open   g/G top, bottom   ^d/^u half page";
        if (app.message.items.len > 0) {
            _ = text(win, win.height - 1, 1, app.message.items, .{ .fg = .{ .index = 3 } });
        } else _ = text(win, win.height - 1, 1, hint, dim);

        if (app.dialog != .none) try app.drawDialog(win);
    }

    /// The names of the lists, in the border above the visible one.
    fn drawListNames(app: *App, win: vaxis.Window) !void {
        const arena = app.frame.allocator();
        var x: u16 = 0;
        for (std.enums.values(List)) |list| {
            const name = switch (list) {
                .active => try std.fmt.allocPrint(arena, " Active {d} ", .{app.active_count}),
                .inactive => try std.fmt.allocPrint(arena, " Inactive {d} ", .{app.inactive_count}),
                // Without a number, so that all names fit in a narrow window.
                .all => " All ",
            };
            const w = win.gwidth(name);
            if (x >= win.width) return;
            const area = win.child(.{ .x_off = x, .width = w });
            _ = text(area, 0, 0, name, if (list == app.list) .{ .fg = accent, .bold = true } else dim);
            try app.hit(area, .{ .list = list });
            x += w;
        }
    }

    fn drawList(app: *App, win: vaxis.Window) !void {
        const arena = app.frame.allocator();
        app.list_height = @max(win.height, 1);
        app.scroll = @min(app.scroll, app.rows.len -| app.list_height);
        if (app.rows.len == 0) {
            const empty = if (app.agents.len == 0)
                "No agents yet. Press n to start one."
            else if (app.search.buf.realLength() > 0)
                switch (app.list) {
                    .active => "No active agents match your search.",
                    .inactive => "No inactive agents match your search.",
                    .all => "No agents match your search.",
                }
            else if (app.list == .inactive)
                "No inactive agents."
            else
                "No active agents. Press n to start one, or ] to see the inactive ones.";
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
            if (on) line.fill(.{ .style = selected_style });
            switch (app.rows[i]) {
                .group => |gi| {
                    const g = app.groups[gi];
                    const folded = app.isFolded(g.name);
                    const col = text(line, 0, 0, if (folded) "▸ " else "▾ ", if (on) selected_style else .{ .fg = accent });
                    const after = text(line, 0, col, g.name, if (on) selected_style else .{ .fg = accent, .bold = true });
                    const n = g.members.items.len;
                    const running = switch (app.list) {
                        .active => try std.fmt.allocPrint(arena, "  {d} running", .{n}),
                        .inactive => try std.fmt.allocPrint(arena, "  {d} ended", .{n}),
                        .all => try std.fmt.allocPrint(arena, "  {d}/{d} running", .{ g.live, n }),
                    };
                    const count = if (g.waiting > 0)
                        try std.fmt.allocPrint(arena, "{s}, {d} waiting", .{ running, g.waiting })
                    else
                        running;
                    _ = text(line, 0, after, count, if (on) selected_style else dim);
                },
                .agent => |ai| {
                    const a = app.agents[ai];
                    const col = text(line, 0, 2, statusIcon(a.status), if (on) selected_style else statusStyle(a.status));
                    const age = try ageText(arena, now - a.updated);
                    const age_col = line.width -| @as(u16, @intCast(age.len)) -| 1;
                    const title = line.child(.{ .x_off = col + 1, .width = age_col -| (col + 2) });
                    _ = text(title, 0, 0, a.displayTitle(), if (on) selected_style else .{ .dim = a.status == .ended });
                    _ = text(line, 0, age_col, age, if (on) selected_style else dim);
                },
            }
        }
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
        const after_kind = text(win, row, text(win, row, col, "  ", .{}), a.kind.label(), dim);
        _ = text(win, row, text(win, row, after_kind, "  ", .{}), a.cwd, dim);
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
        else if (a.kind == .agy or a.kind == .jcode)
            "This agent runs outside tmux, so there is no preview."
        else
            "This agent runs outside tmux, so there is no preview. Open it to continue in a copy.";
        _ = view.print(&.{.{ .text = why, .style = dim }}, .{ .wrap = .word });
    }

    fn button(app: *App, win: vaxis.Window, x: u16, y: u16, label: []const u8, action: Action, main: bool) !u16 {
        const w = win.gwidth(label) + 2;
        const b = win.child(.{ .x_off = x, .y_off = y, .width = w, .height = 1 });
        const style: vaxis.Style = if (main) selected_style else .{ .fg = accent };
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
        x = try app.button(win, x, 0, if (app.currentGroup() != null) "Rename (r)" else "Regroup (r)", .regroup, false);
        x = try app.button(win, x, 0, if (ended) "Remove (x)" else "Stop (x)", .stop, false);
        x = try app.button(win, x, 0, "Search (s)", .search, false);
        x = try app.button(win, x, 0, "Scan (c)", .scan, false);
        x = try app.button(win, x, 0, "History (H)", .history, false);
        x = try app.button(win, x, 0, "Quit (q)", .quit, false);
        // Last, so that a narrow window cuts off this one and not the others.
        if (app.current() != null) _ = try app.button(win, x, 0, "Copy ID (y)", .copy_id, false);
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
            .scan => .{ "Hold the QR code of an agent up to the camera.", "" },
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
        const x = if (yes.len > 0) try app.button(inner, 0, 5, yes, .confirm, true) else 0;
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
        const agent_row = inner.child(.{ .height = 1 });
        var ax = text(agent_row, 0, 1, "Agent: ", dim);
        for ([_]Kind{ .claude, .agy, .jcode, .omp }) |k| {
            const label = try std.fmt.allocPrint(app.frame.allocator(), " {s} ", .{k.label()});
            const kw = agent_row.gwidth(label);
            const pill = agent_row.child(.{ .x_off = ax, .width = kw, .height = 1 });
            const style: vaxis.Style = if (app.new_kind == k) selected_style else dim;
            pill.fill(.{ .style = style });
            _ = text(pill, 0, 0, label, style);
            try app.hit(pill, .{ .kind = k });
            ax += kw + 1;
        }
        const path_area = inner.child(.{ .y_off = 1, .height = 3 });
        const field = path_area.child(.{ .border = .{ .where = .all, .style = if (app.browsing) dim else on } });
        _ = text(path_area, 0, 2, " Path ", if (app.browsing) dim else on);
        app.folder.draw(field);
        if (app.browsing) win.hideCursor();
        try app.hit(path_area, .{ .action = .folder_text });

        const browser_area = inner.child(.{ .y_off = 4, .height = inner.height - 5 });
        const pane = browser_area.child(.{ .border = .{ .where = .all, .style = if (app.browsing) on else dim } });
        _ = text(browser_area, 0, 2, " Folders ", if (app.browsing) on else dim);

        const parent = pane.child(.{ .height = 1 });
        _ = text(parent, 0, text(parent, 0, 0, "↑ ..  " ++ open_folder_icon, .{ .fg = accent }), b.path, dim);
        try app.hit(parent, .{ .action = .folder_up });

        const prompt_height: u16 = if (app.finding or app.pattern != null) 1 else 0;
        if (prompt_height > 0) {
            const prompt = pane.child(.{ .y_off = pane.height - 1, .height = 1 });
            const after = text(prompt, 0, 0, "/", .{ .fg = accent });
            if (app.finding) {
                app.find.draw(prompt.child(.{ .x_off = after }));
            } else _ = text(prompt, 0, after, app.found.items, dim);
        }
        const list = pane.child(.{ .y_off = 1, .height = pane.height - 1 - prompt_height });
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
            const on_line = b.highlighted == i;
            const style: vaxis.Style = if (on_line) selected_style else .{ .dim = !app.browsing };
            line.fill(.{ .style = style });
            var icon_style = style;
            icon_style.fg = accent;
            const after = text(line, 0, 2, if (on_line) open_folder_icon else folder_icon, icon_style);
            const name = b.names[i];
            var x = after;
            if (if (app.pattern) |re| re.find(name) else null) |m| {
                var match_style = style;
                match_style.ul_style = .single;
                if (!on_line) match_style.fg = .{ .index = 3 };
                x = text(line, 0, x, name[0..m.start], style);
                x = text(line, 0, x, name[m.start..m.end], match_style);
                x = text(line, 0, x, name[m.end..], style);
            } else x = text(line, 0, x, name, style);
            _ = text(line, 0, x, "/", style);
            try app.hit(line, .{ .folder = i });
        }

        const x = try app.button(inner, 0, inner.height - 1, "Start", .confirm, true);
        _ = try app.button(inner, x, inner.height - 1, "Cancel", .cancel, false);
    }
};

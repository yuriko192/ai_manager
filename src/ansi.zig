//! Draws text with ANSI colours, as printed by `tmux capture-pane -e`.
const std = @import("std");
const vaxis = @import("vaxis");

pub fn draw(win: vaxis.Window, text: []const u8) void {
    var style: vaxis.Style = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    var row: u16 = 0;
    while (lines.next()) |line| : (row += 1) {
        if (row >= win.height) return;
        drawLine(win, row, line, &style);
    }
}

fn drawLine(win: vaxis.Window, row: u16, line: []const u8, style: *vaxis.Style) void {
    var col: u16 = 0;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b) {
            i = escape(line, i + 1, style);
        } else if (line[i] < 0x20) {
            i += 1;
        } else {
            const start = i;
            while (i < line.len and line[i] >= 0x20) i += 1;
            const r = win.print(&.{.{ .text = line[start..i], .style = style.* }}, .{
                .row_offset = row,
                .col_offset = col,
                .wrap = .none,
            });
            col = r.col;
        }
    }
}

/// Handles the sequence after ESC and returns the index that follows it.
fn escape(line: []const u8, at: usize, style: *vaxis.Style) usize {
    if (at >= line.len) return at;
    switch (line[at]) {
        '[' => {
            var end = at + 1;
            while (end < line.len and (line[end] < 0x40 or line[end] > 0x7e)) end += 1;
            if (end >= line.len) return end;
            if (line[end] == 'm') sgr(line[at + 1 .. end], style);
            return end + 1;
        },
        ']' => { // OSC, such as hyperlinks: skip to BEL or ST
            var end = at + 1;
            while (end < line.len) : (end += 1) {
                if (line[end] == 0x07) return end + 1;
                if (line[end] == 0x1b) return @min(end + 2, line.len);
            }
            return end;
        },
        '(', ')' => return @min(at + 2, line.len),
        else => return at + 1,
    }
}

fn sgr(params: []const u8, style: *vaxis.Style) void {
    var it = std.mem.splitAny(u8, params, ";");
    while (it.next()) |p| {
        // Underline styles use a colon, as in 4:3.
        if (std.mem.startsWith(u8, p, "4:")) {
            style.ul_style = if (std.mem.eql(u8, p, "4:0")) .off else if (std.mem.eql(u8, p, "4:3")) .curly else .single;
            continue;
        }
        const n = if (p.len == 0) 0 else std.fmt.parseInt(u8, p, 10) catch continue;
        switch (n) {
            0 => style.* = .{},
            1 => style.bold = true,
            2 => style.dim = true,
            3 => style.italic = true,
            4 => style.ul_style = .single,
            5 => style.blink = true,
            7 => style.reverse = true,
            8 => style.invisible = true,
            9 => style.strikethrough = true,
            22 => {
                style.bold = false;
                style.dim = false;
            },
            23 => style.italic = false,
            24 => style.ul_style = .off,
            25 => style.blink = false,
            27 => style.reverse = false,
            28 => style.invisible = false,
            29 => style.strikethrough = false,
            30...37 => style.fg = .{ .index = n - 30 },
            38 => style.fg = color(&it) orelse style.fg,
            39 => style.fg = .default,
            40...47 => style.bg = .{ .index = n - 40 },
            48 => style.bg = color(&it) orelse style.bg,
            49 => style.bg = .default,
            58 => style.ul = color(&it) orelse style.ul,
            59 => style.ul = .default,
            90...97 => style.fg = .{ .index = n - 90 + 8 },
            100...107 => style.bg = .{ .index = n - 100 + 8 },
            else => {},
        }
    }
}

fn color(it: anytype) ?vaxis.Color {
    const kind = number(it) orelse return null;
    if (kind == 5) return .{ .index = number(it) orelse return null };
    if (kind != 2) return null;
    return .{ .rgb = .{
        number(it) orelse return null,
        number(it) orelse return null,
        number(it) orelse return null,
    } };
}

fn number(it: anytype) ?u8 {
    return std.fmt.parseInt(u8, it.next() orelse return null, 10) catch null;
}

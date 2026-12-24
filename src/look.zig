//! How the TUIs look: colours, and the texts that they share.
const std = @import("std");
const vaxis = @import("vaxis");
const tmux = @import("tmux.zig");
const Status = @import("db.zig").Status;

pub const accent: vaxis.Color = .{ .index = tmux.accent };
pub const selected: vaxis.Style = .{ .fg = accent, .bold = true, .reverse = true };
pub const dim: vaxis.Style = .{ .dim = true };
pub const double_click_ms = 400;

/// Returns the column after the text.
pub fn text(win: vaxis.Window, row: u16, col: u16, s: []const u8, style: vaxis.Style) u16 {
    if (row >= win.height) return col;
    return win.print(&.{.{ .text = s, .style = style }}, .{ .row_offset = row, .col_offset = col, .wrap = .none }).col;
}

pub fn statusIcon(s: Status) []const u8 {
    return switch (s) {
        .starting, .working => "●",
        .needs_input => "◆",
        .idle => "○",
        .ended => "·",
    };
}

/// Only agents that work or wait have a colour of their own.
pub fn statusStyle(s: Status) vaxis.Style {
    return switch (s) {
        .starting, .working => .{ .fg = .{ .index = 2 } },
        .needs_input => .{ .fg = .{ .index = 3 }, .bold = true },
        .idle => .{},
        .ended => dim,
    };
}

pub fn ageText(arena: std.mem.Allocator, secs: i64) ![]const u8 {
    if (secs < 60) return "now";
    if (secs < 3600) return std.fmt.allocPrint(arena, "{d}m", .{@divTrunc(secs, 60)});
    if (secs < 86400) return std.fmt.allocPrint(arena, "{d}h", .{@divTrunc(secs, 3600)});
    return std.fmt.allocPrint(arena, "{d}d", .{@divTrunc(secs, 86400)});
}

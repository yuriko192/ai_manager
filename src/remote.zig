//! Shows the screen of an agent to other devices, and types into it for them.
const std = @import("std");
const tmux = @import("tmux.zig");
const util = @import("util.zig");
const Ctx = util.Ctx;
const Allocator = std.mem.Allocator;

/// How many lines above the visible part other devices get.
const scrollback = "-300";

pub const Screen = struct {
    /// Text with ANSI colors.
    screen: []const u8,
    /// Changes with the visible text.
    version: []const u8,
};

pub const Key = enum {
    enter,
    escape,
    up,
    down,
    left,
    right,
    tab,
    shift_tab,
    ctrl_c,
    @"0",
    @"1",
    @"2",
    @"3",
    @"4",
    @"5",
    @"6",
    @"7",
    @"8",
    @"9",

    fn tmuxName(key: Key) []const u8 {
        return switch (key) {
            .enter => "Enter",
            .escape => "Escape",
            .up => "Up",
            .down => "Down",
            .left => "Left",
            .right => "Right",
            .tab => "Tab",
            .shift_tab => "BTab",
            .ctrl_c => "C-c",
            else => @tagName(key),
        };
    }

    /// Whether the key can approve something that the agent asks.
    fn answers(key: Key) bool {
        return switch (key) {
            .escape, .up, .down, .left, .right, .tab, .shift_tab, .ctrl_c => false,
            else => true,
        };
    }
};

/// Either a text or a key.
pub const Input = struct {
    text: ?[]const u8 = null,
    key: ?Key = null,
    /// The version of the screen that the user saw. Required for a key that can approve something.
    version: []const u8 = "",
};

pub const InputError = error{
    /// Not exactly one of text and key, or a missing version.
    BadInput,
    /// The screen is not the one that the user saw.
    ScreenChanged,
    /// The typed text did not show up, for example because the agent asks for a permission.
    NotAccepted,
};

/// Keeps the inputs of two devices apart.
var typing: std.Io.Mutex = .init;

/// `target` is a tmux target, see `Agent.target`.
pub fn look(ctx: Ctx, arena: Allocator, target: []const u8) !Screen {
    // One command, so that all parts are from the same moment: the height, the visible text and the colored text.
    const r = try tmux.run(ctx, arena, &.{
        "display-message", "-p", "-t", target,     "#{pane_height}", ";",
        "capture-pane",    "-p", "-t", target,     ";",              "capture-pane",
        "-e",              "-p", "-S", scrollback, "-t",             target,
    });
    if (!r.ok) return error.TmuxFailed;
    const height_end = std.mem.indexOfScalar(u8, r.out, '\n') orelse return error.TmuxFailed;
    const height = std.fmt.parseInt(usize, r.out[0..height_end], 10) catch return error.TmuxFailed;
    var split = height_end + 1;
    for (0..height) |_| split = 1 + (std.mem.indexOfScalarPos(u8, r.out, split, '\n') orelse return error.TmuxFailed);

    // Claude Code blinks this dot while it waits for an answer. The colors do not matter either, because `❯` marks the
    // selected choice.
    const steady = try std.mem.replaceOwned(u8, arena, try squeeze(arena, r.out[height_end + 1 .. split]), "●", "");
    return .{
        .screen = try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(std.mem.trimEnd(u8, r.out[split..], " \n"))}),
        .version = try std.fmt.allocPrint(arena, "{x:0>16}", .{std.hash.Wyhash.hash(0, steady)}),
    };
}

pub fn send(ctx: Ctx, arena: Allocator, target: []const u8, input: Input) !void {
    if ((input.text == null) == (input.key == null)) return error.BadInput;
    try typing.lock(ctx.io);
    defer typing.unlock(ctx.io);

    if (input.text) |text| {
        const typed = try printable(arena, text);
        if (typed.len == 0) return error.BadInput;
        return sendText(ctx, arena, target, typed);
    }
    const key = input.key.?;
    if (key.answers()) {
        if (input.version.len == 0) return error.BadInput;
        if (!std.mem.eql(u8, (try look(ctx, arena, target)).version, input.version)) return error.ScreenChanged;
    }
    try leaveScrolling(ctx, arena, target);
    try sendKey(ctx, arena, target, key);
}

fn sendKey(ctx: Ctx, arena: Allocator, target: []const u8, key: Key) !void {
    const r = try tmux.run(ctx, arena, &.{ "send-keys", "-t", target, key.tmuxName() });
    if (!r.ok) return error.TmuxFailed;
}

/// While someone scrolls in tmux, it takes the keys itself.
fn leaveScrolling(ctx: Ctx, arena: Allocator, target: []const u8) !void {
    // Fails when nobody does.
    _ = try tmux.run(ctx, arena, &.{ "send-keys", "-t", target, "-X", "cancel" });
}

/// Pastes the text, and presses Enter only once the text is on the screen. A permission prompt ignores the text, and
/// Enter would approve it.
fn sendText(ctx: Ctx, arena: Allocator, target: []const u8, text: []const u8) !void {
    try leaveScrolling(ctx, arena, target);
    const before = try visible(ctx, arena, target);
    try tmux.paste(ctx, arena, target, text);

    const start = beginning(try squeeze(arena, text));
    // Claude Code and Gemini-based CLIs show placeholders instead of long pasted text.
    const placeholder = "[Pastedtext#";
    const alt_placeholder = "[PastedText";
    for (0..30) |_| {
        try ctx.io.sleep(.fromMilliseconds(50), .awake);
        const now = try visible(ctx, arena, target);
        if (count(now, start) > count(before, start) or
            count(now, placeholder) > count(before, placeholder) or
            count(now, alt_placeholder) > count(before, alt_placeholder))
            return sendKey(ctx, arena, target, .enter);
    }
    return error.NotAccepted;
}

fn count(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

/// The visible text without spaces and line breaks, because the agent wraps lines.
fn visible(ctx: Ctx, arena: Allocator, target: []const u8) ![]const u8 {
    const r = try tmux.run(ctx, arena, &.{ "capture-pane", "-p", "-t", target });
    if (!r.ok) return error.TmuxFailed;
    return squeeze(arena, r.out);
}

fn squeeze(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| if (!std.ascii.isWhitespace(c)) try out.append(arena, c);
    return out.items;
}

/// Enough to recognize the text, cut at a character boundary.
fn beginning(text: []const u8) []const u8 {
    var len = @min(text.len, 24);
    while (len < text.len and text[len] & 0xC0 == 0x80) len += 1;
    return text[0..len];
}

/// Leaves out control characters. They could end the paste early and act as keys.
fn printable(arena: Allocator, text: []const u8) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return error.BadInput;
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| {
        if ((c < ' ' and c != '\n' and c != '\t') or c == 0x7f) continue;
        // U+0080 to U+009F are control characters too.
        if (c == 0xC2 and text[i + 1] < 0xA0) continue;
        if (c >= 0x80 and c < 0xA0 and i > 0 and text[i - 1] == 0xC2) continue;
        try out.append(arena, c);
    }
    return std.mem.trim(u8, out.items, " \t\n");
}

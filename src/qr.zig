//! Draws a QR code in the terminal, with libqrencode. The C API is declared by hand because only two functions are
//! needed.
const std = @import("std");

const Code = extern struct {
    version: c_int,
    width: c_int,
    /// One byte for each square, row by row. The lowest bit is set for black.
    data: [*]const u8,
};

extern fn QRcode_encodeData(size: c_int, data: [*]const u8, version: c_int, level: c_int) ?*Code;
extern fn QRcode_free(code: *Code) void;

const LEVEL_L = 0;
/// The white border that scanners need, in squares.
const border = 4;

pub const Drawing = struct {
    text: []const u8,
    columns: usize,
    rows: usize,
};

/// Always black on white, also in a dark terminal, because some scanners cannot read inverted codes.
pub fn draw(arena: std.mem.Allocator, text: []const u8) !Drawing {
    const code = QRcode_encodeData(@intCast(text.len), text.ptr, 0, LEVEL_L) orelse return error.QrFailed;
    defer QRcode_free(code);
    const size = @as(usize, @intCast(code.width)) + 2 * border;

    var out: std.ArrayList(u8) = .empty;
    var y: usize = 0;
    // Each character shows two squares, one above the other.
    while (y < size) : (y += 2) {
        // Colors 16 and 231 are always black and white. Themes change the first 16.
        try out.appendSlice(arena, "\x1b[38;5;16;48;5;231m");
        for (0..size) |x| {
            const top = isBlack(code, x, y);
            const bottom = isBlack(code, x, y + 1);
            try out.appendSlice(arena, if (top and bottom) "█" else if (top) "▀" else if (bottom) "▄" else " ");
        }
        try out.appendSlice(arena, "\x1b[0m\n");
    }
    return .{ .text = out.items, .columns = size, .rows = (size + 1) / 2 };
}

fn isBlack(code: *const Code, x: usize, y: usize) bool {
    const width: usize = @intCast(code.width);
    if (x < border or y < border or x >= width + border or y >= width + border) return false;
    return code.data[(y - border) * width + (x - border)] & 1 == 1;
}

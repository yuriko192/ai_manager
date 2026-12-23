//! Regular expressions, in the extended POSIX syntax of the C library.
const std = @import("std");

const Handle = opaque {};
extern fn aim_regex_new(pattern: [*:0]const u8, ignore_case: c_int) ?*Handle;
extern fn aim_regex_find(re: *const Handle, text: [*:0]const u8, start: *usize, end: *usize) c_int;
extern fn aim_regex_free(re: *Handle) void;

pub const Span = struct { start: usize, end: usize };

pub const Regex = struct {
    handle: *Handle,

    /// Ignores case unless the pattern has a capital letter, like `smartcase` in Neovim.
    /// Returns null if the pattern is not valid.
    pub fn compile(gpa: std.mem.Allocator, pattern: []const u8) !?Regex {
        const terminated = try gpa.dupeSentinel(u8, pattern, 0);
        defer gpa.free(terminated);
        const ignore_case = for (pattern) |c| {
            if (std.ascii.isUpper(c)) break false;
        } else true;
        return .{ .handle = aim_regex_new(terminated, @intFromBool(ignore_case)) orelse return null };
    }

    pub fn deinit(re: Regex) void {
        aim_regex_free(re.handle);
    }

    /// The first match in `text`, which is UTF-8.
    pub fn find(re: Regex, text: []const u8) ?Span {
        var buffer: [4096]u8 = undefined;
        if (text.len >= buffer.len) return null;
        @memcpy(buffer[0..text.len], text);
        buffer[text.len] = 0;
        var span: Span = undefined;
        if (aim_regex_find(re.handle, buffer[0..text.len :0], &span.start, &span.end) == 0) return null;
        // The C library may match single bytes, and half a character cannot be drawn.
        while (span.start > 0 and span.start < text.len and isContinuation(text[span.start])) span.start -= 1;
        while (span.end < text.len and isContinuation(text[span.end])) span.end += 1;
        return span;
    }

    fn isContinuation(c: u8) bool {
        return c & 0xc0 == 0x80;
    }
};

test "patterns ignore case until they have a capital" {
    const gpa = std.testing.allocator;
    const lower = (try Regex.compile(gpa, "^ai.*er$")).?;
    defer lower.deinit();
    try std.testing.expectEqual(Span{ .start = 0, .end = 10 }, lower.find("AI_manager").?);
    try std.testing.expectEqual(null, lower.find("my_ai_manager"));
    const upper = (try Regex.compile(gpa, "AI")).?;
    defer upper.deinit();
    try std.testing.expectEqual(null, upper.find("ai_manager"));
    try std.testing.expectEqual(null, try Regex.compile(gpa, "("));
}

test "a match never splits a character" {
    const re = (try Regex.compile(std.testing.allocator, "f.")).?;
    defer re.deinit();
    try std.testing.expectEqual(Span{ .start = 0, .end = 3 }, re.find("fé").?);
}

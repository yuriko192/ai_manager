//! Reads QR codes with the default camera.
const std = @import("std");

extern fn cam_access() c_int;
extern fn cam_start(out: *?*anyopaque) c_int;
extern fn cam_read(handle: *anyopaque, out: [*]u8, cap: usize, len: *usize) c_int;
extern fn cam_stop(handle: *anyopaque) void;

// Keep in sync with the enum in camera.m.
fn check(code: c_int) !void {
    return switch (code) {
        0 => {},
        1 => error.Waiting,
        2 => error.CameraDenied,
        3 => error.NoCamera,
        5 => error.QrTooLong,
        else => error.CameraFailed,
    };
}

const poll_ms = 100;

/// Returns the text of the first QR code seen, stored in `buf`. Canceling turns the camera off.
pub fn scanQr(io: std.Io, buf: []u8, timeout_s: usize) ![]const u8 {
    while (true) {
        check(cam_access()) catch |err| switch (err) {
            error.Waiting => {
                try io.sleep(.fromMilliseconds(poll_ms), .awake);
                continue;
            },
            else => return err,
        };
        break;
    }
    var handle: ?*anyopaque = null;
    try check(cam_start(&handle));
    defer cam_stop(handle.?);
    for (0..timeout_s * std.time.ms_per_s / poll_ms) |_| {
        try io.sleep(.fromMilliseconds(poll_ms), .awake);
        var len: usize = 0;
        check(cam_read(handle.?, buf.ptr, buf.len, &len)) catch |err| switch (err) {
            error.Waiting => continue,
            else => return err,
        };
        return buf[0..len];
    }
    return error.NoQrCode;
}

//! The parts that differ between operating systems. Chosen when aim is built, so it only contains those of its own system.
const builtin = @import("builtin");

/// Looks up processes.
pub const process = switch (builtin.os.tag) {
    .linux => @import("linux/process.zig"),
    .macos => @import("macos/process.zig"),
    else => @compileError("aim only supports Linux and macOS"),
};

/// Runs `aim serve` in the background.
pub const service = switch (builtin.os.tag) {
    .linux => @import("linux/service.zig"),
    .macos => @import("macos/service.zig"),
    else => @compileError("aim only supports Linux and macOS"),
};

/// Reads QR codes with the camera.
pub const camera = switch (builtin.os.tag) {
    .linux => @import("linux/camera.zig"),
    .macos => @import("macos/camera.zig"),
    else => @compileError("aim only supports Linux and macOS"),
};

//! Looks up processes with libproc, because macOS has no /proc.
const std = @import("std");
const util = @import("../util.zig");
const Ctx = util.Ctx;
const Proc = util.Proc;

/// `struct proc_bsdinfo` in <sys/proc_info.h>.
const BsdInfo = extern struct {
    flags: u32,
    status: u32,
    xstatus: u32,
    pid: u32,
    ppid: u32,
    uid: u32,
    gid: u32,
    ruid: u32,
    rgid: u32,
    svuid: u32,
    svgid: u32,
    reserved: u32,
    comm: [16]u8,
    name: [32]u8,
    nfiles: u32,
    pgid: u32,
    pjobc: u32,
    tdev: u32,
    tpgid: u32,
    nice: i32,
    start_seconds: u64,
    start_microseconds: u64,
};
comptime {
    std.debug.assert(@sizeOf(BsdInfo) == 136);
}
const bsd_info = 3;
const max_path = 4096;
const kern_procargs2 = 49;

extern fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, size: c_int) c_int;
extern fn proc_pidpath(pid: c_int, buffer: [*]u8, size: u32) c_int;
extern fn proc_listallpids(buffer: ?[*]c_int, size: c_int) c_int;
extern fn getsid(pid: c_int) c_int;

/// Null if the process is gone or belongs to another user.
pub fn get(_: Ctx, arena: std.mem.Allocator, pid: i64) ?Proc {
    if (pid <= 0) return null;
    const id = std.math.cast(c_int, pid) orelse return null;
    var info: BsdInfo = undefined;
    if (proc_pidinfo(id, bsd_info, 0, &info, @sizeOf(BsdInfo)) != @sizeOf(BsdInfo)) return null;
    const session = getsid(id);
    if (session < 0) return null;
    return .{
        .comm = arena.dupe(u8, name(id, &info)) catch return null,
        .ppid = info.ppid,
        .session = session,
        .start = @intCast(info.start_seconds * std.time.us_per_s + info.start_microseconds),
    };
}

fn name(pid: c_int, info: *const BsdInfo) []const u8 {
    // Claude Code's file is named after its version, such as `~/.local/share/claude/versions/2.1.0`. On Linux it
    // changes the name of its process, which macOS does not support.
    var buf: [max_path]u8 = undefined;
    const len = proc_pidpath(pid, &buf, buf.len);
    if (len > 0 and std.mem.indexOf(u8, buf[0..@intCast(len)], "/claude/versions/") != null) return "claude";
    return std.mem.sliceTo(&info.comm, 0);
}

/// All processes.
pub fn pids(_: Ctx, arena: std.mem.Allocator) ![]const i64 {
    var size: usize = 1024;
    while (true) : (size *= 2) {
        const buf = try arena.alloc(c_int, size);
        const count = proc_listallpids(buf.ptr, @intCast(size * @sizeOf(c_int)));
        if (count <= 0) return error.NoProcesses;
        // A full buffer may have cut off the rest.
        if (count >= size) continue;
        const out = try arena.alloc(i64, @intCast(count));
        for (out, buf[0..out.len]) |*to, from| to.* = from;
        return out;
    }
}

/// Whether this is a helper that Claude Code keeps running in a session of its own, although it is not a command of the
/// agent: Git's file watcher.
pub fn isHelper(_: Ctx, arena: std.mem.Allocator, pid: i64) bool {
    var mib = [_]c_int{ std.c.CTL.KERN, kern_procargs2, std.math.cast(c_int, pid) orelse return false };
    var len: usize = 0;
    if (std.c.sysctl(&mib, mib.len, null, &len, null, 0) != 0) return false;
    const data = arena.alloc(u8, len) catch return false;
    if (std.c.sysctl(&mib, mib.len, data.ptr, &len, null, 0) != 0 or len < @sizeOf(c_int)) return false;
    // The number of arguments, the path of the program, the arguments, and then the environment.
    const count = std.mem.readInt(c_int, data[0..@sizeOf(c_int)], .native);
    var words = std.mem.tokenizeScalar(u8, data[@sizeOf(c_int)..len], 0);
    _ = words.next();
    var i: c_int = 0;
    while (i < count) : (i += 1) {
        if (std.mem.eql(u8, words.next() orelse return false, "fsmonitor--daemon")) return true;
    }
    return false;
}

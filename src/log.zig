const std = @import("std");

/// Which worker a log line comes from: 0 is the thread that accepts
/// connections, 1 and up are the workers of a connection.
pub threadlocal var worker_id: u32 = 0;

/// Off: the per-operation lines (a COMPOUND and the operations in it,
/// indented under it) are not written; startup, connections, leases,
/// recalls and the rest still are. A production server's clients send
/// thousands of compounds a minute, and the NAS's root filesystem and
/// single core have better things to do. SIGUSR1 flips it on Linux
/// (background.recaller), with no restart.
pub var verbose = true;

pub fn log(comptime fmt: []const u8, args: anytype) void {
    const per_op = comptime std.mem.startsWith(u8, fmt, " ") or std.mem.startsWith(u8, fmt, "COMPOUND");
    if (per_op and !@atomicLoad(bool, &verbose, .monotonic)) return;
    std.debug.print("[{d}] " ++ fmt ++ "\n", .{worker_id} ++ args);
}

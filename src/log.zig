const std = @import("std");

/// Which worker a log line comes from: 0 is the thread that accepts
/// connections, 1 and up are the workers of a connection.
pub threadlocal var worker_id: u32 = 0;

pub fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[{d}] " ++ fmt ++ "\n", .{worker_id} ++ args);
}

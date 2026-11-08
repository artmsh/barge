const std = @import("std");
const Io = std.Io;
const Nfs4 = @import("nfs/protocol.zig");
const Export = @import("export.zig");
const transport = @import("transport.zig");
const Pool = transport.Pool;
const connection = transport.connection;
const listen = transport.listen;
const background = @import("nfs/background.zig");
const laundromat = background.laundromat;
const recaller = background.recaller;
const recovery = @import("nfs/recovery.zig");
const loadKey = recovery.loadKey;
const denyRecorded = recovery.denyRecorded;
const countRecords = recovery.countRecords;
const log = @import("log.zig").log;

pub fn main(init: std.process.Init.Minimal) !void {
    // Before any thread exists, so every thread inherits the mask.
    const signals: i32 = if (Nfs4.delegations) blk: {
        const linux = std.os.linux;
        var set = linux.sigemptyset();
        linux.sigaddset(&set, @fromBackingInt(@intCast(Nfs4.lease_signal)));
        _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
        break :blk @intCast(linux.signalfd(-1, &set, linux.SFD.CLOEXEC));
    } else -1;
    var threaded: Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var port: u16 = 20490;
    var export_path: []const u8 = ".";
    var workers: u32 = 4;
    var limits: Nfs4.Limits = .{};
    var writable = false;
    var args = init.args.iterate();
    _ = args.next();
    if (args.next()) |arg| port = try std.fmt.parseInt(u16, arg, 10);
    if (args.next()) |arg| export_path = arg;
    if (args.next()) |arg| workers = @max(1, try std.fmt.parseInt(u32, arg, 10));
    if (args.next()) |arg| limits.slots = @min(@max(1, try std.fmt.parseInt(u32, arg, 10)), Nfs4.Server.max_slots);
    if (args.next()) |arg| limits.lease = @max(1, try std.fmt.parseInt(u32, arg, 10));
    if (args.next()) |arg| writable = !std.mem.eql(u8, arg, "0");
    var buffers: u32 = 0; // shared request/reply buffers (Part 4, exercise 4); 0 = one per worker
    if (args.next()) |arg| buffers = @max(1, try std.fmt.parseInt(u32, arg, 10));

    const now = Io.Clock.Timestamp.now(io, .real);
    const seconds: u64 = @intCast(@divTrunc(now.raw.nanoseconds, std.time.ns_per_s));
    const export_dir = try Io.Dir.cwd().openDir(io, export_path, .{ .iterate = true });
    const key = try loadKey(io);
    var server: Nfs4.Server = .{
        .limits = limits,
        .boot = seconds & 0xffff_ffff,
        .io = io,
        .export_dir = try Export.init(export_dir, export_path, key),
        .writable = writable,
    };
    if (Nfs4.delegations) server.notify = @intCast(std.os.linux.inotify_init1(std.os.linux.IN.CLOEXEC));
    const pool = try Pool.init(&server, if (buffers == 0) workers else buffers);
    const recorded = try denyRecorded(io);
    server.deny_grace = recorded != null;
    server.deny_recorded = recorded != null;
    server.reclaimers = try countRecords(io);
    server.purged = server.reclaimers == 0;
    const grace: u32 = if (server.reclaimers == 0) 0 else @max(limits.lease, recorded orelse 0);
    server.grace_end = server.now() + grace;

    const addr = try Io.net.IpAddress.parse("0.0.0.0", port);
    var listener = try listen(addr);
    defer listener.deinit(io);
    log("barge: NFSv4.1 and 4.2 on {f}, exporting \"{s}\" {s}, granting up to {d}-byte requests and replies, {d} slots, {d} workers per connection, {d} shared buffers, {d} s lease, read delegations {s}", .{ addr, export_path, if (writable) "read-write" else "read-only", limits.max_request, limits.slots, workers, pool.slots.len, limits.lease, if (Nfs4.delegations) "on" else "off" });
    if (server.reclaimers == 0)
        log("no client from the last instance to wait for: no grace period", .{})
    else
        log("grace period {d} s for the last instance's {d} client(s): reclaims, and {s}", .{ grace, server.reclaimers, if (recorded != null) "no new opens (barge.deny is here)" else "new opens that do not deny reads" });
    var connections: Io.Group = .init;
    try connections.concurrent(io, laundromat, .{ io, &server });
    if (Nfs4.delegations) try connections.concurrent(io, recaller, .{ &server, signals });
    while (true) {
        const stream = try listener.accept(io);
        log("connection from {f}", .{stream.socket.address});
        connections.concurrent(io, connection, .{ io, &server, pool, stream, workers }) catch |err| {
            log("connection error: {t}", .{err});
            stream.close(io);
        };
    }
}

test {
    _ = @import("tests.zig");
}

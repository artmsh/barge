const std = @import("std");
const Io = std.Io;
const Nfs4 = @import("nfs/protocol.zig");
const Export = @import("export.zig");
const Exports = @import("exports.zig");
const transport = @import("transport.zig");
const Pool = transport.Pool;
const connection = transport.connection;
const accept = transport.accept;
const listen = transport.listen;
const background = @import("nfs/background.zig");
const laundromat = background.laundromat;
const recaller = background.recaller;
const recovery = @import("nfs/recovery.zig");
const loadKey = recovery.loadKey;
const denyRecorded = recovery.denyRecorded;
const countRecords = recovery.countRecords;
const logging = @import("log.zig");
const Allow = @import("allow.zig");
const log = logging.log;

pub fn main(init: std.process.Init.Minimal) !void {
    // Before any thread exists, so every thread inherits the mask.
    const signals: i32 = if (Nfs4.delegations) blk: {
        const linux = std.os.linux;
        var set = linux.sigemptyset();
        linux.sigaddset(&set, @fromBackingInt(@intCast(Nfs4.lease_signal)));
        linux.sigaddset(&set, .USR1); // per-operation logging on and off (log.zig)
        _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
        break :blk @intCast(linux.signalfd(-1, &set, linux.SFD.CLOEXEC));
    } else -1;
    var threaded: Io.Threaded = .init(std.heap.page_allocator, .{ .stack_size = transport.worker_stack });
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
    var buffers: u32 = 0; // shared request/reply buffers (Part 4, exercise 4); 0 = one per worker and two more
    if (args.next()) |arg| {
        const n = try std.fmt.parseInt(u32, arg, 10);
        buffers = if (n == 0) 0 else n;
    }
    // all_squash: every client is UID:GID; "0" or absent, barge's own ids
    var squash: ?Export.Ids = null;
    if (args.next()) |arg| if (!std.mem.eql(u8, arg, "0")) {
        const colon = std.mem.indexOfScalar(u8, arg, ':') orelse return error.SquashNotUidColonGid;
        squash = .{ .uid = try std.fmt.parseInt(u32, arg[0..colon], 10), .gid = try std.fmt.parseInt(u32, arg[colon + 1 ..], 10) };
    };
    if (args.next()) |arg| logging.verbose = !std.mem.eql(u8, arg, "0");
    const delegations_enabled = if (args.next()) |arg| !std.mem.eql(u8, arg, "0") else true;
    // CLIENTS (#14): the hosts that may connect; "0" or absent, every host
    const allow: Allow = if (args.next()) |arg| (if (std.mem.eql(u8, arg, "0")) .{} else try Allow.parse(arg)) else .{};
    const exports_arg: ?[]const u8 = args.next();
    const exports_setting: ?[]const u8 = exports_arg orelse init.environ.getPosix("BARGE_EXPORTS");
    // A create's mode is the client's, which has applied its own umask.
    if (@import("builtin").os.tag == .linux) _ = std.os.linux.syscall1(.umask, 0) else _ = std.c.umask(0);

    var groups_buf: [64]u32 = undefined;
    var groups_len: usize = 0;
    if (@import("builtin").os.tag == .linux) {
        const n = std.os.linux.getgroups(groups_buf.len, &groups_buf);
        groups_len = if (std.os.linux.errno(n) == .SUCCESS) @intCast(n) else 0;
    }
    const groups = groups_buf[0..groups_len];

    const now = Io.Clock.Timestamp.now(io, .real);
    const seconds: u64 = @intCast(@divTrunc(now.raw.nanoseconds, std.time.ns_per_s));
    const key = try loadKey(io);
    const loaded = try loadExports(io, exports_setting, export_path, writable, squash, allow, key, groups);
    const server = try std.heap.page_allocator.create(Nfs4.Server);
    defer std.heap.page_allocator.destroy(server);
    server.* = .{
        .limits = limits,
        .boot = 0, // nextBoot, once the port is this instance's
        .io = io,
        .exports = loaded.table,
        .delegations_enabled = delegations_enabled,
    };
    defer server.exports.deinit(io);
    if (Nfs4.delegations) server.notify = @intCast(std.os.linux.inotify_init1(std.os.linux.IN.CLOEXEC | std.os.linux.IN.NONBLOCK));
    if (Nfs4.delegations) server.wake = @intCast(std.os.linux.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK));
    const pool = try Pool.init(server, if (buffers == 0) Pool.default(workers) else buffers);
    const recorded = try denyRecorded(io);
    server.deny_grace = recorded != null;
    server.deny_recorded = recorded != null;
    server.deny_lease = recorded orelse 0;
    server.reclaimers = try countRecords(io);
    server.purged = server.reclaimers == 0;
    const grace: u32 = if (server.reclaimers == 0) 0 else @max(limits.lease, recorded orelse 0);
    server.grace_end = server.now() + grace;

    const addr = try Io.net.IpAddress.parse("0.0.0.0", port);
    var listener = try listen(addr);
    defer listener.deinit(io);
    server.boot = try recovery.nextBoot(io, Io.Dir.cwd(), @truncate(seconds));
    if (loaded.file) |path| {
        if (allow.len != 0) log("BARGE_CLIENTS is ignored because exports file \"{s}\" sets per-export host rules", .{path});
        logExports(&server.exports, path, addr, port, limits, workers, pool.slots.len, delegations_enabled);
    } else {
        if (squash) |ids| log("all_squash: every client is uid {d} gid {d}", .{ ids.uid, ids.gid });
        if (allow.len == 0)
            log("no CLIENTS list: every host that reaches port {d} may connect", .{port})
        else
            log("clients: {f}; other hosts are disconnected at accept", .{&allow});
        log("barge: NFSv4.1 and 4.2 on {f}, exporting \"{s}\" {s}, granting up to {d}-byte requests and replies, {d} slots, {d} workers per connection, {d} shared buffers, {d} s lease, read delegations {s}", .{ addr, export_path, if (writable) "read-write" else "read-only", limits.max_request, limits.slots, workers, pool.slots.len, limits.lease, if (Nfs4.delegations and delegations_enabled) "on" else "off" });
    }
    ensureNofile();
    if (server.reclaimers == 0)
        log("no client from the last instance to wait for: no grace period", .{})
    else
        log("grace period {d} s for the last instance's {d} client(s): reclaims, and {s}", .{ grace, server.reclaimers, if (recorded != null) "no new opens (barge.deny is here)" else "new opens that do not deny reads" });
    var connections: Io.Group = .init;
    try connections.concurrent(io, laundromat, .{ io, server });
    if (Nfs4.delegations) try connections.concurrent(io, recaller, .{ server, signals });
    while (true) {
        const stream = accept(io, &listener) catch |err| {
            // The threads that serve still use what main's defers would free.
            log("accept: {t}; giving up", .{err});
            std.process.exit(1);
        };
        if (!server.exports.permitsTcp(stream.socket.address)) {
            log("connection from {f}: not in allowed clients, closed", .{stream.socket.address});
            stream.close(io);
            continue;
        }
        log("connection from {f}", .{stream.socket.address});
        connections.concurrent(io, connection, .{ io, server, pool, stream, workers }) catch |err| {
            log("connection error: {t}", .{err});
            stream.close(io);
        };
    }
}

const LoadedExports = struct {
    table: Exports,
    file: ?[]const u8 = null,
};

fn loadExports(
    io: Io,
    setting: ?[]const u8,
    export_path: []const u8,
    writable: bool,
    squash: ?Export.Ids,
    allow: Allow,
    key: [16]u8,
    groups: []const u32,
) !LoadedExports {
    if (try Exports.loadStartup(io, setting, Exports.default_path, export_path, key, groups)) |loaded| {
        var table = loaded.table;
        try table.keepNumbers(io, .cwd());
        return .{ .table = table, .file = loaded.file };
    }
    const export_dir = try Io.Dir.cwd().openDir(io, export_path, .{ .iterate = true });
    errdefer export_dir.close(io);
    var exp = try Export.init(export_dir, export_path, key);
    exp.squash = squash;
    @memcpy(exp.groups[0..groups.len], groups);
    exp.groups_len = @intCast(groups.len);
    var table = Exports.singleWithAllow(exp, writable, allow);
    try table.keepNumbers(io, .cwd());
    return .{ .table = table };
}

fn logExports(
    exports: *const Exports,
    path: []const u8,
    addr: Io.net.IpAddress,
    port: u16,
    limits: Nfs4.Limits,
    workers: u32,
    pool_slots: usize,
    delegations_enabled: bool,
) void {
    var any_open = false;
    log("exports from \"{s}\": {d} share(s), root is {s}", .{ path, exports.count, if (exports.root_is_pseudo) "pseudo-root /" else "direct export" });
    for (0..exports.count) |i| {
        const idx: u8 = @intCast(i);
        const entry = &exports.entries[i];
        const nfs = exports.nfsPath(idx);
        const disk = exports.diskPath(idx);
        log("  export[{d}] \"/{s}\" -> \"{s}\" ({d} rule(s))", .{ entry.exp.index, nfs, disk, entry.rule_len });
        for (exports.rules[entry.rule_start..][0..entry.rule_len]) |*rule| {
            if (rule.allow.len == 0) any_open = true;
            if (rule.squash) |q| {
                if (rule.allow.len == 0)
                    log("    * -> {s}, all_squash {d}:{d}", .{ if (rule.writable) "rw" else "ro", q.uid, q.gid })
                else
                    log("    {f} -> {s}, all_squash {d}:{d}", .{ &rule.allow, if (rule.writable) "rw" else "ro", q.uid, q.gid });
            } else {
                if (rule.allow.len == 0)
                    log("    * -> {s}, no_all_squash", .{if (rule.writable) "rw" else "ro"})
                else
                    log("    {f} -> {s}, no_all_squash", .{ &rule.allow, if (rule.writable) "rw" else "ro" });
            }
        }
    }
    if (any_open)
        log("exports allow '*': every host that reaches port {d} may connect", .{port})
    else
        log("TCP accept restricted to the union of hosts in \"{s}\"", .{path});
    log("barge: NFSv4.1 and 4.2 on {f}, granting up to {d}-byte requests and replies, {d} slots, {d} workers per connection, {d} shared buffers, {d} s lease, read delegations {s}", .{ addr, limits.max_request, limits.slots, workers, pool_slots, limits.lease, if (Nfs4.delegations and delegations_enabled) "on" else "off" });
}

/// Check `RLIMIT_NOFILE`, raise the soft limit to the hard limit if it is
/// lower than the open and delegation tables need, and log the limit
/// next to the table sizes (#23).
fn ensureNofile() void {
    const need: std.posix.rlim_t = Nfs4.Server.max_opens + Nfs4.Server.max_delegs + 64;
    var lim = std.posix.getrlimit(.NOFILE) catch |err| {
        log("tables: {d} clients, {d} opens, {d} delegations, {d} locks, RLIMIT_NOFILE unavailable ({t})", .{ Nfs4.Server.max_clients, Nfs4.Server.max_opens, Nfs4.Server.max_delegs, Nfs4.Server.max_locks, err });
        return;
    };
    if (lim.cur < need and lim.max > lim.cur) {
        std.posix.setrlimit(.NOFILE, .{ .cur = lim.max, .max = lim.max }) catch |err| {
            // macOS reports RLIM_INFINITY for the hard limit and rejects setting it literally (EINVAL)
            if (err == error.LimitTooBig) {
                std.posix.setrlimit(.NOFILE, .{ .cur = @min(lim.max, 10240), .max = lim.max }) catch {};
            }
        };
        lim = std.posix.getrlimit(.NOFILE) catch lim;
    }
    var cur_buf: [24]u8 = undefined;
    var max_buf: [24]u8 = undefined;
    log("tables: {d} clients, {d} opens, {d} delegations, {d} locks, RLIMIT_NOFILE {s}/{s}", .{
        Nfs4.Server.max_clients,
        Nfs4.Server.max_opens,
        Nfs4.Server.max_delegs,
        Nfs4.Server.max_locks,
        formatLimit(&cur_buf, lim.cur),
        formatLimit(&max_buf, lim.max),
    });
    if (lim.cur < need) {
        log("warning: RLIMIT_NOFILE soft limit {s} is below {d} descriptors needed by tables and sockets", .{ formatLimit(&cur_buf, lim.cur), need });
    }
}

fn formatLimit(buf: []u8, value: std.posix.rlim_t) []const u8 {
    if (value == std.posix.system.RLIM.INFINITY) return "unlimited";
    return std.fmt.bufPrint(buf, "{d}", .{value}) catch "?";
}

test {
    _ = @import("tests.zig");
    _ = @import("tests_state.zig");
    _ = @import("tests_names.zig");
    _ = transport;
    _ = @import("tests_properties.zig");
}

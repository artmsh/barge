//! Persistent handle key, client records and restart grace.
const std = @import("std");
const Io = std.Io;
const log = @import("../log.zig").log;
const Server = @import("server.zig");
const max_records = Server.max_records;
const deny_read = Server.deny_read;
const records_dir = Server.records_dir;

/// barge.deny, beside barge.key, is §8.4.2.1's "summary information
/// on whether ... share reservations specifying deny modes" exist. It
/// is written, and synced with its directory, before the first open
/// that denies reads is granted, and holds the lease, which the next
/// instance's grace period has to be at least as long as.
pub fn recordDeny(s: *Server) !void {
    if (s.deny_recorded) return;
    var buf: [16]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}\n", .{s.limits.lease});
    const file = try Io.Dir.cwd().createFile(s.io, "barge.deny", .{});
    defer file.close(s.io);
    try file.writePositionalAll(s.io, text, 0);
    try file.sync(s.io);
    const dir = try Io.Dir.cwd().openDir(s.io, ".", .{});
    defer dir.close(s.io);
    _ = std.posix.system.fsync(dir.handle);
    s.deny_recorded = true;
    log("  barge.deny written: an open denies reads", .{});
}

/// The laundromat removes barge.deny once the grace period is over and
/// no open denies reads. Called under the lock.
pub fn sweepDeny(s: *Server) void {
    if (!s.deny_recorded or s.inGrace()) return;
    for (s.opens) |entry| if (entry) |o| if (o.deny & deny_read != 0) return;
    Io.Dir.cwd().deleteFile(s.io, "barge.deny") catch |err| return log("barge.deny not removed: {t}", .{err});
    s.deny_recorded = false;
    log("barge.deny removed: the grace period is over and no open denies reads", .{});
}

/// A record's name: the owner's MD5 in hex, as nfsd names the
/// directories under /var/lib/nfs/v4recovery, so that a 128-byte
/// owner fits a file name.
pub fn recordName(owner: []const u8) [32]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(owner, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn recordPath(buf: *[records_dir.len + 33]u8, owner: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, records_dir ++ "/{s}", .{recordName(owner)}) catch unreachable;
}

pub fn hasRecord(s: *Server, owner: []const u8) bool {
    var buf: [records_dir.len + 33]u8 = undefined;
    Io.Dir.cwd().access(s.io, recordPath(&buf, owner), .{}) catch return false;
    return true;
}

/// §8.4.3's record, written when the client sends RECLAIM_COMPLETE,
/// as nfsd writes its: from here on, the next instance lets this
/// owner reclaim. The file holds the owner, for whoever lists the
/// directory; the name is what barge looks up.
pub fn writeRecord(s: *Server, owner: []const u8) !void {
    var buf: [records_dir.len + 33]u8 = undefined;
    const path = recordPath(&buf, owner);
    const file = try Io.Dir.cwd().createFile(s.io, path, .{});
    defer file.close(s.io);
    try file.writePositionalAll(s.io, owner, 0);
    try file.sync(s.io);
    try s.syncRecords();
    log("  record {s} written", .{path[records_dir.len + 1 ..]});
}

pub fn removeRecord(s: *Server, owner: []const u8, why: []const u8) void {
    var buf: [records_dir.len + 33]u8 = undefined;
    const path = recordPath(&buf, owner);
    Io.Dir.cwd().deleteFile(s.io, path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return log("record {s} not removed: {t}", .{ path, err }),
    };
    s.syncRecords() catch {};
    log("  record {s} removed: {s}", .{ path[records_dir.len + 1 ..], why });
}

/// The directory entry is what the next instance finds, so the
/// directory is synced after every record written or removed.
pub fn syncRecords(s: *Server) !void {
    const dir = try Io.Dir.cwd().openDir(s.io, records_dir, .{});
    defer dir.close(s.io);
    _ = std.posix.system.fsync(dir.handle);
}

/// Once the grace period is over, the record of every client that has
/// not sent RECLAIM_COMPLETE since this start goes: what it held, a
/// client may have been granted since, and that is §8.4.3's second
/// edge condition. Runs once, in the laundromat, under the lock. The
/// names are read before anything is removed, as nfsd reads them.
pub fn purgeRecords(s: *Server) void {
    if (s.purged or s.inGrace()) return;
    s.purged = true;
    var dir = Io.Dir.cwd().openDir(s.io, records_dir, .{ .iterate = true }) catch |err| return log("records not listed: {t}", .{err});
    defer dir.close(s.io);
    var names: [max_records][32]u8 = undefined;
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(s.io) catch null) |entry| {
        if (entry.name.len != 32 or n == max_records) continue;
        names[n] = entry.name[0..32].*;
        n += 1;
    }
    var removed: u32 = 0;
    for (names[0..n]) |name| {
        const finished = for (&s.clients) |*entry| {
            if (entry.*) |*c| if (c.reclaimed and std.mem.eql(u8, &recordName(c.owner[0..c.owner_len]), &name)) break true;
        } else false;
        if (finished) continue;
        dir.deleteFile(s.io, &name) catch continue;
        removed += 1;
    }
    if (removed > 0) s.syncRecords() catch {};
    log("grace period over: {d} of the last instance's {d} client(s) did not finish reclaiming, their records removed", .{ removed, s.reclaimers });
}

/// The key barge signs handles with: 16 bytes in barge.key, in the directory
/// barge runs from, which is not the export, made 0600 on the first run and
/// kept. A new key makes every handle a client holds stale.
pub fn loadKey(io: Io) ![16]u8 {
    var key: [16]u8 = undefined;
    const cwd = Io.Dir.cwd();
    if (cwd.openFile(io, "barge.key", .{})) |file| {
        defer file.close(io);
        if (try file.readPositionalAll(io, &key, 0) != key.len) return error.ShortKey;
        return key;
    } else |err| if (err != error.FileNotFound) return err;
    try io.randomSecure(&key);
    const file = try cwd.createFile(io, "barge.key", .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    try file.writePositionalAll(io, &key, 0);
    return key;
}

/// The lease in barge.deny, if the last instance left one there.
pub fn denyRecorded(io: Io) !?u32 {
    const file = Io.Dir.cwd().openFile(io, "barge.deny", .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    var buf: [16]u8 = undefined;
    const n = try file.readPositionalAll(io, &buf, 0);
    return std.fmt.parseInt(u32, std.mem.trimEnd(u8, buf[0..n], "\n"), 10) catch 90;
}

/// The clients the last instance recorded, in barge.clients beside barge.key.
/// The first start makes the directory.
pub fn countRecords(io: Io) !u32 {
    const cwd = Io.Dir.cwd();
    cwd.createDir(io, Server.records_dir, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    var dir = try cwd.openDir(io, Server.records_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: u32 = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

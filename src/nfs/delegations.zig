//! Read delegations, kernel leases and backchannel recalls.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const Xdr = @import("../xdr.zig");
const Rpc = @import("../rpc.zig");
const Export = @import("../export.zig");
const Connection = @import("../transport.zig").Connection;
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const Server = @import("server.zig");
const minor = protocol.minor;
const Status = protocol.Status;
const cb_version = protocol.cb_version;
const cb_recall = protocol.cb_recall;
const cb_sequence = protocol.cb_sequence;
const delegations = protocol.delegations;
const lease_signal = protocol.lease_signal;
const Session = Server.Session;
const Deleg = Server.Deleg;
const Sequenced = Server.Sequenced;
const result = @import("compound.zig").result;
const resolve = @import("opens.zig").resolve;
const readStateid = @import("opens.zig").readStateid;

/// A delegation the client reclaims. barge kept nothing of the file as
/// it was when the last instance granted it, and a client holding a
/// delegation trusts its cache, so every one is granted recalled
/// (§10.2.1): the client returns it and opens again. The sweep revokes
/// one that is not returned within a lease.
pub fn grantRecalled(s: *Server, fh: Export.Fh, seq: *Sequenced) ?usize {
    if (!delegations) return null;
    const i = for (s.delegs, 0..) |entry, i| {
        if (entry == null) break i;
    } else return null;
    const file = s.export_dir.openFile(s.io, fh) catch return null;
    s.delegs[i] = .{ .fh = fh, .gen = s.next_gen, .clientid = seq.clientid, .file = file, .state = .recalled, .since = s.millis(), .why = "it was reclaimed" };
    s.next_gen += 1;
    log("  OPEN \"{s}\": delegation {d} reclaimed, granted recalled", .{ fh.label(), i });
    return i;
}

/// A connection is closing: no session may call back on it any more.
pub fn forget(s: *Server, conn: *Connection) void {
    for (&s.clients) |*entry| {
        const c = &(entry.* orelse continue);
        const session = &(c.session orelse continue);
        if (session.back.conn == conn) session.back = .{};
    }
}

/// A read delegation for `fh`, if the client wants one, has a
/// backchannel to recall it over, and the kernel grants barge a read
/// lease on the file, which it refuses while anyone has it open for
/// writing. A client holding one already gets the same one again.
pub fn grant(s: *Server, fh: Export.Fh, want: u32, seq: *Sequenced) ?usize {
    if (!delegations) return null;
    switch (want) {
        0, 0x100, 0x300 => {}, // no preference, WANT_READ_DELEG, WANT_ANY_DELEG
        else => return null, // WANT_NO_DELEG, WANT_WRITE_DELEG, WANT_CANCEL
    }
    const client = s.findClient(seq.clientid) orelse return null;
    const back = &(client.session orelse return null).back;
    if (back.conn == null) return null;
    var free: ?usize = null;
    for (&s.delegs, 0..) |*entry, i| {
        const d = &(entry.* orelse {
            if (free == null) free = i;
            continue;
        });
        if (d.fh.eql(&fh)) {
            if (d.clientid == seq.clientid and d.state == .held) return i;
            if (d.state != .held) return null; // a recall is under way; no new delegations until it is done
        }
    }
    const i = free orelse return null;
    // a delegation lets its client open without asking, so not past a deny
    if (s.shareConflict(fh, 0x1, 0, seq.clientid)) return null;
    const file = s.export_dir.openFile(s.io, fh) catch return null;
    if (!lease(file)) {
        log("  OPEN \"{s}\": the kernel refused a read lease, someone has it open for writing -> no delegation", .{fh.label()});
        file.close(s.io);
        return null;
    }
    const inode = inodeOf(file);
    const watch = s.watchInode(file);
    if (inode == null or watch == null) {
        log("  OPEN \"{s}\": no inotify watch on the file -> no delegation", .{fh.label()});
        file.close(s.io);
        return null;
    }
    s.delegs[i] = .{ .fh = fh, .gen = s.next_gen, .clientid = seq.clientid, .file = file, .watch = watch.?, .ctime = inode.?.ctime };
    s.next_gen += 1;
    log("  OPEN \"{s}\": read delegation {d} for clientid {x}", .{ fh.label(), i, seq.clientid });
    return i;
}

/// fcntl(F_SETLEASE, F_RDLCK): the kernel will now hold up anyone who
/// opens the file for writing or truncates it, and send lease_signal,
/// with this descriptor in the signal's info (F_SETSIG), until barge
/// lets go or lease-break-time runs out.
pub fn lease(file: Io.File) bool {
    const linux = std.os.linux;
    if (linux.errno(linux.fcntl(file.handle, linux.F.SETSIG, lease_signal)) != .SUCCESS) return false;
    return linux.errno(linux.fcntl(file.handle, linux.F.SETLEASE, linux.F.RDLCK)) == .SUCCESS;
}

/// An inotify watch on the inode `file` holds, through its
/// /proc/self/fd link, so the watch is on the inode barge has open and
/// not on whatever the path names by the time the call runs. Two
/// descriptors on one inode get the same watch descriptor back.
pub fn watchInode(s: *Server, file: Io.File) ?i32 {
    const linux = std.os.linux;
    var buf: [32]u8 = undefined;
    const path = std.mem.printSentinel(&buf, "/proc/self/fd/{d}", .{file.handle}, 0) catch return null;
    const rc = linux.inotify_add_watch(s.notify, path, linux.IN.ATTRIB | linux.IN.MOVE_SELF);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

/// The number and change time of the inode `file` holds: fstatat64
/// with AT_EMPTY_PATH, the same syscall and record as Export.stat.
pub fn inodeOf(file: Io.File) ?struct { ino: u64, ctime: Export.Stat.Time } {
    var st: Export.Raw = undefined;
    const rc = if (builtin.os.tag == .linux)
        std.os.linux.syscall4(.fstatat64, @as(usize, @bitCast(@as(isize, file.handle))), @intFromPtr(""), @intFromPtr(&st), 0x1000) // AT_EMPTY_PATH
    else
        unreachable;
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    return .{ .ino = st.ino, .ctime = .{ .sec = st.ctime, .nsec = st.ctime_nsec } };
}

/// Give up delegation `i`: closing the descriptor ends the lease, and
/// the writer the kernel was holding up goes ahead.
pub fn freeDeleg(s: *Server, i: usize) void {
    const d = s.delegs[i].?;
    d.file.close(s.io);
    s.delegs[i] = null;
    if (!delegations or d.watch < 0) return;
    // closing the descriptor does not remove the watch, and another
    // delegation on the same inode may still need it
    for (s.delegs) |entry| if (entry) |other| if (other.watch == d.watch) return;
    _ = std.os.linux.inotify_rm_watch(s.notify, d.watch);
}

/// A client that is gone takes its delegations with it (§10.2).
pub fn dropDelegs(s: *Server, clientid: u64, why: []const u8) void {
    for (&s.delegs, 0..) |*entry, i| {
        if (entry.*) |d| if (d.clientid == clientid) {
            log("  delegation {d} on \"{s}\" released: {s}", .{ i, d.fh.label(), why });
            s.freeDeleg(i);
        };
    }
}

pub fn delegreturn(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const fh = current orelse return result(w, .delegreturn, .nofilehandle);
    const sid = resolve(try readStateid(r), seq) orelse return result(w, .delegreturn, .bad_stateid);
    const i = s.lookupDeleg(sid, fh, seq.clientid) orelse {
        log("  DELEGRETURN \"{s}\" with a stateid that is not ours, or not this client's -> bad_stateid", .{fh.label()});
        return result(w, .delegreturn, .bad_stateid);
    };
    const d = s.delegs[i].?;
    switch (d.state) {
        .held => log("  DELEGRETURN \"{s}\" delegation {d}, not recalled", .{ fh.label(), i }),
        else => log("  DELEGRETURN \"{s}\" delegation {d}, {d} ms after {s}", .{ fh.label(), i, s.millis() - d.since, d.why }),
    }
    s.freeDeleg(i);
    return result(w, .delegreturn, .ok);
}

/// Milliseconds on the monotonic clock, for timing a recall.
pub fn millis(s: *Server) i64 {
    return @intCast(@divTrunc(Io.Clock.Timestamp.now(s.io, .awake).raw.nanoseconds, std.time.ns_per_ms));
}

/// The kernel broke the lease on `fd`: someone wants to write the
/// file. Recall the delegation it belongs to. Called under the lock.
pub fn leaseBroken(s: *Server, fd: i32) void {
    for (&s.delegs, 0..) |*entry, i| {
        const d = &(entry.* orelse continue);
        if (d.file.handle != fd or d.state != .held) continue;
        d.state = .breaking;
        d.since = s.millis();
        d.why = "the kernel broke the lease";
        log("lease on \"{s}\" broken: someone opened it for writing; recalling delegation {d}", .{ d.fh.label(), i });
        s.sendRecalls(d.clientid);
        return;
    }
}

/// The inode behind watch `wd` changed in a way no lease sees: it was
/// renamed, or its link count, mode or times moved, which is also how
/// a rename over it and an unlink of it look from the old inode.
/// Every delegation on that inode is recalled. Called under the lock.
pub fn fileChanged(s: *Server, wd: i32, what: []const u8) void {
    for (&s.delegs, 0..) |*entry, i| {
        const d = &(entry.* orelse continue);
        if (d.watch != wd or d.state != .held) continue;
        d.state = .breaking;
        d.since = s.millis();
        d.why = "the file changed";
        log("\"{s}\" {s}; recalling delegation {d}", .{ d.fh.label(), what, i });
        s.sendRecalls(d.clientid);
    }
}

/// CB_COMPOUND { CB_SEQUENCE, CB_RECALL } on the session's
/// backchannel: an RPC call from the server, on the client's own
/// connection, written between the replies to its requests.
pub fn callRecall(s: *Server, session: *Session, d: *Deleg, i: usize) !void {
    const back = &session.back;
    const conn = back.conn.?;
    var buf: [512]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &buf };
    s.next_cb_xid += 1;
    try w.word(s.next_cb_xid);
    try w.word(@backingInt(Rpc.MsgType.call));
    try w.word(Rpc.version);
    try w.word(back.program);
    try w.word(cb_version);
    try w.word(1); // CB_COMPOUND
    // AUTH_SYS, as CREATE_SESSION's callback security offered: the
    // Linux client denies any callback but CB_NULL that comes with AUTH_NONE.
    try w.word(@backingInt(Rpc.AuthFlavor.sys));
    try w.word(28); // body: stamp, name, uid, gid, gids
    try w.word(0); // stamp
    try w.bytes("barge"); // machine name, 5 bytes and 3 of padding
    try w.word(0); // uid
    try w.word(0); // gid
    try w.word(0); // no other groups
    try w.word(@backingInt(Rpc.AuthFlavor.none));
    try w.word(0);
    try w.bytes("barge recall");
    try w.word(minor);
    try w.word(0); // callback_ident: "MUST be ignored" in 4.1 (§2.10.2.1)
    try w.word(2);
    try w.word(cb_sequence);
    try w.fixed(&session.id);
    try w.word(back.seq +% 1);
    try w.word(0); // slot
    try w.word(0); // highest slot
    try w.word(0); // cachethis
    try w.word(0); // no referring calls
    try w.word(cb_recall);
    try s.writeDelegStateid(&w, i);
    try w.word(0); // truncate: false
    try w.bytes(d.fh.wire());
    conn.write_mutex.lockUncancelable(s.io);
    defer conn.write_mutex.unlock(s.io);
    try Rpc.writeRecord(&conn.writer.interface, w.written());
    back.seq +%= 1;
    back.busy = true;
    d.state = .recalled;
    log("  CB_RECALL delegation {d} \"{s}\" -> clientid {x}, backchannel seq {d}, xid {x}", .{ i, d.fh.label(), d.clientid, back.seq, s.next_cb_xid });
}

/// Send the next recall this client is owed, if its backchannel slot
/// is free. A client with no backchannel cannot be asked, so its
/// delegation is revoked on the spot (§10.4.5). Called under the lock.
pub fn sendRecalls(s: *Server, clientid: u64) void {
    const client = s.findClient(clientid);
    const session = if (client) |c| (if (c.session) |*session| session else null) else null;
    for (&s.delegs, 0..) |*entry, i| {
        const d = &(entry.* orelse continue);
        if (d.clientid != clientid or d.state != .breaking) continue;
        const back = if (session) |x| &x.back else null;
        if (back == null or back.?.conn == null) {
            log("  delegation {d} revoked: clientid {x} has no backchannel", .{ i, clientid });
            s.freeDeleg(i);
            continue;
        }
        if (back.?.busy) return; // the reply to the last callback sends the next one
        s.callRecall(session.?, d, i) catch |err| {
            log("  CB_RECALL for delegation {d} not sent ({t}); revoked", .{ i, err });
            s.freeDeleg(i);
            continue;
        };
        return;
    }
}

/// A reply on a connection is the client answering a callback: free
/// the backchannel slot and send whatever recall is waiting for it.
pub fn callbackReply(s: *Server, conn: *Connection, record: []const u8) void {
    s.hold();
    defer s.release();
    var r: Xdr.Reader = .{ .buf = record };
    const xid = r.word() catch 0;
    _ = r.word() catch 0; // REPLY
    var heard = false;
    if (r.word() catch 1 != @backingInt(Rpc.ReplyStat.accepted)) {
        const why = r.word() catch 0; // reject_stat
        const auth = r.word() catch 0; // auth_stat, for AUTH_ERROR
        log("callback reply xid {x}: denied, reject_stat {d} auth_stat {d}", .{ xid, why, auth });
    } else {
        _ = r.word() catch 0; // verifier flavor
        _ = r.bytes() catch "";
        const accept = r.word() catch 1;
        const status = if (accept == 0) r.word() catch 0 else 0;
        log("callback reply xid {x}: accept_stat {d}, CB_COMPOUND status {d}", .{ xid, accept, status });
        // 0: the client is returning it; NFS4ERR_BADHANDLE: it holds no
        // delegation on that handle any more (nfs4_callback_recall)
        heard = accept == 0 and (status == 0 or status == @backingInt(Status.badhandle));
    }
    for (&s.clients) |*entry| {
        const c = &(entry.* orelse continue);
        const session = &(c.session orelse continue);
        if (session.back.conn != conn) continue;
        session.back.busy = false;
        if (heard) s.releaseNameless(c.clientid);
        s.sendRecalls(c.clientid);
    }
}

/// A recalled delegation on an inode with no name left cannot come
/// back: the client returns a delegation with PUTFH of its handle,
/// GETATTR and DELEGRETURN, and PUTFH answers NFS4ERR_STALE for an
/// inode whose link count is 0 (unlinked, or renamed over), so
/// DELEGRETURN never runs. The client has answered the recall, so
/// barge lets go now. A rename away, of the file or a folder above it,
/// keeps the handle good, and the return arrives as usual.
pub fn releaseNameless(s: *Server, clientid: u64) void {
    for (&s.delegs, 0..) |*entry, i| {
        const d = entry.* orelse continue;
        if (d.clientid != clientid or d.state != .recalled) continue;
        const st = Export.statAt(d.file.handle, "") catch continue;
        if (st.nlink != 0) continue;
        log("  delegation {d} on \"{s}\" released, {d} ms after {s}: the inode has no name left, so the client cannot return it", .{ i, d.fh.label(), s.millis() - d.since, d.why });
        s.freeDeleg(i);
    }
}

/// The laundromat's other job. A lease the kernel is breaking whose
/// signal never arrived (the real-time queue has a limit) is recalled
/// now, and so is a file whose change time moved without an inotify
/// event (the event queue has a limit too); a recall unanswered for a
/// whole lease is revoked (§10.4.5). Called under the lock.
pub fn sweepDelegs(s: *Server) void {
    const linux = std.os.linux;
    const t = s.millis();
    for (&s.delegs, 0..) |*entry, i| {
        const d = entry.* orelse continue;
        if (d.state == .held) {
            // F_GETLEASE answers F_UNLCK for a lease that is being broken
            if (linux.fcntl(d.file.handle, linux.F.GETLEASE, 0) == linux.F.UNLCK) {
                s.leaseBroken(d.file.handle);
            } else if (inodeOf(d.file)) |current| {
                if (current.ctime.sec != d.ctime.sec or current.ctime.nsec != d.ctime.nsec) s.fileChanged(d.watch, "changed, seen by the sweep");
            }
            continue;
        }
        if (t - d.since <= @as(i64, s.limits.lease) * 1000) continue;
        log("  delegation {d} on \"{s}\" revoked: recalled {d} ms ago and not returned", .{ i, d.fh.label(), t - d.since });
        s.freeDeleg(i);
    }
}

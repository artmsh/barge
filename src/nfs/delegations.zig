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
    if (!delegations or !s.delegations_enabled) return null;
    const i = for (&s.delegs, 0..) |*entry, i| {
        if (entry.* == null) break i;
    } else return null;
    const exp = s.exports.byHandle(fh) orelse return null;
    const file = exp.openFile(s.io, fh) catch return null;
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
        if (session.back.conn == conn) s.loseBackchannel(session);
    }
}

/// The session's backchannel connection is gone, closed or replaced by
/// BIND_CONN_TO_SESSION. The program and the slot's sequence id stay
/// with the session: the client's callback slot outlives the
/// connection. A recall out without its reply goes back to waiting,
/// with the sequence id it went with, so the next connection carries
/// the same CB_SEQUENCE: new to a client that never got it, a retry
/// (answered NFS4ERR_RETRY_UNCACHED_REP) to one that did. One sequence
/// id further would be NFS4ERR_SEQ_MISORDERED to the first, and the
/// slot would stay misordered for good. Called under the lock.
pub fn loseBackchannel(s: *Server, session: *Session) void {
    const back = &session.back;
    back.conn = null;
    if (back.busy) if (requeue(s, back)) |i| {
        back.seq -%= 1;
        log("  delegation {d}: its CB_RECALL lost the connection before a reply; sent again on the next one", .{i});
    };
    back.busy = false;
    back.pending = null;
    back.not_before = 0;
    back.backoff = 0;
}

/// The recall out on this backchannel goes back to waiting, if its
/// delegation is still the one it was sent for; returns its index.
/// The delegation keeps its `since`, so the sweep still revokes it a
/// lease after the first recall.
fn requeue(s: *Server, back: *Server.Backchannel) ?usize {
    const i = back.pending orelse return null;
    const d = &(s.delegs[i] orelse return null);
    if (d.gen != back.pending_gen or d.state != .recalled) return null;
    d.state = .breaking;
    return i;
}

/// Hold this backchannel's callbacks for `ms`; the recaller thread
/// sends them when the time is up (recallsDue). Called under the lock.
pub fn recallLater(s: *Server, back: *Server.Backchannel, ms: u32) void {
    back.not_before = s.millis() + ms;
    if (delegations and s.wake >= 0) {
        const one: u64 = 1;
        _ = std.os.linux.write(s.wake, std.mem.asBytes(&one), 8);
    }
}

/// Send the recalls whose wait is over. Returns when the next one is
/// due, 0 for none. The recaller thread calls it, under the lock.
pub fn recallsDue(s: *Server) i64 {
    const t = s.millis();
    var next: i64 = 0;
    for (&s.clients) |*entry| {
        const c = &(entry.* orelse continue);
        const session = &(c.session orelse continue);
        const at = session.back.not_before;
        if (at == 0) continue;
        if (at <= t) {
            session.back.not_before = 0;
            s.sendRecalls(c.clientid);
        } else if (next == 0 or at < next) next = at;
    }
    return next;
}

/// A read delegation for `fh`, if the client wants one, has a
/// backchannel to recall it over, and the kernel grants barge a read
/// lease on the file, which it refuses while anyone has it open for
/// writing. A client holding one already gets the same one again.
pub fn grant(s: *Server, fh: Export.Fh, want: u32, seq: *Sequenced) ?usize {
    if (!delegations or !s.delegations_enabled) return null;
    switch (want) {
        0, 0x100, 0x300 => {}, // no preference, WANT_READ_DELEG, WANT_ANY_DELEG
        else => return null, // WANT_NO_DELEG, WANT_WRITE_DELEG, WANT_CANCEL
    }
    const client = s.findClient(seq.clientid) orelse return null;
    const session = &(client.session orelse return null);
    const back = &session.back;
    if (back.conn == null) return null;
    const open_seq = if (seq.slot) |slot| if (slot < session.slots.len) session.slots[slot].seq else 0 else 0;
    var free: ?usize = null;
    for (&s.delegs, 0..) |*entry, i| {
        const d = &(entry.* orelse {
            if (free == null) free = i;
            continue;
        });
        if (d.state == .revoked) continue;
        if (d.fh.eql(&fh)) {
            if (d.clientid == seq.clientid and d.state == .held) {
                d.open_slot = seq.slot;
                d.open_seq = open_seq;
                return i;
            }
            if (d.state != .held) return null; // a recall is under way; no new delegations until it is done
        }
    }
    const i = free orelse return null;
    // a delegation lets its client open without asking, so not past a deny
    if (s.shareConflict(fh, 0x1, 0, seq.clientid)) return null;
    const exp = s.exports.byHandle(fh) orelse return null;
    const file = exp.openFile(s.io, fh) catch return null;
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
    s.delegs[i] = .{ .fh = fh, .gen = s.next_gen, .clientid = seq.clientid, .file = file, .open_slot = seq.slot, .open_seq = open_seq, .watch = watch.?, .ctime = inode.?.ctime };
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
    const st = Export.statAt(file.handle, "") catch return null;
    return .{ .ino = st.ino, .ctime = st.ctime };
}

fn releaseFile(s: *Server, i: usize) void {
    const d = &(s.delegs[i] orelse return);
    if (d.file) |file| {
        file.close(s.io);
        d.file = null;
    }
    const watch = d.watch;
    d.watch = -1;
    if (!delegations or watch < 0) return;
    // closing the descriptor does not remove the watch, and another
    // live delegation on the same inode may still need it
    for (&s.delegs) |*entry| if (entry.*) |other| if (other.state != .revoked and other.watch == watch) return;
    _ = std.os.linux.inotify_rm_watch(s.notify, watch);
}

/// Give up delegation `i`: closing the descriptor ends the lease, and
/// the writer the kernel was holding up goes ahead.
pub fn freeDeleg(s: *Server, i: usize) void {
    releaseFile(s, i);
    s.delegs[i] = null;
}

fn slotRetired(c: *const Server.Client, d: *const Deleg) bool {
    const slot_id = d.open_slot orelse return false;
    const session = &(c.session orelse return true);
    if (slot_id >= session.slots.len) return true;
    return session.slots[slot_id].seq != d.open_seq;
}

/// Revoke delegation `i`: release its kernel lease and inotify watch,
/// and park the record as `.revoked` unless its CB_RECALL was already
/// rejected after the granting OPEN's session slot moved on.
pub fn revokeDeleg(s: *Server, i: usize) void {
    const d = &(s.delegs[i] orelse return);
    if (d.recall_rejected) {
        log("  delegation {d} on \"{s}\" freed on revocation: CB_RECALL was rejected after its OPEN slot retired", .{ i, d.fh.label() });
        s.freeDeleg(i);
        return;
    }
    releaseFile(s, i);
    d.state = .revoked;
    d.revoked_at = s.millis();
    if (d.since == 0) d.since = d.revoked_at;
    if (d.why.len == 0) d.why = "it was revoked";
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
    const i = switch (s.findDeleg(sid, fh, seq.clientid)) {
        .active, .revoked => |i| i,
        .none => {
            log("  DELEGRETURN \"{s}\" with a stateid that is not ours, or not this client's -> bad_stateid", .{fh.label()});
            return result(w, .delegreturn, .bad_stateid);
        },
    };
    const d = s.delegs[i].?;
    switch (d.state) {
        .held => log("  DELEGRETURN \"{s}\" delegation {d}, not recalled", .{ fh.label(), i }),
        .revoked => log("  DELEGRETURN \"{s}\" revoked delegation {d}, {d} ms after {s}", .{ fh.label(), i, s.millis() - d.since, d.why }),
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
        const file = d.file orelse continue;
        if (file.handle != fd or d.state != .held) continue;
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
    try encodeRecall(s, session, d, i, &w);
    conn.write_mutex.lockUncancelable(s.io);
    defer conn.write_mutex.unlock(s.io);
    try Rpc.writeRecord(&conn.writer.interface, w.written());
    back.seq +%= 1;
    back.busy = true;
    back.pending = i;
    back.pending_gen = d.gen;
    d.state = .recalled;
    log("  CB_RECALL delegation {d} \"{s}\" -> clientid {x}, backchannel seq {d}, xid {x}", .{ i, d.fh.label(), d.clientid, back.seq, s.next_cb_xid });
}

/// Encode the actual RPC callback, shared by transport and wire regression tests.
pub fn encodeRecall(s: *Server, session: *Session, d: *Deleg, i: usize, w: *Xdr.Writer) !void {
    const back = &session.back;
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
    try w.word(session.minor);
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
    try s.writeDelegStateid(w, i);
    try w.word(0); // truncate: false
    try w.bytes(d.fh.wire());
}

/// Send the next recall this client is owed, if its backchannel slot
/// is free. A client with no backchannel cannot be asked, so its
/// delegation is revoked on the spot (§10.4.5), unless SEQUENCE is
/// telling it CB_PATH_DOWN: that client binds a new connection with
/// BIND_CONN_TO_SESSION, and the recall waits for it, a lease at most
/// (sweepDelegs). Called under the lock.
pub fn sendRecalls(s: *Server, clientid: u64) void {
    const client = s.findClient(clientid);
    const session = if (client) |c| (if (c.session) |*session| session else null) else null;
    const rebinds = if (client) |c| s.statusFlags(c) & protocol.nfs4.seq4_status_cb_path_down != 0 else false;
    for (&s.delegs, 0..) |*entry, i| {
        const d = &(entry.* orelse continue);
        if (d.clientid != clientid or d.state != .breaking) continue;
        const back = if (session) |x| &x.back else null;
        if (rebinds) {
            log("  delegation {d}: clientid {x} has lost its backchannel; the recall waits for BIND_CONN_TO_SESSION", .{ i, clientid });
            return;
        }
        if (back == null or back.?.conn == null) {
            log("  delegation {d} on \"{s}\" revoked: clientid {x} has no backchannel", .{ i, d.fh.label(), clientid });
            s.revokeDeleg(i);
            continue;
        }
        if (back.?.busy) return; // the reply to the last callback sends the next one
        if (back.?.not_before != 0) return; // recallsDue sends it
        s.callRecall(session.?, d, i) catch |err| {
            s.loseBackchannel(session.?);
            const tells_down = s.statusFlags(client.?) & protocol.nfs4.seq4_status_cb_path_down != 0;
            if (tells_down) {
                log("  CB_RECALL for delegation {d} not sent ({t}); clientid {x} notified CB_PATH_DOWN", .{ i, err, clientid });
                return;
            }
            log("  CB_RECALL for delegation {d} on \"{s}\" not sent ({t}); revoked", .{ i, d.fh.label(), err });
            s.revokeDeleg(i);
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
    var rejected = false;
    var unmoved = false;
    var delay = false;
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
        // NFS4ERR_BADHANDLE: the client holds no delegation on that handle
        // any more (nfs4_callback_recall); BAD_STATEID: it holds no delegation
        // on that stateid any more; 0 means DELEGRETURN is coming, so keep
        // the unlinked delegation live until DELEGRETURN or revocation (#23).
        rejected = accept == 0 and (status == @backingInt(Status.badhandle) or status == @backingInt(Status.bad_stateid));
        heard = accept == 0 and status == @backingInt(Status.badhandle);
        if (accept == 0) {
            _ = r.bytes() catch ""; // tag
            const ran = r.word() catch 0;
            _ = r.word() catch 0; // CB_SEQUENCE
            const seq_status = if (ran > 0) r.word() catch 0 else 0;
            // §20.9.3: a CB_SEQUENCE that fails leaves the slot as it was,
            // so the next call takes the same sequence id again. A retry
            // the client recognises (RETRY_UNCACHED_REP, SEQ_FALSE_RETRY)
            // is the slot's own id: it moved the first time.
            const replay = seq_status == @backingInt(Status.retry_uncached_rep) or seq_status == @backingInt(Status.seq_false_retry);
            unmoved = ran == 0 or (seq_status != 0 and !replay);
            // Linux drains its callback slot table while BIND_CONN_TO_SESSION
            // is out, and answers any callback then with NFS4ERR_DELAY
            delay = status == @backingInt(Status.delay);
        }
    }
    for (&s.clients) |*entry| {
        const c = &(entry.* orelse continue);
        const session = &(c.session orelse continue);
        if (session.back.conn != conn) continue;
        const back = &session.back;
        back.busy = false;
        if (unmoved) back.seq -%= 1;
        if (delay) {
            if (requeue(s, back)) |i| {
                back.backoff = if (back.backoff == 0) 100 else @min(2 * back.backoff, 2000);
                log("  delegation {d}: clientid {x} said NFS4ERR_DELAY; recalling again in {d} ms", .{ i, c.clientid, back.backoff });
                s.recallLater(back, back.backoff);
            }
        } else back.backoff = 0;
        if (rejected) {
            if (back.pending) |pi| {
                if (s.delegs[pi]) |*d| {
                    if (d.gen == back.pending_gen and d.state == .recalled and slotRetired(c, d)) {
                        d.recall_rejected = true;
                    }
                }
            }
        }
        back.pending = null;
        if (heard) s.releaseNameless(c.clientid);
        s.sendRecalls(c.clientid);
    }
}

/// A recalled delegation whose client answered NFS4ERR_BADHANDLE will
/// never get a DELEGRETURN: the client already dropped that handle, so
/// barge lets go now if the inode has no name left.
pub fn releaseNameless(s: *Server, clientid: u64) void {
    for (&s.delegs, 0..) |*entry, i| {
        const d = entry.* orelse continue;
        if (d.clientid != clientid or d.state != .recalled) continue;
        const file = d.file orelse continue;
        const st = Export.statAt(file.handle, "") catch continue;
        if (st.nlink != 0) continue;
        log("  delegation {d} on \"{s}\" released, {d} ms after {s}: the inode has no name left, so the client cannot return it", .{ i, d.fh.label(), s.millis() - d.since, d.why });
        s.freeDeleg(i);
    }
}

/// The laundromat's other job. A lease the kernel is breaking whose
/// signal never arrived (the real-time queue has a limit) is recalled
/// now, and so is a file whose change time moved without an inotify
/// event (the event queue has a limit too); a recall unanswered for a
/// whole lease is revoked (§10.4.5), parked as `.revoked` until
/// DELEGRETURN/FREE_STATEID or `courtesy_leases` leases (kept past
/// `courtesy_leases` for `apple.com` until DELEGRETURN or client
/// release). Called under the lock.
pub fn sweepDelegs(s: *Server) void {
    const t = s.millis();
    for (&s.delegs, 0..) |*entry, i| {
        const d = entry.* orelse continue;
        if (d.state == .held) {
            if (delegations) {
                const linux = std.os.linux;
                const file = d.file orelse continue;
                // F_GETLEASE answers F_UNLCK for a lease that is being broken
                if (linux.fcntl(file.handle, linux.F.GETLEASE, 0) == linux.F.UNLCK) {
                    s.leaseBroken(file.handle);
                } else if (inodeOf(file)) |current| {
                    if (current.ctime.sec != d.ctime.sec or current.ctime.nsec != d.ctime.nsec) s.fileChanged(d.watch, "changed, seen by the sweep");
                }
            }
            continue;
        }
        if (d.state == .revoked) {
            const client = s.findClient(d.clientid);
            if (client == null or client.?.seq_flags) {
                if (t - d.revoked_at > @as(i64, Server.courtesy_leases) * s.limits.lease * 1000) {
                    log("  revoked delegation {d} on \"{s}\" dropped after {d} leases", .{ i, d.fh.label(), Server.courtesy_leases });
                    s.freeDeleg(i);
                }
            }
            continue;
        }
        if (t - d.since <= @as(i64, s.limits.lease) * 1000) continue;
        log("  delegation {d} on \"{s}\" revoked: recalled {d} ms ago and not returned", .{ i, d.fh.label(), t - d.since });
        s.revokeDeleg(i);
    }
}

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
    } else if (back.call_len != 0) {
        back.seq -%= 1; // it never went out
    };
    back.call_len = 0;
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
        if (s.exports.sameFile(&d.fh, &fh)) {
            if (d.clientid == seq.clientid and d.state == .held and d.fh.eql(&fh)) {
                d.open_slot = seq.slot;
                d.open_seq = open_seq;
                return i;
            }
            if (d.state != .held) return null; // a recall is under way; no new delegations until it is done
        }
    }
    const i = free orelse return null;
    if (delegationBlocked(s, fh)) {
        log("  OPEN \"{s}\": recalled for another's change in the last {d} s -> no delegation", .{ fh.label(), Server.recalled_hold_ms / 1000 });
        return null;
    }
    // a delegation lets its client open without asking, so not past a deny
    if (s.shareConflict(fh, 0x1, 0)) return null;
    const exp = s.exports.byHandle(fh) orelse return null;
    const file = exp.openFile(s.io, fh) catch return null;
    if (!lease(file)) {
        log("  OPEN \"{s}\": the kernel refused a read lease, someone has it open for writing -> no delegation", .{fh.label()});
        file.close(s.io);
        return null;
    }
    const inode = seenOf(file);
    const watch = s.watchInode(file);
    if (inode == null or watch == null) {
        log("  OPEN \"{s}\": no inotify watch on the file -> no delegation", .{fh.label()});
        file.close(s.io);
        return null;
    }
    s.delegs[i] = .{ .fh = fh, .gen = s.next_gen, .clientid = seq.clientid, .file = file, .open_slot = seq.slot, .open_seq = open_seq, .watch = watch.?, .seen = inode.? };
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

/// The inode `file` holds as Seen records it: fstatat64 with
/// AT_EMPTY_PATH, the same syscall and record as Export.stat.
pub fn seenOf(file: Io.File) ?Server.Seen {
    const st = Export.statAt(file.handle, "") catch return null;
    return .of(st);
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
        blockDelegations(s, d.fh);
        log("lease on \"{s}\" broken: someone opened it for writing; recalling delegation {d}", .{ d.fh.label(), i });
        s.sendRecalls(d.clientid);
        return;
    }
}

/// The inode behind watch `wd` changed in a way no lease sees: it was
/// renamed, or its link count, mode or times moved, which is also how
/// a rename over it and an unlink of it look from the old inode.
/// Every delegation on that inode is recalled, unless the change is one
/// barge already counted: its holder's, in flight, or an inode still as
/// recorded at the grant or after the holder's last change, which an
/// event queued before the grant also finds (dk 1931). Called under the
/// lock.
pub fn fileChanged(s: *Server, wd: i32, what: []const u8) void {
    notifyChanged(s, wd, what, false);
}

/// A rename may leave the entire snapshot unchanged in one ctime tick.
pub fn fileMoved(s: *Server, wd: i32) void {
    notifyChanged(s, wd, "was renamed", true);
}

fn notifyChanged(s: *Server, wd: i32, what: []const u8, moved: bool) void {
    for (&s.delegs, 0..) |*entry, i| {
        const d = &(entry.* orelse continue);
        if (d.watch != wd or d.state != .held) continue;
        if (d.own > 0 or (!moved and counted(d))) {
            log("\"{s}\" {s} by the holder of delegation {d}; kept", .{ d.fh.label(), what, i });
            continue;
        }
        d.state = .breaking;
        d.since = s.millis();
        d.why = "the file changed";
        blockDelegations(s, d.fh);
        log("\"{s}\" {s}; recalling delegation {d}", .{ d.fh.label(), what, i });
        s.sendRecalls(d.clientid);
    }
}

/// Whether a change seen on delegation `d`'s file is one barge already
/// counted in the inode snapshot.
fn counted(d: *const Deleg) bool {
    const file = d.file orelse return false;
    const now = seenOf(file) orelse return false;
    return now.eql(d.seen);
}

/// A change a client makes to a file through barge, from changeBegin to
/// changeEnd: the holder's own delegation it counts as the holder's, if any.
/// `t` is the entry in `changing` that counts it.
pub const Change = struct { i: ?usize = null, gen: u32 = 0, t: ?usize = null };

/// A delegation on `fh` was recalled because someone other than its
/// holder changed the file: no new one is granted on it for
/// recalled_hold_ms, as nfsd's block_delegations arranges. Without that a
/// client that keeps reopening the file gets a fresh delegation each
/// time, and another client's RENAME or REMOVE, answered NFS4ERR_DELAY
/// until the file has none, can wait for as long as that goes on.
fn blockDelegations(s: *Server, fh: Export.Fh) void {
    const now = s.millis();
    const until = now + Server.recalled_hold_ms;
    var spare: ?usize = null;
    for (&s.recalled_files, 0..) |*entry, k| {
        if (entry.*) |*r| {
            if (s.exports.sameFile(&r.fh, &fh)) {
                r.until = until;
                return;
            }
            if (r.until <= now and spare == null) spare = k;
        } else if (spare == null) spare = k;
    }
    // a full ring of live hold-offs gives up its oldest slot in turn
    const k = spare orelse blk: {
        const k = s.next_recalled_file;
        s.next_recalled_file = (k + 1) % Server.max_recalled_files;
        break :blk k;
    };
    s.recalled_files[k] = .{ .fh = fh, .until = until };
}

/// Whether `fh` was recalled for another's change within recalled_hold_ms.
fn delegationBlocked(s: *Server, fh: Export.Fh) bool {
    const now = s.millis();
    for (&s.recalled_files) |*entry| if (entry.*) |r| if (r.until > now and s.exports.sameFile(&r.fh, &fh)) return true;
    return false;
}

/// Whether a client other than `clientid` has a change to `fh` in flight.
fn othersChanging(s: *const Server, fh: Export.Fh, clientid: u64) bool {
    for (&s.changing) |*entry| if (entry.*) |c| if (c.clientid != clientid and s.exports.sameFile(&c.fh, &fh)) return true;
    return false;
}

/// Whether any client has a change to `fh` in flight: OPEN grants no
/// delegation then, since a change that began before the grant, such as
/// a WRITE with the bypass stateid, does not see the new lease. Called
/// under the lock.
pub fn changingNow(s: *const Server, fh: Export.Fh) bool {
    for (&s.changing) |*entry| if (entry.*) |c| if (s.exports.sameFile(&c.fh, &fh)) return true;
    return false;
}

/// Counts a change by `clientid` to `fh`; a full table is NFS4ERR_DELAY.
fn track(s: *Server, fh: Export.Fh, clientid: u64) error{WouldBlock}!usize {
    var free: ?usize = null;
    for (&s.changing, 0..) |*entry, t| {
        if (entry.*) |*c| {
            if (c.clientid == clientid and c.fh.eql(&fh)) {
                c.n += 1;
                return t;
            }
        } else if (free == null) free = t;
    }
    const t = free orelse return error.WouldBlock;
    s.changing[t] = .{ .fh = fh, .clientid = clientid, .n = 1 };
    return t;
}

/// Whether any delegation is live. Called under the lock.
pub fn hasDelegs(s: *const Server) bool {
    if (!delegations) return false;
    for (&s.delegs) |entry| if (entry) |d| if (d.state != .revoked) return true;
    return false;
}

/// Recall the delegations clients other than `clientid` hold on the file,
/// through whichever export, for something it is about to do, and hold off
/// new ones. Whether there were any: then it waits (NFS4ERR_DELAY).
/// Called under the lock.
pub fn recallOthers(s: *Server, fh: Export.Fh, clientid: u64, why: []const u8) bool {
    if (!delegations) return false;
    var others = false;
    for (&s.delegs, 0..) |*entry, i| {
        const d = &(entry.* orelse continue);
        if (d.state == .revoked or d.clientid == clientid or !s.exports.sameFile(&d.fh, &fh)) continue;
        others = true;
        if (d.state != .held) continue;
        d.state = .breaking;
        d.since = s.millis();
        d.why = why;
        log("\"{s}\": {s}; recalling delegation {d}", .{ d.fh.label(), why, i });
        s.sendRecalls(d.clientid);
    }
    if (others) blockDelegations(s, fh);
    return others;
}

/// Client `clientid` is about to change `fh` through barge (WRITE,
/// SETATTR, RENAME...). Another client's delegation on the file is
/// recalled here and the change waits (error.WouldBlock, NFS4ERR_DELAY),
/// as nfsd breaks delegations in notify_change, vfs_rename, vfs_link and
/// vfs_unlink: a RENAME, LINK or SETATTR of mode breaks no lease, and its
/// inotify event could otherwise land inside the holder's next change and
/// be taken for the holder's. The holder's own held delegation counts the
/// change as its own (`own`); a `data` change also lifts its kernel lease
/// until changeEnd, so that barge's open for writing does not break it.
/// The holder's change waits while another client's change to the file
/// is in flight, one that began before the delegation existed. A holder
/// whose delegation is already being recalled writes its cached data
/// back: barge lets go of that lease for good, as nfsd lets the holder's
/// writes past its own pending lease break (dk 1931). Called under the lock.
pub fn changeBeginLocked(s: *Server, fh: Export.Fh, clientid: u64, kind: Server.ChangeKind) error{WouldBlock}!Change {
    if (!delegations or !s.delegations_enabled) return .{};
    if (recallOthers(s, fh, clientid, "another client changed the file")) return error.WouldBlock;
    var mine: ?usize = null;
    var recalling: ?usize = null;
    for (&s.delegs, 0..) |*entry, i| {
        const d = &(entry.* orelse continue);
        if (d.state == .revoked or d.clientid != clientid or !s.exports.sameFile(&d.fh, &fh)) continue;
        if (d.state == .held) mine = i else recalling = i;
    }
    if (mine != null and othersChanging(s, fh, clientid)) return error.WouldBlock;
    const t = try track(s, fh, clientid);
    if (recalling) |r| if (kind == .data and !s.delegs[r].?.unleased) {
        unlease(&s.delegs[r].?);
        log("  delegation {d} on \"{s}\" is being recalled and its holder writes the file back; lease let go", .{ r, fh.label() });
    };
    const i = mine orelse return .{ .t = t };
    const d = &s.delegs[i].?;
    if (kind == .data and !d.unleased) {
        unlease(d);
        log("  delegation {d} on \"{s}\": its holder writes the file; lease lifted", .{ i, d.fh.label() });
    }
    d.own += 1;
    return .{ .i = i, .gen = d.gen, .t = t };
}

fn unlease(d: *Deleg) void {
    if (d.file) |file| _ = std.os.linux.fcntl(file.handle, std.os.linux.F.SETLEASE, std.os.linux.F.UNLCK);
    d.unleased = true;
}

/// The change changeBeginLocked began is over. The inode as it is now is
/// recorded as counted, and once no change of the holder's is in flight
/// a lifted lease is taken again. The kernel refuses it while someone
/// else has the file open for writing: that writer is the conflict, and
/// the delegation is recalled. A holder that removed the file's last
/// name holds a delegation on an inode only barge's descriptor keeps:
/// it is recalled, without holding off new grants, so that the client
/// returns it and the space is freed (dk 1931). Called under the lock.
pub fn changeEndLocked(s: *Server, c: Change) void {
    if (!delegations) return;
    if (c.t) |t| if (s.changing[t]) |*entry| {
        entry.n -= 1;
        if (entry.n == 0) s.changing[t] = null;
    };
    const i = c.i orelse return;
    const d = &(s.delegs[i] orelse return);
    if (d.gen != c.gen or d.own == 0) return;
    d.own -= 1;
    const file = d.file orelse return;
    if (seenOf(file)) |now| d.seen = now;
    if (d.state != .held) return;
    if (d.seen.nlink == 0) {
        d.state = .breaking;
        d.since = s.millis();
        d.why = "its holder removed the file";
        log("\"{s}\" has no name left after its holder's change; recalling delegation {d}", .{ d.fh.label(), i });
        s.sendRecalls(d.clientid);
        return;
    }
    if (d.own != 0 or !d.unleased) return;
    if (lease(file)) {
        d.unleased = false;
        return;
    }
    d.state = .breaking;
    d.since = s.millis();
    d.why = "someone else had it open for writing";
    blockDelegations(s, d.fh);
    log("lease on \"{s}\" not taken back after its holder's change: someone else has it open for writing; recalling delegation {d}", .{ d.fh.label(), i });
    s.sendRecalls(d.clientid);
}

/// changeBeginLocked for an operation that runs outside the lock.
pub fn changeBegin(s: *Server, fh: Export.Fh, clientid: u64, kind: Server.ChangeKind) error{WouldBlock}!Change {
    if (!delegations) return .{};
    s.hold();
    defer s.release();
    return changeBeginLocked(s, fh, clientid, kind);
}

/// changeEndLocked for an operation that runs outside the lock.
pub fn changeEnd(s: *Server, c: Change) void {
    if (!delegations or (c.i == null and c.t == null)) return;
    s.hold();
    defer s.release();
    changeEndLocked(s, c);
}

/// CB_COMPOUND { CB_SEQUENCE, CB_RECALL } on the session's
/// backchannel: an RPC call from the server, on the client's own
/// connection, written between the replies to its requests. It is only
/// left here for that connection's thread to write (sendCalls): a client
/// that stops reading holds up whoever writes to it, for as long as it
/// likes, and under the server lock that would be every client (dk 2088).
pub fn callRecall(s: *Server, session: *Session, d: *Deleg, i: usize) void {
    const back = &session.back;
    var w: Xdr.Writer = .{ .buf = &back.call };
    encodeRecall(s, session, d, i, &w) catch unreachable; // under 300 bytes with the largest handle
    back.call_len = @intCast(w.pos);
    back.xid = s.next_cb_xid;
    back.sent = s.millis();
    back.seq +%= 1;
    back.busy = true;
    back.pending = i;
    back.pending_gen = d.gen;
    d.state = .recalled;
    log("  CB_RECALL delegation {d} \"{s}\" -> clientid {x}, backchannel seq {d}, xid {x}", .{ i, d.fh.label(), d.clientid, back.seq, s.next_cb_xid });
    back.conn.?.calls.set(s.io);
}

/// What the connection's own thread does while its workers run: write the
/// callbacks left for it, with the server lock released.
pub fn sendCalls(s: *Server, conn: *Connection) void {
    var buf: [512]u8 = undefined;
    while (true) {
        conn.calls.waitUncancelable(s.io);
        conn.calls.reset(); // before the look, so that a call left after it sets it again
        if (conn.closing.load(.acquire)) return;
        while (takeCall(s, conn, &buf)) |record| {
            conn.sendCallback(record) catch |err| {
                callFailed(s, conn, std.mem.readInt(u32, record[0..4], .big), err);
                return conn.fail(err);
            };
        }
    }
}

fn takeCall(s: *Server, conn: *Connection, buf: *[512]u8) ?[]const u8 {
    s.hold();
    defer s.release();
    for (&s.clients) |*entry| {
        const c = &(entry.* orelse continue);
        const back = &(c.session orelse continue).back;
        if (back.conn != conn or back.call_len == 0) continue;
        const record = buf[0..back.call_len];
        @memcpy(record, back.call[0..record.len]);
        back.call_len = 0;
        back.taken = back.xid;
        return record;
    }
    return null;
}

/// A callback could not be written: the connection is no backchannel any
/// more. Its recalls wait for the next, or, where the client cannot be
/// told to bind one, are revoked now (sendRecalls).
pub fn callFailed(s: *Server, conn: *Connection, xid: u32, err: anyerror) void {
    s.hold();
    defer s.release();
    for (&s.clients) |*entry| {
        const c = &(entry.* orelse continue);
        const session = &(c.session orelse continue);
        if (session.back.conn != conn) continue;
        log("  CB_RECALL to clientid {x} not sent ({t})", .{ c.clientid, err });
        const back = &session.back;
        if (back.taken == xid) { // the client cannot have run it: its sequence id is the next one's
            if (back.busy and back.xid == xid) back.call_len = 1 else back.seq -%= 1;
        }
        s.loseBackchannel(session);
        s.sendRecalls(c.clientid);
    }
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
        s.callRecall(session.?, d, i);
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
        const back = &session.back;
        // another session's, or the late reply to a callback given up on
        if (back.conn != conn or !back.busy or back.xid != xid) continue;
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
                    if (d.gen == back.pending_gen and d.state == .recalled) {
                        if (slotRetired(c, d)) d.recall_rejected = true;
                        if (heard) s.releaseNameless(pi);
                    }
                }
            }
        }
        back.pending = null;
        s.sendRecalls(c.clientid);
    }
}

/// A recalled delegation whose client answered its recall with
/// NFS4ERR_BADHANDLE will never get a DELEGRETURN: the client already
/// dropped that handle, so barge lets go now if the inode has no name left.
pub fn releaseNameless(s: *Server, i: usize) void {
    const d = &s.delegs[i].?;
    const file = d.file orelse return;
    const st = Export.statAt(file.handle, "") catch return;
    if (st.nlink != 0) return;
    log("  delegation {d} on \"{s}\" released, {d} ms after {s}: the inode has no name left, so the client cannot return it", .{ i, d.fh.label(), s.millis() - d.since, d.why });
    s.freeDeleg(i);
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
                // the holder is changing the file: its lease is lifted on purpose
                if (d.unleased) continue;
                if (linux.fcntl(file.handle, linux.F.GETLEASE, 0) == linux.F.UNLCK) {
                    s.leaseBroken(file.handle);
                } else if (seenOf(file)) |current| {
                    if (!current.eql(d.seen)) s.fileChanged(d.watch, "changed, seen by the sweep");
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
    // a callback nobody answered for a lease: its reply will not come, and
    // the one slot is needed for the client's next recall (dk 2088)
    for (&s.clients) |*entry| {
        const c = &(entry.* orelse continue);
        const back = &(c.session orelse continue).back;
        if (!back.busy or t - back.sent <= @as(i64, s.limits.lease) * 1000) continue;
        log("  callback xid {x} to clientid {x} unanswered for a lease: given up", .{ back.xid, c.clientid });
        if (back.call_len != 0) back.seq -%= 1; // it never went out
        back.call_len = 0;
        back.busy = false;
        back.pending = null;
        s.sendRecalls(c.clientid);
    }
}

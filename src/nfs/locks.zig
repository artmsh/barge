//! Byte-range locks (§9, §18.10-12), OPEN_DOWNGRADE (§18.18), and the
//! stateid housekeeping a 4.1 client sends during recovery: TEST_STATEID
//! (§18.48) and FREE_STATEID (§18.38). Locks live in barge's tables only:
//! they keep NFS clients from one another, not from processes on the NAS,
//! as an export's clients are the only writers barge is asked to order.
const std = @import("std");
const Xdr = @import("../xdr.zig");
const Export = @import("../export.zig");
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const Server = @import("server.zig");
const Status = protocol.Status;
const Sequenced = Server.Sequenced;
const Stateid = Server.Stateid;
const max_owner = Server.max_owner;
const max_opens = Server.max_opens;
const max_delegs = Server.max_delegs;
const max_locks = Server.max_locks;
const lock_base = Server.lock_base;
const opens = @import("opens.zig");
const readStateid = opens.readStateid;
const resolve = opens.resolve;
const compound = @import("compound.zig");
const result = compound.result;
const fsStatus = compound.fsStatus;

/// The last byte of a range of `length` bytes from `offset`; all
/// ones is "to the end of the file" (§18.10.3). Null for a range that
/// is empty or runs past 2^64 - 1, which is NFS4ERR_INVAL.
pub fn rangeLast(offset: u64, length: u64) ?u64 {
    if (length == 0) return null;
    if (length == std.math.maxInt(u64)) return std.math.maxInt(u64);
    return (std.math.add(u64, offset, length) catch return null) - 1;
}

fn overlaps(r: Server.Range, start: u64, last: u64) bool {
    return r.start <= last and start <= r.last;
}

/// Whether `l` is a lock state of this lock-owner on this file.
fn ownedBy(s: *Server, l: *const Server.LockState, fh: Export.Fh, clientid: u64, owner: []const u8) bool {
    return l.clientid == clientid and std.mem.eql(u8, l.owner[0..l.owner_len], owner) and s.exports.sameFile(&l.fh, &fh);
}

pub fn lockStateidOf(s: *Server, i: usize) Stateid {
    var sid: Stateid = .{ .seqid = s.locks[i].?.seqid, .other = undefined };
    std.mem.writeInt(u32, sid.other[0..4], @truncate(s.boot), .big);
    std.mem.writeInt(u32, sid.other[4..8], @intCast(lock_base + i), .big);
    std.mem.writeInt(u32, sid.other[8..12], s.locks[i].?.gen, .big);
    return sid;
}

/// The lock state a stateid names, by §8.2.4's checks.
pub fn lookupLock(s: *Server, sid: Stateid, fh: ?Export.Fh, clientid: u64) ?usize {
    const boot = std.mem.readInt(u32, sid.other[0..4], .big);
    const slot = std.mem.readInt(u32, sid.other[4..8], .big);
    const gen = std.mem.readInt(u32, sid.other[8..12], .big);
    if (boot != @as(u32, @truncate(s.boot)) or slot < lock_base or slot >= lock_base + max_locks) return null;
    const l = s.locks[slot - lock_base] orelse return null;
    if (l.gen != gen or l.clientid != clientid) return null;
    if (fh) |f| if (!l.fh.eql(&f)) return null;
    return slot - lock_base;
}

/// §8.2.2 for any stateid's seqid.
pub fn seqidStatus(given: u32, current: u32) Status {
    if (given == 0 or given == current) return .ok;
    const ahead: i32 = @bitCast(given -% current);
    return if (ahead < 0) .old_stateid else .bad_stateid;
}

fn bump(seqid: *u32) void {
    seqid.* = if (seqid.* == 0xffff_ffff) 1 else seqid.* + 1;
}

/// Whether lock state `i` holds any range.
pub fn holdsRanges(s: *Server, i: usize) bool {
    for (&s.ranges) |*entry| if (entry.*) |r| if (r.state == i) return true;
    return false;
}

pub fn freeLock(s: *Server, i: usize) void {
    for (&s.ranges) |*entry| if (entry.*) |r| if (r.state == i) {
        entry.* = null;
    };
    s.locks[i] = null;
}

/// Everything a client locked, at lease expiry or a dropped client.
pub fn dropLocks(s: *Server, clientid: u64) void {
    for (&s.locks, 0..) |*entry, i| if (entry.*) |l| if (l.clientid == clientid) s.freeLock(i);
}

/// The lock states made under open slot `open`: freed if none holds a
/// range; true if one does, and CLOSE is NFS4ERR_LOCKS_HELD (§18.2.3).
pub fn closeLocks(s: *Server, open: usize) bool {
    for (&s.locks, 0..) |*entry, i| if (entry.*) |l| if (l.open == open and s.holdsRanges(i)) return true;
    for (&s.locks, 0..) |*entry, i| if (entry.*) |l| if (l.open == open) s.freeLock(i);
    return false;
}

/// The first range on `fh` another lock-owner holds that refuses this
/// one: any overlap when either is a write lock. `mine` is the asking
/// owner's state, if it has one, and `clientid`/`owner` name it when it
/// has none (LOCKT).
pub fn conflict(s: *Server, fh: Export.Fh, start: u64, last: u64, write: bool, clientid: u64, owner: []const u8) ?Server.Range {
    scan: while (true) {
        for (&s.ranges) |*entry| {
            const r = entry.* orelse continue;
            if (!overlaps(r, start, last) or !(write or r.write)) continue;
            const l = &s.locks[r.state].?;
            if (!s.exports.sameFile(&l.fh, &fh) or ownedBy(s, l, fh, clientid, owner)) continue;
            // a courtesy client's lock gives way, and the client with it (posix_test_lock too)
            if (s.releaseCourtesy(l.clientid, "for a conflicting lock")) continue :scan;
            return r;
        }
        return null;
    }
}

/// Take [start, last] off every range the lock-owner of state `i` holds
/// on the file, under any of its opens: a byte has one lock of an owner's.
/// Splits a range that covers it on both sides. False when a split finds
/// no free range.
pub fn cut(s: *Server, i: usize, start: u64, last: u64) bool {
    const mine = &s.locks[i].?;
    for (&s.ranges) |*entry| {
        const r = entry.* orelse continue;
        if (!overlaps(r, start, last)) continue;
        if (r.state != i and !ownedBy(s, &s.locks[r.state].?, mine.fh, mine.clientid, mine.owner[0..mine.owner_len])) continue;
        if (r.start < start and r.last > last) {
            const slot = freeRange(s) orelse return false;
            s.ranges[slot] = .{ .state = r.state, .start = last + 1, .last = r.last, .write = r.write };
            entry.*.?.last = start - 1;
        } else if (r.start < start) {
            entry.*.?.last = start - 1;
        } else if (r.last > last) {
            entry.*.?.start = last + 1;
        } else entry.* = null;
    }
    return true;
}

/// A new lock state for `owner` under open slot `open`. While the
/// table is full, the courtesy client idle longest that holds a lock
/// state is released for one.
fn newLockState(s: *Server, fh: Export.Fh, clientid: u64, owner: []const u8, open: usize) ?usize {
    while (true) {
        for (&s.locks, 0..) |*entry, i| {
            if (entry.* != null) continue;
            entry.* = .{ .fh = fh, .gen = s.next_gen, .clientid = clientid, .owner = undefined, .owner_len = @intCast(owner.len), .open = open, .seqid = 0 };
            @memcpy(entry.*.?.owner[0..owner.len], owner);
            s.next_gen += 1;
            return i;
        }
        if (!s.releaseIdlest(.locks, clientid, "for a LOCK: all lock states in use")) return null;
    }
}

/// `cut`, then a free range for the new one. While the range table is
/// full, the courtesy client idle longest that holds a range is
/// released. A `cut` that stopped at a split is safe to repeat: what
/// it already took off no longer overlaps.
fn cutAndFree(s: *Server, i: usize, start: u64, last: u64, clientid: u64) ?usize {
    while (true) {
        if (s.cut(i, start, last)) if (freeRange(s)) |free| return free;
        if (!s.releaseIdlest(.ranges, clientid, "for a LOCK: the range table is full")) return null;
    }
}

fn freeRange(s: *Server) ?usize {
    for (&s.ranges, 0..) |*entry, i| if (entry.* == null) return i;
    return null;
}

fn writeDenied(w: *Xdr.Writer, s: *Server, r: Server.Range) !void {
    const l = s.locks[r.state].?;
    try w.hyper(r.start);
    try w.hyper(if (r.last == std.math.maxInt(u64)) std.math.maxInt(u64) else r.last - r.start + 1);
    try w.word(if (r.write) 2 else 1); // WRITE_LT or READ_LT
    try w.hyper(l.clientid);
    try w.bytes(l.owner[0..l.owner_len]);
}

fn writeSid(w: *Xdr.Writer, sid: Stateid) !void {
    try w.word(sid.seqid);
    try w.fixed(&sid.other);
}

/// LOCK (§18.10). A blocking lock type is answered like a plain one: a
/// conflict is NFS4ERR_DENIED, and the client polls.
pub fn lock(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const locktype = try r.word();
    const reclaim = try r.boolean();
    const offset = try r.hyper();
    const length = try r.hyper();
    const new_owner = try r.boolean();
    var open_sid: Stateid = undefined;
    var lock_sid: Stateid = undefined;
    var owner: []const u8 = "";
    if (new_owner) {
        _ = try r.word(); // open_seqid: ignored in 4.1, as OPEN's is
        open_sid = try readStateid(r);
        _ = try r.word(); // lock_seqid
        _ = try r.hyper(); // lock_owner4.clientid: the session's client is the owner's
        owner = try r.bytes();
        if (owner.len > max_owner) return result(w, .lock, .bad_stateid);
    } else {
        lock_sid = try readStateid(r);
        _ = try r.word(); // lock_seqid
    }
    const fh = current orelse return result(w, .lock, .nofilehandle);
    if (locktype < 1 or locktype > 4) return result(w, .lock, .inval);
    const write = locktype == 2 or locktype == 4;
    const last = rangeLast(offset, length) orelse return result(w, .lock, .inval);
    const client = s.findClient(seq.clientid) orelse return result(w, .lock, .stale_clientid);
    if (reclaim) {
        if (client.reclaimed or !s.inGrace()) return result(w, .lock, .no_grace);
        if (!client.recorded) return result(w, .lock, .reclaim_bad);
    } else if (!client.reclaimed or s.inGrace()) {
        log("  LOCK \"{s}\" in the grace period -> grace", .{fh.label()});
        return result(w, .lock, .grace);
    }
    s.ensureRecord(client) catch return result(w, .lock, .serverfault);
    var idx: usize = undefined;
    if (new_owner) {
        const sid = resolve(open_sid, seq) orelse return result(w, .lock, .bad_stateid);
        const open = s.lookupOpen(sid, fh, seq.clientid) orelse {
            log("  LOCK \"{s}\" under an open stateid that is not this client's -> bad_stateid", .{fh.label()});
            return result(w, .lock, .bad_stateid);
        };
        const gen = s.checkSeqid(sid, open);
        if (gen != .ok) {
            log("  LOCK \"{s}\" under open seqid {d} -> {t}", .{ fh.label(), sid.seqid, gen });
            return result(w, .lock, gen);
        }
        // §18.10.4: a write lock needs an open for write; a read lock, for read
        const access = s.opens[open].?.access;
        if ((write and access & 0x2 == 0) or (!write and access & 0x1 == 0)) {
            log("  LOCK \"{s}\" {s} under an open with access 0x{x} -> openmode", .{ fh.label(), if (write) "write" else "read", access });
            return result(w, .lock, .openmode);
        }
        // one lock state per lock-owner and open (§8.2.1), with that open's
        // mode and life: a second open_to_lock_owner for an owner that has
        // one is that state
        idx = for (&s.locks, 0..) |*entry, i| {
            if (entry.*) |*l| if (l.open == open and std.mem.eql(u8, l.owner[0..l.owner_len], owner)) break i;
        } else newLockState(s, fh, seq.clientid, owner, open) orelse {
            log("  LOCK \"{s}\": all {d} lock states in use, none a courtesy client's -> serverfault", .{ fh.label(), max_locks });
            return result(w, .lock, .serverfault);
        };
    } else {
        const sid = resolve(lock_sid, seq) orelse return result(w, .lock, .bad_stateid);
        idx = s.lookupLock(sid, fh, seq.clientid) orelse {
            log("  LOCK \"{s}\" with a lock stateid that is not this client's -> bad_stateid", .{fh.label()});
            return result(w, .lock, .bad_stateid);
        };
        const gen = seqidStatus(sid.seqid, s.locks[idx].?.seqid);
        if (gen != .ok) {
            log("  LOCK \"{s}\" lock seqid {d}, not {d} -> {t}", .{ fh.label(), sid.seqid, s.locks[idx].?.seqid, gen });
            return result(w, .lock, gen);
        }
        const l = s.locks[idx].?;
        owner = l.owner[0..l.owner_len];
        const access = s.opens[l.open].?.access;
        if ((write and access & 0x2 == 0) or (!write and access & 0x1 == 0)) return result(w, .lock, .openmode);
    }
    const l = &s.locks[idx].?;
    if (s.conflict(fh, offset, last, write, seq.clientid, l.owner[0..l.owner_len])) |held| {
        log("  LOCK \"{s}\" {s} [{d}, {d}] -> denied by [{d}, {d}]", .{ fh.label(), if (write) "write" else "read", offset, last, held.start, held.last });
        if (l.seqid == 0 and !s.holdsRanges(idx)) s.locks[idx] = null; // a state made for this LOCK alone
        _ = try result(w, .lock, .denied);
        try writeDenied(w, s, held);
        return .denied;
    }
    // POSIX: the owner's own ranges under the new one take its type
    const free = cutAndFree(s, idx, offset, last, seq.clientid) orelse {
        log("  LOCK \"{s}\": the range table is full, none of it a courtesy client's -> serverfault", .{fh.label()});
        return result(w, .lock, .serverfault);
    };
    s.ranges[free] = .{ .state = @intCast(idx), .start = offset, .last = last, .write = write };
    bump(&l.seqid);
    const sid = s.lockStateidOf(idx);
    log("  LOCK \"{s}\" {s} [{d}, {d}] -> lock state {d} seqid {d}", .{ fh.label(), if (write) "write" else "read", offset, last, idx, sid.seqid });
    _ = try result(w, .lock, .ok);
    try writeSid(w, sid);
    seq.current_sid = sid;
    return .ok;
}

/// LOCKT (§18.11): would this lock be granted? Nothing is held.
pub fn lockt(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const locktype = try r.word();
    const offset = try r.hyper();
    const length = try r.hyper();
    _ = try r.hyper(); // lock_owner4.clientid
    const owner = try r.bytes();
    const fh = current orelse return result(w, .lockt, .nofilehandle);
    const v = s.exports.viewFor(fh, seq.conn.peer) catch |err| return result(w, .lockt, fsStatus(err));
    if (v.isPseudo()) return result(w, .lockt, .isdir);
    if (locktype < 1 or locktype > 4) return result(w, .lockt, .inval);
    const last = rangeLast(offset, length) orelse return result(w, .lockt, .inval);
    const st = @import("named.zig").statFh(s, fh, seq.conn.peer) catch |err| return result(w, .lockt, fsStatus(err));
    switch (st.kind) { // §18.11.3: only what LOCK could lock
        .file, .named => {},
        .directory, .attrdir => return result(w, .lockt, .isdir),
        .symlink => return result(w, .lockt, .symlink),
        .block, .character, .socket, .fifo => return result(w, .lockt, .wrong_type),
    }
    const write = locktype == 2 or locktype == 4;
    if (s.conflict(fh, offset, last, write, seq.clientid, owner)) |held| {
        log("  LOCKT \"{s}\" [{d}, {d}] -> denied", .{ fh.label(), offset, last });
        _ = try result(w, .lockt, .denied);
        try writeDenied(w, s, held);
        return .denied;
    }
    log("  LOCKT \"{s}\" [{d}, {d}] -> free", .{ fh.label(), offset, last });
    return result(w, .lockt, .ok);
}

/// LOCKU (§18.12): the range is released; the lock state stays until
/// FREE_STATEID or CLOSE.
pub fn locku(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    _ = try r.word(); // locktype
    _ = try r.word(); // seqid
    const given = try readStateid(r);
    const offset = try r.hyper();
    const length = try r.hyper();
    const fh = current orelse return result(w, .locku, .nofilehandle);
    const last = rangeLast(offset, length) orelse return result(w, .locku, .inval);
    const sid = resolve(given, seq) orelse return result(w, .locku, .bad_stateid);
    const idx = s.lookupLock(sid, fh, seq.clientid) orelse {
        log("  LOCKU \"{s}\" with a lock stateid that is not this client's -> bad_stateid", .{fh.label()});
        return result(w, .locku, .bad_stateid);
    };
    const gen = seqidStatus(sid.seqid, s.locks[idx].?.seqid);
    if (gen != .ok) {
        log("  LOCKU \"{s}\" seqid {d}, not {d} -> {t}", .{ fh.label(), sid.seqid, s.locks[idx].?.seqid, gen });
        return result(w, .locku, gen);
    }
    if (!s.cut(idx, offset, last)) return result(w, .locku, .serverfault);
    const l = &s.locks[idx].?;
    bump(&l.seqid);
    const out = s.lockStateidOf(idx);
    log("  LOCKU \"{s}\" [{d}, {d}] -> lock state {d} seqid {d}", .{ fh.label(), offset, last, idx, out.seqid });
    _ = try result(w, .locku, .ok);
    try writeSid(w, out);
    seq.current_sid = out;
    return .ok;
}

/// OPEN_DOWNGRADE (§18.18): the open keeps only the access and deny bits
/// given, which must be among those it has.
pub fn openDowngrade(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    _ = try r.word(); // seqid
    const access = try r.word() & 0x3;
    const deny = try r.word();
    const fh = current orelse return result(w, .open_downgrade, .nofilehandle);
    const sid = resolve(given, seq) orelse return result(w, .open_downgrade, .bad_stateid);
    const slot = s.lookupOpen(sid, fh, seq.clientid) orelse return result(w, .open_downgrade, .bad_stateid);
    const gen = s.checkSeqid(sid, slot);
    if (gen != .ok) return result(w, .open_downgrade, gen);
    const o = &s.opens[slot].?;
    if (access == 0 or access & ~o.access != 0 or deny & ~o.deny != 0) {
        log("  OPEN_DOWNGRADE \"{s}\" to access {d} deny {d} from {d}/{d} -> inval", .{ fh.label(), access, deny, o.access, o.deny });
        return result(w, .open_downgrade, .inval);
    }
    o.access = access | (o.access & ~@as(u32, 0x3));
    o.deny = deny;
    bump(&o.seqid);
    log("  OPEN_DOWNGRADE \"{s}\" slot {d} -> access {d} deny {d}, seqid {d}", .{ fh.label(), slot, access, deny, o.seqid });
    _ = try result(w, .open_downgrade, .ok);
    try s.writeStateid(w, slot);
    seq.current_sid = s.stateidOf(slot);
    return .ok;
}

/// What a stateid is to this client, with no filehandle to match:
/// TEST_STATEID's answer for it.
pub fn classify(s: *Server, sid: Stateid, clientid: u64) Status {
    const boot = std.mem.readInt(u32, sid.other[0..4], .big);
    const slot = std.mem.readInt(u32, sid.other[4..8], .big);
    const gen = std.mem.readInt(u32, sid.other[8..12], .big);
    if (boot != @as(u32, @truncate(s.boot))) return .bad_stateid;
    if (slot < max_opens) {
        const o = s.opens[slot] orelse return .bad_stateid;
        if (o.gen != gen or o.clientid != clientid) return .bad_stateid;
        return seqidStatus(sid.seqid, o.seqid);
    }
    if (slot < lock_base) {
        return switch (s.findDeleg(sid, null, clientid)) {
            .active => .ok,
            .revoked => .deleg_revoked,
            .none => .bad_stateid,
        };
    }
    if (slot < lock_base + max_locks) {
        const l = s.locks[slot - lock_base] orelse return .bad_stateid;
        if (l.gen != gen or l.clientid != clientid) return .bad_stateid;
        return seqidStatus(sid.seqid, l.seqid);
    }
    return .bad_stateid;
}

/// TEST_STATEID (§18.48): one status per stateid, the operation itself OK.
pub fn testStateid(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, seq: *Sequenced) !Status {
    const n = try r.word();
    if (n > 1024) return error.BadLength;
    var sids: [1024]Stateid = undefined;
    for (sids[0..n]) |*sid| sid.* = try readStateid(r);
    _ = try result(w, .test_stateid, .ok);
    try w.word(n);
    log("  TEST_STATEID {d} stateid(s)", .{n});
    for (sids[0..n]) |sid| {
        const st = s.classify(sid, seq.clientid);
        try w.word(@backingInt(st));
        if (st != .ok) log("    stateid -> {t}", .{st});
    }
    return .ok;
}

/// FREE_STATEID (§18.38): a lock stateid with no range held goes; one
/// with ranges, or an open or delegation stateid, which have their own
/// ways to end (CLOSE, DELEGRETURN), is NFS4ERR_LOCKS_HELD.
pub fn freeStateid(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    const sid = resolve(given, seq) orelse return result(w, .free_stateid, .bad_stateid);
    switch (s.classify(sid, seq.clientid)) {
        .bad_stateid, .old_stateid => |st| return result(w, .free_stateid, st),
        else => {},
    }
    if (s.lookupLock(sid, null, seq.clientid)) |i| {
        if (s.holdsRanges(i)) return result(w, .free_stateid, .locks_held);
        s.freeLock(i);
        log("  FREE_STATEID lock state {d}", .{i});
        return result(w, .free_stateid, .ok);
    }
    switch (s.findDeleg(sid, null, seq.clientid)) {
        .revoked => |i| {
            s.freeDeleg(i);
            log("  FREE_STATEID revoked delegation {d}", .{i});
            return result(w, .free_stateid, .ok);
        },
        .active, .none => return result(w, .free_stateid, .locks_held),
    }
}

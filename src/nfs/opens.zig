//! Open owners, share reservations and stateid validation.
const std = @import("std");
const Xdr = @import("../xdr.zig");
const Export = @import("../export.zig");
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const Server = @import("server.zig");
const Status = protocol.Status;
const max_owner = Server.max_owner;
const deny_read = Server.deny_read;
const max_opens = Server.max_opens;
const max_delegs = Server.max_delegs;
const Sequenced = Server.Sequenced;
const Stateid = Server.Stateid;
const result = @import("compound.zig").result;
const fsStatus = @import("compound.zig").fsStatus;
const Attrs = @import("attributes.zig");
const named = @import("named.zig");

/// The special stateid that means "the current one" (§8.2.3).
pub fn isCurrent(sid: Stateid) bool {
    return sid.seqid == 1 and std.mem.allEqual(u8, &sid.other, 0);
}

/// The stateid an operation was given, with the special value replaced by
/// the current stateid; null when the compound has none to put there.
pub fn resolve(sid: Stateid, seq: *const Sequenced) ?Stateid {
    return if (isCurrent(sid)) seq.current_sid else sid;
}

/// Before OPEN's share check: a courtesy client whose open would refuse
/// this one is released (Server.releaseCourtesy).
pub fn releaseCourtesyShares(s: *Server, fh: Export.Fh, access: u32, deny: u32, clientid: u64) void {
    scan: while (true) {
        for (&s.opens) |*entry| {
            const o = &(entry.* orelse continue);
            if (o.clientid == clientid or !s.exports.sameFile(&o.fh, &fh)) continue;
            if (access & o.deny == 0 and deny & o.access & 0x3 == 0) continue;
            if (s.releaseCourtesy(o.clientid, "for a conflicting OPEN")) continue :scan;
        }
        return;
    }
}

/// §9.7's test against every open on the file, the client's own
/// included. Another client's delegation, which counts as a read, is not
/// asked here: it can be recalled (recallOthers). On a read-only export
/// every access is a read, so only DENY_READ refuses.
pub fn shareConflict(s: *Server, fh: Export.Fh, access: u32, deny: u32) bool {
    for (&s.opens) |*entry| {
        const o = &(entry.* orelse continue);
        if (access & o.deny == 0 and deny & o.access & 0x3 == 0) continue;
        if (s.exports.sameFile(&o.fh, &fh)) return true;
    }
    return false;
}

/// Whether any open of `fh`, from any client, has write access.
pub fn writeOpened(s: *const Server, fh: Export.Fh) bool {
    for (&s.opens) |*entry| {
        const o = &(entry.* orelse continue);
        if (o.access & 0x2 != 0 and s.exports.sameFile(&o.fh, &fh)) return true;
    }
    return false;
}

pub fn readStateid(r: *Xdr.Reader) !Stateid {
    const seqid = try r.word();
    var sid: Stateid = .{ .seqid = seqid, .other = undefined };
    @memcpy(&sid.other, try r.fixed(12));
    return sid;
}

/// A stateid's "other" field is ours to define: the server's boot
/// time, the slot in `opens`, and that slot's generation, so a
/// stateid from a previous run or a closed open is recognised as such.
pub fn stateidOf(s: *Server, slot: usize) Stateid {
    var sid: Stateid = .{ .seqid = s.opens[slot].?.seqid, .other = undefined };
    std.mem.writeInt(u32, sid.other[0..4], @truncate(s.boot), .big);
    std.mem.writeInt(u32, sid.other[4..8], @intCast(slot), .big);
    std.mem.writeInt(u32, sid.other[8..12], s.opens[slot].?.gen, .big);
    return sid;
}

pub fn writeStateid(s: *Server, w: *Xdr.Writer, slot: usize) !void {
    const sid = s.stateidOf(slot);
    try w.word(sid.seqid);
    try w.fixed(&sid.other);
}

pub fn writeDelegStateid(s: *Server, w: *Xdr.Writer, i: usize) !void {
    try w.word(1);
    try w.word(@truncate(s.boot));
    try w.word(@intCast(max_opens + i));
    try w.word(s.delegs[i].?.gen);
}

/// The same four checks for a delegation's stateid.
pub const DelegMatch = union(enum) {
    none,
    active: usize,
    revoked: usize,
};

pub fn findDeleg(s: *const Server, sid: Stateid, fh: ?Export.Fh, clientid: u64) DelegMatch {
    const boot = std.mem.readInt(u32, sid.other[0..4], .big);
    const slot = std.mem.readInt(u32, sid.other[4..8], .big);
    const gen = std.mem.readInt(u32, sid.other[8..12], .big);
    if (boot != @as(u32, @truncate(s.boot)) or slot < max_opens or slot >= max_opens + max_delegs) return .none;
    const i = slot - max_opens;
    const d = s.delegs[i] orelse return .none;
    if (d.gen != gen or d.clientid != clientid) return .none;
    if (fh) |f| if (!d.fh.eql(&f)) return .none;
    if (d.state == .revoked) return .{ .revoked = i };
    return if (sid.seqid > 1) .none else .{ .active = i }; // §8.2.2: it never had one but its first
}

pub fn lookupDeleg(s: *const Server, sid: Stateid, fh: Export.Fh, clientid: u64) ?usize {
    return switch (findDeleg(s, sid, fh, clientid)) {
        .active => |i| i,
        .revoked, .none => null,
    };
}

/// §8.2.4's four checks on a stateid that is not special: the index
/// is in the table, the generation matches, the filehandle matches,
/// and the entry belongs to the client the session belongs to.
pub fn lookupOpen(s: *Server, sid: Stateid, fh: Export.Fh, clientid: u64) ?usize {
    const boot = std.mem.readInt(u32, sid.other[0..4], .big);
    const slot = std.mem.readInt(u32, sid.other[4..8], .big);
    const gen = std.mem.readInt(u32, sid.other[8..12], .big);
    if (boot != @as(u32, @truncate(s.boot)) or slot >= max_opens) return null;
    const o = s.opens[slot] orelse return null;
    if (o.gen != gen or !o.fh.eql(&fh)) return null;
    if (o.clientid != clientid) return null;
    return slot;
}

/// What a stateid that names no state of the caller's points at, for the
/// log: its seqid, table index and generation, and what that index
/// holds now. The caller holds the lock.
pub fn stateidWhat(s: *const Server, sid: Stateid, buf: []u8) []const u8 {
    const boot = std.mem.readInt(u32, sid.other[0..4], .big);
    const slot = std.mem.readInt(u32, sid.other[4..8], .big);
    const gen = std.mem.readInt(u32, sid.other[8..12], .big);
    const head = std.fmt.bufPrint(buf, "seqid {d} index {d} gen {d}", .{ sid.seqid, slot, gen }) catch return "";
    const rest = buf[head.len..];
    const tail = if (boot != @as(u32, @truncate(s.boot)))
        std.fmt.bufPrint(rest, ", another boot", .{})
    else if (slot < max_opens) if (s.opens[slot]) |o|
        std.fmt.bufPrint(rest, ", now an open of \"{s}\" gen {d} seqid {d} access 0x{x} of clientid {x}", .{ o.fh.label(), o.gen, o.seqid, o.access, o.clientid })
    else
        std.fmt.bufPrint(rest, ", a free open slot", .{}) else if (slot < max_opens + Server.max_delegs) if (s.delegs[slot - max_opens]) |d|
        std.fmt.bufPrint(rest, ", a delegation on \"{s}\" gen {d} {t}", .{ d.fh.label(), d.gen, d.state })
    else
        std.fmt.bufPrint(rest, ", a free delegation slot", .{}) else if (slot >= Server.lock_base and slot < Server.lock_base + Server.max_locks) if (s.locks[slot - Server.lock_base]) |l|
        std.fmt.bufPrint(rest, ", a lock state gen {d} seqid {d} under open {d}", .{ l.gen, l.seqid, l.open })
    else
        std.fmt.bufPrint(rest, ", a free lock slot", .{}) else std.fmt.bufPrint(rest, ", out of range", .{});
    const n = if (tail) |t| t.len else |_| 0;
    return buf[0 .. head.len + n];
}

/// The open an I/O stateid stands for (READ, WRITE, COPY): an open
/// stateid's own slot, or the slot of the open a lock stateid was made
/// under -- a Linux client sends the lock stateid with every READ and
/// WRITE of a process that holds a lock on the file (§8.2.2: "the
/// stateid ... for the lock-owner"). Its seqid is checked against its
/// own state's. Null when it is neither.
pub fn ioOpen(s: *Server, sid: Stateid, fh: Export.Fh, clientid: u64) ?struct { slot: usize, status: Status } {
    if (s.lookupOpen(sid, fh, clientid)) |slot| return .{ .slot = slot, .status = s.checkSeqid(sid, slot) };
    const i = s.lookupLock(sid, fh, clientid) orelse return null;
    const l = s.locks[i].?;
    if (s.opens[l.open] == null) return null;
    return .{ .slot = l.open, .status = @import("locks.zig").seqidStatus(sid.seqid, l.seqid) };
}

/// §8.2.2's rule for the seqid of an open's stateid: zero means the
/// current one; an older one is OLD_STATEID, a newer one BAD_STATEID.
/// The comparison wraps, as nfsd's does.
pub fn checkSeqid(s: *Server, sid: Stateid, slot: usize) Status {
    const current = s.opens[slot].?.seqid;
    if (sid.seqid == 0 or sid.seqid == current) return .ok;
    const ahead: i32 = @bitCast(sid.seqid -% current);
    return if (ahead < 0) .old_stateid else .bad_stateid;
}

pub fn open(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, seq: *Sequenced) !Status {
    _ = try r.word(); // seqid: "MAY have any value, and the server MUST ignore" it
    const share_access = try r.word();
    const share_deny = try r.word();
    const owner_clientid = try r.hyper();
    const owner = try r.bytes();
    if (owner.len > max_owner) return result(w, .open, .resource);
    const opentype = try r.word();
    const start = current.* orelse return result(w, .open, .nofilehandle);
    const peer = seq.conn.peer;
    const start_view = s.exports.viewFor(start, peer) catch null;
    const start_squash = if (start_view) |v| v.squash else null;
    const creating = opentype != 0; // OPEN4_CREATE
    var exclusive = false;
    var verifier: ?[8]u8 = null;
    var attrs: Attrs.Settable = .{};
    if (creating) {
        const mode = try r.word(); // createmode4
        switch (mode) {
            0, 1 => attrs = Attrs.readSettable(r, start_squash) catch |err| switch (err) { // UNCHECKED4 / GUARDED4: createattrs
                error.AttrNotSupp => return result(w, .open, .attrnotsupp),
                error.BadOwner => return result(w, .open, .badowner),
                error.Invalid => return result(w, .open, .inval),
                else => return err,
            },
            2 => verifier = (try r.fixed(8))[0..8].*, // EXCLUSIVE4: 8-byte create verifier stored in atime/mtime
            3 => { // EXCLUSIVE4_1: a verifier then a fattr4 -- what O_EXCL sends on 4.1 and 4.2
                verifier = (try r.fixed(8))[0..8].*;
                attrs = Attrs.readSettable(r, start_squash) catch |err| switch (err) {
                    error.AttrNotSupp => return result(w, .open, .attrnotsupp),
                    error.BadOwner => return result(w, .open, .badowner),
                    error.Invalid => return result(w, .open, .inval),
                    else => return err,
                };
                // §18.16.4: EXCLUSIVE4_1 keeps the verifier in atime/mtime, so createattrs cannot set them
                if (attrs.atime != null or attrs.mtime != null) return result(w, .open, .inval);
            },
            else => {
                log("  OPEN createmode {d} -> notsupp", .{mode});
                return result(w, .open, .notsupp);
            },
        }
        const v_check = s.exports.viewFor(start, peer) catch |err| return result(w, .open, fsStatus(err));
        if (v_check.isPseudo() or !v_check.writable) {
            log("  OPEN with create on a read-only export -> rofs", .{});
            return result(w, .open, .rofs);
        }
        exclusive = mode != 0; // GUARDED, EXCLUSIVE and EXCLUSIVE4_1 forbid an existing file
        if (attrs.size) |size| if (size != 0) {
            log("  OPEN with create attribute size {d}: only 0 is applied here -> attrnotsupp", .{size});
            return result(w, .open, .attrnotsupp);
        };
    }
    const access_bits = share_access & 0xff; // without OPEN4_SHARE_ACCESS_WANT_*
    if (share_deny > 3 or access_bits == 0 or access_bits > 3) return result(w, .open, .inval); // §18.16.3
    const client = s.findClient(seq.clientid) orelse return result(w, .open, .stale_clientid);
    const claim = try r.word();
    const sv = s.exports.viewFor(start, peer) catch |err| return result(w, .open, fsStatus(err));
    switch (claim) {
        0, 1, 2, 4, 5 => {},
        else => { // CLAIM_DELEGATE_PREV and CLAIM_DELEG_PREV_FH: never, so not GRACE, which means "later"
            log("  OPEN claim {d} -> notsupp", .{claim});
            return result(w, .open, .notsupp);
        },
    }
    if (claim != 1) {
        // Check grace before creating so a refused OPEN leaves no file behind (§8.4.2.1).
        if (!client.reclaimed) {
            log("  OPEN \"{s}\" claim {d} before this client's RECLAIM_COMPLETE -> grace", .{ start.label(), claim });
            return result(w, .open, .grace);
        }
        // and during the grace period, anything a reclaim could conflict with
        if (s.inGrace() and (share_deny & deny_read != 0 or s.deny_grace)) {
            log("  OPEN \"{s}\" deny {d} in the grace period{s} -> grace", .{ start.label(), share_deny, if (s.deny_grace) ", after an instance that denied reads" else "" });
            return result(w, .open, .grace);
        }
    }
    var reclaim_deleg: u32 = 0;
    var dir_before: u64 = 0;
    var created = false;
    const fh: Export.Fh = switch (claim) {
        0 => blk: { // CLAIM_NULL: a name in the current directory
            const name = try r.bytes();
            if (name.len == 0) return result(w, .open, .inval);
            if (sv.pseudo_node) |nid| {
                if (creating) return result(w, .open, .rofs);
                return switch (s.exports.pseudoLookup(nid, name, peer)) {
                    .fh => result(w, .open, .isdir),
                    .access => result(w, .open, .access),
                    .noent => result(w, .open, .noent),
                    .nametoolong => result(w, .open, .nametoolong),
                };
            }
            const exp = sv.exp.?;
            if (start.named() == .dir) { // a named attribute (OPENATTR)
                dir_before = (named.statFh(s, start, peer) catch return result(w, .open, .noent)).change();
                if (creating and !sv.writable) return result(w, .open, .rofs);
                // a new or emptied attribute is a change to its file by this client (dk 1879)
                const change = if (creating and s.hasDelegs()) s.changeBeginLocked(exp.baseOf(start), seq.clientid, .meta) catch return result(w, .open, .delay) else Server.Change{};
                defer s.changeEndLocked(change);
                const lock = named.lockAttrs(s, exp.baseOf(start));
                defer lock.unlock(s.io);
                const got = named.openChild(sv, start, name, creating, exclusive, false) catch |err| {
                    log("  OPEN named \"{s}\" in \"{s}\" -> {t}", .{ name, start.label(), err });
                    return result(w, .open, switch (err) {
                        error.NoAttr => .noent,
                        error.TooBig, error.NoSpace => .nospc,
                        else => fsStatus(err),
                    });
                };
                created = got.created;
                break :blk got.fh;
            }
            const pst = exp.stat(s.io, start) catch return result(w, .open, .noent);
            if (pst.kind != .directory) return result(w, .open, .notdir); // nfsd: fh_verify(..., S_IFDIR, ...)
            dir_before = pst.change();
            if (creating) {
                const made = sv.createChild(start, name, exclusive, verifier, attrs.mode orelse 0o644, false) catch |err| {
                    log("  OPEN create \"{s}\" in \"{s}\" -> {t}", .{ name, start.label(), err });
                    return result(w, .open, if (err == error.WouldBlock) .delay else fsStatus(err));
                };
                created = !made.existed;
                break :blk made.fh;
            }
            if (s.exports.nestedChild(exp, start, name) catch |err| return result(w, .open, fsStatus(err))) |sub| {
                _ = sub.ruleFor(s.exports.rules[0..s.exports.rules_len], peer) orelse return result(w, .open, .access);
                return result(w, .open, .isdir);
            }
            break :blk exp.child(start, name) catch |err|
                return result(w, .open, if (err == error.NameTooLong) .nametoolong else if (err == error.Access) .access else .noent);
        },
        1 => blk: { // CLAIM_PREVIOUS: the current filehandle is the file the client had open
            reclaim_deleg = try r.word(); // the delegation it had on it: 0 none, 1 read
            if (client.reclaimed) {
                log("  OPEN claim 1 \"{s}\" after this client's RECLAIM_COMPLETE -> no_grace", .{start.label()});
                return result(w, .open, .no_grace);
            }
            if (!s.inGrace()) {
                log("  OPEN claim 1 \"{s}\" after the grace period -> no_grace", .{start.label()});
                return result(w, .open, .no_grace);
            }
            if (!client.recorded) {
                log("  OPEN claim 1 \"{s}\" from a client the last instance did not record -> reclaim_bad", .{start.label()});
                return result(w, .open, .reclaim_bad);
            }
            break :blk start;
        },
        4 => start, // CLAIM_FH: the current filehandle is the file itself
        2, 5 => blk: { // CLAIM_DELEGATE_CUR, CLAIM_DELEG_CUR_FH: an open made under a delegation being returned
            const sid = try readStateid(r);
            const fh = if (claim == 2) blk2: {
                const exp = sv.exp orelse return result(w, .open, .isdir);
                break :blk2 exp.child(start, try r.bytes()) catch return result(w, .open, .noent);
            } else start;
            switch (s.findDeleg(sid, fh, seq.clientid)) {
                .active => {},
                .revoked => {
                    log("  OPEN claim {d} \"{s}\" with a revoked delegation -> deleg_revoked", .{ claim, fh.label() });
                    return result(w, .open, .deleg_revoked);
                },
                .none => {
                    log("  OPEN claim {d} \"{s}\" with a delegation that is not this client's -> bad_stateid", .{ claim, fh.label() });
                    return result(w, .open, .bad_stateid);
                },
            }
            break :blk fh;
        },
        else => unreachable, // answered above
    };
    const v = s.exports.viewFor(fh, peer) catch |err| return result(w, .open, fsStatus(err));
    if (v.isPseudo()) return result(w, .open, .isdir);
    const want = share_access & 0xff00; // §18.16.3: OPEN4_SHARE_ACCESS_WANT_*
    if (share_access & 0x2 != 0 and !v.writable) { // OPEN4_SHARE_ACCESS_WRITE
        log("  OPEN \"{s}\" for write on a read-only export -> rofs", .{fh.label()});
        return result(w, .open, .rofs);
    }
    const st = named.statFh(s, fh, peer) catch return result(w, .open, .noent);
    switch (st.kind) {
        .file, .named => {},
        .directory, .attrdir => return result(w, .open, .isdir),
        .symlink => return result(w, .open, .symlink),
        .block, .character, .socket, .fifo => return result(w, .open, .wrong_type),
    }
    // the squashed client's rights by the mode; a file this OPEN made is
    // the creator's to open however it asked (POSIX open(2) with O_CREAT)
    const may = v.rights(st);
    if (!created and ((share_access & 0x1 != 0 and may & 4 == 0) or (share_access & 0x2 != 0 and may & 2 == 0))) {
        log("  OPEN \"{s}\" access 0x{x}: mode {o} owner {d}:{d} refuses it -> access", .{ fh.label(), share_access & 0x3, st.mode, st.uid, st.gid });
        return result(w, .open, .access);
    }
    // the directory the file was opened in, for change_info: CLAIM_NULL
    // names it; a claim by handle has none, and nfsd answers zeros
    var dir_change: u64 = if (claim == 0 or claim == 2)
        (named.statFh(s, start, peer) catch return result(w, .open, .noent)).change()
    else
        0;
    if (claim != 0) dir_before = dir_change;
    s.releaseCourtesyShares(fh, share_access & 0x3, share_deny, seq.clientid);
    if (s.shareConflict(fh, share_access & 0x3, share_deny)) {
        const status: Status = if (claim == 1) .reclaim_conflict else .share_denied;
        log("  OPEN \"{s}\" claim {d} deny {d}: another open's share reservation refuses it -> {t}", .{ fh.label(), claim, share_deny, status });
        return result(w, .open, status);
    }
    // §10.4: another client reads from its cache as long as it holds a read
    // delegation, so it is told before anyone may write the file or deny
    // reads, as nfsd_open_break_lease has it. Not for a reclaim: the
    // delegations there are now were reclaimed as well, and are recalled
    if (claim != 1 and (share_access & 0x2 != 0 or share_deny & deny_read != 0) and
        s.recallOthers(fh, seq.clientid, "another client opened the file")) return result(w, .open, .delay);
    if (share_deny & deny_read != 0) s.recordDeny() catch |err| {
        log("  OPEN \"{s}\" deny {d}: barge.deny not written ({t}) -> serverfault", .{ fh.label(), share_deny, err });
        return result(w, .open, .serverfault);
    };
    s.ensureRecord(client) catch |err| {
        log("  OPEN recovery record failed: {t}", .{err});
        return result(w, .open, .serverfault);
    };
    const upgraded = findOpen(s, fh, seq.clientid, owner);
    const slot = upgraded orelse allocOrRelease(s, fh, share_access, share_deny, seq.clientid, owner) orelse {
        log("  OPEN \"{s}\": all {d} open slots in use, none a courtesy client's -> resource", .{ fh.label(), max_opens });
        return result(w, .open, .resource);
    };
    if (upgraded == null) {
        s.opens[slot].?.inode = s.retainInode(fh) catch |err| {
            s.opens[slot] = null;
            log("  OPEN \"{s}\": hold inode failed ({t})", .{ fh.label(), err });
            return result(w, .open, if (err == error.Resource) .resource else fsStatus(err));
        };
    }
    // UNCHECKED4 with size 0 on a file that was there: only now, when nothing
    // else can refuse the OPEN, since a refused one takes no effect (dk 2088)
    if (attrs.size != null and !exclusive and !created) {
        empty(s, v, fh, seq.clientid) catch |err| {
            log("  OPEN \"{s}\" with size 0 -> {t}", .{ fh.label(), err });
            if (upgraded == null) {
                s.dropInode(s.opens[slot].?.inode);
                s.opens[slot] = null;
            }
            return result(w, .open, fsStatus(err));
        };
        // an attribute's directory changes with the file that carries both
        if (fh.named() != .plain) if (named.statFh(s, start, peer)) |now| {
            dir_change = now.change();
        } else |_| {};
    }
    if (upgraded != null) _ = s.upgradeOpen(fh, share_access, share_deny, seq.clientid, owner);
    // §18.16.3: the owner's clientid field "MUST be ignored"; the client is the session's
    log("  OPEN \"{s}\" claim {d} access 0x{x} deny {d} owner {x}/{d} bytes, for clientid {x} -> slot {d}", .{ fh.label(), claim, share_access, share_deny, owner_clientid, owner.len, seq.clientid, slot });
    if (upgraded != null) log("  OPEN \"{s}\": this owner had it open; slot {d} upgraded to seqid {d}", .{ fh.label(), slot, s.opens[slot].?.seqid });
    current.* = fh;
    const deleg = if (fh.named() != .plain) null else switch (claim) {
        // a reclaimed delegation is granted recalled, but not beside a
        // writer either: its client would trust the cache meanwhile (dk 1931)
        1 => if (reclaim_deleg == 1 and !s.writeOpened(fh) and !s.changingNow(fh)) s.grantRecalled(fh, seq) else null,
        2, 5 => null,
        // no read delegation beside a write open, this one, the open it
        // upgraded, or any other client's: barge holds no write descriptor
        // between WRITEs, so the kernel's lease check cannot see them; nor
        // while a change to the file runs, which began before the lease (dk 1879)
        else => if (s.writeOpened(fh) or s.changingNow(fh)) null else s.grant(fh, want, seq),
    };
    _ = try result(w, .open, .ok);
    try s.writeStateid(w, slot);
    seq.current_sid = s.stateidOf(slot); // §16.2.3.1.2: an operation that returns a stateid sets the current one
    try w.word(@intFromBool(dir_before == dir_change)); // change_info4.atomic
    try w.hyper(dir_before);
    try w.hyper(dir_change);
    try w.word(0x4); // rflags: OPEN4_RESULT_LOCKTYPE_POSIX, without which Linux refuses fcntl locks (ENOLCK)
    var attrset: Attrs.Bitmap = .{};
    if (created and attrs.mode != null) attrset.set(Attrs.A.mode);
    if (attrs.size != null) attrset.set(Attrs.A.size);
    if (created and verifier != null and fh.named() == .plain) {
        attrset.set(Attrs.A.time_access);
        attrset.set(Attrs.A.time_modify);
    }
    try attrset.write(w);
    const i = deleg orelse {
        try w.word(0); // OPEN_DELEGATE_NONE
        return .ok;
    };
    try w.word(1); // OPEN_DELEGATE_READ
    try s.writeDelegStateid(w, i);
    // recall: true for a reclaimed delegation (§10.2.1)
    try w.word(@intFromBool(s.delegs[i].?.state == .recalled));
    // nfsace4: who may open the file without asking (§6.2.1)
    try w.word(0); // ACE4_ACCESS_ALLOWED_ACE_TYPE
    try w.word(0); // no flags
    try w.word(0x0000_0001 | 0x0000_0080); // ACE4_READ_DATA | ACE4_READ_ATTRIBUTES
    try w.bytes("EVERYONE@");
    return .ok;
}

/// Cut the file, or the named attribute, that an OPEN with size 0 names:
/// a change to it by this client, as a SETATTR of the size is (dk 1879).
fn empty(s: *Server, v: @import("../exports.zig").View, fh: Export.Fh, clientid: u64) !void {
    const base = v.exp.?.baseOf(fh);
    const change = try s.changeBeginLocked(base, clientid, if (fh.named() == .plain) .data else .meta);
    defer s.changeEndLocked(change);
    if (fh.named() != .plain) {
        const lock = named.lockAttrs(s, base);
        defer lock.unlock(s.io);
        var name: [Export.attr_name_max]u8 = undefined;
        return v.xattrSet(base, try v.exp.?.attrName(&fh, &name), "", .replace);
    }
    var setter = try v.setter(fh);
    defer setter.deinit();
    try setter.truncate(0);
}

/// `allocSlot`; while the table is full, the courtesy client idle
/// longest that holds an open is released for a slot.
fn allocOrRelease(s: *Server, fh: Export.Fh, access: u32, deny: u32, clientid: u64, owner: []const u8) ?usize {
    while (true) {
        if (allocSlot(s, fh, access, deny, clientid, owner)) |i| return i;
        if (!s.releaseIdlest(.opens, clientid, "for an OPEN: all open slots in use")) return null;
    }
}

fn allocSlot(s: *Server, fh: Export.Fh, access: u32, deny: u32, clientid: u64, owner: []const u8) ?usize {
    for (&s.opens, 0..) |*slot, i| {
        if (slot.* != null) continue;
        slot.* = .{ .fh = fh, .gen = s.next_gen, .access = access, .deny = deny, .clientid = clientid, .owner = undefined, .owner_len = @intCast(owner.len) };
        @memcpy(slot.*.?.owner[0..owner.len], owner);
        s.next_gen += 1;
        return i;
    }
    return null;
}

pub fn allocOpen(s: *Server, fh: Export.Fh, access: u32, deny: u32, clientid: u64, owner: []const u8) ?usize {
    const slot = allocSlot(s, fh, access, deny, clientid, owner) orelse return null;
    if (fh.len > 0) {
        s.opens[slot].?.inode = s.retainInode(fh) catch {
            s.opens[slot] = null;
            return null;
        };
    }
    return slot;
}

/// Hold one shared ref-counted open-inode descriptor (`O_PATH` on
/// Linux) for `fh`, keeping unlinked open files alive until the last
/// CLOSE, lease release or grace purge (#23).
pub fn retainInode(s: *Server, fh: Export.Fh) !usize {
    const exp = s.exports.byHandle(fh) orelse return error.Stale;
    var base = exp.baseOf(fh);
    var free: ?usize = null;
    for (&s.inodes, 0..) |*entry, i| {
        if (entry.*) |*in| {
            if (in.fh.eql(&base)) {
                in.refs += 1;
                return i;
            }
        } else if (free == null) free = i;
    }
    const i = free orelse return error.Resource;
    const fd = try exp.resolve(&base, .look);
    s.inodes[i] = .{ .fh = base, .fd = fd };
    return i;
}

pub fn dropInode(s: *Server, idx: ?usize) void {
    const i = idx orelse return;
    const entry = &(s.inodes[i] orelse return);
    entry.refs -= 1;
    if (entry.refs == 0) {
        Export.close(entry.fd);
        s.inodes[i] = null;
    }
}

/// True while an open inode descriptor or delegation keeps `fh` live.
pub fn holdsHandle(s: *const Server, fh: Export.Fh) bool {
    const exp = s.exports.byHandle(fh) orelse return false;
    const base = exp.baseOf(fh);
    for (s.inodes) |entry| {
        if (entry) |in| if (in.fh.eql(&base)) return true;
    }
    for (s.delegs) |entry| {
        if (entry) |d| {
            const dexp = s.exports.byHandle(d.fh) orelse continue;
            if (d.state != .revoked and dexp.baseOf(d.fh).eql(&base)) return true;
        }
    }
    return false;
}

/// §9.9: an OPEN by an open-owner that has the file open already is
/// that open, upgraded: the same `other`, the next seqid, and the union
/// of the access and deny bits. One CLOSE ends both.
pub fn upgradeOpen(s: *Server, fh: Export.Fh, access: u32, deny: u32, clientid: u64, owner: []const u8) ?usize {
    const i = findOpen(s, fh, clientid, owner) orelse return null;
    const o = &s.opens[i].?;
    o.access |= access;
    o.deny |= deny;
    o.seqid = if (o.seqid == 0xffff_ffff) 1 else o.seqid + 1; // §8.2.2: after the largest, one
    return i;
}

/// The open this open-owner has of the file, if any.
fn findOpen(s: *Server, fh: Export.Fh, clientid: u64, owner: []const u8) ?usize {
    for (&s.opens, 0..) |*entry, i| {
        if (entry.*) |*o| if (o.clientid == clientid and o.fh.eql(&fh) and std.mem.eql(u8, o.owner[0..o.owner_len], owner)) return i;
    }
    return null;
}

pub fn close(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    _ = try r.word(); // seqid, ignored like OPEN's
    const fh = current orelse return result(w, .close, .nofilehandle);
    const sid = resolve(try readStateid(r), seq) orelse {
        log("  CLOSE \"{s}\" with the current stateid, when nothing in this compound returned one -> bad_stateid", .{fh.label()});
        return result(w, .close, .bad_stateid);
    };
    const slot = s.lookupOpen(sid, fh, seq.clientid) orelse {
        log("  CLOSE \"{s}\" with a stateid that is not ours, or not this client's -> bad_stateid", .{fh.label()});
        return result(w, .close, .bad_stateid);
    };
    const generation = s.checkSeqid(sid, slot);
    if (generation != .ok) {
        log("  CLOSE \"{s}\" slot {d} with seqid {d}, not its {d} -> {t}", .{ fh.label(), slot, sid.seqid, s.opens[slot].?.seqid, generation });
        return result(w, .close, generation);
    }
    if (s.closeLocks(slot)) {
        log("  CLOSE \"{s}\" slot {d} with locks held -> locks_held", .{ fh.label(), slot });
        return result(w, .close, .locks_held);
    }
    log("  CLOSE \"{s}\" slot {d}", .{ fh.label(), slot });
    s.dropInode(s.opens[slot].?.inode);
    s.opens[slot] = null;
    _ = try result(w, .close, .ok);
    // §18.2.4: the returned stateid is deprecated, and the server SHOULD
    // hand back the invalid special stateid so any use of it fails.
    try w.word(0xffff_ffff);
    try w.fixed(&[12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    seq.current_sid = .{ .seqid = 0xffff_ffff, .other = @splat(0) }; // nfsd does the same: the next use of it fails
    return .ok;
}

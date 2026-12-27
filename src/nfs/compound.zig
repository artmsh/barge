//! COMPOUND dispatch and operation ordering.
const std = @import("std");
const Xdr = @import("../xdr.zig");
const Rpc = @import("../rpc.zig");
const Export = @import("../export.zig");
const Connection = @import("../transport.zig").Connection;
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const Server = @import("server.zig");
const Op = protocol.Op;
const Status = protocol.Status;
const Trailer = protocol.Trailer;
const Sequenced = Server.Sequenced;
const files = @import("files.zig");
const args = @import("args.zig");

pub fn compound(s: *Server, call: Rpc.Call, w: *Xdr.Writer, conn: *Connection) !?Trailer {
    var r: Xdr.Reader = .{ .buf = call.args };
    const header = try args.compoundHeader(&r);
    const tag = header.tag;
    const minorversion = header.minorversion;
    const nops = header.nops;
    log("COMPOUND \"{s}\" minor {d}, {d} op{s}", .{ tag, minorversion, nops, if (nops == 1) "" else "s" });

    const status_at = try w.hole();
    try w.bytes(tag);
    const count_at = try w.hole();

    if (minorversion != 1 and minorversion != 2) {
        // barge serves NFSv4.1 and, from this part, NFSv4.2 (RFC 7862
        // §1.2: 4.2 is a superset of 4.1). nfsd serves 0, 1 and 2.
        w.patch(status_at, @backingInt(Status.minor_vers_mismatch));
        return null;
    }

    var seq: Sequenced = .{ .body_at = status_at, .count_at = count_at, .conn = conn, .minor = minorversion };
    errdefer if (seq.slot) |slot| s.forgetSlot(seq.sessionid, slot);
    var done: u32 = 0;
    var status: Status = .ok;
    var current: ?Export.Fh = null;
    var saved: ?Export.Fh = null;
    const whole = w.buf;
    defer w.buf = whole;
    while (done < nops and status == .ok) : (done += 1) {
        const op: Op = @fromBackingInt(@intCast(try r.word()));
        const op_at = w.pos;
        seq.first_op = done == 0;
        seq.last_op = done + 1 == nops;
        // an operation with no name in the protocol is answered OP_ILLEGAL below, first or not
        if (done == 0 and op != .sequence) if (std.enums.tagName(Op, op)) |name| {
            // §2.10.6.4, §18.35.3: without a SEQUENCE nothing runs but one of these, alone
            const refused: Status = if (!startsCompound(op)) .op_not_in_session else if (!seq.last_op) .not_only_op else .ok;
            if (refused != .ok) {
                log("  {s} first of {d}, without a SEQUENCE -> {t}", .{ name, nops, refused });
                status = try refuse(w, op, seq.minor, refused);
                done += 1;
                break;
            }
        };
        if (done == 1) seq.second_op = op;
        // The reply, RPC header included, stays within the session's
        // ca_maxresponsesize (§18.36.3); every operation but the last
        // leaves room behind it for the next one's error.
        const response = if (seq.slot != null) @min(whole.len, seq.max_response) else whole.len;
        // The replay slot stores the compound body, excluding the RPC header.
        const limit = if (seq.cachethis) @min(response, seq.body_at + seq.max_cached) else response;
        w.buf = whole[0..@max(w.pos, if (seq.last_op) limit else limit -| error_room)];
        const need = mutationRoom(op);
        if (need > w.room().len) {
            w.buf = whole;
            status = try refuse(w, op, seq.minor, if (seq.cachethis) .rep_too_big_to_cache else .rep_too_big);
            continue;
        }
        status = (if (op == .sequence) s.sequenceOp(&r, w, &seq, done, nops) else s.operation(op, &r, w, &current, &saved, &seq)) catch |err| switch (err) {
            error.NoSpace => blk: {
                // §2.10.6.4: the reply has outgrown ca_maxresponsesize at this operation
                w.pos = op_at;
                w.buf = whole;
                const st: Status = if (seq.cachethis) .rep_too_big_to_cache else .rep_too_big;
                log("  {s} reply would not fit the {d}-byte response -> {t}", .{ nameOf(op), limit, st });
                break :blk try refuse(w, op, seq.minor, st);
            },
            error.Truncated, error.BadLength => return err, // GARBAGE_ARGS
            else => blk: {
                // Without a reply the client sends the same request again on every new connection.
                log("  {s} failed: {t} -> serverfault", .{ nameOf(op), err });
                w.pos = op_at;
                w.buf = whole;
                break :blk try refuse(w, op, seq.minor, .serverfault);
            },
        };
        if (seq.replayed) return null;
    }
    w.patch(status_at, @backingInt(status));
    w.patch(count_at, done);
    if (seq.slot) |slot| try s.remember(seq.sessionid, slot, &seq, w.written()[seq.body_at..]);
    return seq.trailer;
}

/// Upper bounds in bytes, including op and status. Reserve before changing
/// state, since discovering NoSpace in the encoder is too late to retry.
/// Session setup can also be seen following SEQUENCE.
fn mutationRoom(op: Op) usize {
    return switch (op) {
        .exchange_id => 108,
        .create_session => Server.create_reply_max,
        .open => 112, // stateid, change_info, flags, bitmap and read delegation
        .rename => 48,
        .create => 44,
        .copy => 40,
        .link, .remove => 28,
        .close, .open_downgrade, .lock, .locku, .write, .setattr => 24,
        .commit => 16,
        .allocate, .deallocate, .clone, .delegreturn, .free_stateid, .reclaim_complete, .destroy_session, .destroy_clientid => 8,
        else => 0,
    };
}

/// For the log: {t} panics on a number the protocol has no name for.
fn nameOf(op: Op) []const u8 {
    return std.enums.tagName(Op, op) orelse "unnamed operation";
}

/// What each operation but the last leaves free in the reply, for the
/// error of the one after it (nfsd's COMPOUND_ERR_SLACK_SPACE).
pub const error_room = 16;

/// The result of an operation that fails before or after it ran. SETATTR's
/// has a bitmap after every status (§18.30.2): of nothing set, here. An
/// operation the client's minor version lacks is OP_ILLEGAL whatever else
/// is wrong: a client cannot decode a result under a number it does not know.
fn refuse(w: *Xdr.Writer, op: Op, minor: u32, status: Status) !Status {
    if (std.enums.tagName(Op, op) == null or op == .illegal or tooNew(op, minor)) return result(w, .illegal, .op_illegal);
    _ = try result(w, op, status);
    if (op == .setattr) try w.word(0);
    return status;
}

/// An NFSv4.2 operation in a minor-version-1 compound.
fn tooNew(op: Op, minor: u32) bool {
    const num = @backingInt(op);
    return num >= 59 and num <= 71 and minor < 2;
}

pub fn startsCompound(op: Op) bool {
    return switch (op) {
        .sequence, .exchange_id, .create_session, .destroy_session, .destroy_clientid, .bind_conn_to_session => true,
        else => false,
    };
}

/// The operations that change the client, session or open state run
/// one at a time; the rest run together, writes to the export included,
/// and take the lock briefly where they touch state.
pub fn changesState(op: Op) bool {
    return switch (op) {
        .exchange_id, .create_session, .destroy_session, .destroy_clientid, .bind_conn_to_session, .open, .close, .delegreturn => true,
        .lock, .lockt, .locku, .open_downgrade, .test_stateid, .free_stateid, .reclaim_complete => true,
        else => false,
    };
}

/// The NFSv4 status for a filesystem error from the export.
pub fn fsStatus(err: anyerror) Status {
    return switch (err) {
        error.NoEnt => .noent,
        error.NotDir => .notdir,
        error.IsDir => .isdir,
        error.Access => .access,
        error.Exist => .exist,
        error.Stale, error.Unlinked => .stale,
        error.NotEmpty => .notempty,
        error.CrossDevice => .xdev,
        error.NameTooLong => .nametoolong,
        error.BadName => .badname,
        // barge's own names (Export.check) and std's (Io.File write and
        // sync), so a full disk on WRITE, COMMIT or COPY is "No space left
        // on device" at the client, not EIO (§15.1)
        error.NoSpace, error.NoSpaceLeft => .nospc,
        error.Quota, error.DiskQuota => .dquot,
        error.AccessDenied, error.PermissionDenied => .access,
        error.InputOutput => .io,
        error.ReadOnly => .rofs,
        error.TooManyLinks => .mlink,
        error.Invalid => .inval,
        error.FileTooBig => .fbig,
        error.Symlink => .symlink,
        error.WrongType, error.NoDevice => .wrong_type,
        error.WouldBlock => .delay,
        error.Busy => .access,
        else => .io,
    };
}

pub fn operation(s: *Server, op: Op, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, saved: *?Export.Fh, seq: *Sequenced) !Status {
    const guarded = changesState(op);
    if (guarded) s.hold();
    defer if (guarded) s.release();
    if (tooNew(op, seq.minor)) {
        log("  {t} is a minor-version-2 operation under minor version 1 -> op_illegal", .{op});
        return result(w, .illegal, .op_illegal);
    }
    // a named attribute handle (OPENATTR) changes what some operations mean
    if (current.*) |fh| if (fh.named() != .plain) {
        if (try @import("named.zig").operation(s, op, r, w, current, saved, seq)) |st| return st;
    };
    if (op == .rename or op == .link) if (saved.*) |fh| if (fh.named() != .plain) {
        // from an attribute directory into a real one, or the reverse
        _ = try r.bytes();
        if (op == .rename) _ = try r.bytes();
        return result(w, op, .xdev);
    };
    switch (op) {
        .openattr => return @import("named.zig").openattr(s, r, w, current, seq.conn.peer),
        .write => return s.writeOp(r, w, current.*, seq),
        .commit => return s.commitOp(r, w, current.*, seq),
        .seek => return @import("extended.zig").seek(s, r, w, current.*, seq),
        .allocate, .deallocate => return @import("extended.zig").allocate(s, op, r, w, current.*, seq),
        .read_plus => return @import("extended.zig").readPlus(s, r, w, current.*, seq),
        .clone => return @import("extended.zig").clone(s, r, w, current.*, saved.*, seq),
        .copy => return s.copyOp(r, w, current.*, saved.*, seq),
        .exchange_id => return s.exchangeId(r, w),
        .create_session => return s.createSession(r, w, seq.conn, seq.minor),
        .bind_conn_to_session => return s.bindConn(r, w, seq.conn, seq.first_op and seq.last_op),
        .savefh => {
            const fh = current.* orelse return result(w, op, .nofilehandle);
            saved.* = fh;
            seq.saved_sid = seq.current_sid; // §18.28.3: the stateid is saved with the filehandle
            log("  SAVEFH \"{s}\"", .{fh.label()});
            return result(w, op, .ok);
        },
        .restorefh => {
            const fh = saved.* orelse return result(w, op, .restorefh);
            current.* = fh;
            seq.current_sid = seq.saved_sid; // and restored with it; none was saved: none is current
            log("  RESTOREFH \"{s}\"", .{fh.label()});
            return result(w, op, .ok);
        },
        .open => return s.open(r, w, current, seq),
        .open_downgrade => return s.openDowngrade(r, w, current.*, seq),
        .lock => return s.lock(r, w, current.*, seq),
        .lockt => return s.lockt(r, w, current.*, seq),
        .locku => return s.locku(r, w, current.*, seq),
        .test_stateid => return s.testStateid(r, w, seq),
        .free_stateid => return s.freeStateid(r, w, seq),
        .create => return s.create(r, w, current, seq.conn.peer),
        .remove => return s.remove(r, w, current.*, seq),
        .rename => return s.rename(r, w, current.*, saved.*, seq),
        .link => return s.link(r, w, current.*, saved.*, seq),
        .setattr => return s.setattr(r, w, current.*, seq),
        .secinfo => {
            // §18.29: the flavors for a name in the current directory;
            // barge has one for everything, and the filehandle is consumed
            const name = try r.bytes();
            const fh = current.* orelse return result(w, op, .nofilehandle);
            const v = s.exports.viewFor(fh, seq.conn.peer) catch |err| return result(w, op, fsStatus(err));
            if (v.pseudo_node) |nid| switch (s.exports.pseudoLookup(nid, name, seq.conn.peer)) {
                .fh => {},
                .noent => return result(w, op, .noent),
                .access => return result(w, op, .access),
                .nametoolong => return result(w, op, .nametoolong),
            } else if (v.exp) |exp| if (s.exports.nestedChild(exp, fh, name) catch |err| return result(w, op, fsStatus(err))) |sub| {
                _ = s.exports.nestedFh(sub, seq.conn.peer) orelse return result(w, op, .access);
            };
            log("  SECINFO \"{s}\" -> AUTH_SYS only", .{name});
            _ = try result(w, op, .ok);
            try w.word(1);
            try w.word(@backingInt(Rpc.AuthFlavor.sys));
            current.* = null;
            return .ok;
        },
        .close => return s.close(r, w, current.*, seq),
        .delegreturn => return s.delegreturn(r, w, current.*, seq),
        .read => return s.read(r, w, current.*, seq),
        .readlink => {
            const fh = current.* orelse return result(w, op, .nofilehandle);
            const v = s.exports.viewFor(fh, seq.conn.peer) catch |err| return result(w, op, fsStatus(err));
            const exp = v.exp orelse return result(w, op, .isdir);
            const st = exp.stat(s.io, fh) catch return result(w, op, .noent);
            switch (st.kind) {
                .symlink => {},
                .directory => return result(w, op, .isdir),
                else => return result(w, op, .wrong_type),
            }
            var buf: [Export.link_max]u8 = undefined;
            const target = exp.readlink(fh, &buf) catch |err| {
                log("  READLINK \"{s}\" -> {t}", .{ fh.label(), err });
                return result(w, op, switch (err) {
                    error.NameTooLong => .nametoolong,
                    error.NoEnt => .noent,
                    error.Access => .access,
                    error.Stale => .stale,
                    error.Inval => .wrong_type, // replaced between the stat and now
                    error.Io => .serverfault,
                });
            };
            // The text is the client's to interpret (§18.24.4): the server never follows it.
            log("  READLINK \"{s}\" -> \"{s}\"", .{ fh.label(), target });
            _ = try result(w, op, .ok);
            try w.bytes(target);
            return .ok;
        },
        .putrootfh => {
            current.* = s.exports.rootFh(seq.conn.peer);
            seq.current_sid = null;
            log("  PUTROOTFH", .{});
            return result(w, op, .ok);
        },
        .putfh => {
            const raw = try r.bytes();
            var fh = Export.decodeWire(&s.exports.key, raw) catch |err| switch (err) {
                error.BadHandle => {
                    log("  PUTFH {d} bytes -> badhandle", .{raw.len});
                    return result(w, op, .badhandle);
                },
                // what nfsd's sign_fh answers for a tag that does not match (or tampered export byte)
                error.Forged => {
                    log("  PUTFH {d} bytes, a tag barge did not write -> stale", .{raw.len});
                    return result(w, op, .stale);
                },
            };
            if (fh.isPseudo()) {
                const nid = s.exports.pseudoNode(fh) orelse {
                    log("  PUTFH pseudo node gone -> stale", .{});
                    return result(w, op, .stale);
                };
                if (!s.exports.isNodeVisible(nid, seq.conn.peer)) {
                    log("  PUTFH pseudo \"{s}\" -> access", .{s.exports.nodePath(nid)});
                    return result(w, op, .access);
                }
                fh.setLabel(s.exports.nodePath(nid), "");
                log("  PUTFH \"{s}\"", .{fh.label()});
                current.* = fh;
                seq.current_sid = null;
                return result(w, op, .ok);
            }
            const exp = s.exports.byHandle(fh) orelse {
                log("  PUTFH export index {d} gone -> stale", .{fh.exportIndex()});
                return result(w, op, .stale);
            };
            _ = s.exports.viewFor(fh, seq.conn.peer) catch |err| {
                log("  PUTFH export {d} \"{s}\" -> {t}", .{ exp.index, exp.prefix[0..exp.prefix_len], err });
                return result(w, op, fsStatus(err));
            };
            // an inode that is gone, or has no name left unless barge
            // holds an open or delegation on it (#23), is dead:
            // NFS4ERR_STALE, and the client looks the name up again
            const held = blk: {
                s.hold();
                defer s.release();
                break :blk s.holdsHandle(fh);
            };
            _ = exp.find(&fh, held) catch |err| {
                const status: Status = if (err == error.Access) .access else .stale;
                log("  PUTFH {x} -> {t} ({t})", .{ fh.wire()[0 .. fh.len - Export.Fh.tag_len], status, err });
                return result(w, op, status);
            };
            log("  PUTFH \"{s}\"", .{fh.label()});
            current.* = fh;
            seq.current_sid = null;
            return result(w, op, .ok);
        },
        .getfh => {
            const fh = current.* orelse return result(w, op, .nofilehandle);
            _ = try result(w, op, .ok);
            try w.bytes(fh.wire());
            return .ok;
        },
        .lookup => {
            const name = try r.bytes();
            const dir = current.* orelse return result(w, op, .nofilehandle);
            if (name.len == 0) return result(w, op, .inval);
            const v = s.exports.viewFor(dir, seq.conn.peer) catch |err| return result(w, op, fsStatus(err));
            if (v.pseudo_node) |nid| {
                switch (s.exports.pseudoLookup(nid, name, seq.conn.peer)) {
                    .fh => |child| {
                        log("  LOOKUP \"{s}\" in \"{s}\" -> \"{s}\"", .{ name, dir.label(), child.label() });
                        current.* = child;
                        seq.current_sid = null;
                        return result(w, op, .ok);
                    },
                    .noent => return result(w, op, .noent),
                    .nametoolong => return result(w, op, .nametoolong),
                    .access => {
                        log("  LOOKUP \"{s}\" in \"{s}\" -> access", .{ name, dir.label() });
                        return result(w, op, .access);
                    },
                }
            }
            const exp = v.exp.?;
            const dst = exp.stat(s.io, dir) catch return result(w, op, .noent);
            switch (dst.kind) {
                .directory => {},
                .symlink => return result(w, op, .symlink),
                else => return result(w, op, .notdir),
            }
            if (@import("files.zig").refusesView(v, op, dir, dst, 1)) return result(w, op, .access); // #14: search on the directory
            // Check nested child exports before handle lookup so mount crossings get the sub-export's rules and index.
            if (s.exports.nestedChild(exp, dir, name) catch |err| return result(w, op, fsStatus(err))) |sub| {
                const root = s.exports.nestedFh(sub, seq.conn.peer) orelse {
                    log("  LOOKUP nested \"{s}\" -> access", .{name});
                    return result(w, op, .access);
                };
                log("  LOOKUP nested \"{s}\" -> export {d}", .{ name, sub.exp.index });
                current.* = root;
                seq.current_sid = null;
                return result(w, op, .ok);
            }
            const child = exp.child(dir, name) catch |err| {
                const st: Status = switch (err) {
                    error.NameTooLong => .nametoolong,
                    error.NotDir => .notdir,
                    error.Stale => .stale,
                    error.Access => .access, // another filesystem mounted there
                    error.HandleTooBig => .serverfault,
                    else => .noent,
                };
                log("  LOOKUP \"{s}\" -> {t} ({t})", .{ name, st, err });
                return result(w, op, st);
            };
            log("  LOOKUP \"{s}\" -> \"{s}\"", .{ name, child.label() });
            current.* = child;
            seq.current_sid = null;
            return result(w, op, .ok);
        },
        .lookupp => {
            const fh = current.* orelse return result(w, op, .nofilehandle);
            const v = s.exports.viewFor(fh, seq.conn.peer) catch |err| return result(w, op, fsStatus(err));
            if (v.pseudo_node) |nid| {
                const parent = (s.exports.parentOfNode(nid, seq.conn.peer) catch |err| return result(w, op, fsStatus(err))) orelse {
                    log("  LOOKUPP at the pseudo-root -> noent", .{});
                    return result(w, op, .noent);
                };
                log("  LOOKUPP -> \"{s}\"", .{parent.label()});
                current.* = parent;
                seq.current_sid = null;
                return result(w, op, .ok);
            }
            const exp = v.exp.?;
            // #14: ".." is looked up in this directory, so it must be searchable (nfsd_lookup)
            const here = exp.stat(s.io, fh) catch |err| return result(w, op, fsStatus(err));
            if (here.kind == .directory and @import("files.zig").refusesView(v, op, fh, here, 1)) return result(w, op, .access);
            if (fh.eql(&exp.root)) {
                const parent = (s.exports.parentOfExportRoot(exp.index, seq.conn.peer) catch |err| return result(w, op, fsStatus(err))) orelse {
                    log("  LOOKUPP at the root -> noent", .{});
                    return result(w, op, .noent);
                };
                log("  LOOKUPP -> \"{s}\"", .{parent.label()});
                current.* = parent;
                seq.current_sid = null;
                return result(w, op, .ok);
            }
            const parent = exp.parent(fh) catch |err| {
                log("  LOOKUPP from \"{s}\" -> {t}", .{ fh.label(), err });
                return result(w, op, if (err == error.NotDir) .notdir else if (err == error.Stale) .stale else .noent);
            } orelse {
                log("  LOOKUPP at the root -> noent", .{});
                return result(w, op, .noent);
            };
            log("  LOOKUPP -> \"{s}\"", .{parent.label()});
            current.* = parent;
            seq.current_sid = null;
            return result(w, op, .ok);
        },
        .getattr => return s.getattr(r, w, current.*, seq.conn.peer),
        .verify, .nverify => return s.verify(op, r, w, current.*, seq.conn.peer),
        .access => return s.accessOp(r, w, current.*, seq.conn.peer),
        .readdir => return s.readdir(r, w, current.*, seq.conn.peer),
        .secinfo_no_name => {
            const style = try r.word();
            if (current.* == null) return result(w, op, .nofilehandle);
            log("  SECINFO_NO_NAME style {d} -> AUTH_SYS only", .{style});
            _ = try result(w, op, .ok);
            try w.word(1); // one flavor follows
            try w.word(@backingInt(Rpc.AuthFlavor.sys));
            current.* = null; // consumed on success, per the spec
            return .ok;
        },
        .reclaim_complete => {
            const one_fs = try r.boolean();
            if (one_fs) {
                // a file system that migrated here; barge's one never moves (§18.51.3)
                log("  RECLAIM_COMPLETE one_fs=true, ignored", .{});
                return result(w, op, .ok);
            }
            const client = s.findClient(seq.clientid) orelse return result(w, op, .stale_clientid);
            if (client.reclaimed) {
                log("  RECLAIM_COMPLETE again from clientid {x} -> complete_already", .{seq.clientid});
                return result(w, op, .complete_already);
            }
            client.reclaimed = true;
            log("  RECLAIM_COMPLETE from clientid {x}: its reclaims are over", .{seq.clientid});
            if (client.awaited and s.inGrace()) {
                client.awaited = false;
                s.completed += 1;
                if (s.completed >= s.reclaimers) {
                    log("  all {d} of the last instance's clients have finished reclaiming: the grace period ends {d} s early", .{ s.reclaimers, s.grace_end - s.now() });
                    s.grace_end = s.now();
                    s.purged = true; // nothing to remove: every record is a client that finished
                }
            }
            return result(w, op, .ok);
        },
        .destroy_session => {
            const sid = try r.fixed(16);
            for (&s.clients) |*entry| {
                if (entry.*) |*c| if (c.session) |*session| if (std.mem.eql(u8, &session.id, sid)) {
                    log("  DESTROY_SESSION {x} of clientid {x}", .{ sid[0..4], c.clientid });
                    s.loseBackchannel(session); // a recall out on it waits for the next
                    c.session = null;
                    return result(w, op, .ok);
                };
            }
            log("  DESTROY_SESSION {x}, which no client has -> badsession", .{sid[0..4]});
            return result(w, op, .badsession);
        },

        .destroy_clientid => {
            const id = try r.hyper();
            for (&s.clients) |*entry| {
                if (entry.*) |*c| if (c.clientid == id) {
                    if (c.session != null) {
                        // §18.50.3: a client with a session is not done yet
                        log("  DESTROY_CLIENTID {x} with a session -> clientid_busy", .{id});
                        return result(w, op, .clientid_busy);
                    }
                    const opens = for (&s.opens) |*o| {
                        if (o.*) |held| if (held.clientid == id) break true;
                    } else false;
                    if (opens) {
                        // §18.50.3 again: nor is one with an open it has not closed
                        log("  DESTROY_CLIENTID {x} with opens -> clientid_busy", .{id});
                        return result(w, op, .clientid_busy);
                    }
                    const delegs = for (&s.delegs) |*d| {
                        if (d.*) |held| if (held.clientid == id) break true;
                    } else false;
                    if (delegs) {
                        // and §18.50.3 names delegations too: the client returns them first
                        log("  DESTROY_CLIENTID {x} with delegations -> clientid_busy", .{id});
                        return result(w, op, .clientid_busy);
                    }
                    log("  DESTROY_CLIENTID {x}", .{id});
                    s.removeRecord(c.owner[0..c.owner_len], "DESTROY_CLIENTID");
                    entry.* = null;
                    return result(w, op, .ok);
                };
            }
            if (s.findReboot(id)) |c| {
                log("  DESTROY_CLIENTID {x}, never confirmed", .{id});
                c.reboot = null;
                return result(w, op, .ok);
            }
            log("  DESTROY_CLIENTID {x}, unknown -> stale_clientid", .{id});
            return result(w, op, .stale_clientid);
        },
        .illegal, _ => {
            log("  op {d} is not an NFSv4.1 operation -> op_illegal", .{@backingInt(op)});
            return result(w, .illegal, .op_illegal);
        },
        else => {
            log("  {t} -> notsupp, compound stops here", .{op});
            return result(w, op, .notsupp);
        },
    }
}

pub fn result(w: *Xdr.Writer, op: Op, status: Status) !Status {
    try w.word(@backingInt(op));
    try w.word(@backingInt(status));
    return status;
}

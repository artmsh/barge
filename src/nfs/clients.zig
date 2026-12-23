//! Client identities, leases, sessions and reply caches.
const std = @import("std");
const Io = std.Io;
const Xdr = @import("../xdr.zig");
const Rpc = @import("../rpc.zig");
const Connection = @import("../transport.zig").Connection;
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const Server = @import("server.zig");
const Status = protocol.Status;
const nfs4 = protocol.nfs4;
const create_session_flag_conn_back_chan = nfs4.create_session4_flag_conn_back_chan;
const delegations = protocol.delegations;
const ChannelAttrs = protocol.ChannelAttrs;
const Client = Server.Client;
const max_clients = Server.max_clients;
const courtesy_leases = Server.courtesy_leases;
const Sequenced = Server.Sequenced;
const compound = @import("compound.zig");
const result = compound.result;

/// The client that named this owner in EXCHANGE_ID, if any.
pub fn findOwner(s: *Server, owner: []const u8) ?*Client {
    for (&s.clients) |*entry| {
        if (entry.*) |*c| if (c.ownedBy(owner)) return c;
    }
    return null;
}

pub fn findClient(s: *Server, clientid: u64) ?*Client {
    for (&s.clients) |*entry| {
        if (entry.*) |*c| if (c.clientid == clientid) return c;
    }
    return null;
}

/// The client whose reboot, not yet confirmed, was given this id, if any.
pub fn findReboot(s: *Server, clientid: u64) ?*Client {
    for (&s.clients) |*entry| {
        if (entry.*) |*c| if (c.reboot) |next| if (next.clientid == clientid) return c;
    }
    return null;
}

/// The client whose session has this id, if any.
pub fn findSession(s: *Server, sessionid: []const u8) ?*Client {
    for (&s.clients) |*entry| {
        if (entry.*) |*c| if (c.session) |*session| if (std.mem.eql(u8, &session.id, sessionid)) return c;
    }
    return null;
}

/// Seconds on the monotonic clock; what leases are measured against.
pub fn now(s: *Server) i64 {
    return Io.Clock.Timestamp.now(s.io, .awake).raw.toSeconds();
}

pub fn inGrace(s: *Server) bool {
    return s.now() < s.grace_end;
}

/// Release the open slots a client holds, and its locks. Returns how
/// many opens.
pub fn dropOpens(s: *Server, clientid: u64) u32 {
    s.dropLocks(clientid);
    var n: u32 = 0;
    for (&s.opens) |*o| {
        if (o.*) |held| if (held.clientid == clientid) {
            s.dropInode(held.inode);
            o.* = null;
            n += 1;
        };
    }
    return n;
}

pub fn countOpens(s: *Server, clientid: u64) u32 {
    var n: u32 = 0;
    for (&s.opens) |*o| {
        if (o.*) |held| n += @intFromBool(held.clientid == clientid);
    }
    return n;
}

/// Whether `c` has a reboot that a CREATE_SESSION may still confirm: an
/// unconfirmed client id is good for a lease, as a new client's is.
fn rebooting(s: *Server, c: *const Client) bool {
    return if (c.reboot) |next| s.now() - next.since <= s.limits.lease else false;
}

/// Record `c` becomes the client its EXCHANGE_ID with another verifier
/// announced, with no session and nothing held: what the old client id
/// had went with the instance that made it, and no session will carry
/// that id again.
fn becomeRebooted(s: *Server, c: *Client, next: Server.Reboot) void {
    const released = s.dropOpens(c.clientid);
    if (released > 0) log("    the old clientid {x}'s {d} open(s) released", .{ c.clientid, released });
    if (c.clientid != 0) s.dropDelegs(c.clientid, "client rebooted");
    c.verifier = next.verifier;
    c.clientid = next.clientid;
    c.seq_flags = next.seq_flags;
    c.create_seq = 1;
    c.create_reply_len = 0; // §18.36.4: the slot starts over, with no result to replay
    c.session = null;
    c.renewed = s.now();
    c.courtesy = false;
    c.reclaimed = false;
    c.persisted = false;
    c.recorded = false;
    c.reboot = null;
}

/// Free record `i` with everything it holds: opens, delegations, and
/// the record on disk. A reboot under way keeps the record, for the
/// CREATE_SESSION to come. Called under the lock.
pub fn releaseClient(s: *Server, i: usize, why: []const u8, idle: i64) void {
    const c = &s.clients[i].?;
    const opens = s.dropOpens(c.clientid);
    log("courtesy clientid {x} (record {d}) released {s} after {d} s idle: {d} open(s) released, session {s}", .{ c.clientid, i, why, idle, opens, if (c.session != null) "dropped" else "none" });
    s.dropDelegs(c.clientid, why);
    s.removeRecord(c.owner[0..c.owner_len], why);
    if (rebooting(s, c)) becomeRebooted(s, c, c.reboot.?) else s.clients[i] = null;
}

/// §8.3, §18.46.3: a successful SEQUENCE renews the lease. A courtesy
/// client was only quiet, so §8.3's "the server MAY renew the lease"
/// is taken and the remaining courtesy state stays intact; any
/// delegation revoked while it was quiet stays parked as `.revoked`
/// and is announced on SEQUENCE (unless `seq_flags` is false) until
/// DELEGRETURN or FREE_STATEID frees it.
pub fn renew(s: *Server, c: *Client) void {
    const t = s.now();
    if (c.courtesy) {
        const i = (@intFromPtr(c) - @intFromPtr(&s.clients)) / @sizeOf(?Client);
        log("courtesy clientid {x} (record {d}) renewed by SEQUENCE after {d} s idle: {d} open(s) kept, session {s}", .{ c.clientid, i, t - c.renewed, s.countOpens(c.clientid), if (c.session != null) "kept" else "none" });
        c.courtesy = false;
    }
    c.renewed = t;
}

/// §8.4.3: a client whose lease has run out may have everything it
/// held released, or kept "for a considerable period" while nothing
/// conflicts. barge keeps it, as nfsd does: the first sweep after the
/// lease marks the client courtesy, and it is released after
/// `courtesyLimit` of silence, or sooner by a conflicting LOCK, LOCKT or
/// OPEN (`releaseCourtesy`) or by a new EXCHANGE_ID that needs the
/// record (`freeRecord`). A delegation a courtesy client holds is
/// recalled like any other when a conflict comes, and revoked when the
/// recall goes unanswered for a lease (§10.4.5). Returns how many
/// records went. Called under the lock.
pub fn expire(s: *Server) u32 {
    const t = s.now();
    var freed: u32 = 0;
    for (&s.clients, 0..) |*entry, i| {
        const c = &(entry.* orelse continue);
        const idle = t - c.renewed;
        if (idle <= s.limits.lease) continue;
        if (idle > s.courtesyLimit(c.clientid)) {
            s.releaseClient(i, "by the laundromat", idle);
            freed += 1;
        } else if (!c.courtesy) {
            c.courtesy = true;
            log("lease of clientid {x} (record {d}) expired after {d} s idle: courtesy, {d} open(s) kept, session {s}", .{ c.clientid, i, idle, s.countOpens(c.clientid), if (c.session != null) "kept" else "none" });
        }
    }
    return freed;
}

/// How long a client may stay silent before its record goes: ten
/// leases if it holds nothing; no limit if it holds opens or delegations
/// (locks come with opens). Such a client is released only for another
/// client: a conflict (`releaseCourtesy`), a full table (`releaseIdlest`)
/// or a record a new EXCHANGE_ID needs (`freeRecord`). nfsd's reaper
/// likewise keeps a courtesy client that holds state until its client
/// count reaches its limit or memory runs short (nfs4_get_client_reaplist,
/// the courtesy shrinker). Ten leases for both was 15 minutes on the NAS:
/// a Mac asleep longer with a file open came back to BADSESSION,
/// reclaimed its open after RECLAIM_COMPLETE, got NO_GRACE and
/// BAD_STATEID, and looped (#7); a day would only move that to a
/// weekend.
pub fn courtesyLimit(s: *Server, clientid: u64) i64 {
    const holds = s.countOpens(clientid) > 0 or for (&s.delegs) |*d| {
        if (d.*) |*held| if (held.clientid == clientid and held.state != .revoked) break true;
    } else false;
    return if (holds) std.math.maxInt(i64) else @as(i64, courtesy_leases) * s.limits.lease;
}

/// nfsd's lm_lock_expirable and nfs4_resolve_deny_conflicts_locked: a
/// courtesy client whose state refuses another client's LOCK, LOCKT or
/// OPEN is released with everything it holds, so a client that went to
/// sleep holding a lock or a deny reservation does not block the others
/// while `courtesyLimit` keeps it, which for such a client is indefinitely. A client whose lease has run
/// out counts before the sweeper has marked it. False for a live client.
/// Called under the lock.
pub fn releaseCourtesy(s: *Server, clientid: u64, why: []const u8) bool {
    for (&s.clients, 0..) |*entry, i| {
        const c = &(entry.* orelse continue);
        if (c.clientid != clientid) continue;
        const idle = s.now() - c.renewed;
        if (!c.courtesy and idle <= s.limits.lease) return false;
        s.releaseClient(i, why, idle);
        return true;
    }
    return false;
}

/// The tables an OPEN or a LOCK can find full.
pub const Table = enum { opens, locks, ranges };

/// A full table is barge's form of nfsd's memory pressure, under which
/// nfsd's shrinker releases courtesy clients, longest idle first
/// (nfs4_get_courtesy_client_reaplist). Releases the courtesy client
/// idle longest that holds a slot in `table`, other than the asking
/// `clientid`, so courtesy clients kept without a time limit never keep
/// a live client from opening or locking. False if there is none. Called under
/// the lock.
pub fn releaseIdlest(s: *Server, table: Table, clientid: u64, why: []const u8) bool {
    const t = s.now();
    var best: ?usize = null;
    var best_idle: i64 = 0;
    for (&s.clients, 0..) |*entry, i| {
        const c = &(entry.* orelse continue);
        const idle = t - c.renewed;
        if (c.clientid == clientid or (!c.courtesy and idle <= s.limits.lease)) continue;
        if (!holdsIn(s, table, c.clientid)) continue;
        if (best == null or idle > best_idle) {
            best = i;
            best_idle = idle;
        }
    }
    const i = best orelse return false;
    s.releaseClient(i, why, best_idle);
    return true;
}

fn holdsIn(s: *Server, table: Table, clientid: u64) bool {
    switch (table) {
        .opens => return s.countOpens(clientid) > 0,
        .locks => for (&s.locks) |*entry| {
            if (entry.*) |*l| if (l.clientid == clientid) return true;
        },
        .ranges => for (&s.ranges) |*entry| {
            if (entry.*) |*r| if ((&s.locks[r.state].?).clientid == clientid) return true;
        },
    }
    return false;
}

/// A record for a new owner. When all are taken, the courtesy clients
/// (those whose lease has run out) give one up: the one holding the
/// fewest opens, the longest idle among those. Null if every record
/// belongs to a client with a live lease. Called under the lock.
pub fn freeRecord(s: *Server) ?*?Client {
    const t = s.now();
    var best: ?usize = null;
    var best_opens: u32 = 0;
    var best_idle: i64 = 0;
    for (&s.clients, 0..) |*entry, i| {
        const c = &(entry.* orelse return entry); // a free record
        const idle = t - c.renewed;
        if ((!c.courtesy and idle <= s.limits.lease) or rebooting(s, c)) continue;
        const opens = s.countOpens(c.clientid);
        if (best == null or opens < best_opens or (opens == best_opens and idle > best_idle)) {
            best = i;
            best_opens = opens;
            best_idle = idle;
        }
    }
    const i = best orelse return null;
    s.releaseClient(i, "for a new EXCHANGE_ID", best_idle);
    return &s.clients[i];
}

pub fn exchangeId(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer) !Status {
    const verifier = try r.fixed(8);
    const ownerid = try r.bytes();
    const flags = try r.word();
    switch (@as(nfs4.StateProtectHow, @fromBackingInt(try r.word()))) {
        .none => {},
        // §18.35.3: both rest on RPCSEC_GSS, and barge has AUTH_SYS only; nfsd's
        // answers to a client without GSS, and for the SSV it does not do either
        .mach_cred => return result(w, .exchange_id, .inval),
        .ssv => return result(w, .exchange_id, .encr_alg_unsupp),
        _ => return error.BadLength,
    }
    const n_impl = try r.word();
    if (n_impl > 1) return error.BadLength;
    var domain: []const u8 = "";
    var name: []const u8 = "";
    if (n_impl == 1) {
        domain = try r.bytes();
        name = try r.bytes();
        _ = try r.hyper(); // nii_date seconds
        _ = try r.word(); // nii_date nseconds
    }
    log("  EXCHANGE_ID verifier {x} owner {d} bytes flags 0x{x:0>8}", .{ verifier, ownerid.len, flags });
    log("    client says it is {s} \"{s}\"", .{ domain, std.mem.trimEnd(u8, name, "\x00") });

    if (ownerid.len > Server.max_client_owner) {
        log("    owner longer than {d} bytes -> resource", .{Server.max_client_owner});
        return result(w, .exchange_id, .resource);
    }
    // macOS turns status flags it does not expect into a full recovery (Client.seq_flags)
    const seq_flags = !std.mem.eql(u8, domain, "apple.com");
    if (!seq_flags) log("    apple.com: CB_PATH_DOWN and RECALLABLE_STATE_REVOKED are not announced to it", .{});
    var next: Server.Reboot = .{ .verifier = verifier[0..8].*, .clientid = 0, .since = s.now(), .seq_flags = seq_flags };
    const client: *Client = if (s.findOwner(ownerid)) |c| c else blk: {
        // §18.35.4 case 1, a new owner: a record and a client id for it
        const free = s.freeRecord() orelse {
            log("    all {d} client records in use, none of them courtesy -> resource", .{max_clients});
            return result(w, .exchange_id, .resource);
        };
        free.* = .{ .verifier = @splat(0), .owner = undefined, .owner_len = @intCast(ownerid.len), .clientid = 0, .create_seq = 1, .renewed = s.now() };
        const record = &free.*.?;
        @memcpy(record.owner[0..ownerid.len], ownerid);
        break :blk record;
    };
    const record = (@intFromPtr(client) - @intFromPtr(&s.clients)) / @sizeOf(?Client);
    if (client.clientid != 0 and std.mem.eql(u8, &client.verifier, verifier)) {
        // §18.35.4 case 2: the same client asking again gets the same answer
        log("    known owner, same verifier -> clientid {x} again", .{client.clientid});
        client.seq_flags = seq_flags;
        next.clientid = client.clientid;
    } else {
        const again = if (client.reboot) |old| std.mem.eql(u8, &old.verifier, verifier) else false;
        if (again) next.clientid = client.reboot.?.clientid else {
            next.clientid = (s.boot << 32) | s.next_clientid;
            s.next_clientid += 1;
        }
        if (client.confirmed()) {
            // §18.35.4 case 5: a restart of the client, or somebody using its
            // name. What it holds stays until a CREATE_SESSION confirms the new id
            client.reboot = next;
            log("    client record {d}: another verifier than clientid {x}'s -> clientid {x}, to be confirmed", .{ record, client.clientid, next.clientid });
        } else {
            // case 1, the new record above, or case 4, one never confirmed, replaced
            becomeRebooted(s, client, next);
            client.recorded = s.inGrace() and s.hasRecord(client.owner[0..client.owner_len]);
            client.awaited = client.recorded;
            if (client.recorded) log("    the last instance recorded this owner: it may reclaim", .{});
            log("    client record {d}: clientid {x}", .{ record, client.clientid });
        }
    }

    _ = try result(w, .exchange_id, .ok);
    try w.hyper(next.clientid);
    try w.word(if (next.clientid == client.clientid) client.create_seq else 1); // eir_sequenceid: what the next CREATE_SESSION must carry
    try w.word(nfs4.exchgid4_flag_use_non_pnfs);
    try w.word(0); // SP4_NONE
    try w.hyper(0); // so_minor_id
    try w.bytes("barge");
    try w.bytes("barge");
    try w.word(1);
    try w.bytes("github.com");
    try w.bytes("barge 0.1");
    try w.hyper(0);
    try w.word(0);
    return .ok;
}

/// The least a request and its reply take: the RPC header with an empty
/// credential, a COMPOUND's own fields, and SEQUENCE.
const min_request = 40 + 12 + 36;
const min_response = 24 + 12 + 44;

pub fn createSession(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, conn: *Connection, minor: u32) !Status {
    const clientid = try r.hyper();
    const seq = try r.word();
    const flags = try r.word();
    const fore = try ChannelAttrs.read(r);
    const back = try ChannelAttrs.read(r);
    const cb_program = try r.word();
    const n_sec = try r.word();
    var i: u32 = 0;
    var usable = n_sec == 0;
    while (i < n_sec) : (i += 1) {
        const flavor: Rpc.AuthFlavor = @fromBackingInt(@intCast(try r.word()));
        switch (flavor) {
            .none => usable = true,
            .sys => {
                usable = true;
                _ = try r.word();
                const machine = try r.bytes();
                const uid = try r.word();
                const gid = try r.word();
                const gids = try r.word();
                var g: u32 = 0;
                while (g < gids) : (g += 1) _ = try r.word();
                log("    callback credentials: AUTH_SYS uid {d} gid {d} from \"{s}\"", .{ uid, gid, machine });
            },
            .gss => { // gss_cb_handles4: a service and two handles
                _ = try r.word();
                _ = try r.bytes();
                _ = try r.bytes();
            },
            _ => return error.BadLength,
        }
    }
    if (!usable) {
        // §18.36.3 has no status for a server without RPCSEC_GSS; this is nfsd's
        log("  CREATE_SESSION clientid {x}: RPCSEC_GSS callbacks only -> encr_alg_unsupp", .{clientid});
        return result(w, .create_session, .encr_alg_unsupp);
    }
    log("  CREATE_SESSION clientid {x} seq {d} flags 0x{x} cb_program 0x{x}", .{ clientid, seq, flags, cb_program });
    log("    asked:   request {d} response {d} cached {d} ops {d} slots {d}", .{ fore.maxrequestsize, fore.maxresponsesize, fore.maxresponsesize_cached, fore.maxoperations, fore.maxrequests });

    const client = s.findClient(clientid) orelse s.findReboot(clientid) orelse {
        log("    no client with that id -> stale_clientid", .{});
        return result(w, .create_session, .stale_clientid);
    };
    const rebooted = client.clientid != clientid; // the first of an unconfirmed client id
    if (!rebooted and seq +% 1 == client.create_seq and client.create_reply_len > 0) {
        // §18.36.4: "the server returns the cached result", the bytes sent the first
        // time, whether or not the session they name has been destroyed since
        const cached = client.create_reply[0..client.create_reply_len];
        log("    CREATE_SESSION seq {d} again -> the first result, {d} bytes, session {x}, {s}", .{ seq, cached.len, cached[8..12], if (client.session != null) "which stands" else "which is gone" });
        try w.fixed(cached);
        return .ok;
    }
    const expected = if (rebooted) 1 else client.create_seq;
    if (seq != expected) {
        log("    CREATE_SESSION seq {d}, expected {d} -> seq_misordered", .{ seq, expected });
        return result(w, .create_session, .seq_misordered);
    }
    // §18.36.3: a session too small for a SEQUENCE could never be used
    if (fore.maxrequestsize < min_request or fore.maxresponsesize < min_response) return result(w, .create_session, .toosmall);
    if (fore.maxoperations == 0 or fore.maxrequests == 0) return result(w, .create_session, .inval);
    if (rebooted) {
        // §18.35.4 case 5: the client did restart
        log("    confirms the reboot of clientid {x}", .{client.clientid});
        becomeRebooted(s, client, client.reboot.?);
    }

    const granted: ChannelAttrs = .{
        .headerpadsize = 0,
        .maxrequestsize = @min(fore.maxrequestsize, s.limits.max_request),
        .maxresponsesize = @min(fore.maxresponsesize, s.limits.max_response),
        .maxresponsesize_cached = @min(fore.maxresponsesize_cached, s.limits.max_cached),
        .maxoperations = @min(fore.maxoperations, s.limits.max_ops),
        .maxrequests = @min(fore.maxrequests, s.limits.slots),
        .rdma_ird = null,
    };
    log("    granted: request {d} response {d} cached {d} ops {d} slots {d}", .{ granted.maxrequestsize, granted.maxresponsesize, granted.maxresponsesize_cached, granted.maxoperations, granted.maxrequests });

    // The clientid, then eight random bytes (#14). A clientid is the boot
    // second and a counter, and BIND_CONN_TO_SESSION and SEQUENCE trust the
    // session id alone (AUTH_SYS has no SP4_MACH_CRED to check it against),
    // so a counter here let any host that could guess it take a client's
    // back channel or act as that client.
    var sessionid: [16]u8 = undefined;
    std.mem.writeInt(u64, sessionid[0..8], clientid, .big);
    s.io.random(sessionid[8..16]);
    // a recall out on the session this one replaces, unanswered, goes on the new one
    if (client.session) |*old| s.loseBackchannel(old);
    client.session = .{ .minor = minor, .id = sessionid, .clientid = clientid, .granted = granted, .csr_flags = sessionFlags(flags), .back_attrs = backGranted(back) };
    // the program stays with the session for a BIND_CONN_TO_SESSION to use
    client.session.?.back = .{ .program = cb_program };
    if (sessionFlags(flags) & create_session_flag_conn_back_chan != 0) {
        // §18.36.3: this connection is now also the session's backchannel
        client.session.?.back.conn = conn;
        log("    backchannel: this connection, program 0x{x}, 1 slot", .{cb_program});
        // the recalls that waited for one; not before the client has this reply (bindConn)
        s.recallLater(&client.session.?.back, 20);
    }
    client.create_seq = seq + 1;

    const start = w.pos;
    _ = try result(w, .create_session, .ok);
    try w.fixed(&sessionid);
    try w.word(seq);
    try w.word(sessionFlags(flags));
    try granted.write(w);
    try backGranted(back).write(w);
    // the slot of §18.36.4 keeps what was just sent
    const sent = w.buf[start..w.pos];
    @memcpy(client.create_reply[0..sent.len], sent);
    client.create_reply_len = @intCast(sent.len);
    return .ok;
}

/// The flags CREATE_SESSION answers: never PERSIST, since the slot reply
/// cache is not kept on disk; CONN_BACK_CHAN if the client asked and barge can use it.
pub fn sessionFlags(asked: u32) u32 {
    const back = if (delegations) create_session_flag_conn_back_chan else 0;
    return asked & back;
}

/// SEQUENCE's sr_status_flags (§18.46.3). RESTART_RECLAIM_NEEDED until
/// the client's global RECLAIM_COMPLETE after a restart. CB_PATH_DOWN
/// while a session that asked for a backchannel has none, because its
/// connection closed: the client then binds a new one with
/// BIND_CONN_TO_SESSION (Linux, nfs41_handle_cb_path_down).
/// RECALLABLE_STATE_REVOKED (0x40) while the client has a parked
/// `.revoked` delegation awaiting FREE_STATEID or DELEGRETURN. Both
/// `CB_PATH_DOWN` and `0x40` are suppressed when `seq_flags` is false
/// (`apple.com`).
pub fn statusFlags(s: *const Server, client: *const Client) u32 {
    var flags: u32 = 0;
    if (client.recorded and !client.reclaimed) flags |= nfs4.seq4_status_restart_reclaim_needed;
    if (!client.seq_flags) return flags;
    if (client.session) |*session| {
        const asked = session.csr_flags & create_session_flag_conn_back_chan != 0;
        if (asked and session.back.conn == null) flags |= nfs4.seq4_status_cb_path_down;
    }
    for (&s.delegs) |*entry| {
        if (entry.*) |d| if (d.clientid == client.clientid and d.state == .revoked) {
            flags |= nfs4.seq4_status_recallable_state_revoked;
            break;
        };
    }
    return flags;
}

/// BIND_CONN_TO_SESSION (§18.34): the connection this request came on
/// joins the session's fore channel, its backchannel, or both. A client
/// whose connection broke binds the new one this way after SEQUENCE
/// says its backchannel is down; the recalls held for it go out then.
/// It must be the compound's only operation (§18.34.3), and it needs no
/// SEQUENCE. Any connection already carries the fore channel (SP4_NONE),
/// so only the backchannel changes. Called under the lock.
pub fn bindConn(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, conn: *Connection, only: bool) !Status {
    const sessionid = try r.fixed(16);
    const dir: nfs4.ChannelDirFromClient = @fromBackingInt(try r.word());
    _ = try r.boolean(); // bctsa_use_conn_in_rdma_mode: barge has TCP only
    if (!only) {
        log("  BIND_CONN_TO_SESSION with other operations -> not_only_op", .{});
        return result(w, .bind_conn_to_session, .not_only_op);
    }
    const client = s.findSession(sessionid) orelse {
        log("  BIND_CONN_TO_SESSION for session {x}, which no client has -> badsession", .{sessionid[0..4]});
        return result(w, .bind_conn_to_session, .badsession);
    };
    const session = &client.session.?;
    // what this connection becomes: the fore channel always; the
    // backchannel when asked for and barge can call back (Linux)
    const answer: nfs4.ChannelDirFromServer = switch (dir) {
        .fore => .fore,
        .fore_or_both => if (delegations) .both else .fore,
        .back => if (delegations) .back else return result(w, .bind_conn_to_session, .inval),
        .back_or_both => if (delegations) .both else return result(w, .bind_conn_to_session, .inval),
        _ => return result(w, .bind_conn_to_session, .inval),
    };
    if (answer != .fore and session.back.conn != conn) {
        if (session.back.conn != null) s.loseBackchannel(session);
        session.back.conn = conn;
        log("  BIND_CONN_TO_SESSION {x} of clientid {x}: this connection is the backchannel now, program 0x{x}, seq {d}", .{ sessionid[0..4], client.clientid, session.back.program, session.back.seq });
        // Not yet: Linux answers any callback NFS4ERR_DELAY until it has
        // this reply (its callback slot table drains while BIND_CONN is out).
        s.recallLater(&session.back, 20);
    } else {
        log("  BIND_CONN_TO_SESSION {x} of clientid {x}, direction {d} -> {d}", .{ sessionid[0..4], client.clientid, @backingInt(dir), @backingInt(answer) });
    }
    _ = try result(w, .bind_conn_to_session, .ok);
    try w.fixed(sessionid);
    try w.word(@backingInt(answer));
    try w.word(0); // bctsr_use_conn_in_rdma_mode: false
    return .ok;
}

/// One callback at a time, so one backchannel slot (§18.36.3).
pub fn backGranted(asked: ChannelAttrs) ChannelAttrs {
    var a = asked;
    a.maxrequests = 1;
    return a;
}

/// SEQUENCE's result: operation, status, session id and five words.
const result_bytes = 8 + 16 + 5 * 4;

pub fn sequenceOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, seq: *Sequenced, position: u32, nops: u32) !Status {
    const sessionid = try r.fixed(16);
    const sequenceid = try r.word();
    const slotid = try r.word();
    const highest_at = r.pos;
    const highest = try r.word();
    const cachethis = try r.boolean();
    if (position != 0) {
        log("  SEQUENCE at position {d} -> sequence_pos", .{position});
        return result(w, .sequence, .sequence_pos);
    }
    s.hold();
    defer s.release();
    const client = s.findSession(sessionid) orelse {
        log("  SEQUENCE for session {x}, which no client has -> badsession", .{sessionid[0..4]});
        return result(w, .sequence, .badsession);
    };
    const idle = s.now() - client.renewed;
    if (idle > s.courtesyLimit(client.clientid)) {
        // past the courtesy limit: the sweeper has not looked yet, but the state is gone all the same
        s.releaseClient((@intFromPtr(client) - @intFromPtr(&s.clients)) / @sizeOf(?Client), "by a late SEQUENCE", idle);
        log("  SEQUENCE for session {x}, whose client was released -> badsession", .{sessionid[0..4]});
        return result(w, .sequence, .badsession);
    }
    const session = &client.session.?;
    seq.clientid = client.clientid;
    const granted = session.granted;
    if (nops > granted.maxoperations) {
        // §18.36.3: more operations than the session was granted; nfsd checks this before the slot
        log("  SEQUENCE in a compound of {d} ops, {d} granted -> too_many_ops", .{ nops, granted.maxoperations });
        return result(w, .sequence, .too_many_ops);
    }
    if (slotid >= granted.maxrequests) {
        log("  SEQUENCE slot {d} of {d} granted -> badslot", .{ slotid, granted.maxrequests });
        return result(w, .sequence, .badslot);
    }
    const slot = &session.slots[slotid];
    // The whole COMPOUND argument but sa_highest_slotid: Linux encodes a resend anew, with the highest slot
    // it uses by then, and a RENAME taken for another request would run a second time under a new id.
    // hash, seq and state are read and written under the same lock.
    var args: std.hash.Wyhash = .init(0);
    args.update(r.buf[0..highest_at]);
    args.update(r.buf[r.pos - 4 ..]);
    const hash = args.final();
    if (slot.state != .idle and sequenceid == slot.seq and hash != slot.hash) {
        // §2.10.6.1.3.1: same slot, same sequence id, different request: not a retry.
        log("  SEQUENCE slot {d} seq {d} again with other arguments -> seq_false_retry", .{ slotid, sequenceid });
        return result(w, .sequence, .seq_false_retry);
    }
    if (slot.state == .busy) {
        // §2.10.6.2: the request on this slot is still running; the answer is "ask again"
        log("  SEQUENCE slot {d} seq {d} while seq {d} is still running -> delay", .{ slotid, sequenceid, slot.seq });
        return result(w, .sequence, .delay);
    }
    if (slot.state == .done and sequenceid == slot.seq) {
        log("  SEQUENCE slot {d} seq {d} again -> {d} cached bytes", .{ slotid, sequenceid, slot.len });
        w.pos = seq.body_at;
        try w.fixed(slot.reply[0..slot.len]);
        seq.replayed = true;
        s.renew(client); // §8.3: a reply from the cache renews too
        return .ok;
    }
    if (sequenceid != slot.seq +% 1) {
        log("  SEQUENCE slot {d} seq {d} after seq {d} -> seq_misordered", .{ slotid, sequenceid, slot.seq });
        return result(w, .sequence, .seq_misordered);
    }
    // §2.10.6.4: the least reply there is, this result and an error after it, has to
    // fit the session and the slot's cache; a long tag or a tiny session leaves no room.
    // Asked before the slot moves: the request has not run.
    const least = w.pos + result_bytes + compound.error_room;
    if (least > granted.maxresponsesize or least - seq.body_at > protocol.reply_cache_bytes) {
        const status: Status = if (least > granted.maxresponsesize) .rep_too_big else .rep_too_big_to_cache;
        log("  SEQUENCE slot {d}: a reply of {d} bytes at least does not fit -> {t}", .{ slotid, least, status });
        return result(w, .sequence, status);
    }
    slot.seq = sequenceid;
    slot.hash = hash;
    slot.state = .busy;
    slot.len = 0;
    s.renew(client); // §18.46.3: SEQUENCE returning NFS4_OK renews the lease
    @memcpy(&seq.sessionid, sessionid);
    seq.slot = slotid;
    seq.cachethis = cachethis;
    seq.max_response = granted.maxresponsesize;
    seq.max_cached = granted.maxresponsesize_cached;
    log("  SEQUENCE slot {d}/{d} seq {d} cachethis={}", .{ slotid, highest, sequenceid, cachethis });
    _ = try result(w, .sequence, .ok);
    try w.fixed(sessionid);
    try w.word(sequenceid);
    try w.word(slotid);
    try w.word(granted.maxrequests - 1);
    try w.word(granted.maxrequests - 1);
    const flags = statusFlags(s, client);
    try w.word(flags);
    if (flags != 0) log("    status flags 0x{x}", .{flags});
    seq.seq_end = w.pos;
    return .ok;
}

/// The compound is done: keep its reply in the slot, whole if the
/// client asked for that, otherwise as the SEQUENCE result followed by
/// the second operation answering NFS4ERR_RETRY_UNCACHED_REP (§2.10.6.1.3).
pub fn remember(s: *Server, sessionid: [16]u8, slotid: u32, seq: *const Sequenced, body: []const u8) !void {
    s.hold();
    defer s.release();
    // The session may have been destroyed while the compound ran; then there is nothing to keep it in.
    const client = s.findSession(&sessionid) orelse return;
    const slot = &client.session.?.slots[slotid];
    var cw: Xdr.Writer = .{ .buf = &slot.reply };
    if (seq.cachethis or seq.second_op == null) {
        try cw.fixed(body);
    } else {
        try cw.fixed(body[0 .. seq.seq_end - seq.body_at]);
        _ = try result(&cw, seq.second_op.?, .retry_uncached_rep);
        cw.patch(0, @backingInt(Status.retry_uncached_rep));
        cw.patch(seq.count_at - seq.body_at, 2);
    }
    slot.len = @intCast(cw.pos);
    slot.state = .done;
}

/// The compound failed after its SEQUENCE, so there is no reply to
/// keep: give the slot back as it was before this request.
pub fn forgetSlot(s: *Server, sessionid: [16]u8, slotid: u32) void {
    s.hold();
    defer s.release();
    // Destroyed while the compound ran: there is no slot to give back.
    const client = s.findSession(&sessionid) orelse return;
    const slot = &client.session.?.slots[slotid];
    slot.seq -%= 1;
    slot.state = .idle;
}

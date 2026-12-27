//! Shared server state. Domain modules implement its operations.
const std = @import("std");
const Io = std.Io;
const Export = @import("../export.zig");
const Exports = @import("../exports.zig");
const Connection = @import("../transport.zig").Connection;
const Server = @This();
const protocol = @import("protocol.zig");
const Limits = protocol.Limits;
const Op = protocol.Op;
const Trailer = protocol.Trailer;
const reply_cache_bytes = protocol.reply_cache_bytes;
const ChannelAttrs = protocol.ChannelAttrs;

limits: Limits = .{},
state_dir: Io.Dir = .cwd(),
/// This start's number, larger than any before it (recovery.nextBoot).
boot: u64,
io: Io,
exports: Exports,
/// Disable delegation grants for controlled recovery tests or clients with broken recovery.
delegations_enabled: bool = true,
next_clientid: u64 = 1,
clients: [max_clients]?Client = @splat(null),
opens: [max_opens]?Open = @splat(null),
inodes: [max_opens]?HeldInode = @splat(null),
delegs: [max_delegs]?Deleg = @splat(null),
/// The changes clients are making through barge, per file and client
/// (dk 1879): while another client's change runs, a holder's own change
/// waits, and no delegation is granted on the file.
changing: [max_changing]?Changing = @splat(null),
/// Files recalled because someone other than the holder changed them:
/// no new delegation on one until `until` (dk 1879), as nfsd's
/// block_delegations holds them off.
recalled_files: [max_recalled_files]?RecalledFile = @splat(null),
next_recalled_file: usize = 0,
locks: [max_locks]?LockState = @splat(null),
ranges: [max_ranges]?Range = @splat(null),
next_gen: u32 = 1,
/// The second half of the write verifier (§18.32.3): bumped whenever a
/// WRITE, COPY or fsync fails, as nfsd's nfsd_reset_write_verifier does,
/// so a client holding UNSTABLE data that may not have reached the disk
/// sees a new verifier at COMMIT and sends it again. `boot` cannot change
/// instead: clientids and stateids carry it.
write_failures: std.atomic.Value(u32) = .init(0),
next_cb_xid: u32 = 0x6200_0000,
/// The inotify instance that watches every delegated inode.
notify: i32 = -1,
/// The recaller thread's eventfd: written when a recall is put off, so
/// that it works out again when to wake (recallsDue).
wake: i32 = -1,
mutex: Io.Mutex = .init,
/// Whole-value xattr replacements must not interleave. Never acquire
/// the server mutex while holding one of these locks.
attr_locks: [64]Io.Mutex = @splat(.init),
/// The grace period (§8.4.2.1): until this second on the monotonic
/// clock, clients may reclaim what the last instance gave them.
grace_end: i64 = 0,
/// barge.deny was there at the start: the last instance may have held
/// an open that denied reads, and every new open waits out the grace
/// period. Whether barge.deny is there now, and the lease it holds.
deny_grace: bool = false,
deny_recorded: bool = false,
deny_lease: u32 = 0,
/// §8.4.3's records: how many clients the last instance recorded,
/// and how many of them have sent RECLAIM_COMPLETE since this start.
/// When the second count reaches the first, the grace period is over.
reclaimers: u32 = 0,
completed: u32 = 0,
/// The records of the clients that did not finish are removed once,
/// when the grace period ends.
purged: bool = false,

/// One client the server knows: the owner it named in EXCHANGE_ID,
/// the client id it was given, the sequence number its next
/// CREATE_SESSION must carry, its session, if it has made one, and
/// when it last renewed its lease.
pub const Client = struct {
    verifier: [8]u8,
    owner: [max_client_owner]u8,
    owner_len: u16,
    clientid: u64,
    create_seq: u32,
    session: ?Session = null,
    renewed: i64,
    /// The client has sent its global RECLAIM_COMPLETE (§18.51.3): no
    /// more reclaims from it, and only now may it open anything new.
    reclaimed: bool = false,
    /// The last instance recorded this owner, so it may reclaim what
    /// it held from it.
    recorded: bool = false,
    /// The grace period waits for this owner's RECLAIM_COMPLETE: as
    /// `recorded`, but it outlives a reboot of the client, which leaves
    /// it nothing to reclaim.
    awaited: bool = false,
    /// Durable record covering this instance's grants, distinct from previous-boot eligibility.
    persisted: bool = false,
    /// The CREATE_SESSION reply cache of §18.36.4, one slot, as the bytes
    /// of the operation's result that went out for sequence
    /// `create_seq - 1`. Empty until the first success, and it outlives
    /// the session: DESTROY_SESSION discards the session's reply cache
    /// (§18.37.3), not this one. (Part 6, exercise 1)
    create_reply: [create_reply_max]u8 = undefined,
    create_reply_len: u8 = 0,
    /// The lease ran out and nothing was released: the record, the
    /// session, the opens and the delegations are kept until another
    /// EXCHANGE_ID needs the record, a conflicting LOCK, LOCKT or OPEN
    /// comes, an OPEN or LOCK finds a table full, or `courtesyLimit`
    /// passes (§8.4.3). (Part 7, exercise 1)
    courtesy: bool = false,
    /// SEQUENCE may tell this client status flags such as CB_PATH_DOWN
    /// or RECALLABLE_STATE_REVOKED. False for a client that says it is
    /// apple.com: macOS has no BIND_CONN_TO_SESSION, and its
    /// nfs41_sequence_get turns unexpected flags into NFSERR_SEQSTATUSERR
    /// and a full state recovery.
    seq_flags: bool = true,
    /// EXCHANGE_ID came with another verifier and no CREATE_SESSION has
    /// confirmed it (§18.35.4 case 5). Kept in the owner's own record, so
    /// that whoever sends such requests fills no table.
    reboot: ?Reboot = null,

    /// Whether a CREATE_SESSION confirmed the client id (§18.35.4).
    pub fn confirmed(c: *const Client) bool {
        return c.create_reply_len > 0;
    }

    pub fn ownedBy(c: *const Client, owner: []const u8) bool {
        return std.mem.eql(u8, c.owner[0..c.owner_len], owner);
    }
};
/// A client id given out and not confirmed: what its record becomes when it is.
pub const Reboot = struct { verifier: [8]u8, clientid: u64, since: i64, seq_flags: bool };
pub const max_clients = 64;
pub const max_records = max_clients;
/// op + status + sessionid + sequenceid + flags + two channel attribute blocks of up to eight words
pub const create_reply_max = 4 + 4 + 16 + 4 + 4 + 2 * 32;
/// How many leases of silence a courtesy client that holds nothing
/// keeps its record and session for. One that holds opens or
/// delegations has no time limit (`courtesyLimit`).
pub const courtesy_leases = 10;
pub const max_owner = 128;
/// A client owner (EXCHANGE_ID's co_ownerid) may be as long as any
/// opaque (NFS4_OPAQUE_LIMIT, RFC 8881 §2.4): macOS 27 sends 151 bytes.
pub const max_client_owner = 1024;

/// One session: its id, the client it belongs to, what CREATE_SESSION
/// granted it, the flags and back channel it answered with, kept for
/// a retry, and its slots.
pub const Session = struct {
    minor: u32 = 1,
    id: [16]u8,
    clientid: u64,
    granted: ChannelAttrs,
    csr_flags: u32,
    back_attrs: ChannelAttrs,
    slots: [max_slots]Slot = @splat(.{}),
    back: Backchannel = .{},
};

/// The connection the client offered for callbacks (§2.10.3.1), the
/// program to call there, and the one slot barge uses on it: its
/// sequence id and whether a callback is out on it now.
pub const Backchannel = struct {
    conn: ?*Connection = null,
    program: u32 = 0,
    seq: u32 = 0,
    busy: bool = false,
    /// The delegation whose CB_RECALL is out now, by index and generation:
    /// if the connection goes before the reply, the recall is sent again
    /// on the next one with the same sequence id.
    pending: ?usize = null,
    pending_gen: u32 = 0,
    /// That callback's xid, which its reply carries, and when it was put
    /// here (millis): the client has a lease to answer it.
    xid: u32 = 0,
    sent: i64 = 0,
    /// The callback itself until the connection's thread takes it to the
    /// socket (sendCalls); empty, it is on its way.
    call: [512]u8 = undefined,
    call_len: u16 = 0,
    /// The xid of the last one it took: by the time the write fails, that
    /// callback may have been given up and a newer one be waiting here.
    taken: u32 = 0,
    /// No callback before this time (millis), 0 for none: the client
    /// answered NFS4ERR_DELAY, or bound this connection a moment ago.
    not_before: i64 = 0,
    /// The last wait after NFS4ERR_DELAY, doubled each time up to 2 s.
    backoff: u32 = 0,
};

/// One slot of the session's reply cache: the last sequence id seen on
/// it, whether that request is still running, and its reply. The reply
/// may be the cache size plus the result of the operation that did not
/// fit (§2.10.6.4).
pub const Slot = struct {
    seq: u32 = 0,
    /// Hash of the arguments of the request that owns `seq`: a retry
    /// must match it (§2.10.6.1.3.1). Part 4, exercise 1.
    hash: u64 = 0,
    state: enum { idle, busy, done } = .idle,
    len: u32 = 0,
    reply: [reply_cache_bytes + compound_ops.error_room]u8 = undefined,
};
pub const max_slots = 64;

/// One OPEN the server has granted and not yet seen CLOSEd: what it
/// denies others (§9.7), the client whose session made it and the
/// open-owner it named, and its stateid's seqid, which an upgrade
/// (§9.9) moves on.
pub const Open = struct {
    fh: Export.Fh,
    gen: u32,
    access: u32,
    deny: u32,
    clientid: u64,
    owner: [max_owner]u8,
    owner_len: u8,
    seqid: u32 = 1,
    inode: ?usize = null,
};

/// One open-inode descriptor shared across every Open slot naming the
/// same file handle, kept alive until the last open drops (#23).
pub const HeldInode = struct {
    fh: Export.Fh,
    fd: i32,
    refs: u32 = 1,
};

pub const deny_read: u32 = 1; // OPEN4_SHARE_DENY_READ
/// Every client's opens together: a Linux client holds one per open
/// file per process owner, and a media scan or a build opens many.
pub const max_opens = 1024;

/// One read delegation: the file, the client holding it, the
/// descriptor that carries barge's kernel lease on the file, and where
/// the recall has got to. Its stateids count from max_opens, so one
/// lookup tells an open's stateid from a delegation's.
pub const Deleg = struct {
    fh: Export.Fh,
    gen: u32,
    clientid: u64,
    file: ?Io.File = null,
    state: enum { held, breaking, recalled, revoked } = .held,
    since: i64 = 0,
    revoked_at: i64 = 0,
    /// Session slot and sequence id of the OPEN that granted this
    /// delegation, so a rejected CB_RECALL knows whether the OPEN reply
    /// had already been received (RFC 8881 §2.10.6.1).
    open_slot: ?u32 = null,
    open_seq: u32 = 0,
    recall_rejected: bool = false,
    /// The inotify watch on the file's inode, shared with every other
    /// delegation on the same inode, and the inode as barge last knew
    /// it: at the grant, then after each of the holder's changes.
    watch: i32 = -1,
    seen: Seen = .{},
    /// What started the recall, for the DELEGRETURN log line.
    why: []const u8 = "",
    /// The holder's own changes through barge in flight (WRITE, SETATTR,
    /// RENAME...). While one that writes or truncates the file runs, the
    /// kernel lease is lifted (`unleased`), so that the holder's write
    /// does not recall its own delegation, as nfsd's lm_breaker_owns_lease
    /// arranges (dk 1879); a RENAME, LINK, REMOVE or attribute change
    /// breaks no lease and keeps it (dk 1931).
    own: u16 = 0,
    unleased: bool = false,
};

/// What barge knows of a delegated file's inode. An inotify event or a
/// sweep that finds the inode as recorded saw a change barge had already
/// counted: one from before the grant, or the holder's own. More than
/// the change time, whose ticks on the NAS are coarse: a rename over the
/// file moves the link count, a chmod the mode (dk 1931).
pub const Seen = struct {
    ctime: Export.Stat.Time = .{ .sec = 0, .nsec = 0 },
    mtime: Export.Stat.Time = .{ .sec = 0, .nsec = 0 },
    nlink: u32 = 0,
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,

    pub fn of(st: Export.Stat) Seen {
        return .{ .ctime = st.ctime, .mtime = st.mtime, .nlink = st.nlink, .mode = st.mode, .uid = st.uid, .gid = st.gid };
    }

    pub fn eql(a: Seen, b: Seen) bool {
        return std.meta.eql(a, b);
    }
};
pub const max_delegs = 64;

/// One client's changes in flight on one file, from changeBegin to changeEnd.
pub const Changing = struct { fh: Export.Fh, clientid: u64, n: u16 };
/// An entry is per file and client, held only while the operation runs
/// (RENAME holds two), so the table fills only when more than this many
/// files are being changed at once; a change past that is NFS4ERR_DELAY.
/// 64 entries could fill under one client's parallel WRITEs (dk 1931).
pub const max_changing = 256;
/// What a change does to the file: `data` opens it for writing or
/// truncates it, which breaks a kernel lease; `meta` (RENAME, LINK,
/// REMOVE, mode, owner, times, named attributes) breaks none.
pub const ChangeKind = enum { data, meta };

/// A file whose delegation was recalled for another's change, and when
/// new delegations on it may be granted again (milliseconds).
pub const RecalledFile = struct { fh: Export.Fh, until: i64 };
pub const max_recalled_files = 32;
/// How long a recall for another's change holds off new delegations:
/// nfsd's block_delegations keeps a handle in its filter for 30 to 60 s.
/// Longer than the macOS client's longest wait between NFS4ERR_DELAY
/// retries (30 s, from its fourth), so that its retry always lands
/// inside the hold-off a retry before it renewed.
pub const recalled_hold_ms = 60_000;

/// One lock-owner's locks on one file (§9.1.4): the lock stateid, made
/// by the first LOCK under an open, with its own seqid. The ranges it
/// holds are in `ranges`. Its stateids count from `lock_base`.
pub const LockState = struct {
    fh: Export.Fh,
    gen: u32,
    clientid: u64,
    owner: [max_owner]u8,
    owner_len: u8,
    /// The open slot whose open_to_lock_owner made it; CLOSE of that
    /// open ends it.
    open: usize,
    seqid: u32,
};
pub const max_locks = 256;
pub const lock_base = max_opens + max_delegs;

/// One locked byte range of a lock state, from `start` to `last`, both
/// included, so that a lock on the last byte there can be is not empty;
/// a `last` of all ones runs to the end of the file, whatever its size.
pub const Range = struct {
    state: u16,
    start: u64,
    last: u64,
    write: bool,
};
pub const max_ranges = 1024;

/// What a compound carries from its SEQUENCE to its end: the slot it
/// runs on, whether the client asked for the whole reply to be kept,
/// and where in the reply the SEQUENCE result ends.
pub const Sequenced = struct {
    body_at: usize,
    count_at: usize,
    conn: *Connection,
    sessionid: [16]u8 = undefined,
    clientid: u64 = 0,
    slot: ?u32 = null,
    cachethis: bool = false,
    /// The session's ca_maxresponsesize and ca_maxresponsesize_cached,
    /// kept here because the session may be destroyed while this runs.
    max_response: u32 = 0,
    max_cached: u32 = 0,
    replayed: bool = false,
    seq_end: usize = 0,
    second_op: ?Op = null,
    first_op: bool = false,
    last_op: bool = false,
    trailer: ?Trailer = null,
    /// §16.2.3.1.2: the stateid the last operation returned, which a
    /// later one in the same compound may name with the special value
    /// (seqid 1, other all zeros), and the copy SAVEFH keeps of it.
    current_sid: ?Stateid = null,
    saved_sid: ?Stateid = null,
    /// The compound's minor version, 1 or 2. The 4.2 operations run
    /// only when it is 2; under 1 each is NFS4ERR_OP_ILLEGAL, as nfsd's
    /// decoder rejects an opnum past LAST_NFS41_OP (58).
    minor: u32 = 1,
};

pub const records_dir = "barge.clients";

pub const Stateid = struct { seqid: u32, other: [12]u8 };

// Keep the server method API while implementations live with their domain.
const compound_ops = @import("compound.zig");
pub const compound = compound_ops.compound;
pub const startsCompound = compound_ops.startsCompound;
pub const changesState = compound_ops.changesState;
pub const operation = compound_ops.operation;
pub const result = compound_ops.result;
const clients_ops = @import("clients.zig");
pub const findOwner = clients_ops.findOwner;
pub const findClient = clients_ops.findClient;
pub const findSession = clients_ops.findSession;
pub const findReboot = clients_ops.findReboot;
pub const now = clients_ops.now;
pub const inGrace = clients_ops.inGrace;
pub const dropOpens = clients_ops.dropOpens;
pub const countOpens = clients_ops.countOpens;
pub const releaseClient = clients_ops.releaseClient;
pub const renew = clients_ops.renew;
pub const expire = clients_ops.expire;
pub const freeRecord = clients_ops.freeRecord;
pub const courtesyLimit = clients_ops.courtesyLimit;
pub const releaseCourtesy = clients_ops.releaseCourtesy;
pub const Table = clients_ops.Table;
pub const releaseIdlest = clients_ops.releaseIdlest;
pub const exchangeId = clients_ops.exchangeId;
pub const createSession = clients_ops.createSession;
pub const sessionFlags = clients_ops.sessionFlags;
pub const backGranted = clients_ops.backGranted;
pub const sequenceOp = clients_ops.sequenceOp;
pub const remember = clients_ops.remember;
pub const forgetSlot = clients_ops.forgetSlot;
pub const bindConn = clients_ops.bindConn;
pub const statusFlags = clients_ops.statusFlags;
const recovery_ops = @import("recovery.zig");
pub const recordDeny = recovery_ops.recordDeny;
pub const sweepDeny = recovery_ops.sweepDeny;
pub const recordName = recovery_ops.recordName;
pub const recordPath = recovery_ops.recordPath;
pub const hasRecord = recovery_ops.hasRecord;
pub const writeRecord = recovery_ops.writeRecord;
pub const ensureRecord = recovery_ops.ensureRecord;
pub const removeRecord = recovery_ops.removeRecord;
pub const syncRecords = recovery_ops.syncRecords;
pub const purgeRecords = recovery_ops.purgeRecords;
const opens_ops = @import("opens.zig");
pub const isCurrent = opens_ops.isCurrent;
pub const resolve = opens_ops.resolve;
pub const shareConflict = opens_ops.shareConflict;
pub const releaseCourtesyShares = opens_ops.releaseCourtesyShares;
pub const readStateid = opens_ops.readStateid;
pub const stateidOf = opens_ops.stateidOf;
pub const writeStateid = opens_ops.writeStateid;
pub const writeDelegStateid = opens_ops.writeDelegStateid;
pub const findDeleg = opens_ops.findDeleg;
pub const lookupDeleg = opens_ops.lookupDeleg;
pub const lookupOpen = opens_ops.lookupOpen;
pub const checkSeqid = opens_ops.checkSeqid;
pub const ioOpen = opens_ops.ioOpen;
pub const open = opens_ops.open;
pub const allocOpen = opens_ops.allocOpen;
pub const upgradeOpen = opens_ops.upgradeOpen;
pub const close = opens_ops.close;
pub const retainInode = opens_ops.retainInode;
pub const dropInode = opens_ops.dropInode;
pub const holdsHandle = opens_ops.holdsHandle;
pub const writeOpened = opens_ops.writeOpened;
pub const stateidWhat = opens_ops.stateidWhat;
const delegations_ops = @import("delegations.zig");
pub const grantRecalled = delegations_ops.grantRecalled;
pub const forget = delegations_ops.forget;
pub const loseBackchannel = delegations_ops.loseBackchannel;
pub const recallLater = delegations_ops.recallLater;
pub const recallsDue = delegations_ops.recallsDue;
pub const grant = delegations_ops.grant;
pub const lease = delegations_ops.lease;
pub const watchInode = delegations_ops.watchInode;
pub const seenOf = delegations_ops.seenOf;
pub const freeDeleg = delegations_ops.freeDeleg;
pub const revokeDeleg = delegations_ops.revokeDeleg;
pub const dropDelegs = delegations_ops.dropDelegs;
pub const delegreturn = delegations_ops.delegreturn;
pub const millis = delegations_ops.millis;
pub const leaseBroken = delegations_ops.leaseBroken;
pub const fileMoved = delegations_ops.fileMoved;
pub const fileChanged = delegations_ops.fileChanged;
pub const callRecall = delegations_ops.callRecall;
pub const sendCalls = delegations_ops.sendCalls;
pub const callFailed = delegations_ops.callFailed;
pub const recallOthers = delegations_ops.recallOthers;
pub const sendRecalls = delegations_ops.sendRecalls;
pub const callbackReply = delegations_ops.callbackReply;
pub const releaseNameless = delegations_ops.releaseNameless;
pub const sweepDelegs = delegations_ops.sweepDelegs;
pub const Change = delegations_ops.Change;
pub const hasDelegs = delegations_ops.hasDelegs;
pub const changingNow = delegations_ops.changingNow;
pub const changeBegin = delegations_ops.changeBegin;
pub const changeEnd = delegations_ops.changeEnd;
pub const changeBeginLocked = delegations_ops.changeBeginLocked;
pub const changeEndLocked = delegations_ops.changeEndLocked;
const locks_ops = @import("locks.zig");
pub const lock = locks_ops.lock;
pub const lockt = locks_ops.lockt;
pub const locku = locks_ops.locku;
pub const openDowngrade = locks_ops.openDowngrade;
pub const testStateid = locks_ops.testStateid;
pub const freeStateid = locks_ops.freeStateid;
pub const lookupLock = locks_ops.lookupLock;
pub const lockStateidOf = locks_ops.lockStateidOf;
pub const holdsRanges = locks_ops.holdsRanges;
pub const freeLock = locks_ops.freeLock;
pub const dropLocks = locks_ops.dropLocks;
pub const closeLocks = locks_ops.closeLocks;
pub const conflict = locks_ops.conflict;
pub const cut = locks_ops.cut;
pub const classify = locks_ops.classify;
const files_ops = @import("files.zig");
pub const getattr = files_ops.getattr;
pub const verify = files_ops.verify;
pub const accessOp = files_ops.accessOp;
pub const readdir = files_ops.readdir;
pub const read = files_ops.read;
pub const writeVerf = files_ops.writeVerf;
pub const writeOp = files_ops.writeOp;
pub const commitOp = files_ops.commitOp;
pub const copyOp = files_ops.copyOp;
pub const copyRange = files_ops.copyRange;
pub const create = files_ops.create;
pub const remove = files_ops.remove;
pub const rename = files_ops.rename;
pub const link = files_ops.link;
pub const setattr = files_ops.setattr;

pub fn rootExport(s: *Server) *Export {
    return s.exports.rootExport();
}

pub fn setWritable(s: *Server, writable: bool) void {
    s.exports.setSingleWritable(writable);
}

pub fn setSquash(s: *Server, squash: ?Export.Ids) void {
    s.exports.setSingleSquash(squash);
}

pub fn hold(s: *Server) void {
    s.mutex.lockUncancelable(s.io);
}

pub fn release(s: *Server) void {
    s.mutex.unlock(s.io);
}

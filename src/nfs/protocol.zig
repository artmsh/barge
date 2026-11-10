//! NFSv4.1/4.2 wire constants and channel limits.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const Xdr = @import("../xdr.zig");
pub const Server = @import("server.zig");

pub const program = 100003;
pub const version = 4;

pub const Proc = enum(u32) { null = 0, compound = 1, _ };

pub const Op = enum(u32) {
    access = 3,
    close = 4,
    commit = 5,
    create = 6,
    delegpurge = 7,
    delegreturn = 8,
    getattr = 9,
    getfh = 10,
    link = 11,
    lock = 12,
    lockt = 13,
    locku = 14,
    lookup = 15,
    lookupp = 16,
    nverify = 17,
    open = 18,
    openattr = 19,
    open_confirm = 20,
    open_downgrade = 21,
    putfh = 22,
    putpubfh = 23,
    putrootfh = 24,
    read = 25,
    readdir = 26,
    readlink = 27,
    remove = 28,
    rename = 29,
    renew = 30,
    restorefh = 31,
    savefh = 32,
    secinfo = 33,
    setattr = 34,
    setclientid = 35,
    setclientid_confirm = 36,
    verify = 37,
    write = 38,
    release_lockowner = 39,
    backchannel_ctl = 40,
    bind_conn_to_session = 41,
    exchange_id = 42,
    create_session = 43,
    destroy_session = 44,
    free_stateid = 45,
    get_dir_delegation = 46,
    getdeviceinfo = 47,
    getdevicelist = 48,
    layoutcommit = 49,
    layoutget = 50,
    layoutreturn = 51,
    secinfo_no_name = 52,
    sequence = 53,
    set_ssv = 54,
    test_stateid = 55,
    want_delegation = 56,
    destroy_clientid = 57,
    reclaim_complete = 58,
    // NFSv4.2 (RFC 7862 §15): every operation is named, so one barge does not
    // implement gets NFS4ERR_NOTSUPP in a minor-version-2 compound, not OP_ILLEGAL.
    allocate = 59,
    copy = 60,
    copy_notify = 61,
    deallocate = 62,
    io_advise = 63,
    layouterror = 64,
    layoutstats = 65,
    offload_cancel = 66,
    offload_status = 67,
    read_plus = 68,
    seek = 69,
    write_same = 70,
    clone = 71,
    illegal = 10044,
    _,
};
pub const Status = enum(u32) {
    ok = 0,
    perm = 1,
    noent = 2,
    io = 5,
    access = 13,
    exist = 17,
    xdev = 18,
    nxio = 6,
    notdir = 20,
    isdir = 21,
    inval = 22,
    fbig = 27,
    nospc = 28,
    rofs = 30,
    mlink = 31,
    nametoolong = 63,
    notempty = 66,
    dquot = 69,
    stale = 70,
    badhandle = 10001,
    bad_cookie = 10003,
    notsupp = 10004,
    toosmall = 10005,
    serverfault = 10006,
    badtype = 10007,
    delay = 10008,
    same = 10009,
    denied = 10010,
    grace = 10013,
    share_denied = 10015,
    resource = 10018,
    nofilehandle = 10020,
    minor_vers_mismatch = 10021,
    stale_clientid = 10022,
    old_stateid = 10024,
    bad_stateid = 10025,
    bad_seqid = 10026,
    not_same = 10027,
    openmode = 10038,
    symlink = 10029,
    restorefh = 10030,
    attrnotsupp = 10032,
    no_grace = 10033,
    reclaim_bad = 10034,
    reclaim_conflict = 10035,
    badxdr = 10036,
    badname = 10041,
    locks_held = 10037,
    badowner = 10039,
    bad_range = 10042,
    op_illegal = 10044,
    badsession = 10052,
    badslot = 10053,
    complete_already = 10054,
    seq_misordered = 10063,
    sequence_pos = 10064,
    rep_too_big = 10066,
    rep_too_big_to_cache = 10067,
    retry_uncached_rep = 10068,
    op_not_in_session = 10071,
    too_many_ops = 10070,
    clientid_busy = 10074,
    seq_false_retry = 10076,
    not_only_op = 10081,
    wrong_type = 10083,
};

pub const exchgid_flag_use_non_pnfs: u32 = 0x0001_0000;
pub const create_session_flag_conn_back_chan: u32 = 0x0000_0002;
/// sr_status_flags (§18.46.3): the client has no backchannel left, and
/// the client must reclaim after a restart.
pub const seq4_status_cb_path_down: u32 = 0x0000_0001;
pub const seq4_status_restart_reclaim_needed: u32 = 0x0000_0100;
/// BIND_CONN_TO_SESSION's directions (§18.34.1): what the client asks
/// for (FORE 1, BACK 2, FORE_OR_BOTH 3, BACK_OR_BOTH 7) and what the
/// server answers (FORE 1, BACK 2, BOTH 3).
pub const cdfc4_fore: u32 = 0x1;
pub const cdfc4_back: u32 = 0x2;
pub const cdfc4_fore_or_both: u32 = 0x3;
pub const cdfc4_back_or_both: u32 = 0x7;
pub const cdfs4_fore: u32 = 0x1;
pub const cdfs4_back: u32 = 0x2;
pub const cdfs4_both: u32 = 0x3;
/// The callback program's version, and the two callback operations barge sends (§20).
pub const cb_version = 1;
pub const cb_recall: u32 = 4;
pub const cb_sequence: u32 = 11;
/// Delegations need the kernel to say when someone opens a file for
/// writing, and only Linux has the lease that does (fcntl F_SETLEASE).
pub const delegations = builtin.os.tag == .linux;
/// The signal the kernel sends when it breaks one of barge's leases: a
/// real-time one, because those queue, one per broken lease, where two
/// SIGIOs would merge into one; and Io.Threaded already uses SIGIO itself.
pub const lease_signal = 34; // SIGRTMIN + 2
/// The most a reply the client asks to have cached may be; ca_maxresponsesize_cached is granted no higher.
pub const reply_cache_bytes = 4096;
pub const ChannelAttrs = struct {
    headerpadsize: u32,
    maxrequestsize: u32,
    maxresponsesize: u32,
    maxresponsesize_cached: u32,
    maxoperations: u32,
    maxrequests: u32,
    rdma_ird: ?u32,

    pub fn read(r: *Xdr.Reader) !ChannelAttrs {
        var a: ChannelAttrs = undefined;
        a.headerpadsize = try r.word();
        a.maxrequestsize = try r.word();
        a.maxresponsesize = try r.word();
        a.maxresponsesize_cached = try r.word();
        a.maxoperations = try r.word();
        a.maxrequests = try r.word();
        const n = try r.word();
        if (n > 1) return error.BadLength;
        a.rdma_ird = if (n == 1) try r.word() else null;
        return a;
    }

    pub fn write(a: ChannelAttrs, w: *Xdr.Writer) !void {
        try w.word(a.headerpadsize);
        try w.word(a.maxrequestsize);
        try w.word(a.maxresponsesize);
        try w.word(a.maxresponsesize_cached);
        try w.word(a.maxoperations);
        try w.word(a.maxrequests);
        if (a.rdma_ird) |ird| {
            try w.word(1);
            try w.word(ird);
        } else try w.word(0);
    }
};

/// The data of a READ that the connection sends after the reply, straight
/// from the file to the socket, instead of through the reply buffer.
pub const Trailer = struct {
    file: Io.File,
    offset: u64,
    count: u32,
    /// The slot the READ ran on, so a reply that cannot be finished can be
    /// taken back (Part 5, exercise 2).
    slot: ?u32 = null,
    session: [16]u8 = undefined,
};

/// What this server will grant on a fore channel, whatever is asked.
pub const Limits = struct {
    max_request: u32 = (1 << 20) + 4096,
    max_response: u32 = (1 << 20) + 4096,
    max_cached: u32 = reply_cache_bytes,
    /// vNFS packs up to 256 operations into one compound (Chen et al., FAST '17, §4).
    max_ops: u32 = 256,
    slots: u32 = 64,
    /// The lease_time attribute, and how long a client may be silent
    /// before its record, session and opens are released (§8.3).
    lease: u32 = 90,
};

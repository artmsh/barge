//! NFSv4.1/4.2 wire constants and channel limits.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const Xdr = @import("../xdr.zig");
pub const Server = @import("server.zig");

/// The NFSv4 numbers are keel's, generated from the RFCs' XDR and shared
/// with tender (docs/shared-core.md). These names are what the rest of
/// barge calls them.
pub const nfs4 = @import("keel").nfs4;
pub const program = nfs4.program;
pub const version = nfs4.version;
pub const Proc = nfs4.Proc;
pub const Op = nfs4.Op;
pub const Status = nfs4.Status;
pub const seq4_status_recallable_state_revoked = nfs4.seq4_status_recallable_state_revoked;
/// The callback program's version, and the two callback operations barge sends (§20).
pub const cb_version = nfs4.cb_version;
pub const cb_recall: u32 = @backingInt(nfs4.CbOp.recall);
pub const cb_sequence: u32 = @backingInt(nfs4.CbOp.sequence);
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

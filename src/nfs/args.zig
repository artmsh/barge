//! The arguments of the COMPOUND header and of the session operations,
//! decoded from the request.
//!
//! Each function reads one structure from where the reader stands. With
//! `-Dxdr=kaitai` (the default) the reading is done by the parser generated
//! from `ksy/nfs4_xdr.ksy`; `-Dxdr=pure` keeps the hand-written sequence of
//! reads it replaced, which is the second half of every function here.
const std = @import("std");
const Xdr = @import("../xdr.zig");
const Rpc = @import("../rpc.zig");
const wire = @import("../wire.zig");
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const ChannelAttrs = protocol.ChannelAttrs;
const Gen = wire.Nfs4Xdr;

pub const CompoundHeader = struct { tag: []const u8, minorversion: u32, nops: u32 };

pub fn compoundHeader(r: *Xdr.Reader) !CompoundHeader {
    if (wire.generated) {
        const h = wire.decode(Gen.CompoundHeader, r, .failing) catch |err| return wire.garbage(err);
        return .{ .tag = h.tag.data, .minorversion = h.minorversion, .nops = h.num_ops };
    }
    return .{ .tag = try r.bytes(), .minorversion = try r.word(), .nops = try r.word() };
}

pub const Sequence = struct { sessionid: []const u8, sequenceid: u32, slotid: u32, highest: u32, cachethis: bool };

pub fn sequence(r: *Xdr.Reader) !Sequence {
    if (wire.generated) {
        const a = wire.decode(Gen.SequenceArgs, r, .failing) catch |err| return wire.garbage(err);
        return .{ .sessionid = a.sessionid, .sequenceid = a.sequenceid, .slotid = a.slotid, .highest = a.highest_slotid, .cachethis = a.cachethis != 0 };
    }
    return .{
        .sessionid = try r.fixed(16),
        .sequenceid = try r.word(),
        .slotid = try r.word(),
        .highest = try r.word(),
        .cachethis = try r.boolean(),
    };
}

pub const BindConn = struct { sessionid: []const u8, dir: u32 };

pub fn bindConn(r: *Xdr.Reader) !BindConn {
    if (wire.generated) {
        const a = wire.decode(Gen.BindConnArgs, r, .failing) catch |err| return wire.garbage(err);
        return .{ .sessionid = a.sessionid, .dir = a.dir };
    }
    const sessionid = try r.fixed(16);
    const dir = try r.word();
    _ = try r.boolean(); // bctsa_use_conn_in_rdma_mode: barge has TCP only
    return .{ .sessionid = sessionid, .dir = dir };
}

pub const ExchangeId = struct {
    verifier: []const u8,
    ownerid: []const u8,
    flags: u32,
    /// What the client says it is, when it says.
    domain: []const u8 = "",
    name: []const u8 = "",
};

pub fn exchangeId(r: *Xdr.Reader) !ExchangeId {
    if (wire.generated) {
        // room for the one implementation id the description allows
        var buf: [512]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const a = wire.decode(Gen.ExchangeIdArgs, r, fba.allocator()) catch |err| return switch (err) {
            error.ValidationNotEqual => error.StateProtectUnsupported,
            error.ValidationGreaterThan => error.BadLength,
            else => wire.garbage(err),
        };
        var out: ExchangeId = .{ .verifier = a.verifier, .ownerid = a.ownerid.data, .flags = a.flags };
        if (a.impl_ids.len == 1) {
            out.domain = a.impl_ids[0].domain.data;
            out.name = a.impl_ids[0].name.data;
        }
        return out;
    }
    var out: ExchangeId = .{ .verifier = try r.fixed(8), .ownerid = try r.bytes(), .flags = try r.word() };
    const state_protect = try r.word();
    if (state_protect != 0) return error.StateProtectUnsupported;
    const n_impl = try r.word();
    if (n_impl > 1) return error.BadLength;
    if (n_impl == 1) {
        out.domain = try r.bytes();
        out.name = try r.bytes();
        _ = try r.hyper(); // nii_date seconds
        _ = try r.word(); // nii_date nseconds
    }
    return out;
}

pub const CreateSession = struct { clientid: u64, seq: u32, flags: u32, fore: ChannelAttrs, back: ChannelAttrs, cb_program: u32 };

fn channelAttrs(c: Gen.ChannelAttrs) ChannelAttrs {
    return .{
        .headerpadsize = c.headerpadsize,
        .maxrequestsize = c.maxrequestsize,
        .maxresponsesize = c.maxresponsesize,
        .maxresponsesize_cached = c.maxresponsesize_cached,
        .maxoperations = c.maxoperations,
        .maxrequests = c.maxrequests,
        .rdma_ird = if (c.rdma_ird.len == 1) c.rdma_ird[0] else null,
    };
}

pub fn createSession(r: *Xdr.Reader) !CreateSession {
    if (wire.generated) {
        // The callback credentials are a list, and each AUTH_SYS one has a
        // group list. They are only logged, so they live as long as this call;
        // a request with more of them than fit here is refused as garbage.
        var buf: [8192]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const a = wire.decode(Gen.CreateSessionArgs, r, fba.allocator()) catch |err| return switch (err) {
            error.ValidationNotAnyOf => error.CallbackSecurityUnsupported,
            else => wire.garbage(err),
        };
        for (a.sec_parms) |parms| if (parms.sys) |sys| {
            log("    callback credentials: AUTH_SYS uid {d} gid {d} from \"{s}\"", .{ sys.uid, sys.gid, sys.machine.data });
        };
        return .{
            .clientid = a.clientid,
            .seq = a.sequence,
            .flags = a.flags,
            .fore = channelAttrs(a.fore_chan_attrs),
            .back = channelAttrs(a.back_chan_attrs),
            .cb_program = a.cb_program,
        };
    }
    const out: CreateSession = .{
        .clientid = try r.hyper(),
        .seq = try r.word(),
        .flags = try r.word(),
        .fore = try ChannelAttrs.read(r),
        .back = try ChannelAttrs.read(r),
        .cb_program = try r.word(),
    };
    const n_sec = try r.word();
    var i: u32 = 0;
    while (i < n_sec) : (i += 1) {
        const flavor: Rpc.AuthFlavor = @fromBackingInt(@intCast(try r.word()));
        switch (flavor) {
            .none => {},
            .sys => {
                _ = try r.word();
                const machine = try r.bytes();
                const uid = try r.word();
                const gid = try r.word();
                const gids = try r.word();
                var g: u32 = 0;
                while (g < gids) : (g += 1) _ = try r.word();
                log("    callback credentials: AUTH_SYS uid {d} gid {d} from \"{s}\"", .{ uid, gid, machine });
            },
            _ => return error.CallbackSecurityUnsupported,
        }
    }
    return out;
}

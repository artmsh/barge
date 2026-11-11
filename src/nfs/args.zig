//! The arguments of the COMPOUND header and of the session operations,
//! decoded from the request.
//!
//! Each function reads one structure from where the reader stands. With
//! `-Dxdr=kaitai` (the default) the reading is done by the parser generated
//! from `ksy/nfs4_xdr.ksy`; `-Dxdr=pure` keeps the hand-written sequence of
//! reads it replaced, which is the second half of every function here.
const std = @import("std");
const kaitai = @import("kaitai");
const Xdr = @import("../xdr.zig");
const Rpc = @import("../rpc.zig");
const wire = @import("../wire.zig");
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const ChannelAttrs = protocol.ChannelAttrs;
const Gen = wire.Gen;

pub const CompoundHeader = struct { tag: []const u8, minorversion: u32, nops: u32 };

pub fn compoundHeader(r: *Xdr.Reader) !CompoundHeader {
    if (wire.generated) return wire.decode(CompoundHeader, Gen.CompoundHeader, r);
    return .{ .tag = try r.bytes(), .minorversion = try r.word(), .nops = try r.word() };
}

pub const Sequence = struct { sessionid: []const u8, sequenceid: u32, slotid: u32, highest: u32, cachethis: bool };

pub fn sequence(r: *Xdr.Reader) !Sequence {
    if (wire.generated) return wire.decode(Sequence, Gen.SequenceArgs, r);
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
    if (wire.generated) return wire.decode(BindConn, Gen.BindConnArgs, r);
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
    if (wire.generated) return wire.decode(ExchangeId, Gen.ExchangeIdArgs, r);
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

pub fn createSession(r: *Xdr.Reader) !CreateSession {
    if (wire.generated) {
        const a = try wire.decode(Gen.CreateSessionArgs, Gen.CreateSessionArgs, r);
        for (0..a.num_sec_parms) |_| {
            const parms = try wire.decode(Gen.CallbackSecParms, Gen.CallbackSecParms, r);
            if (parms.sys) |sys| log("    callback credentials: AUTH_SYS uid {d} gid {d} from \"{s}\"", .{ sys.uid, sys.gid, sys.machine.value });
        }
        return kaitai.into(CreateSession, a);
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

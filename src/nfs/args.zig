//! The arguments of the COMPOUND header and of the session operations, decoded from the request.
//!
//! Each function reads one structure from where the reader stands. By default the parser generated
//! from `ksy/nfs4_xdr.ksy` does the reading; `-Dxdr=pure` keeps the hand-written reads it replaced,
//! the second half of every function here. PROP-15 holds the two to the same answers.
const std = @import("std");
const nfs4 = @import("keel").nfs4;
const kaitai = @import("kaitai");
const Xdr = @import("../xdr.zig");
const Rpc = @import("../rpc.zig");
const wire = @import("../wire.zig");
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const ChannelAttrs = protocol.ChannelAttrs;
const Gen = wire.Gen;

pub const CompoundHeader = struct { tag: []const u8, minorversion: u32, nops: u32 };
pub const Sequence = struct { sessionid: []const u8, sequenceid: u32, slotid: u32, highest: u32, cachethis: bool };
pub const BindConn = struct { sessionid: []const u8, dir: u32 };
pub const ExchangeId = struct {
    verifier: []const u8,
    ownerid: []const u8,
    flags: u32,
    /// With any but `none` the rest of the arguments is not read.
    state_protect: nfs4.StateProtectHow = .none,
    /// What the client says it is, when it says.
    domain: []const u8 = "",
    name: []const u8 = "",
};
pub const CreateSession = struct {
    clientid: u64,
    seq: u32,
    flags: u32,
    fore: ChannelAttrs,
    back: ChannelAttrs,
    cb_program: u32,
    /// Whether barge can call back with one of the credentials offered, or none was.
    callbacks: bool = true,
};

const selected = Decoder(wire.generated);
pub const compoundHeader = selected.compoundHeader;
pub const sequence = selected.sequence;
pub const bindConn = selected.bindConn;
pub const exchangeId = selected.exchangeId;
pub const createSession = selected.createSession;

pub fn Decoder(comptime generated: bool) type {
    return struct {
        pub fn compoundHeader(r: *Xdr.Reader) !CompoundHeader {
            if (generated) return wire.decode(CompoundHeader, Gen.CompoundHeader, r);
            return .{ .tag = try r.bytes(), .minorversion = try r.word(), .nops = try r.word() };
        }

        pub fn sequence(r: *Xdr.Reader) !Sequence {
            if (generated) return wire.decode(Sequence, Gen.SequenceArgs, r);
            return .{
                .sessionid = try r.fixed(16),
                .sequenceid = try r.word(),
                .slotid = try r.word(),
                .highest = try r.word(),
                .cachethis = try r.boolean(),
            };
        }

        pub fn bindConn(r: *Xdr.Reader) !BindConn {
            if (generated) return wire.decode(BindConn, Gen.BindConnArgs, r);
            const sessionid = try r.fixed(16);
            const dir = try r.word();
            _ = try r.boolean(); // bctsa_use_conn_in_rdma_mode: barge has TCP only
            return .{ .sessionid = sessionid, .dir = dir };
        }

        pub fn exchangeId(r: *Xdr.Reader) !ExchangeId {
            if (generated) {
                var out = try wire.decode(ExchangeId, Gen.ExchangeIdArgs, r);
                if (out.state_protect == .none) kaitai.update(&out, try wire.decode(Impl, Gen.ImplId, r));
                return out;
            }
            var out: ExchangeId = .{ .verifier = try r.fixed(8), .ownerid = try r.bytes(), .flags = try r.word() };
            out.state_protect = @fromBackingInt(try r.word());
            if (out.state_protect != .none) return out;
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

        pub fn createSession(r: *Xdr.Reader) !CreateSession {
            if (generated) {
                const a = try wire.decode(Gen.CreateSessionArgs, Gen.CreateSessionArgs, r);
                var out = kaitai.into(CreateSession, a);
                out.callbacks = a.num_sec_parms == 0;
                for (0..a.num_sec_parms) |_| {
                    const parms = try wire.decode(Gen.CallbackSecParms, Gen.CallbackSecParms, r);
                    if (parms.flavor != .gss) out.callbacks = true;
                    if (parms.sys) |sys| log("    callback credentials: AUTH_SYS uid {d} gid {d} from \"{s}\"", .{ sys.uid, sys.gid, sys.machine.value });
                }
                return out;
            }
            var out: CreateSession = .{
                .clientid = try r.hyper(),
                .seq = try r.word(),
                .flags = try r.word(),
                .fore = try ChannelAttrs.read(r),
                .back = try ChannelAttrs.read(r),
                .cb_program = try r.word(),
            };
            const n_sec = try r.word();
            out.callbacks = n_sec == 0;
            for (0..n_sec) |_| {
                const flavor: Rpc.AuthFlavor = @fromBackingInt(@intCast(try r.word()));
                switch (flavor) {
                    .none => out.callbacks = true,
                    .sys => {
                        out.callbacks = true;
                        _ = try r.word();
                        const machine = try r.bytes();
                        const uid = try r.word();
                        const gid = try r.word();
                        const gids = try r.word();
                        for (0..gids) |_| _ = try r.word();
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
            return out;
        }
    };
}

const Impl = struct { domain: []const u8 = "", name: []const u8 = "" };
